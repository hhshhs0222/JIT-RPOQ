//
//  AppModel.swift
//  JIT RPOQ
//

import Foundation
import Combine
import SwiftUI
import UIKit

struct LogEntry: Identifiable {
    let id = UUID()
    let time: Date
    let text: String
    let isError: Bool
}

enum PairingKind: String {
    case classic = "经典配对文件"
    case rpp = "RPP 配对文件（iOS 26）"
}

@MainActor
final class AppModel: ObservableObject {
    static let shared = AppModel()

    @Published var pairingExists = false
    @Published var pairingKind: PairingKind = .classic
    @Published var pairingMeta: [String: String] = [:]
    @Published var vpnConnected = false
    @Published var vpnPort: UInt16?
    @Published var vpnMessage = "未检测"
    @Published var apps: [InstalledApp] = []
    @Published var icons: [String: Data] = [:]
    @Published var isLoadingApps = false
    @Published var logs: [LogEntry] = []
    @Published var busyBundle: String?
    @Published var lastError: String?
    @Published var toast: String?

    @Published var autoMode: Bool {
        didSet { UserDefaults.standard.set(autoMode, forKey: "autoMode") }
    }
    @Published var useIOS26Script: Bool {
        didSet { UserDefaults.standard.set(useIOS26Script, forKey: "useIOS26Script") }
    }
    @Published var lastBundleID: String? {
        didSet { UserDefaults.standard.set(lastBundleID, forKey: "lastBundleID") }
    }
    @Published var favourites: Set<String> {
        didSet { UserDefaults.standard.set(Array(favourites), forKey: "favourites") }
    }

    /// 学习到的「必须靠 iOS 26 脚本才能用 JIT」的应用，下次直接走脚本模式
    @Published var scriptOnlyApps: Set<String> {
        didSet { UserDefaults.standard.set(Array(scriptOnlyApps), forKey: "scriptOnlyApps") }
    }

    /// 每个应用绑定的脚本名（"jit26" 表示内置 26 脚本，其它为自定义/导入脚本文件名）
    @Published var scriptAssignments: [String: String] {
        didSet { UserDefaults.standard.set(scriptAssignments, forKey: "scriptAssignments") }
    }

    @Published var language: String {
        didSet { UserDefaults.standard.set(language, forKey: "language") }
    }
    @Published var skyAnimation: Bool {
        didSet { UserDefaults.standard.set(skyAnimation, forKey: "skyAnimation") }
    }

    @Published var sessionBundle: String?
    /// 外部应用发来的 JIT 申请
    @Published var incomingRequest: JITRequest?
    /// 申请执行的当前阶段，驱动面板进度
    @Published var requestPhase: JITRequestPhase = .preparing
    /// 本次申请是否已经成功
    @Published var requestSucceeded = false
    @Published var homeRequest = UUID()
    @Published var batchRunning = false
    @Published var batchTotal = 0
    @Published var batchDone = 0
    private var vpnTimer: Timer?
    private var vpnProbing = false
    private var iconLoading = false
    private var didAutoRefresh = false
    var activeSession: JITSession?

    private init() {
        autoMode = UserDefaults.standard.object(forKey: "autoMode") as? Bool ?? true
        useIOS26Script = UserDefaults.standard.object(forKey: "useIOS26Script") as? Bool ?? true
        lastBundleID = UserDefaults.standard.string(forKey: "lastBundleID")
        favourites = Set(UserDefaults.standard.stringArray(forKey: "favourites") ?? [])
        scriptOnlyApps = Set(UserDefaults.standard.stringArray(forKey: "scriptOnlyApps") ?? [])
        scriptAssignments = UserDefaults.standard.dictionary(forKey: "scriptAssignments") as? [String: String] ?? [:]
        language = UserDefaults.standard.string(forKey: "language") ?? AppLanguage.zh.rawValue
        skyAnimation = UserDefaults.standard.object(forKey: "skyAnimation") as? Bool ?? true
        JITEngine.shared.setLogSink { [weak self] line in
            Task { @MainActor in self?.append(line, error: false) }
        }
        loadCachedIcons()
        refreshPairingState()
        probeVPN()
        startVPNMonitor()
    }

