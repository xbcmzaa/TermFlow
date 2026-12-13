import Foundation
import Citadel
import NIOCore

// MARK: - 跳板链数据模型

/// 一跳连接描述（凭据已在 MainActor 解析完毕，Sendable 可安全跨域）
/// 目标会话与跳板会话共用此结构
struct SSHHop: Sendable {
    let config: SessionConfig
    let credentials: TerminalSession.Credentials
    let hostKeyDecider: @Sendable (HostKeyChallenge) async -> Bool
    /// TF-OPS-01 Phase 3：该跳的代理路由（已解析完毕，可直接跨域）。
    let proxy: SSHProxyRoute

    init(config: SessionConfig,
         credentials: TerminalSession.Credentials,
         hostKeyDecider: @escaping @Sendable (HostKeyChallenge) async -> Bool,
         proxy: SSHProxyRoute = .direct) {
        self.config = config
        self.credentials = credentials
        self.hostKeyDecider = hostKeyDecider
        self.proxy = proxy
    }
}

/// 连接计划（决定目标会话如何建连；Sendable）
enum SSHJumpPlan: Sendable {
    /// 无跳板：直连目标
    case direct
    /// 经跳板链（外 → 内，不含目标）
    case via([SSHHop])
    /// 拓扑无效（成环 / 引用的跳板会话已被删除）：连接时明确报错，绝不静默降级直连（安全红线）
    case broken(String)
}

/// 一次完整 SSH 连接：目标客户端 + 跳板链（关闭联动）
/// SSHClient 非 Sendable → 本结构仅在 nonisolated 网络域内流转
/// （与各会话现有的 client 存储模式一致，不跨隔离域发送）
struct SSHConnection {
    /// 目标（最后一跳）客户端
    let client: SSHClient
    /// 跳板链（外 → 内，非空时连接关闭须联动）
    private(set) var bastions: [SSHClient]
    /// 本次连接使用的本地代理桥（关闭时回收监听器；通常 0 或 1 个）
    private(set) var bridges: [LocalProxyBridge] = []

    /// 关闭目标后按内 → 外关闭跳板，最后停止代理桥监听
    func close() async {
        try? await client.close()
        for bastion in bastions.reversed() {
            try? await bastion.close()
        }
        for bridge in bridges {
            bridge.stop()
        }
    }
}

// MARK: - 跳板拓扑解析（纯函数，可测）

/// 从会话库拓扑解析跳板链
enum SSHHopChain {

    /// 解析目标的跳板配置链（外 → 内，不含目标）
    /// - Returns: 无跳板返回 `[]`；成环或引用缺失返回 `nil`（调用方应视为配置无效）
    static func resolve(allSessions: [SessionConfig], target: SessionConfig) -> [SessionConfig]? {
        guard target.jumpSessionID != nil else { return [] }
        var visited: Set<UUID> = [target.id]
        var chain: [SessionConfig] = []
        var cursor: SessionConfig? = target
        while let jumpID = cursor?.jumpSessionID {
            guard let bastion = allSessions.first(where: { $0.id == jumpID }) else {
                return nil // 引用的跳板会话不存在（已删除）
            }
            guard !visited.contains(bastion.id) else {
                return nil // 成环（A→B→…→A）
            }
            visited.insert(bastion.id)
            chain.insert(bastion, at: 0) // 先遇到的在内层 → 头插得到外 → 内
            cursor = bastion
        }
        return chain
    }

    /// candidate 能否作为 target 的跳板（编辑器过滤用）：
    /// 排除自身；沿 candidate 的跳板链走到 target 即成环 → 不可用
    static func canJump(via candidate: SessionConfig, to target: SessionConfig,
                        allSessions: [SessionConfig]) -> Bool {
        guard candidate.id != target.id else { return false }
        var visited: Set<UUID> = []
        var cursor: SessionConfig? = candidate
        while let current = cursor {
            if current.id == target.id { return false }
            guard !visited.contains(current.id) else { return false } // 链上自成环，无法到达目标
            visited.insert(current.id)
            guard let next = current.jumpSessionID else { break }
            cursor = allSessions.first(where: { $0.id == next })
        }
        return true
    }
}

// MARK: - 统一连接工厂

