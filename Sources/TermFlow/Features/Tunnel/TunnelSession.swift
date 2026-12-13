import Foundation
import Citadel
import NIO
import NIOSSH
import Darwin
import os

/// 本地端口转发会话（SSH -L）：本地 127.0.0.1:localPort → SSH 服务器 → remoteHost:remotePort
/// 规则存 SessionConfig.forwards（隧道面板编辑并持久化）；会话独立于标签页，由侧栏面板驱动（同监控面板模式）
///
/// 并发模型：
/// - UI 状态（phase/forwardStates）在 MainActor
/// - SSH 客户端、NIO 监听通道、每连接泵在 nonisolated 网络域（LockedBox 保护）
@MainActor
final class TunnelSession: ObservableObject, Identifiable {

    enum Phase: Equatable {
        case idle
        case connecting
        case active
        case failed(String)
        case closed
    }

    /// 单条转发的运行状态（key = ForwardRule.id）
    struct ForwardState: Equatable {
        var listening: Bool = false
        /// 失败原因（监听端口被占用等；nil = 正常）
        var message: String?
        /// 当前活跃的本地连接数
        var activeConnections: Int = 0
        /// -R 时服务器实际绑定的端口（请求 0 时可能不同）
        var boundPort: Int?
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var forwardStates: [UUID: ForwardState] = [:]

    nonisolated let id = UUID()
    nonisolated let config: SessionConfig
    nonisolated let credentials: TerminalSession.Credentials
    nonisolated let hostKeyDecider: @Sendable (HostKeyChallenge) async -> Bool
    /// 跳板连接计划（v0.7.0；默认直连）
    nonisolated let jumpPlan: SSHJumpPlan
    /// TF-OPS-01 Phase 3：目标会话的代理路由
    nonisolated let proxyRoute: SSHProxyRoute

    nonisolated static let log = Logger(subsystem: "com.termflow.mac", category: "tunnel")

    // MARK: - 网络域状态（nonisolated，锁保护）

    /// SSH 客户端（连接成功后回填；关闭时置 nil）
    private nonisolated(unsafe) let clientBox = LockedBox<SSHClient?>(nil)
    /// 跳板链（关闭联动；空 = 直连）
    private nonisolated(unsafe) let bastionsBox = LockedBox<[SSHClient]>([])
    /// 本地代理桥（关闭联动）
    private let bridgesBox = LockedBox<[LocalProxyBridge]>([])
    /// forwardID → 本地监听 channel
    private nonisolated(unsafe) let listenersBox = LockedBox<[UUID: Channel]>([:])
    /// -R：forwardID → 保持远程监听的任务（取消即撤销远程监听）
    private let remoteTasksBox = LockedBox<[UUID: Task<Void, Never>]>([:])
    /// 正在启动的规则：防止“编辑规则 + 点击启动”并发时为同一规则绑定两个监听。
    private let startingRulesBox = LockedBox<Set<UUID>>([])
    /// 规则与运行实例分离：规则来自仓储，本对象只承载运行状态
    private let rulesBox: LockedBox<[OpsForwardRule]>
    /// TF-OPS-WORKBENCH-02 §7.4：`-D` SOCKS5 密码（按规则 ID；由 UI 域从 SecretStore 解析后注入，不落库）
    private let socksSecrets = LockedBox<[UUID: String]>([:])
    /// 用户显式启动过的规则
    private var startRequested: Set<UUID> = []
    /// 用户显式停止的规则（自动重启时不恢复）
    private var userStoppedRules: Set<UUID> = []
    /// 生命周期完全由本类持有（stop 时 shutdownGracefully）；nonisolated(unsafe) 供 deinit/网络域访问
    private nonisolated(unsafe) let ioGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    private var userStopped = false
    private var runTask: Task<Void, Never>?

    init(config: SessionConfig, credentials: TerminalSession.Credentials,
         hostKeyDecider: @Sendable @escaping (HostKeyChallenge) async -> Bool,
         jumpPlan: SSHJumpPlan = .direct,
         proxyRoute: SSHProxyRoute = .direct,
         rules: [OpsForwardRule]) {
        self.config = config
        self.credentials = credentials
        self.hostKeyDecider = hostKeyDecider
        self.jumpPlan = jumpPlan
        self.proxyRoute = proxyRoute
        self.rulesBox = LockedBox(rules)
        for rule in rules where rule.enabled {
            forwardStates[rule.id] = ForwardState()
        }
    }

    /// 兼容旧调用：把 SessionConfig.forwards 映射为运行规则并默认启动全部。
    convenience init(config: SessionConfig, credentials: TerminalSession.Credentials,
                     hostKeyDecider: @Sendable @escaping (HostKeyChallenge) async -> Bool,
                     jumpPlan: SSHJumpPlan = .direct,
                     proxyRoute: SSHProxyRoute = .direct) {
        let rules = config.forwards.enumerated().map {
            OpsForwardRule.legacy($1, sessionID: config.id, index: $0)
        }
        self.init(config: config, credentials: credentials, hostKeyDecider: hostKeyDecider,
                  jumpPlan: jumpPlan, proxyRoute: proxyRoute, rules: rules)
        startRequested = Set(rules.map(\.id))
    }

