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

    /// 解析端口；失败返回 nil（调用方自己决定退回哪个端口）。
    static func resolvePort(timeout: TimeInterval = 5) -> (port: UInt16, source: String)? {
        let worker = Worker()
        let result = worker.run(timeout: timeout)
        if let result {
            record("\(result.source) 端口 \(result.port)")
        } else {
            record("未发现 _remotepairing 服务（退回默认端口）")
        }
        return result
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