    private func startVPNMonitor() {
        vpnTimer?.invalidate()
        vpnTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.probeVPN() }
        }
        if let vpnTimer {
            RunLoop.main.add(vpnTimer, forMode: .common)
        }
    }

    // MARK: - 日志

    func append(_ text: String, error: Bool = false) {
        logs.append(LogEntry(time: Date(), text: text, isError: error))
        if logs.count > 800 { logs.removeFirst(logs.count - 800) }
    }

    func clearLogs() { logs.removeAll() }

    /// 打开作者仓库（系统浏览器）
    func openRepository() {
        guard let url = URL(string: "https://github.com/hjm98-rgb/JIT-RPOQ") else { return }
        UIApplication.shared.open(url)
    }

    /// 清空图标缓存
    func clearIconCache() {
        let dir = iconCacheDirectory()
        if let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for file in files { try? FileManager.default.removeItem(at: file) }
        }
        icons = [:]
        toast = L10n.t("settings.cacheDone", language)
        append("图标缓存已清理")
    }

    private func fail(_ error: Error) {
        lastError = error.localizedDescription
        append(error.localizedDescription, error: true)
    }

    // MARK: - 配对

    func refreshPairingState() {
        pairingExists = JITEngine.shared.hasPairingFile()
        guard pairingExists else {
            pairingMeta = [:]
            return
        }
        let url = JITEngine.shared.pairingFileURL()
        pairingMeta = JITEngine.shared.pairingMetadata(at: url)
        let hasCerts = (pairingMeta["HasHostCert"] == "1" && pairingMeta["HasDeviceCert"] == "1")
        pairingKind = (pairingMeta["UDID"] != nil || hasCerts) ? .classic : .rpp
        if let kind = UserDefaults.standard.string(forKey: "pairingKind"), let parsed = PairingKind(rawValue: kind) {
            pairingKind = parsed
        }
    }

    /// 导入配对文件。文件已由 DocumentPicker(asCopy) 复制进沙盒，直接读就行。
    /// kind 传 nil 时自动识别：能读出证书链的算经典，读不出结构的算 RPP。
    func importPairing(from url: URL, kind: PairingKind? = nil) {
        append("开始导入：\(url.lastPathComponent)")
        do {
            let accessing = url.startAccessingSecurityScopedResource()
            let data = try Data(contentsOf: url)
            if accessing { url.stopAccessingSecurityScopedResource() }

            guard data.count > 100 else {
                throw JITEngineError.pairingInvalid("文件内容太小，可能选错了")
            }

            let destination = JITEngine.shared.pairingFileURL()
            try data.write(to: destination, options: .atomic)

            let detected = kind ?? Self.detectKind(at: destination)
            if detected == .classic {
                throw JITEngineError.pairingInvalid("这是经典配对记录（只有 X.509 证书链），iOS 26 的隧道只认 RPP 配对文件（必须含 public_key / private_key / identifier）。请用「一键生成配对文件」或导出 RPP 格式的文件。")
            }
            _ = try JITEngine.shared.validatePairingFile(at: destination)
            UserDefaults.standard.set(detected.rawValue, forKey: "pairingKind")
            refreshPairingState()
            pairingKind = detected
            toast = "配对文件已导入：\(detected.rawValue)"
            append("已导入配对文件 \(url.lastPathComponent)（\(detected.rawValue)）")
        } catch {
            fail(error)
        }
    }

    static func detectKind(at url: URL) -> PairingKind {
        guard let data = try? Data(contentsOf: url),
              let object = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dict = object as? [String: Any] else {
            return .rpp
        }
        // 判定依据只有一个：有没有 RPP 的 Ed25519 钥匙对。
        // iOS 26 的隧道（tunnel_create_rppairing）只认 RPP 文件，
        // 纯 X.509 证书链的经典配对记录即使有 UDID 也喂不进去。
        if dict["public_key"] != nil, dict["private_key"] != nil {
            return .rpp
        }
        return .classic
    }

    /// iOS 27 本机配对完成后：配对文件已在沙盒里，直接校验 + 生效。

    func applyGeneratedPairing() {
        do {
            _ = try JITEngine.shared.validatePairingFile()
            UserDefaults.standard.set(PairingKind.rpp.rawValue, forKey: "pairingKind")
            pairingKind = .rpp
            refreshPairingState()
            toast = "本机配对完成，配对文件已自动导入"
            append("iOS 27 本机配对成功，配对文件已自动导入")
        } catch {
            fail(error)
        }
    }

    func importPairingFromText(_ text: String, kind: PairingKind = .classic) {
        do {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("<?xml") || trimmed.hasPrefix("<plist") || trimmed.hasPrefix("bplist") else {
                throw JITEngineError.pairingInvalid("内容不像 plist")
            }
            var data: Data
            if let raw = Data(base64Encoded: trimmed) {
                data = raw
            } else {
                data = Data(trimmed.utf8)
            }
            let destination = JITEngine.shared.pairingFileURL()
            try data.write(to: destination, options: .atomic)
            _ = try JITEngine.shared.validatePairingFile(at: destination)
            UserDefaults.standard.set(kind.rawValue, forKey: "pairingKind")
            refreshPairingState()
            pairingKind = kind
            toast = "配对文件已写入"
        } catch {
            fail(error)
        }
    }

    func deletePairing() {
        try? FileManager.default.removeItem(at: JITEngine.shared.pairingFileURL())
        refreshPairingState()
        toast = "已移除配对文件"
    }

    // MARK: - VPN

    func probeVPN(completion: ((Bool) -> Void)? = nil) {
        guard !vpnProbing else { return }
        vpnProbing = true
        Task.detached(priority: .utility) {
            let probe = JITEngine.shared.probeLoopback()
            await MainActor.run {
                self.vpnConnected = probe.ok
                self.vpnPort = probe.port
                self.vpnMessage = probe.message
                self.vpnProbing = false
                if probe.ok {
                    self.loadIconsIfNeeded()
                    if self.apps.isEmpty && self.pairingExists && !self.isLoadingApps && !self.didAutoRefresh {
                        self.didAutoRefresh = true
                        self.refreshApps()
                    }
                } else {
                    self.didAutoRefresh = false
                }
                completion?(probe.ok)
            }
        }
    }

    // MARK: - 图标

    private func iconCacheDirectory() -> URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("AppIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func loadCachedIcons() {
        let dir = iconCacheDirectory()
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        var loaded: [String: Data] = [:]
        for file in files where file.pathExtension == "png" {
            if let data = try? Data(contentsOf: file) {
                loaded[file.deletingPathExtension().lastPathComponent] = data
            }
        }
        icons = loaded
    }

    func icon(for bundleID: String) -> UIImage? {
        guard let data = icons[bundleID] else { return nil }
        return UIImage(data: data)
    }

    func loadIconsIfNeeded(force: Bool = false) {
        guard pairingExists, vpnConnected else { return }
        guard !iconLoading else { return }
        let missing = apps.filter { icons[$0.bundleID] == nil }.map(\.bundleID)
        guard !missing.isEmpty || force else { return }
        iconLoading = true
        let targets = force ? apps.map(\.bundleID) : missing

        Task.detached(priority: .utility) {
            var fetched: [String: Data] = [:]
            do {
                try JITEngine.shared.fetchIcons(bundleIDs: targets) { bundleID, data in
                    fetched[bundleID] = data
                    let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("AppIcons", isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    try? data.write(to: dir.appendingPathComponent("\(bundleID).png"))
                }
            } catch {
                await MainActor.run { self.append("图标加载中断：\(error.localizedDescription)", error: true) }
            }
            await MainActor.run {
                for (bundleID, data) in fetched {
                    self.icons[bundleID] = data
                }
                self.iconLoading = false
                if !fetched.isEmpty {
                    self.append("已加载 \(fetched.count) 个应用图标")
                }
            }
        }
    }

    /// 一键自检：配对文件 + VPN + 隧道 + 权限。
    func runDiagnostics() {
        append("开始自检…")
        guard pairingExists else {
            fail(JITEngineError.pairingMissing)
            return
        }
        do {
            _ = try JITEngine.shared.validatePairingFile()
            append("配对文件解析通过（\(pairingKind.rawValue)）")
        } catch {
            fail(error)
            return
        }
        probeVPN { ok in
            guard ok else {
                self.lastError = "VPN 未开启，隧道不可达"
                self.append("自检失败：VPN 未开启", error: true)
                return
            }
            Task.detached(priority: .userInitiated) {
                do {
                    let tunnel = try JITEngine.shared.createTunnelAuto { line in
                        Task { @MainActor in AppModel.shared.append(line) }
                    }
                    tunnel.close()
                    await MainActor.run {
                        self.append("隧道连接成功，配置完整")
                        self.toast = "自检通过"
                    }
                } catch {
                    await MainActor.run { self.fail(error) }
                }
            }
        }
    }

    // MARK: - 一键操作

    /// 一键补齐配置：校验配对 → 探测 VPN → 拉应用列表 → 预载图标
    func oneTapSetup() {
        guard pairingExists else {
            fail(JITEngineError.pairingMissing)
            return
        }
        append("一键补齐配置：开始")
        probeVPN { ok in
            guard ok else {
                self.lastError = "VPN 未开启，先把 LocalDevVPN 连上"
                self.append("一键补齐失败：VPN 未开启", error: true)
                return
            }
            self.runDiagnostics()
            self.refreshApps(force: true)
            self.loadIconsIfNeeded(force: true)
            self.toast = "配置已补齐"
        }
    }

    /// 批量开 JIT（逐个启动、逐个附加、逐个分离）
    func enableBatch(_ apps: [InstalledApp]) {
        let targets = apps.filter { $0.isJITCapable }
        guard !targets.isEmpty, !batchRunning else { return }
        guard pairingExists else {
            fail(JITEngineError.pairingMissing)
            return
        }
        batchRunning = true
        batchTotal = targets.count
        batchDone = 0
        let activeBundle = sessionBundle
        append("批量开启 JIT：共 \(targets.count) 个应用")

        Task.detached(priority: .userInitiated) {
            var okCount = 0
            for app in targets {
                if app.bundleID == activeBundle {
                    await MainActor.run { self.batchDone += 1 }
                    okCount += 1
                    continue
                }
                await MainActor.run {
                    self.busyBundle = app.bundleID
                    self.append(">>> 批量开启：\(app.name)")
                }
                do {
                    try JITEngine.shared.enableJIT(bundleID: app.bundleID) { line in
                        Task { @MainActor in AppModel.shared.append(line) }
                    }
                    okCount += 1
                } catch {
                    await MainActor.run {
                        self.append("失败：\(app.name) — \(error.localizedDescription)", error: true)
                    }
                }
                await MainActor.run {
                    self.batchDone += 1
                    self.busyBundle = nil
                }
            }
            await MainActor.run {
                self.batchRunning = false
                self.busyBundle = nil
                self.toast = "批量完成 \(okCount)/\(targets.count)"
                self.append("批量开启结束：成功 \(okCount)/\(targets.count)")
            }
        }
    }

    /// 把配对文件导出到「文件」App，其他 JIT 启动器可以直接拿去导入
    @discardableResult
    func exportPairingForOtherLaunchers() -> URL? {
        let source = JITEngine.shared.pairingFileURL()
        guard FileManager.default.fileExists(atPath: source.path) else {
            lastError = JITEngineError.pairingMissing.localizedDescription
            return nil
        }
        do {
            let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let dir = documents.appendingPathComponent("Export", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let destination = dir.appendingPathComponent("JITRPOQ-pairing.plist")
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: source, to: destination)
            toast = "已导出到 文件 App › JIT RPOQ › Export"
            append("配对文件已导出：\(destination.lastPathComponent)")
            return destination
        } catch {
            fail(error)
            return nil
        }
    }

    // MARK: - 应用

    func refreshApps(force: Bool = false) {
        guard pairingExists else {
            lastError = JITEngineError.pairingMissing.localizedDescription
            return
        }
        probeVPN()
        guard vpnConnected || force else {
            lastError = JITEngineError.loopbackUnreachable.localizedDescription
            return
        }
        isLoadingApps = true
        lastError = nil
        append("读取应用列表…")
        append(JITEngine.shared.pairingDiagnostics())

        Task.detached(priority: .userInitiated) {
            do {
                let list = try JITEngine.shared.fetchApps { line in
                    Task { @MainActor in AppModel.shared.append(line) }
                }
                await MainActor.run {
                    self.apps = list.sorted {
                        if $0.isJITCapable != $1.isJITCapable { return $0.isJITCapable }
                        return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                    }
                    self.isLoadingApps = false
                    self.append("读取到 \(list.count) 个应用，其中 \(list.filter { $0.isJITCapable }.count) 个可开 JIT")
                }
                await MainActor.run {
                    self.loadIconsIfNeeded()
                }
            } catch {
                await MainActor.run {
                    self.isLoadingApps = false
                    self.fail(error)
                }
            }
        }
    }

    func requestHome() {
        homeRequest = UUID()
    }

    /// iOS 27 无线配对生成的文件：直接导入并提示。
    func importGeneratedPairing(at url: URL, deviceName: String?) {
        importPairing(from: url, kind: .rpp)
        toast = deviceName.map { "配对完成：\($0)" } ?? "配对文件已生成"
    }

    /// 当前设备是否处在需要 JIT 脚本（iOS 26）的版本区间
    static var deviceNeedsScript: Bool {
        let version = UIDevice.current.systemVersion
        let major = Int(version.split(separator: ".").first ?? "0") ?? 0
        return major >= 26
    }

    /// 逐应用判定：
    /// - 手动指定脚本 / 已学习为「必须脚本」→ 脚本模式
    /// - iOS 26 起先用调试附加模式尝试，若目标进程随即死亡，说明它需要脚本接管 brk
    private func decideMode(app: InstalledApp, script: String?) -> (needsScript: Bool, text: String?) {
        if let script, !script.isEmpty { return (true, script) }
        if let assigned = assignedScript(for: app.bundleID), !assigned.isEmpty {
            return (true, assigned)
        }
        let mustScript = scriptOnlyApps.contains(app.bundleID)
        if mustScript || (Self.deviceNeedsScript && useIOS26Script && !canRunLegacy) {
            let text = Self.bundledScript
            return (text.isEmpty ? (false, nil) : (true, text))
        }
        return (false, nil)
    }

    /// iOS 26 起 JIT 必须在调试器持续守着 brk #0xf00d 时才可用，
    /// 「attach 完立刻 detach」的老路只会得到一个假成功。
    private var canRunLegacy: Bool {
        if #available(iOS 26.0, *) { return false }
        return true
    }

    func enable(_ app: InstalledApp, script: String? = nil) {
        busyBundle = app.bundleID
        lastError = nil
        append(">>> 开启 JIT：\(app.name) [\(app.bundleID)]")
        Task {
            do {
                try await performEnable(app, script: script, progress: nil)
            } catch {
                busyBundle = nil
                fail(error)
            }
        }
    }

    /// 真正执行开启流程。progress 为 nil 表示普通手动操作（不推进外部申请面板）。
    private func performEnable(_ app: InstalledApp,
                               script: String?,
                               progress: ((JITRequestPhase) -> Void)?) async throws {
        guard pairingExists else {
            busyBundle = nil
            throw JITEngineError.pairingMissing
        }

        let bundleID = app.bundleID
        let name = app.name
        let mode = decideMode(app: app, script: script)
        if mode.needsScript {
            append("自动判定：\(name) 需要 iOS 26 脚本接管 JIT 页，会话保持：开")
        } else {
            append("自动判定：\(name) 先试调试附加模式，若进程退出会自动改用脚本")
        }
        let scriptText = mode.text
        let bundledScript = Self.bundledScript

        let emit: (String) -> Void = { line in
            Task { @MainActor in AppModel.shared.append(line) }
        }

        if mode.needsScript, let scriptText {
            progress?(.runningScript)
            do {
                let session = try await Task.detached(priority: .userInitiated) {
                    try JITEngine.shared.startSession(bundleID: bundleID, script: scriptText, log: emit)
                }.value
                session.onFinish = {
                    Task { @MainActor in
                        if self.sessionBundle == bundleID {
                            self.sessionBundle = nil
                            BackgroundKeepAlive.shared.stop()
                            self.append("JIT 会话已结束：\(name)")
                        }
                    }
                }
                progress?(.keepingAlive)
                self.activeSession?.close()
                self.activeSession = session
                self.sessionBundle = bundleID
                self.busyBundle = nil
                self.lastBundleID = bundleID
                self.toast = "\(name) 的 JIT 会话已接管"
                self.append("JIT 会话运行中：\(name)，已开启后台保活")
                BackgroundKeepAlive.shared.start()

                // 真成功判定：脚本必须真的为它标记过 JIT 页，而不是「进程没崩」
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if session.stats.preparedRegions > 0 {
                    self.append("\(name) 已真实握手：标记 \(session.stats.preparedRegions) 段 JIT 内存（\(session.stats.preparedBytes) 字节）")
                    self.toast = "\(name) 的 JIT 已真正开启"
                } else {
                    self.append("\(name) 会话在线，但还没收到 JIT 页申请：应用可能尚未需要 JIT，或它不实现 brk #0xf00d 协议", error: true)
                }
                return
            } catch {
                append("脚本模式未建立：\(error.localizedDescription)，改用调试附加模式", error: true)
            }
        }

        progress?(.launchingApp)
        do {
            let pid = try await Task.detached(priority: .userInitiated) {
                try JITEngine.shared.enableJIT(bundleID: bundleID, log: emit)
            }.value
            progress?(.attaching)
            self.lastBundleID = bundleID
            self.append("JIT 已开启：\(name)（PID \(pid)）")

            // 附加模式跑不动的应用，进程会在几秒内退出
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let fallbackScript = bundledScript
            if !Self.processIsAlive(pid: pid), !fallbackScript.isEmpty {
                self.scriptOnlyApps.insert(bundleID)
                self.append("检测到 \(name) 在附加模式下退出，判定为需要 iOS 26 脚本，自动重新开启", error: true)
                progress?(.runningScript)
                let session = try await Task.detached(priority: .userInitiated) {
                    try JITEngine.shared.startSession(bundleID: bundleID, script: fallbackScript, log: emit)
                }.value
                session.onFinish = {
                    Task { @MainActor in
                        if self.sessionBundle == bundleID {
                            self.sessionBundle = nil
                            BackgroundKeepAlive.shared.stop()
                            self.append("JIT 会话已结束：\(name)")
                        }
                    }
                }
                progress?(.keepingAlive)
                self.activeSession?.close()
                self.activeSession = session
                self.sessionBundle = bundleID
                self.busyBundle = nil
                self.toast = "\(name) 的 JIT 已开启（脚本模式）"
                BackgroundKeepAlive.shared.start()
                return
            }

            self.busyBundle = nil
            self.toast = "\(name) 的 JIT 已开启"
        } catch {
            self.busyBundle = nil
            throw error
        }
    }

    // MARK: - 外部申请

    /// 执行一次外部应用发来的 JIT 申请
    func execute(_ request: JITRequest) async {
        requestPhase = .preparing
        requestSucceeded = false
        busyBundle = request.bundleID
        try? await Task.sleep(nanoseconds: 220_000_000)

        guard pairingExists else {
            requestPhase = .failed(JITEngineError.pairingMissing.localizedDescription)
            busyBundle = nil
            return
        }

        requestPhase = .checkingPairing
        do {
            _ = try JITEngine.shared.validatePairingFile()
        } catch {
            requestPhase = .failed(error.localizedDescription)
            busyBundle = nil
            return
        }

        // 应用列表可能还没拉，等一小会儿
        var target = app(named: request.bundleID)
        if target == nil {
            refreshApps(force: true)
            for _ in 0..<20 {
                try? await Task.sleep(nanoseconds: 450_000_000)
                if let found = app(named: request.bundleID) { target = found; break }
            }
        }
        guard let target else {
            requestPhase = .failed("设备上没有找到 \(request.bundleID)，请确认应用已安装")
            busyBundle = nil
            return
        }

        requestPhase = .connectingTunnel
        var reachable = false
        for _ in 0..<4 {
            let probe = await Task.detached(priority: .utility) {
                JITEngine.shared.probeLoopback()
            }.value
            if probe.ok {
                reachable = true
                vpnConnected = true
                vpnPort = probe.port
                vpnMessage = probe.message
                break
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
        }
        guard reachable else {
            requestPhase = .failed("LocalDevVPN 未连接，无法建立隧道")
            busyBundle = nil
            return
        }

        requestPhase = .launchingApp
        do {
            try await performEnable(target, script: request.script) { [weak self] phase in
                Task { @MainActor in self?.requestPhase = phase }
            }
            requestPhase = .keepingAlive
            requestSucceeded = true
            requestPhase = .returning
            append("外部申请已完成：\(request.displayName)")
            if request.autoReturn, returnURL(request) != nil {
                try? await Task.sleep(nanoseconds: 550_000_000)
                returnToCaller()
            } else {
                requestPhase = .finished
            }
        } catch {
            requestPhase = .failed(error.localizedDescription)
            busyBundle = nil
        }
    }

    private func returnURL(_ request: JITRequest) -> URL? {
        if let url = request.returnURL { return url }
        // 没有显式回跳地址时，直接用隧道把目标应用拉到前台
        return nil
    }

    /// 回到调用方应用
    func returnToCaller() {
        guard let request = incomingRequest else { return }
        if let url = request.returnURL {
            append("回跳：\(url.absoluteString)")
            UIApplication.shared.open(url, options: [:]) { [weak self] ok in
                Task { @MainActor in
                    guard let self else { return }
                    if ok {
                        self.incomingRequest = nil
                        self.requestPhase = .finished
                    } else {
                        self.append("回跳失败，改用隧道启动目标应用", error: true)
                        self.launchRequestedApp()
                    }
                }
            }
            return
        }
        launchRequestedApp()
    }

    private func launchRequestedApp() {
        guard let request = incomingRequest else { return }
        let bundleID = request.bundleID
        let name = request.displayName
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try JITEngine.shared.launchApp(bundleID: bundleID) { line in
                        Task { @MainActor in AppModel.shared.append(line) }
                    }
                }.value
                append("已切回 \(name)")
            } catch {
                append("切回失败：\(error.localizedDescription)", error: true)
            }
            incomingRequest = nil
            requestPhase = .finished
        }
    }

    func cancelIncomingRequest() {
        incomingRequest = nil
        requestPhase = .preparing
        requestSucceeded = false
        busyBundle = nil
    }

    nonisolated static func processIsAlive(pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        errno = 0
        let result = kill(pid, 0)
        if result == 0 { return true }
        // 权限不足说明进程存在但不可发信号，按存活处理
        return errno == EPERM
    }

    func launchOnly(_ app: InstalledApp) {
        busyBundle = app.bundleID
        Task.detached(priority: .userInitiated) {
            do {
                try JITEngine.shared.launchApp(bundleID: app.bundleID) { line in
                    Task { @MainActor in AppModel.shared.append(line) }
                }
                await MainActor.run {
                    self.busyBundle = nil
                    self.toast = "已启动 \(app.name)"
                }
            } catch {
                await MainActor.run {
                    self.busyBundle = nil
                    self.fail(error)
                }
            }
        }
    }

    func stopSession() {
        activeSession?.close()
        activeSession = nil
        sessionBundle = nil
        BackgroundKeepAlive.shared.stop()
        toast = "JIT 会话已停止"
    }

    func app(named bundleID: String) -> InstalledApp? {
        apps.first { $0.bundleID == bundleID }
    }

    func toggleFavourite(_ app: InstalledApp) {
        if favourites.contains(app.bundleID) {
            favourites.remove(app.bundleID)
        } else {
            favourites.insert(app.bundleID)
        }
    }

    // MARK: - 脚本

    /// 自定义脚本目录（与「脚本」页一致）
    static var scriptsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Scripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 可分配的全部脚本标签
    static func availableScriptNames() -> [String] {
        let custom = (try? FileManager.default.contentsOfDirectory(atPath: scriptsDirectory.path))?
            .filter { $0.hasSuffix(".js") }
            .sorted() ?? []
        return ["jit26"] + custom
    }

    /// 绑定在这个应用上的脚本内容；没绑定返回 nil
    func assignedScript(for bundleID: String) -> String? {
        guard let name = scriptAssignments[bundleID] else { return nil }
        if name == "jit26" { return Self.bundledScript }
        let url = Self.scriptsDirectory.appendingPathComponent(name)
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// 分配 / 取消分配（name 为 nil 表示取消）
    func assignScript(_ name: String?, to bundleID: String) {
        if let name {
            scriptAssignments[bundleID] = name
            append("已为 \(bundleID) 分配脚本：\(name)")
        } else {
            scriptAssignments.removeValue(forKey: bundleID)
            append("已取消 \(bundleID) 的脚本分配")
        }
    }

    static var bundledScript: String { loadScript(named: "jit26") ?? "" }

    static func loadScript(named name: String) -> String? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "js") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    /// 用脚本给最后使用的应用开 JIT。
    func runScriptOnLastApp() {
        guard let bundleID = lastBundleID, let app = app(named: bundleID) else {
            lastError = "还没有目标应用，先在「应用」页开一次 JIT。"
            return
        }
        enable(app, script: Self.bundledScript)
    }

    // MARK: - 自动开启

    enum VPNKind: String {
        case salute = "salutevpn"
        case localdev = "localdevvpn"

        var displayName: String {
            switch self {
            case .salute: return "saluteVPN"
            case .localdev: return "LocalDevVPN"
            }
        }

        var installURL: String {
            switch self {
            case .salute: return "https://github.com/hhshhs0222/saluteVPN/releases"
            case .localdev: return "https://apps.apple.com/us/app/localdevvpn/id6755608044"
            }
        }
    }

    /// 两个隧道 App 都支持 enable 链接：打开即自动连接，连上后按 scheme 回跳本 App。
    func openVPN(_ kind: VPNKind) {
        guard let url = URL(string: "\(kind.rawValue)://enable?scheme=jitrpoq") else { return }
        append("正在打开 \(kind.displayName) 并自动连接…")
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            guard !opened else { return }
            Task { @MainActor in
                self?.append("没打开 \(kind.displayName)：可能没安装。", error: true)
                if let fallback = URL(string: kind.installURL) {
                    UIApplication.shared.open(fallback)
                }
            }
        }
    }

    /// 旧入口保留：等价于打开 LocalDevVPN。
    func openLocalDevVPN() { openVPN(.localdev) }

    func handleURL(_ url: URL) {
        guard let scheme = url.scheme?.lowercased(), scheme == "jitrpoq" else { return }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let bundle = comps?.queryItems?.first(where: { $0.name == "bundle" || $0.name == "bundleId" })?.value
        let action = url.host?.lowercased() ?? ""

        switch action {
        case "", "vpn":
            append("已回到 JIT RPOQ，重新检测 VPN")
            probeVPN()
        case "enable", "jit", "auto":
            // 外部应用主动申请：优先走完整申请流程（带面板、脚本、回跳）
            if let request = JITRequest.parse(url) {
                append("收到 JIT 申请：\(request.bundleID)（来自 \(request.displaySource)）")
                incomingRequest = request
                requestPhase = .preparing
                return
            }
            // 只有 bundle 参数的旧式链接，保持兼容
            guard let bundle else {
                lastError = "链接缺少 bundle 参数"
                return
            }
            let legacy = JITRequest(bundleID: bundle, appName: nil, sourceName: nil,
                                    script: nil, scriptRequired: false,
                                    returnURL: nil, autoReturn: false)
            incomingRequest = legacy
            requestPhase = .preparing
        case "launch":
            if let bundle, let app = app(named: bundle) {
                launchOnly(app)
            } else {
                refreshApps()
            }
        case "vpn":
            append("LocalDevVPN 已连上，重新检测")
            probeVPN()
        case "importpairing":
            toast = "请点「导入配对文件」"
        default:
            break
        }
    }

    /// 应用列表刷新完成后，补一次图标，供申请面板显示真实图标。
    func consumePendingAuto() {
        guard incomingRequest != nil else { return }
        loadIconsIfNeeded()
    }
}