    var rules: [OpsForwardRule] {
        rulesBox.withLockedValue { $0 }
    }

    var isEnded: Bool {
        switch phase {
        case .closed, .failed: return true
        default: return false
        }
    }

    // MARK: - 生命周期

    func start() {
        guard runTask == nil else { return }
        switch phase {
        case .failed, .closed: phase = .idle
        default: break
        }
        guard phase == .idle else { return }
        userStopped = false
        phase = .connecting
        runTask = Task { await runLoop() }
    }

    func stop() {
        userStopped = true
        runTask?.cancel()
        runTask = nil
        cancelRemoteTasks()
        Task { await shutdownAll() }
        phase = .closed
    }

    /// 启动单条规则（必要时先建立 SSH 连接）
    func startRule(_ ruleID: UUID) {
        guard rules.contains(where: { $0.id == ruleID && $0.enabled }) else { return }
        startRequested.insert(ruleID)
        userStoppedRules.remove(ruleID)
        switch phase {
        case .active:
            if let rule = rules.first(where: { $0.id == ruleID }),
               forwardStates[ruleID]?.listening != true {
                Task { await startListener(rule) }
            }
        case .connecting:
            break
        case .idle, .failed, .closed:
            start()
        }
    }

    /// 停止单条规则（保留 SSH 连接；用户显式停止的规则不会被自动恢复）
    func stopRule(_ ruleID: UUID) {
        startRequested.remove(ruleID)
        userStoppedRules.insert(ruleID)
        closeListener(ruleID)
        cancelRemoteTask(ruleID)
        updateForward(ruleID) { state in
            state.listening = false
            state.activeConnections = 0
            state.message = "已停止"
        }
    }

    /// TF-OPS-WORKBENCH-02 §7.4：注入 `-D` 规则的 SOCKS5 密码。
    /// 由 UI/Session 层从 SecretStore 解析后传入；本对象不持久化口令。
    func setSocksSecrets(_ secrets: [UUID: String]) {
        socksSecrets.withLockedValue { $0 = secrets }
    }

    /// 新增/更新规则（规则持久化由管理器负责）
    func addForward(_ rule: OpsForwardRule) {        var current = rulesBox.withLockedValue { $0 }
        if let index = current.firstIndex(where: { $0.id == rule.id }) {
            current[index] = rule
        } else {
            current.append(rule)
        }
        rulesBox.withLockedValue { $0 = current }
        if forwardStates[rule.id] == nil, rule.enabled {
            forwardStates[rule.id] = ForwardState()
        }
        guard phase == .active else { return }
        if !rule.enabled {
            closeListener(rule.id)
            cancelRemoteTask(rule.id)
            updateForward(rule.id) { state in
                state.listening = false
                state.activeConnections = 0
                state.message = "已禁用"
            }
            return
        }
        guard shouldStart(rule) else { return }
        // 运行中编辑（端口/目标变化）：startListener 会先关闭旧监听再重新绑定。
        Task { await startListener(rule) }
    }

    /// 移除转发并停掉监听
    func removeForward(ruleID: UUID) {
        rulesBox.withLockedValue { $0.removeAll { $0.id == ruleID } }
        startRequested.remove(ruleID)
        userStoppedRules.remove(ruleID)
        closeListener(ruleID)
        cancelRemoteTask(ruleID)
        forwardStates[ruleID] = nil
    }

    private func closeListener(_ ruleID: UUID) {
        let channel = listenersBox.withLockedValue { $0.removeValue(forKey: ruleID) }
        if let channel {
            Task { try? await channel.close() }
        }
    }

    private func cancelRemoteTask(_ ruleID: UUID) {
        let task = remoteTasksBox.withLockedValue { $0.removeValue(forKey: ruleID) }
        task?.cancel()
    }

    private func cancelRemoteTasks() {
        let tasks = remoteTasksBox.withLockedValue { tasks -> [Task<Void, Never>] in
            let values = Array(tasks.values)
            tasks.removeAll()
            return values
        }
        for task in tasks { task.cancel() }
    }

    // MARK: - 连接循环（nonisolated 网络域）