/// 连接工厂错误（LocalizedError：会话 UI 直接展示）
enum SSHConnectionFactoryError: LocalizedError, Sendable {
    /// 跳板拓扑无效（环 / 引用缺失）
    case brokenChain(String)
    /// 跳板必填凭据缺失（名称）
    case missingHopCredential(String)
    /// 跳板链路上某一跳失败（跳板名 + 底层错误）
    case hopFailed(name: String, underlying: Error)

    var errorDescription: String? {
        switch self {
        case .brokenChain(let reason):
            return "跳板配置无效：\(reason)"
        case .missingHopCredential(let name):
            return "跳板「\(name)」缺少凭据：请先在会话库中正常连接该跳板一次以保存凭据"
        case .hopFailed(let name, let underlying):
            return "跳板「\(name)」连接失败：\(underlying.localizedDescription)"
        }
    }
}

/// 四类会话（终端 / SFTP / 监控 / 隧道）统一连接入口
/// - 无跳板：等价于原 `SSHClient.connect(host:port:...)`
/// - 有跳板：先直连最外层跳板，再逐层 `client.jump(to:)` 抵达目标；
///   目标客户端是内层跳板的 SSH 子通道 → 关闭必须联动（SSHConnection.close）
/// - Citadel `jump` 内部经 `pipeline.handler(...).get()` 等待子通道激活，
///   不会踩"激活前写入挂起"的坑（已核实 0.12.1 源码）
enum SSHConnectionFactory {

    /// 建立到目标的完整连接（按计划经跳板链）
    nonisolated static func connect(target: SSHHop, plan: SSHJumpPlan) async throws -> SSHConnection {
        switch plan {
        case .direct:
            let established = try await directConnect(hop: target)
            return SSHConnection(client: established.client, bastions: [],
                                 bridges: established.bridge.map { [$0] } ?? [])

        case .broken(let reason):
            throw SSHConnectionFactoryError.brokenChain(reason)

        case .via(let hops):
            // 跳板凭据预检：缺必填凭据时报可操作错误（免得拿空密码硬连一遍）
            for hop in hops {
                if let name = missingRequiredCredential(hop: hop) {
                    throw SSHConnectionFactoryError.missingHopCredential(name)
                }
            }
            var bastions: [SSHClient] = []
            var bridges: [LocalProxyBridge] = []
            do {
                var carrier: SSHClient?
                for hop in hops {
                    let established = try await connectHop(hop, via: carrier,
                                                           name: hop.config.displayName)
                    if let bridge = established.bridge { bridges.append(bridge) }
                    bastions.append(established.client)
                    carrier = established.client
                }
                // 目标失败不包装：保留 TerminalSession 对 channelFailure/HostKeyRejected 的既有判定
                let targetClient: SSHClient
                if let carrier {
                    // 经跳板时目标行走 direct-tcpip 子通道；目标自身的代理配置不生效
                    // （与 OpenSSH 一致：ProxyJump 优先于 ProxyCommand）。
                    targetClient = try await carrier.jump(to: settings(for: target))
                } else {
                    let established = try await directConnect(hop: target)
                    if let bridge = established.bridge { bridges.append(bridge) }
                    targetClient = established.client
                }
                return SSHConnection(client: targetClient, bastions: bastions, bridges: bridges)
            } catch {
                // 失败收尾：关闭已建立的跳板链（内 → 外）与本地代理桥
                for bastion in bastions.reversed() {
                    try? await bastion.close()
                }
                for bridge in bridges {
                    bridge.stop()
                }
                throw error
            }
        }
    }

    // MARK: - 单跳连接

    private struct EstablishedHop {
        let client: SSHClient
        /// 非直连时由本地 loopback 桥承接代理；关闭连接时必须回收。
        let bridge: LocalProxyBridge?
    }

