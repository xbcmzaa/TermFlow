import Foundation
import Citadel
import NIO
import NIOSSH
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
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var forwardStates: [UUID: ForwardState] = [:]

    nonisolated let id = UUID()
    nonisolated let config: SessionConfig
    nonisolated let credentials: TerminalSession.Credentials
    nonisolated let hostKeyDecider: @Sendable (HostKeyChallenge) async -> Bool
    /// 跳板连接计划（v0.7.0；默认直连）
    nonisolated let jumpPlan: SSHJumpPlan

    nonisolated static let log = Logger(subsystem: "com.termflow.mac", category: "tunnel")

    // MARK: - 网络域状态（nonisolated，锁保护）

    /// SSH 客户端（连接成功后回填；关闭时置 nil）
    private nonisolated(unsafe) let clientBox = LockedBox<SSHClient?>(nil)
    /// 跳板链（关闭联动；空 = 直连）
    private nonisolated(unsafe) let bastionsBox = LockedBox<[SSHClient]>([])
    /// forwardID → 本地监听 channel
    private nonisolated(unsafe) let listenersBox = LockedBox<[UUID: Channel]>([:])
    /// 生命周期完全由本类持有（stop 时 shutdownGracefully）；nonisolated(unsafe) 供 deinit/网络域访问
    private nonisolated(unsafe) let ioGroup = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    private var userStopped = false
    private var runTask: Task<Void, Never>?

    init(config: SessionConfig, credentials: TerminalSession.Credentials,
         hostKeyDecider: @Sendable @escaping (HostKeyChallenge) async -> Bool,
         jumpPlan: SSHJumpPlan = .direct) {
        self.config = config
        self.credentials = credentials
        self.hostKeyDecider = hostKeyDecider
        self.jumpPlan = jumpPlan
        // 初始状态：所有已配置规则标为未监听
        for rule in config.forwards {
            forwardStates[rule.id] = ForwardState()
        }
    }

    var isEnded: Bool {
        switch phase {
        case .closed, .failed: return true
        default: return false
        }
    }

    // MARK: - 生命周期

    func start() {
        guard phase == .idle, runTask == nil else { return }
        phase = .connecting
        runTask = Task { await runLoop() }
    }

    func stop() {
        userStopped = true
        runTask?.cancel()
        runTask = nil
        Task { await shutdownAll() }
        phase = .closed
    }

    /// 添加转发并立即启动监听（会话 active 后有效；规则持久化由面板负责写回 SessionStore）
    func addForward(_ rule: ForwardRule) {
        guard forwardStates[rule.id] == nil else { return }
        forwardStates[rule.id] = ForwardState()
        guard phase == .active else {
            forwardStates[rule.id]?.message = "隧道未连接，稍后自动启动"
            return
        }
        Task { await startListener(rule) }
    }

    /// 移除转发并停掉监听
    func removeForward(ruleID: UUID) {
        forwardStates[ruleID] = nil
        let channel = listenersBox.withLockedValue { $0.removeValue(forKey: ruleID) }
        if let channel {
            Task { try? await channel.close() }
        }
    }

    // MARK: - 连接循环（nonisolated 网络域）

    private nonisolated func runLoop() async {
        do {
            await setPhase(.connecting)
            Self.log.notice("隧道连接开始 → \(self.config.host, privacy: .public):\(self.config.port)")

            let targetHop = SSHHop(config: config, credentials: credentials, hostKeyDecider: hostKeyDecider)
            let conn = try await SSHConnectionFactory.connect(target: targetHop, plan: jumpPlan)
            let client = conn.client
            clientBox.withLockedValue { $0 = client }
            bastionsBox.withLockedValue { $0 = conn.bastions }
            await setPhase(.active)
            Self.log.notice("隧道 SSH 连接成功，启动 \(self.config.forwards.count, privacy: .public) 条监听")

            // 依次启动全部已配置的监听
            for rule in config.forwards {
                await startListener(rule)
            }

            // 保持运行直至被取消（监听器复用这条 SSH 连接）
            while true {
                try await Task.sleep(for: .seconds(1))
            }
        } catch is CancellationError {
            // 用户停止 → 走收尾
        } catch {
            if !(await isUserStopped()) {
                let message = error is HostKeyRejected
                    ? "主机密钥校验失败：连接被拒绝"
                    : error.localizedDescription
                await setPhase(.failed(message))
                Self.log.error("隧道连接失败: \(String(describing: error), privacy: .public)")
            }
        }
        await shutdownAll()
        if await isUserStopped() {
            await setPhase(.closed)
        }
    }

    /// 启动一条转发的本地监听（结果写回 forwardStates）
    private nonisolated func startListener(_ rule: ForwardRule) async {
        guard (1...65535).contains(rule.localPort), (1...65535).contains(rule.remotePort),
              !rule.remoteHost.isEmpty else {
            await updateForward(rule.id) { $0.message = "参数非法（端口范围 1-65535，目标主机非空）" }
            return
        }
        guard let client = clientBox.withLockedValue({ $0 }) else {
            await updateForward(rule.id) { $0.message = "SSH 未连接" }
            return
        }

        let group = ioGroup
        let ruleID = rule.id
        let countCallbacks = makeConnectionCountCallbacks(ruleID: ruleID)
        // SSHClient 非 Sendable，而 NIO childChannelInitializer 闭包要求 @Sendable：
        // Citadel 的 SSHClient 内部全部状态经锁/eventLoop 串行化，建道调用线程安全（官方 jump/直连均跨线程使用），
        // 此处显式标注跳过检查并把引用交给 handler 持有
        nonisolated(unsafe) let clientRef = client
        let remoteHost = rule.remoteHost
        let remotePort = rule.remotePort
        let bootstrap = ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_REUSEADDR), value: 1)
            .childChannelInitializer { channel in
                channel.pipeline.addHandlers([
                    LocalRelayHandler(
                        client: clientRef,
                        remoteHost: remoteHost,
                        remotePort: remotePort,
                        onOpen: countCallbacks.onOpen,
                        onClose: countCallbacks.onClose
                    )
                ])
            }

        do {
            let server = try await bootstrap.bind(host: "127.0.0.1", port: rule.localPort).get()
            listenersBox.withLockedValue { $0[ruleID] = server }
            await updateForward(ruleID) { state in
                state.listening = true
                state.message = nil
            }
            Self.log.notice("隧道监听 127.0.0.1:\(rule.localPort, privacy: .public) → \(rule.remoteHost, privacy: .public):\(rule.remotePort, privacy: .public)")
        } catch {
            await updateForward(ruleID) { state in
                state.listening = false
                state.message = "监听 127.0.0.1:\(rule.localPort) 失败：\(error.localizedDescription)"
            }
            Self.log.error("监听 \(rule.localPort, privacy: .public) 失败：\(String(describing: error), privacy: .public)")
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

    @MainActor private func updateForward(_ ruleID: UUID, _ mutate: (inout ForwardState) -> Void) {
        var state = forwardStates[ruleID] ?? ForwardState()
        mutate(&state)
        forwardStates[ruleID] = state
    }

    private nonisolated func shutdownAll() async {
        let listeners = listenersBox.withLockedValue { listeners -> [Channel] in
            let values = Array(listeners.values)
            listeners.removeAll()
            return values
        }
        for channel in listeners {
            try? await channel.close()
        }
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
    }

    deinit {
        // 兜底：面板销毁未调 stop 时回收网络资源
        nonisolated(unsafe) let listeners = listenersBox
        nonisolated(unsafe) let client = clientBox
        nonisolated(unsafe) let bastions = bastionsBox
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
            try? await group.shutdownGracefully()
        }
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