    private nonisolated func runLoop() async {
        var attempt = 0
        while true {
            do {
                await setPhase(.connecting)
                Self.log.notice("隧道连接开始 → \(self.config.host, privacy: .public):\(self.config.port)")

                let targetHop = SSHHop(config: config, credentials: credentials,
                                       hostKeyDecider: hostKeyDecider, proxy: proxyRoute)
                let conn = try await SSHConnectionFactory.connect(target: targetHop, plan: jumpPlan)
                clientBox.withLockedValue { $0 = conn.client }
                bastionsBox.withLockedValue { $0 = conn.bastions }
                bridgesBox.withLockedValue { $0 = conn.bridges }
                await setPhase(.active)
                attempt = 0

                let snapshot = rulesBox.withLockedValue { $0 }
                var launch: [OpsForwardRule] = []
                for rule in snapshot {
                    if await shouldStart(rule) { launch.append(rule) }
                }
                Self.log.notice("隧道 SSH 连接成功，启动 \(launch.count, privacy: .public) 条转发")

                // 依次启动需要的转发
                for rule in launch {
                    await startListener(rule)
                }

                // 保持运行直至被取消（监听器复用这条 SSH 连接）
                while true {
                    try await Task.sleep(for: .seconds(1))
                }
            } catch is CancellationError {
                break
            } catch {
                if await isUserStopped() { break }
                if await hasResumableRules() {
                    attempt += 1
                    let delay = min(30, 2 * (1 << min(attempt, 4)))
                    await markResuming(delay: delay, attempt: attempt)
                    try? await Task.sleep(for: .seconds(delay))
                    let stoppedAfterDelay = await isUserStopped()
                    if Task.isCancelled || stoppedAfterDelay { break }
                    await shutdownConnection()
                    continue
                }
                let message = error is HostKeyRejected
                    ? "主机密钥校验失败：连接被拒绝"
                    : error.localizedDescription
                await setPhase(.failed(message))
                Self.log.error("隧道连接失败: \(String(describing: error), privacy: .public)")
                break
            }
        }
        await shutdownAll()
        if await isUserStopped() {
            await setPhase(.closed)
        }
        await clearRunTask()
    }

    /// 启动一条转发的本地监听（结果写回 forwardStates）
    private nonisolated func startListener(_ rule: OpsForwardRule) async {
        let issues = rule.validationIssues()
        guard issues.isEmpty else {
            await updateForward(rule.id) { $0.message = issues.joined(separator: "；") }
            return
        }
        guard let client = clientBox.withLockedValue({ $0 }) else {
            await updateForward(rule.id) { $0.message = "SSH 未连接" }
            return
        }

        let ruleID = rule.id
        // 同一规则同一时刻只允许一个 startListener 在途，避免并发绑定同一端口。
        let claimed = startingRulesBox.withLockedValue { $0.insert(ruleID).inserted }
        guard claimed else { return }
        defer { startingRulesBox.withLockedValue { $0.remove(ruleID) } }

        let countCallbacks = makeConnectionCountCallbacks(ruleID: ruleID)
        // SSHClient 非 Sendable，而 NIO 闭包要求 @Sendable：Citadel 内部经锁/eventLoop 串行化，
        // 跨线程建道安全（与 LocalRelayHandler 既有做法一致）。
        nonisolated(unsafe) let clientRef = client

        // 规则被编辑后重启：先撤销旧监听/旧远程任务，避免旧 socket 被覆盖后泄漏。
        let supersededRemote = remoteTasksBox.withLockedValue { $0.removeValue(forKey: ruleID) }
        supersededRemote?.cancel()
        if let superseded = listenersBox.withLockedValue({ $0.removeValue(forKey: ruleID) }) {
            try? await superseded.close()
        }

        switch rule.kind {
        case .local, .dynamic:
            let listenHost = rule.localHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let bindHost = listenHost.isEmpty ? "127.0.0.1" : listenHost

            // TF-OPS-WORKBENCH-02 §7.4：`-D` 对外监听必须携带 SOCKS5 认证，
            // 否则等于把「可被局域网任意人使用的无认证 HTTP/SOCKS 出口」开放出去。
            var socksAuth: DynamicRelayHandler.Auth?
            if rule.kind == .dynamic {
                if rule.socksAuthEnabled {
                    let password = socksSecrets.withLockedValue { $0[rule.id] }
                    guard let password, !password.isEmpty else {
                        await updateForward(ruleID) { state in
                            state.listening = false
                            state.message = "SOCKS5 认证密码不可用：请重新选择密码凭据"
                        }
                        return
                    }
                    socksAuth = DynamicRelayHandler.Auth(username: rule.socksUsername, password: password)
                } else if !rule.isLoopbackBind {
                    await updateForward(ruleID) { state in
                        state.listening = false
                        state.message = "对外监听必须启用 SOCKS5 认证（\(bindHost) 可被其他主机访问）"
                    }
                    return
                }
            }

            let bootstrap = ServerBootstrap(group: ioGroup)
                .serverChannelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
                .childChannelInitializer { channel in
                    if rule.kind == .local {
                        return channel.pipeline.addHandler(LocalRelayHandler(
                            client: clientRef,
                            remoteHost: rule.remoteHost,
                            remotePort: rule.remotePort,
                            onOpen: countCallbacks.onOpen,
                            onClose: countCallbacks.onClose
                        ))
                    }
                    return channel.pipeline.addHandler(DynamicRelayHandler(
                        client: clientRef,
                        auth: socksAuth,
                        onOpen: countCallbacks.onOpen,
                        onClose: countCallbacks.onClose
                    ))
                }
            do {
                let server = try await bootstrap.bind(host: bindHost, port: rule.localPort).get()
                listenersBox.withLockedValue { $0[ruleID] = server }
                await updateForward(ruleID) { state in
                    state.listening = true
                    state.message = nil
                }
                Self.log.notice("转发监听 \(bindHost, privacy: .public):\(rule.localPort, privacy: .public) [\(rule.kind.rawValue, privacy: .public)]")
            } catch {
                await updateForward(ruleID) { state in
                    state.listening = false
                    state.message = "监听 \(bindHost):\(rule.localPort) 失败：\(error.localizedDescription)"
                }
                Self.log.error("监听 \(rule.localPort, privacy: .public) 失败：\(String(describing: error), privacy: .public)")
            }

        case .remote:
            let localHost = rule.localHost.trimmingCharacters(in: .whitespacesAndNewlines)
            let targetHost = localHost.isEmpty ? "127.0.0.1" : localHost
            let targetPort = rule.localPort
            let remoteHost = rule.remoteHost
            let remotePort = rule.remotePort
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                do {
                    try await clientRef.withRemotePortForward(
                        host: remoteHost,
                        port: remotePort,
                        onOpen: { bound in
                            await self.remoteForwardOpened(ruleID: ruleID, boundPort: bound.boundPort)
                        },
                        handleChannel: { channel, _ in
                            Self.glueRemoteForward(channel: channel,
                                                   targetHost: targetHost,
                                                   targetPort: targetPort)
                        }
                    )
                } catch is CancellationError {
                    // 用户停止 → 无需报错
                } catch {
                    await self.remoteForwardFailed(ruleID: ruleID,
                                                   message: error.localizedDescription)
                }
            }
            remoteTasksBox.withLockedValue { $0[ruleID] = task }
        }
    }

