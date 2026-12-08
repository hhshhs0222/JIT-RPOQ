//
//  JITRequest.swift
//  JIT RPOQ
//
//  外部应用主动申请 JIT 的请求模型与 URL 解析。
//

import Foundation

/// 一次来自外部应用的 JIT 申请
struct JITRequest: Identifiable, Equatable {
    let id = UUID()
    /// 目标应用 Bundle ID
    let bundleID: String
    /// 目标应用显示名（外部传入，可能为空）
    let appName: String?
    /// 调用方名字（外部传入，仅用于显示）
    let sourceName: String?
    /// 该应用需要运行的脚本；nil 表示由启动器自行判定
    let script: String?
    /// 是否由调用方要求「必须走脚本」
    let scriptRequired: Bool
    /// 完成后回跳的地址（一般是调用方的自定义 scheme）
    let returnURL: URL?
    /// 完成后是否自动回跳
    let autoReturn: Bool

    /// 界面上展示的名称
    var displayName: String {
        if let appName, !appName.isEmpty { return appName }
        return bundleID
    }

    var displaySource: String {
        if let sourceName, !sourceName.isEmpty { return sourceName }
        return "外部应用"
    }

    // MARK: - 解析

    /// 解析 jitrpoq://enable?... 形式的链接
    /// 支持的参数：
    ///   bundle / bundleId   目标应用 Bundle ID（必填）
    ///   name                目标应用名称（用于界面显示）
    ///   from                调用方名称（用于界面显示）
    ///   script              内联 JS 脚本（URL 编码）
    ///   script64            内联 JS 脚本（Base64，避免特殊字符被截断）
    ///   scriptname          使用启动器内置脚本，目前支持 jit26
    ///   require_script=1    强制走脚本模式
    ///   back                完成后回跳的完整 URL
    ///   auto=0              不自动回跳
    @MainActor
    static func parse(_ url: URL) -> JITRequest? {
        guard url.scheme?.lowercased() == "jitrpoq" else { return nil }
        let host = (url.host ?? "").lowercased()
        guard ["enable", "jit", "auto"].contains(host) else { return nil }

        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let items = comps?.queryItems ?? []

        func value(_ names: [String]) -> String? {
            for name in names {
                if let item = items.first(where: { $0.name.lowercased() == name }),
                   let v = item.value, !v.isEmpty {
                    return v
                }
            }
            return nil
        }

        guard let bundle = value(["bundle", "bundleid", "id"]) else { return nil }
        // Bundle ID 只允许字母数字和点，防止把奇怪的字符串塞进隧道
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_")
        guard bundle.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }

        var script: String?
        if let encoded = value(["script64"]), let data = Data(base64Encoded: encoded) {
            script = String(data: data, encoding: .utf8)
        } else if let inline = value(["script"]) {
            script = inline
        } else if let key = value(["scriptname"]) {
            switch key.lowercased() {
            case "jit26", "default", "ios26":
                script = AppModel.bundledScript
            default:
                script = AppModel.loadScript(named: key)
            }
        }

        let requireScript = value(["require_script", "requirescript"]) == "1"

        let backValue = value(["back", "return", "callback"])
        let returnURL = backValue.flatMap { URL(string: $0) }

        let autoReturn = value(["auto"]) != "0"

        return JITRequest(
            bundleID: bundle,
            appName: value(["name", "app"]),
            sourceName: value(["from", "source"]),
            script: (script?.isEmpty == false) ? script : nil,
            scriptRequired: requireScript,
            returnURL: returnURL,
            autoReturn: autoReturn
        )
    }
}

/// 申请执行阶段，驱动界面上的进度
enum JITRequestPhase: Equatable {
    case preparing
    case checkingPairing
    case connectingTunnel
    case launchingApp
    case attaching
    case runningScript
    case keepingAlive
    case returning
    case finished
    case failed(String)

    var title: String {
        switch self {
        case .preparing: return "收到申请"
        case .checkingPairing: return "检查配对文件"
        case .connectingTunnel: return "连接 RPP 隧道"
        case .launchingApp: return "启动目标应用"
        case .attaching: return "附加调试并开启 JIT"
        case .runningScript: return "运行 JIT 脚本"
        case .keepingAlive: return "保持会话"
        case .returning: return "返回应用"
        case .finished: return "完成"
        case .failed: return "失败"
        }
    }

    var progress: Double {
        switch self {
        case .preparing: return 0.04
        case .checkingPairing: return 0.14
        case .connectingTunnel: return 0.30
        case .launchingApp: return 0.46
        case .attaching: return 0.64
        case .runningScript: return 0.82
        case .keepingAlive: return 0.94
        case .returning: return 1.0
        case .finished: return 1.0
        case .failed: return 1.0
        }
    }

    var stepIndex: Int {
        switch self {
        case .preparing, .checkingPairing: return 0
        case .connectingTunnel: return 1
        case .launchingApp: return 2
        case .attaching: return 3
        case .runningScript: return 4
        case .keepingAlive, .returning, .finished, .failed: return 5
        }
    }
}