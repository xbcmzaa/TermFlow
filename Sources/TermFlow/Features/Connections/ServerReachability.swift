import Foundation
import Network

// MARK: - 服务器 TCP 探活（v0.28.2：中央服务器表格「在线」状态）
//
// 只测 host:port TCP 可达（不发 SSH 认证、不用凭据、无锁号风险）：
// 可达 = 端口开放（绿点「在线」）；不可达 = 拒绝/超时；串口会话无 host 不探。
// 结果带时间戳缓存，同一会话 30 秒内不重复探测；并发去重（in-flight 不重发）。

@MainActor
final class ServerReachability: ObservableObject {

    /// 单台结果：nil = 探测中/未知
    @Published private(set) var results: [UUID: Bool] = [:]
    @Published private(set) var lastProbedAt: Date?

    private struct ProbeState {
        var cached: (reachable: Bool, at: Date)?
        var inFlight = false
    }
    private var states: [UUID: ProbeState] = [:]
    /// 单次探测超时（秒）
    nonisolated static let timeout: TimeInterval = 3
    /// 结果缓存有效期（秒）
    nonisolated static let cacheTTL: TimeInterval = 30

    /// 探测一台（去抖：30s 内有缓存直接用；in-flight 忽略）
    func probeIfNeeded(_ config: SessionConfig) {
        guard config.proto != .serial, !config.host.isEmpty else { return }
        guard let port = config.proto.defaultPort ?? Optional(config.port) else { return }
        var state = states[config.id] ?? ProbeState()
        if let cached = state.cached,
           Date().timeIntervalSince(cached.at) < Self.cacheTTL { return }
        guard !state.inFlight else { return }
        state.inFlight = true
        states[config.id] = state
        results[config.id] = nil

        let host = config.host
        let id = config.id
        Task {
            let reachable = await Self.tcpReachable(host: host, port: port)
            var st = states[id] ?? ProbeState()
            st.inFlight = false
            st.cached = (reachable, Date())
            states[id] = st
            results[id] = reachable
            lastProbedAt = Date()
        }
    }

    /// 批量探测（表格刷新/定时触发；跳过缓存内的）
    func probeAll(_ configs: [SessionConfig]) {
        for config in configs {
            probeIfNeeded(config)
        }
    }

    /// 清缓存强刷（手动刷新按钮）
    func invalidate() {
        states.removeAll()
        results.removeAll()
    }

    /// TCP 连接探测（static 网络域；NWConnection 独立实例互不干扰）
    nonisolated private static func tcpReachable(host: String, port: Int) async -> Bool {
        guard let portNumber = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return false }
        let nwPort = portNumber
        let queue = DispatchQueue(label: "termflow.reachability")
        return await withCheckedContinuation { continuation in
            let conn = NWConnection(
                host: NWEndpoint.Host(host),
                port: nwPort,
                using: .tcp
            )
            let resumed = StateLock()
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.claim() {
                        conn.cancel()
                        continuation.resume(returning: true)
                    }
                case .failed, .cancelled:
                    if resumed.claim() {
                        continuation.resume(returning: false)
                    }
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                if resumed.claim() {
                    conn.cancel()
                    continuation.resume(returning: false)
                }
            }
        }
    }

    /// 一次性锁（state handler / 超时竞速，只放行一次）
    private final class StateLock: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        func claim() -> Bool {
            lock.lock(); defer { lock.unlock() }
            guard !claimed else { return false }
            claimed = true
            return true
        }
    }
}