    // MARK: - -R 回调

    @MainActor
    private func remoteForwardOpened(ruleID: UUID, boundPort: Int) {
        updateForward(ruleID) { state in
            state.listening = true
            state.boundPort = boundPort
            state.message = nil
        }
    }

    @MainActor
    private func remoteForwardFailed(ruleID: UUID, message: String) {
        updateForward(ruleID) { state in
            state.listening = false
            state.message = "远程监听失败：\(message)"
        }
    }

    /// -R：把服务器送来的 forwarded-tcpip 通道接到本地目标服务。
    private nonisolated static func glueRemoteForward(channel: Channel,
                                                      targetHost: String,
                                                      targetPort: Int) -> EventLoopFuture<Void> {
        ClientBootstrap(group: channel.eventLoop)
            .connect(host: targetHost, port: targetPort)
            .flatMap { local in
                channel.pipeline.addHandler(SSHToLocalPump(target: local)).flatMap {
                    local.pipeline.addHandler(LocalToSSHPump(target: channel))
                }
            }
            .flatMapError { error in
                channel.close(promise: nil)
                return channel.eventLoop.makeSucceededVoidFuture()
            }
    }

    /// 本地连接计数回调（NIO 线程 → MainActor 异步跳）
    private nonisolated func makeConnectionCountCallbacks(ruleID: UUID)
        -> (onOpen: @Sendable () -> Void, onClose: @Sendable () -> Void) {
        let onOpen: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.bumpConnections(ruleID: ruleID, delta: 1) }
        }
        let onClose: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in self?.bumpConnections(ruleID: ruleID, delta: -1) }
        }
        return (onOpen, onClose)
    }

    private func bumpConnections(ruleID: UUID, delta: Int) {
        forwardStates[ruleID]?.activeConnections = max(0, (forwardStates[ruleID]?.activeConnections ?? 0) + delta)
    }

    @MainActor private func setPhase(_ newPhase: Phase) { phase = newPhase }
    @MainActor private func isUserStopped() -> Bool { userStopped }
    @MainActor private func clearRunTask() { runTask = nil }

    /// 该规则是否应在连接建立后启动：启用、未被用户停止，且显式启动或 autoStart。
    @MainActor private func shouldStart(_ rule: OpsForwardRule) -> Bool {
        rule.enabled
            && !userStoppedRules.contains(rule.id)
            && (startRequested.contains(rule.id) || rule.autoStart)
    }

    /// 是否存在需要断线恢复的规则。
    @MainActor private func hasResumableRules() -> Bool {
        rules.contains { rule in
            rule.enabled
                && rule.autoResume
                && !userStoppedRules.contains(rule.id)
                && (startRequested.contains(rule.id) || rule.autoStart)
        }
    }

    @MainActor private func markResuming(delay: Int, attempt: Int) {
        phase = .connecting
        for (ruleID, state) in forwardStates where state.listening {
            forwardStates[ruleID]?.listening = false
        }
        for rule in rules where shouldStart(rule) {
            forwardStates[rule.id]?.message = "连接中断，第 \(attempt) 次自动恢复将在 \(delay) 秒后重试"
        }
    }

    @MainActor private func updateForward(_ ruleID: UUID, _ mutate: (inout ForwardState) -> Void) {
        var state = forwardStates[ruleID] ?? ForwardState()
        mutate(&state)
        forwardStates[ruleID] = state
    }

    /// 仅关闭连接与监听（保留 ioGroup，供自动恢复复用）
    private nonisolated func shutdownConnection() async {
        let listeners = listenersBox.withLockedValue { listeners -> [Channel] in
            let values = Array(listeners.values)
            listeners.removeAll()
            return values
        }
        for channel in listeners {
            try? await channel.close()
        }
        let remoteTasks = remoteTasksBox.withLockedValue { tasks -> [Task<Void, Never>] in
            let values = Array(tasks.values)
            tasks.removeAll()
            return values
        }
        for task in remoteTasks { task.cancel() }
        let client = clientBox.withLockedValue { client -> SSHClient? in
            let c = client
            client = nil
            return c
        }
        try? await client?.close()
        // 跳板链联动（内 → 外）
        let chain = bastionsBox.withLockedValue { chain -> [SSHClient] in
            let values = chain
            chain = []
            return values
        }
        for bastion in chain.reversed() {
            try? await bastion.close()
        }
        // 本地代理桥（关闭监听器；已连接的上游随 SSH 关闭）
        let bridges = bridgesBox.withLockedValue { bridges -> [LocalProxyBridge] in
            let values = bridges
            bridges = []
            return values
        }
        for bridge in bridges {
            bridge.stop()
        }
    }

    private nonisolated func shutdownAll() async {
        await shutdownConnection()
        try? await ioGroup.shutdownGracefully()
    }

    deinit {
        // 兜底：面板销毁未调 stop 时回收网络资源
        nonisolated(unsafe) let listeners = listenersBox
        nonisolated(unsafe) let client = clientBox
        nonisolated(unsafe) let bastions = bastionsBox
        let bridges = bridgesBox
        nonisolated(unsafe) let group = ioGroup
        Task<Void, Never> {
            let channels = listeners.withLockedValue { l -> [Channel] in
                let values = Array(l.values)
                l.removeAll()
                return values
            }
            for channel in channels { try? await channel.close() }
            try? await client.withLockedValue { $0 }?.close()
            let chain = bastions.withLockedValue { $0 }
            for bastion in chain.reversed() { try? await bastion.close() }
            let bridgeList = bridges.withLockedValue { $0 }
            for bridge in bridgeList { bridge.stop() }
            try? await group.shutdownGracefully()
        }
    }

    /// 定长比较：不因前缀匹配长度提前返回（避免按字节时序探测 SOCKS5 口令）。
    /// 由 `DynamicRelayHandler`（nonisolated 网络域）与单元测试共用。
    nonisolated static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in 0..<left.count {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }
}