    /// 直连目标（必要时先建立本地代理桥；SSH 主机密钥仍校验真实目标）。
    private nonisolated static func directConnect(hop: SSHHop) async throws -> EstablishedHop {
        let auth = try AuthFactory.make(config: hop.config, credentials: hop.credentials)
        switch hop.proxy {
        case .direct:
            let client = try await SSHClient.connect(
                host: hop.config.host,
                port: hop.config.port,
                authenticationMethod: auth,
                hostKeyValidator: .custom(TOFUHostKeyValidator(decide: hop.hostKeyDecider)),
                reconnect: .never,
                connectTimeout: timeout(for: hop.config)
            )
            return EstablishedHop(client: client, bridge: nil)

        case .broken(let reason):
            throw SSHProxyError.invalidRoute(reason)

        case .http, .socks5, .command:
            let bridge = try await LocalProxyBridge.start(
                route: hop.proxy,
                targetHost: hop.config.host,
                targetPort: hop.config.port,
                timeout: timeout(for: hop.config)
            )
            do {
                let client = try await SSHClient.connect(
                    host: "127.0.0.1",
                    port: bridge.localPort,
                    authenticationMethod: auth,
                    hostKeyValidator: .custom(TOFUHostKeyValidator(decide: hop.hostKeyDecider)),
                    reconnect: .never,
                    connectTimeout: timeout(for: hop.config)
                )
                return EstablishedHop(client: client, bridge: bridge)
            } catch {
                bridge.stop()
                throw error
            }
        }
    }

    /// 经上一跳（carrier）连接本跳；carrier 为 nil 时直连。
    /// 跳板层失败包装为 hopFailed（HostKeyRejected 除外——用户明确拒绝，须原样透传给会话层"不重试"判定）
    private nonisolated static func connectHop(_ hop: SSHHop, via carrier: SSHClient?,
                                               name: String) async throws -> EstablishedHop {
        do {
            if let carrier {
                // 内层跳板经上一跳的 direct-tcpip 子通道建立：无法再叠加本地代理。
                return EstablishedHop(client: try await carrier.jump(to: settings(for: hop)),
                                      bridge: nil)
            }
            return try await directConnect(hop: hop)
        } catch let error as HostKeyRejected {
            throw error
        } catch {
            throw SSHConnectionFactoryError.hopFailed(name: name, underlying: error)
        }
    }

    private nonisolated static func settings(for hop: SSHHop) -> SSHClientSettings {
        let config = hop.config
        let credentials = hop.credentials
        var settings = SSHClientSettings(
            host: config.host,
            port: config.port,
            authenticationMethod: {
                // 跳板/子通道握手在 NIO 网络线程回调，闭包不能抛错。
                // 构造失败时用 Delegate 携带真实原因失败——绝不降级成
                // `.passwordBased(password: "")`（服务器只会回「认证失败」，把用户引向密码）。
                do {
                    return try AuthFactory.make(config: config, credentials: credentials)
                } catch {
                    return .custom(SSHUnavailableAuthDelegate(
                        error: .authenticationUnavailable(error.localizedDescription)))
                }
            },
            hostKeyValidator: .custom(TOFUHostKeyValidator(decide: hop.hostKeyDecider))
        )
        settings.connectTimeout = timeout(for: config)
        return settings
    }

    /// 每会话建连超时（3–300 秒，默认 30）
    private nonisolated static func timeout(for config: SessionConfig) -> TimeAmount {
        .seconds(Int64(min(300, max(3, config.connectTimeoutSeconds))))
    }

    // MARK: - 凭据预检（跳板用）

    /// 必填凭据缺失（密码认证空密码 / 加密私钥空口令）→ 返回会话名，否则 nil
    nonisolated static func missingRequiredCredential(hop: SSHHop) -> String? {
        switch (hop.config.auth, hop.credentials) {
        case (.password, .password(let pw)) where pw.isEmpty:
            return hop.config.displayName
        case (.key, .keyFile(let path, let passphrase))
        where (passphrase ?? "").isEmpty && OpenSSHKeyParser.isEncryptedFile(at: path) == true:
            return hop.config.displayName
        default:
            return nil
        }
    }
}

// MARK: - TerminalSession 重试判定扩展（跳板错误解包）

extension TerminalSession {
    /// 跳板包装错误是否可重试：
    /// - brokenChain / missingHopCredential：配置问题，重试无意义 → false
    /// - hopFailed(channelFailure)：跳板服务器明确拒绝 direct-tcpip，确定性失败 → false
    /// - hopFailed(其余)：交给底层错误判定（认证失败不重试，网络类重试）
    nonisolated func shouldRetryJumpError(_ error: Error) -> Bool? {
        guard let factoryError = error as? SSHConnectionFactoryError else { return nil }
        switch factoryError {
        case .brokenChain, .missingHopCredential:
            return false
        case .hopFailed(_, let underlying):
            if let citadelError = underlying as? CitadelError, case .channelFailure = citadelError {
                return false
            }
            return shouldRetry(underlying)
        }
    }
}
