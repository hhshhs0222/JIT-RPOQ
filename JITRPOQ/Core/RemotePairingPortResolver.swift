//
//  RemotePairingPortResolver.swift
//  JIT RPOQ
//
//  设备每次通告的 RemotePairing 端口不一定是 49152，写死会撞空（对端 RST）。
//  这里用 Bonjour 浏览 `_remotepairing._tcp`，优先取回环接口上的那条，
//  再从连接的真实远端端点读出端口号；取不到才退回 49152。
//

import Foundation
import Network

enum RemotePairingPortResolver {

    static let fallback: UInt16 = 49152

    private static let lock = NSLock()
    private static var lastDescription = "尚未尝试"

    /// 最近一次选中的端点描述，便于日志定位。
    static var lastAttempt: String {
        lock.lock()
        defer { lock.unlock() }
        return lastDescription
    }

    private static func record(_ text: String) {
        lock.lock()
        lastDescription = text
        lock.unlock()
    }

    /// 解析端口；NWBrowser 拿不到时用 NetServiceBrowser 再扫一遍，都失败才返回 nil。
    static func resolvePort(timeout: TimeInterval = 5) -> (port: UInt16, source: String)? {
        if let result = Worker().run(timeout: timeout) {
            record("\(result.source) 端口 \(result.port)")
            return result
        }
        if let result = NetServiceWorker().run(timeout: timeout) {
            record("\(result.source) 端口 \(result.port)")
            return result
        }
        record("NWBrowser 与 NetServiceBrowser 均未发现 _remotepairing 服务")
        return nil
    }

    private final class Worker {
        private let queue = DispatchQueue(label: "com.rpoq.remotepairing.discovery")
        private let done = DispatchSemaphore(value: 0)
        private var browser: NWBrowser?
        private var connection: NWConnection?
        private var port: UInt16?
        private var source = "Bonjour"
        private var finished = false
        private var sawLoopback = false

        func run(timeout: TimeInterval) -> (port: UInt16, source: String)? {
            queue.async { [weak self] in self?.startBrowser() }
            _ = done.wait(timeout: .now() + timeout)
            return queue.sync { () -> (port: UInt16, source: String)? in
                finish()
                guard let port, port != 0 else { return nil }
                return (port, source)
            }
        }

        private func startBrowser() {
            guard !finished else { return }
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true

            let browser = NWBrowser(
                for: .bonjour(type: "_remotepairing._tcp", domain: "local."),
                using: parameters
            )
            self.browser = browser

            browser.browseResultsChangedHandler = { [weak self] results, _ in
                guard let self, !self.finished else { return }
                let candidates = results.filter { result in
                    if case .service = result.endpoint { return true }
                    return false
                }
                // 优先回环接口：设备与自己在同一条 utun 上时，只有 lo 那条可达。
                let chosen = candidates.first { result in
                    result.interfaces.contains { $0.name.hasPrefix("lo") }
                } ?? candidates.first
                guard let chosen else { return }
                let isLoopback = chosen.interfaces.contains { $0.name.hasPrefix("lo") }
                if self.connection != nil && (self.sawLoopback || !isLoopback) { return }
                self.sawLoopback = isLoopback
                self.connection?.cancel()

                let connection = NWConnection(to: chosen.endpoint, using: parameters)
                self.connection = connection
                connection.stateUpdateHandler = { [weak self] state in
                    guard let self, !self.finished else { return }
                    switch state {
                    case .ready, .waiting:
                        self.readPort()
                    case .failed:
                        self.finish()
                    default:
                        break
                    }
                }
                connection.start(queue: self.queue)
            }

            browser.stateUpdateHandler = { [weak self] state in
                if case .failed = state { self?.finish() }
            }
            browser.start(queue: queue)
        }

        private func readPort() {
            guard let connection, !finished else { return }
            guard case .hostPort(_, let port) = connection.currentPath?.remoteEndpoint,
                  port.rawValue != 0 else { return }
            self.port = port.rawValue
            source = sawLoopback ? "Bonjour(回环)" : "Bonjour"
            finish()
        }

        private func finish() {
            guard !finished else { return }
            finished = true
            browser?.cancel()
            connection?.cancel()
            done.signal()
        }
    }
}


/// 老 API 兜底：部分系统版本上只有 NetService 能解析出 lo 接口上的 `_remotepairing`。
private final class NetServiceWorker: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {

    private let done = DispatchSemaphore(value: 0)
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var best: (port: UInt16, loopback: Bool)?

    func run(timeout: TimeInterval) -> (port: UInt16, source: String)? {
        browser.delegate = self
        browser.includesPeerToPeer = true
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        let deadline = Date().addingTimeInterval(timeout)
        while best == nil && Date() < deadline {
            RunLoop.current.run(until: min(deadline, Date().addingTimeInterval(0.05)))
        }
        browser.stop()
        services.forEach { $0.stop() }
        guard let best, best.port != 0 else { return nil }
        return (best.port, best.loopback ? "NetService(回环)" : "NetService")
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        services.append(service)
        service.delegate = self
        service.resolve(withTimeout: 4)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        done.signal()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard sender.port > 0, sender.port <= Int(UInt16.max) else { return }
        let loopback = (sender.addresses ?? []).contains { Self.isLoopback($0) }
        if let current = best, current.loopback, !loopback { return }
        best = (UInt16(sender.port), loopback)
        done.signal()
    }

    private static func isLoopback(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: sockaddr.self) else { return false }
            switch Int32(base.pointee.sa_family) {
            case AF_INET:
                let addr = raw.load(as: sockaddr_in.self)
                return UInt32(bigEndian: addr.sin_addr.s_addr) == 0x7F00_0001
            case AF_INET6:
                let addr6 = raw.load(as: sockaddr_in6.self)
                var v6 = addr6.sin6_addr
                let bytes = withUnsafeBytes(of: &v6) { Array($0) }
                return bytes.count == 16 && bytes.prefix(15).allSatisfy { $0 == 0 } && bytes[15] == 1
            default:
                return false
            }
        }
    }
}