// MARK: - NIO 转发泵

/// 本地入站连接 ↔ SSH direct-tcpip 通道的双向绑定（每个本地连接一个实例）
///
/// 首包安全：SSH 通道建立前收到的数据缓存于锁保护状态，建立后在锁内回放（保证与后续直写顺序一致）。
/// SSH 客户端按 Citadel 设计可从任意线程发起建道（内部经 eventLoop.flatSubmit 串行化）。
private final class LocalRelayHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let client: SSHClient
    private let remoteHost: String
    private let remotePort: Int
    private let onOpen: @Sendable () -> Void
    private let onClose: @Sendable () -> Void

    private struct RelayState {
        var sshChannel: Channel?
        var buffered: [ByteBuffer] = []
        var connecting = false
    }
    private let state = LockedBox<RelayState>(RelayState())

    init(client: SSHClient, remoteHost: String, remotePort: Int,
         onOpen: @escaping @Sendable () -> Void, onClose: @escaping @Sendable () -> Void) {
        self.client = client
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.onOpen = onOpen
        self.onClose = onClose
    }

    func channelActive(context: ChannelHandlerContext) {
        onOpen()
        let localChannel = context.channel
        let alreadyConnecting = state.withLockedValue { s -> Bool in
            if s.connecting { return true }
            s.connecting = true
            return false
        }
        guard !alreadyConnecting else { return }

        Task<Void, Never> {
            do {
                let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
                let sshChannel = try await client.createDirectTCPIPChannel(
                    using: SSHChannelType.DirectTCPIP(
                        targetHost: remoteHost,
                        targetPort: remotePort,
                        originatorAddress: originator
                    )
                ) { channel in
                    // SSH → 本地：把 SSH 通道读到的数据泵回本地连接
                    channel.pipeline.addHandlers([SSHToTargetPump(target: localChannel)])
                }

                guard localChannel.isActive else {
                    // 建道期间本地连接已断开 → 直接关掉 SSH 通道
                    sshChannel.close(promise: nil)
                    return
                }

                // ⚠️ 必须等 SSH 子通道激活后再写入（NIOSSH 实测语义，版本锁定 0.12.1）：
                // - 激活前：写入直通 multiplexer，需要裸 SSHChannelData，且管线 handler 尚未落地；
                //   Citadel 的 DataToBufferCodec 与本 handler 都在激活时才进管线
                // - 激活后：写入走管线，经 codec 自动包装，直接写 ByteBuffer 即可
                // Citadel 自身 TTY 路径也是只在激活后写。
                let closed = LockedBox<Bool>(false)
                sshChannel.closeFuture.whenComplete { _ in
                    closed.withLockedValue { $0 = true }
                }
                let deadline = Date().addingTimeInterval(5)
                while !sshChannel.isActive {
                    if closed.withLockedValue({ $0 }) || Date() >= deadline {
                        TunnelSession.log.error("direct-tcpip 通道未能在期限内激活")
                        sshChannel.close(promise: nil)
                        localChannel.close(promise: nil)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }

                // 回填 + 锁内回放缓存（与 channelRead 的直写路径经同一把锁串行，保序）
                state.withLockedValue { s in
                    guard s.sshChannel == nil else {
                        sshChannel.close(promise: nil)
                        return
                    }
                    s.sshChannel = sshChannel
                    for buffer in s.buffered {
                        sshChannel.writeAndFlush(buffer, promise: nil)
                    }
                    s.buffered.removeAll()
                }
                TunnelSession.log.notice("direct-tcpip 通道已激活 → \(self.remoteHost, privacy: .public):\(self.remotePort, privacy: .public)")
            } catch {
                TunnelSession.log.error("direct-tcpip 建立失败: \(String(describing: error), privacy: .public)")
                localChannel.close(promise: nil)
            }
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let buffer = unwrapInboundIn(data)
        let target = state.withLockedValue { s -> Channel? in
            if let channel = s.sshChannel { return channel }
            s.buffered.append(buffer)
            return nil
        }
        if let target {
            // 激活后经 codec 包装，直接写 ByteBuffer（见 channelActive 内注释）
            target.writeAndFlush(buffer, promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        onClose()
        let sshChannel = state.withLockedValue { s -> Channel? in
            let c = s.sshChannel
            s.sshChannel = nil
            return c
        }
        sshChannel?.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        // 出错关本地连接（channelInactive 联动关 SSH 通道）
        context.channel.close(promise: nil)
    }
}

/// SSH 通道 → 本地连接 的单向泵（挂在 SSH 子通道上）
/// InboundIn = ByteBuffer：激活后 Citadel 的 DataToBufferCodec 已在管线中完成 SSHChannelData→ByteBuffer 转换
private final class SSHToTargetPump: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let target: Channel

    init(target: Channel) {
        self.target = target
    }

    func handlerAdded(context: ChannelHandlerContext) {
        // 对端半关闭传播（与 Citadel DataToBufferCodec 同款设置）
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { error in
            context.fireErrorCaught(error)
        }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        target.writeAndFlush(unwrapInboundIn(data), promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        target.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.channel.close(promise: nil)
    }
}

// MARK: - -D 动态转发（本地 SOCKS5）

/// 本地 SOCKS5 服务器：握手完成后为每个 CONNECT 建立 SSH direct-tcpip 通道，
/// 之后双向泵数据。
///
/// TF-OPS-WORKBENCH-02 §7.4：
/// - 未配置认证时只接受 127.0.0.1 上的无认证连接（默认仅本机使用）；
/// - 配置了用户名密码时按 RFC 1929 做子协商，认证失败直接断开，不会建道；
/// - 对外监听（非回环地址）必须携带认证，由 `TunnelSession.startListener` 强制校验。
private final class DynamicRelayHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    /// RFC 1929 用户名密码认证。
    struct Auth: Sendable {
        let username: String
        let password: String
    }

    private enum State {
        case greeting
        case auth
        case command
        case connecting
        case relaying
    }

    private struct Relay {
        var sshChannel: Channel?
        var pending: [ByteBuffer] = []
    }

    private let client: SSHClient
    private let auth: Auth?
    private let onOpen: @Sendable () -> Void
    private let onClose: @Sendable () -> Void

    private var state: State = .greeting
    private var buffer = ByteBuffer()
    private let relay = LockedBox(Relay())

    init(client: SSHClient,
         auth: Auth?,
         onOpen: @escaping @Sendable () -> Void,
         onClose: @escaping @Sendable () -> Void) {
        self.client = client
        self.auth = auth
        self.onOpen = onOpen
        self.onClose = onClose
    }

    func channelActive(context: ChannelHandlerContext) {
        onOpen()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        if state == .relaying {
            if let target = relay.withLockedValue({ $0.sshChannel }) {
                target.writeAndFlush(incoming, promise: nil)
            }
            return
        }
        buffer.writeBuffer(&incoming)
        process(context: context)
    }

    func channelInactive(context: ChannelHandlerContext) {
        onClose()
        relay.withLockedValue { value -> Channel? in
            let channel = value.sshChannel
            value.sshChannel = nil
            return channel
        }?.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.channel.close(promise: nil)
    }

    // MARK: 握手

    private func process(context: ChannelHandlerContext) {
        switch state {
        case .greeting:
            guard buffer.readableBytes >= 2,
                  let version = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
                  let count = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self),
                  buffer.readableBytes >= 2 + Int(count) else { return }
            guard version == 5 else {
                writeReply([0x05, 0xFF], context: context)
                context.close(promise: nil)
                return
            }
            var methods: [UInt8] = []
            for offset in 0..<Int(count) {
                if let method = buffer.getInteger(at: buffer.readerIndex + 2 + offset, as: UInt8.self) {
                    methods.append(method)
                }
            }
            buffer.moveReaderIndex(forwardBy: 2 + Int(count))
            if let auth {
                // 配置了认证：只接受用户名密码（0x02），不降级为无认证。
                guard !auth.username.isEmpty, methods.contains(0x02) else {
                    writeReply([0x05, 0xFF], context: context)
                    context.close(promise: nil)
                    return
                }
                writeReply([0x05, 0x02], context: context)
                state = .auth
                process(context: context)
            } else {
                guard methods.contains(0x00) else {
                    writeReply([0x05, 0xFF], context: context)
                    context.close(promise: nil)
                    return
                }
                writeReply([0x05, 0x00], context: context)
                state = .command
                process(context: context)
            }

        case .auth:
            // RFC 1929：version(1) | ulen(1) | uname | plen(1) | passwd
            guard buffer.readableBytes >= 2,
                  let subVersion = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
                  let ulen = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self),
                  buffer.readableBytes >= 3 + Int(ulen),
                  let plen = buffer.getInteger(at: buffer.readerIndex + 2 + Int(ulen), as: UInt8.self),
                  buffer.readableBytes >= 3 + Int(ulen) + Int(plen) else { return }
            let start = buffer.readerIndex + 2
            let username = buffer.getBytes(at: start, length: Int(ulen))
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
            let password = buffer.getBytes(at: start + Int(ulen) + 1, length: Int(plen))
                .map { String(decoding: $0, as: UTF8.self) } ?? ""
            buffer.moveReaderIndex(forwardBy: 3 + Int(ulen) + Int(plen))

            let expected = auth
            let valid = subVersion == 0x01
                && expected != nil
                && TunnelSession.constantTimeEquals(expected!.username, username)
                && TunnelSession.constantTimeEquals(expected!.password, password)
            guard valid else {
                writeReply([0x01, 0x01], context: context)
                context.close(promise: nil)
                return
            }
            writeReply([0x01, 0x00], context: context)
            state = .command
            process(context: context)

        case .command:
            guard buffer.readableBytes >= 4,
                  let version = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self),
                  let command = buffer.getInteger(at: buffer.readerIndex + 1, as: UInt8.self),
                  let addressType = buffer.getInteger(at: buffer.readerIndex + 3, as: UInt8.self) else { return }
            guard version == 5, command == 0x01 else {
                writeReply(Self.failureReply(0x07), context: context)
                context.close(promise: nil)
                return
            }
            guard let destination = Self.parseDestination(buffer: buffer, addressType: addressType) else {
                writeReply(Self.failureReply(0x08), context: context)
                context.close(promise: nil)
                return
            }
            buffer.moveReaderIndex(forwardBy: destination.consumed)
            state = .connecting
            if buffer.readableBytes > 0 {
                var rest = buffer
                buffer.moveReaderIndex(to: buffer.writerIndex)
                relay.withLockedValue { $0.pending.append(rest) }
            }
            openSSHChannel(host: destination.host, port: destination.port, context: context)

        case .connecting:
            relay.withLockedValue { $0.pending.append(buffer) }
            buffer.moveReaderIndex(to: buffer.writerIndex)

        case .relaying:
            if let target = relay.withLockedValue({ $0.sshChannel }) {
                target.writeAndFlush(buffer, promise: nil)
                buffer.moveReaderIndex(to: buffer.writerIndex)
            }
        }
    }

    private func openSSHChannel(host: String, port: Int, context: ChannelHandlerContext) {
        let localChannel = context.channel
        Task<Void, Never> { [weak self] in
            guard let self else { return }
            do {
                let originator = try SocketAddress(ipAddress: "127.0.0.1", port: 0)
                let sshChannel = try await client.createDirectTCPIPChannel(
                    using: SSHChannelType.DirectTCPIP(
                        targetHost: host,
                        targetPort: port,
                        originatorAddress: originator
                    )
                ) { channel in
                    channel.pipeline.addHandler(SSHToTargetPump(target: localChannel))
                }

                guard localChannel.isActive else {
                    sshChannel.close(promise: nil)
                    return
                }

                let closed = LockedBox<Bool>(false)
                sshChannel.closeFuture.whenComplete { _ in
                    closed.withLockedValue { $0 = true }
                }
                let deadline = Date().addingTimeInterval(5)
                while !sshChannel.isActive {
                    if closed.withLockedValue({ $0 }) || Date() >= deadline {
                        sshChannel.close(promise: nil)
                        localChannel.close(promise: nil)
                        return
                    }
                    try await Task.sleep(for: .milliseconds(10))
                }

                let pending = relay.withLockedValue { value -> [ByteBuffer] in
                    value.sshChannel = sshChannel
                    let buffers = value.pending
                    value.pending.removeAll()
                    return buffers
                }
                localChannel.eventLoop.execute { [weak self] in
                    guard let self else { return }
                    localChannel.writeAndFlush(ByteBuffer(bytes: Self.successReply), promise: nil)
                    for buffer in pending {
                        sshChannel.writeAndFlush(buffer, promise: nil)
                    }
                    self.state = .relaying
                    // 切换到 relaying 后可能还有握手期间累积的字节（在 buffer 中）
                    if self.buffer.readableBytes > 0 {
                        let leftover = self.buffer
                        self.buffer.moveReaderIndex(to: self.buffer.writerIndex)
                        sshChannel.writeAndFlush(leftover, promise: nil)
                    }
                }
            } catch {
                TunnelSession.log.error("动态转发建道失败: \(String(describing: error), privacy: .public)")
                localChannel.writeAndFlush(ByteBuffer(bytes: Self.failureReply(0x05)), promise: nil)
                localChannel.close(promise: nil)
            }
        }
    }

    private func writeReply(_ bytes: [UInt8], context: ChannelHandlerContext) {
        context.writeAndFlush(NIOAny(ByteBuffer(bytes: bytes)), promise: nil)
    }

    // MARK: SOCKS5 解析

    private struct Destination {
        let host: String
        let port: Int
        let consumed: Int
    }

    private static let successReply: [UInt8] = [0x05, 0x00, 0x00, 0x01, 0, 0, 0, 0, 0, 0]

    private static func failureReply(_ code: UInt8) -> [UInt8] {
        [0x05, code, 0x00, 0x01, 0, 0, 0, 0, 0, 0]
    }

    private static func parseDestination(buffer: ByteBuffer, addressType: UInt8) -> Destination? {
        let base = buffer.readerIndex
        let start = base + 4
        switch addressType {
        case 0x01:
            guard let bytes = buffer.getBytes(at: start, length: 4) else { return nil }
            let host = "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])"
            guard let port = readPort(buffer: buffer, at: start + 4) else { return nil }
            return Destination(host: host, port: port, consumed: 4 + 4 + 2)
        case 0x04:
            guard let bytes = buffer.getBytes(at: start, length: 16) else { return nil }
            var address = in6_addr()
            withUnsafeMutableBytes(of: &address) { $0.copyBytes(from: bytes) }
            var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &address, &text, socklen_t(INET6_ADDRSTRLEN)) != nil else { return nil }
            guard let port = readPort(buffer: buffer, at: start + 16) else { return nil }
            return Destination(host: String(cString: text), port: port, consumed: 4 + 16 + 2)
        case 0x03:
            guard let length = buffer.getInteger(at: start, as: UInt8.self),
                  let bytes = buffer.getBytes(at: start + 1, length: Int(length)) else { return nil }
            guard let port = readPort(buffer: buffer, at: start + 1 + Int(length)) else { return nil }
            return Destination(host: String(decoding: bytes, as: UTF8.self),
                               port: port,
                               consumed: 4 + 1 + Int(length) + 2)
        default:
            return nil
        }
    }

    private static func readPort(buffer: ByteBuffer, at index: Int) -> Int? {
        guard let high = buffer.getInteger(at: index, as: UInt8.self),
              let low = buffer.getInteger(at: index + 1, as: UInt8.self) else { return nil }
        return Int(high) << 8 | Int(low)
    }

    /// 定长比较：不因前缀匹配长度提前返回（避免按字节时序探测口令）。
    /// 放在 `TunnelSession` 上是为了让 SOCKS5 握手处理器与单元测试共用同一份实现。
    nonisolated static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        guard left.count == right.count else { return false }
        var difference: UInt8 = 0
        for index in 0..<left.count {
            difference |= left[index] ^ right[index]
        }
        return difference == 0
    }
}

// MARK: - -R 的 SSHChannelData 双向泵（forwarded-tcpip 通道无 Citadel codec）

private final class SSHToLocalPump: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let target: Channel

    init(target: Channel) {
        self.target = target
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let data = unwrapInboundIn(data)
        guard case .byteBuffer(let bytes) = data.data else { return }
        target.writeAndFlush(bytes, promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        target.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

private final class LocalToSSHPump: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer

    private let target: Channel

    init(target: Channel) {
        self.target = target
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let bytes = unwrapInboundIn(data)
        target.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(bytes)), promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        target.close(promise: nil)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}
