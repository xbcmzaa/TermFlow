import Foundation
import Citadel
import Combine
import Crypto
import NIO
import NIOSSH
import os

/// 一个打开的终端会话实例（同一份配置可以开多个实例 = 多个标签页）
/// 状态机：idle → connecting → connected ⇄ reconnecting → closed / failed
///
/// 并发模型：
/// - UI 状态（phase/title/directory）在 MainActor
/// - SSH 连接与 PTY 泵循环在 nonisolated（run），避免每包 hop MainActor
/// - 跨域共享的 writer/尺寸/暂存输入由 PumpState 用 NSLock 保护
/// 登录后命令的一次性闸门：同一 TerminalSession 只在首次建连时放行，
/// 自动重连 / 手动重启都不会重复执行（与编辑器里的说明保持一致）。
fileprivate final class LoginCommandGate: @unchecked Sendable {
    private let lock = NSLock()
    private var delivered = false

    func take(_ raw: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard !delivered else { return nil }
        delivered = true
        let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return command.isEmpty ? nil : command
    }
}

@MainActor
final class TerminalSession: ObservableObject, Identifiable {

    enum Credentials: Sendable {
        case password(String)
        /// - Parameters:
        ///   - path: 私钥文件路径
        ///   - passphrase: 加密私钥的口令（未加密私钥忽略；nil = 未提供）
        case keyFile(String, passphrase: String?)
    }

    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case reconnecting(attempt: Int)
        case failed(String)
        case closed
    }

    // MARK: - 连接过程可视化（v0.28.1：连接弹窗数据源）

    /// 连接步骤（递进；与连接弹窗左侧进度列表对应）
    enum ConnectStep: Int, Equatable, Sendable {
        case starting = 0          // 发起连接
        case connecting = 1         // 建立连接（TCP + SSH 握手；期间可能弹 TOFU）
        case authenticated = 2       // 认证身份（Citadel connect 返回即代表完成）
        case launchingShell = 3     // 启动 Shell（PTY 已建立）
        case ready = 4               // 连接就绪（收到首包输出）
    }

    /// 连接日志行（弹窗右侧面板数据源）
    struct ConnectLogLine: Identifiable, Equatable, Sendable {
        enum Level: String, Sendable { case info, success, failure }
        let id: Int
        let level: Level
        let text: String
        /// 行记录时刻（memberwise 构造自动取当前时间）
        private(set) var timestamp: Date? = nil
        var recordedAt: Date { timestamp ?? Date() }
    }

    nonisolated let id = UUID()
    nonisolated let config: SessionConfig
    /// 登录命令一次性闸门（首连放行，重连不再执行）
    fileprivate nonisolated let loginCommandGate = LoginCommandGate()
    nonisolated let credentials: Credentials
    /// 主机密钥决策（TOFU）：必传，查 known_hosts/弹确认在闭包内完成
    nonisolated let hostKeyDecider: @Sendable (HostKeyChallenge) async -> Bool
    /// 跳板连接计划（v0.7.0；默认直连，兼容既有调用方与测试）
    nonisolated let jumpPlan: SSHJumpPlan
    nonisolated private let pump = PumpState()

    /// 工作区恢复的会话：不自动连接，等待用户点击连接
    var isRestored = false
    /// 会话临时主题（右键格头切换；nil = 跟随服务器/全局）
    @Published var themeOverrideID: String?
    /// v0.28.4：相位变化向 AppState 的转发桥（由 AppState 装配；会话释放自动取消）。
    /// 让观察 AppState 的外层视图（右栏监控展开权限等）能感知连接建立/断开；
    /// $phase 为 willSet 语义 + receive(on: RunLoop.main) 延后一拍 → 订阅方读到新值
    var phaseForwarding: AnyCancellable?

    /// 分屏附加 pane（主会话即本实例，最多 3 个附加格，共 4 格）
    /// 生命周期随主会话：主会话断开/关闭时全部 pane 一并断开
    @Published var panes: [TerminalSession] = []

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var title: String
    @Published private(set) var currentDirectory: String?
    /// 当前终端尺寸（状态栏显示用）
    @Published private(set) var columns = 100
    @Published private(set) var rows = 30

    // MARK: 连接过程可视化（v0.28.1；仅首连生命周期内有效）
    /// 当前进度到的步骤（nil = 未在连接中）
    @Published private(set) var connectStep: ConnectStep?
    /// 连接日志（上限 200 行防内存失控；取消/重连不清空——用户还在看）
    @Published private(set) var connectLog: [ConnectLogLine] = []
    /// 连接发起时刻（弹窗耗时显示用）
    @Published private(set) var connectStartedAt: Date?
    /// v0.28.92：本次失败是否为「凭据被服务器拒绝」——连接弹窗据此提供「重新输入密码」入口
    /// （否则用户只能反复点重试，永远拿同一条错误密码去撞）
    @Published private(set) var failureNeedsCredentials = false
    private var connectLogSerial = 0

    /// 连接诊断日志（notice 级别落盘，Console.app 搜 "com.termflow.mac" 可见）
    nonisolated static let log = Logger(subsystem: "com.termflow.mac", category: "terminal")

    /// 终端输出订阅（token → sink；同一会话可被多个窗口/多个 Surface 同时订阅）
    /// - 按插入顺序分发：每个订阅者收到的字节顺序与 emit 顺序一致
    /// - token 由 Surface 持有：同 Surface 复用时只更新闭包，释放时只摘掉自己的 token
    private struct OutputSubscription {
        let token: UUID
        var sink: (ArraySlice<UInt8>) -> Void
    }
    private var outputSinks: [OutputSubscription] = []
    /// 无任何订阅者时的 head 输出缓存（避免连接先于视图挂载导致黑屏）
    private var outputBacklog: [[UInt8]] = []
    /// 会话彻底结束（正常退出/失败且不重连）
    var onEnded: ((TerminalSession) -> Void)?

    /// SSHClient 的生命周期完全由 run() 循环管理（局部变量，所有退出路径统一 close），
    /// 避免 non-Sendable 类型跨隔离域传递
    private var userClosed = false
    private var runTask: Task<Void, Never>?

    /// P5：远程补全 exec 代理（只读命令）。
    /// 常量闭包（init 一次构造）：连接状态由 execHandle.client 动态表达——
    /// nil = 无活跃连接；连接关闭后 in-flight 请求自然抛错返回 nil，无悬挂访问。
    nonisolated let remoteExecProxy: @Sendable (_ command: String) async -> String?
    /// exec 客户端句柄（独立小对象：@Sendable 代理闭包只捕获它，避免跨域捕获 SSHClient/Session）
    nonisolated let execHandle = RemoteExecHandle()

    init(config: SessionConfig, credentials: Credentials,
         hostKeyDecider: @Sendable @escaping (HostKeyChallenge) async -> Bool,
         jumpPlan: SSHJumpPlan = .direct) {
        self.config = config
        self.credentials = credentials
        self.hostKeyDecider = hostKeyDecider
        self.jumpPlan = jumpPlan
        self.title = config.displayName
        // P5：远程补全 exec 代理（常量：运行时经句柄动态判连接，无连接立即返回 nil）
        let handle = execHandle
        self.remoteExecProxy = { command in
            guard let client = handle.client else { return nil }
            // SSHClient 非 Sendable：与 MonitorSession 采集闭包同模式（nonisolated(unsafe) 传递）
            nonisolated(unsafe) let captured = client
            do {
                let buffer = try await captured.executeCommand(command)
                return String(buffer: buffer)
            } catch {
                return nil
            }
        }
    }

    var isEnded: Bool {
        switch phase {
        case .closed, .failed: return true
        default: return false
        }
    }

    /// 挂载/复用终端 Surface 时订阅输出（同一 token 重复挂载只更新闭包并沿用原订阅位）。
    /// 若此前没有任何订阅者，backlog 一次性 flush 给本订阅者。
    func attachOutputSink(token: UUID, _ sink: @escaping (ArraySlice<UInt8>) -> Void) {
        if let index = outputSinks.firstIndex(where: { $0.token == token }) {
            outputSinks[index].sink = sink
            Self.log.notice("沿用输出订阅 token=\(token.uuidString, privacy: .public)（更新闭包）")
        } else {
            outputSinks.append(OutputSubscription(token: token, sink: sink))
            Self.log.notice("新增输出订阅 token=\(token.uuidString, privacy: .public)，当前订阅数 \(self.outputSinks.count, privacy: .public)")
        }
        let pending = outputBacklog
        outputBacklog = []
        guard !pending.isEmpty else { return }
        Self.log.notice("flush \(pending.count, privacy: .public) 段缓存输出到 token=\(token.uuidString, privacy: .public)")
        for chunk in pending {
            sink(chunk[...])
        }
    }

    /// Surface 释放时只移除自己的订阅——绝不影响其他窗口/其他 Surface 的订阅
    func detachOutputSink(token: UUID) {
        let before = outputSinks.count
        outputSinks.removeAll { $0.token == token }
        if outputSinks.count != before {
            Self.log.notice("移除输出订阅 token=\(token.uuidString, privacy: .public)，剩余 \(self.outputSinks.count, privacy: .public)")
        }
    }

    /// 会话销毁兜底：清空全部订阅（普通 Surface 释放应使用 detachOutputSink(token:)）
    func detachAllOutputSinks() {
        outputSinks.removeAll()
        outputBacklog.removeAll()
    }

    #if DEBUG
    /// 测试注入：直接产生一段输出（走与 SSH 泵相同的 emit 分发路径）
    func debugEmitOutput(_ bytes: [UInt8]) { emit(bytes) }
    /// 测试观测：当前订阅数量
    var debugOutputSubscriptionCount: Int { outputSinks.count }
    #endif

    // MARK: - 生命周期（MainActor）

    func start() {
        guard runTask == nil, !userClosed else { return }
        beginConnectTrace()
        runTask = Task { await run() }
    }

    /// 失败后手动重连
    func restart() {
        guard runTask == nil, !userClosed else { return }
        phase = .idle
        beginConnectTrace()
        runTask = Task { await run() }
    }

    /// 用户主动关闭标签（连同全部分屏 pane）
    func disconnect() {
        userClosed = true
        runTask?.cancel()
        pump.clearWriter()
        execHandle.client = nil
        phase = .closed
        for pane in panes {
            pane.disconnect()
        }
        panes.removeAll()
    }

    // MARK: - 终端交互（MainActor 入口）

    func send(_ data: [UInt8]) {
        guard !data.isEmpty else { return }
        Task { await pump.write(data) }
    }

    func resize(cols: Int, rows: Int) {
        columns = cols
        self.rows = rows
        Task { await pump.resize(cols: cols, rows: rows) }
    }

    /// 远端通过 OSC 0/2 设置窗口标题
    func setTitle(_ newTitle: String) {
        guard !newTitle.isEmpty, newTitle != title else { return }
        title = newTitle
    }

    /// 远端通过 OSC 7 上报当前目录（SFTP 目录跟随用）
    func setCurrentDirectory(_ dir: String?) {
        currentDirectory = dir
    }

    // MARK: - 主流程（nonisolated，SSH 网络域）

    /// 开始记录连接过程（start/restart 入口；日志保留旧内容供重试时回看）
    private func beginConnectTrace() {
        connectStep = .starting
        connectStartedAt = Date()
    }

    /// 步骤推进（只前进不后退；重试重新从 starting 走）
    private func recordStep(_ step: ConnectStep) {
        guard step.rawValue >= (connectStep?.rawValue ?? -1) else { return }
        connectStep = step
    }

    private func recordConnectLog(_ text: String, level: ConnectLogLine.Level = .info) {
        connectLogSerial += 1
        connectLog.append(ConnectLogLine(id: connectLogSerial, level: level, text: text))
        if connectLog.count > 200 { connectLog.removeFirst(connectLog.count - 200) }
    }

    private func resetConnectTraceForRetry() {
        connectStep = .starting
    }

    #if DEBUG
    /// 快照测试注入（渲染验证用）：跳过真实连接直接呈现连接过程状态
    /// - Parameter simulateFailed: 非 nil 时同时置 phase 为失败（渲染弹窗失败态）
    func debugInjectConnectTrace(step: ConnectStep?, log: [(String, ConnectLogLine.Level)],
                                 simulateFailed message: String? = nil) {
        connectStep = step
        connectLog = log.enumerated().map { ConnectLogLine(id: $0.offset, level: $0.element.1, text: $0.element.0) }
        if let message { phase = .failed(message) }
    }
    #endif

    // 外层负责统一关闭连接（含跳板链联动；defer 不能 await，所以拆两层）
    nonisolated private func run() async {
        let leftoverConnection = await runLoop()
        try? await leftoverConnection?.close()
    }

    nonisolated private func runLoop() async -> SSHConnection? {
        var attempt = 0
        var activeConnection: SSHConnection?
        while await shouldContinue() {
            do {
                await setPhase(attempt == 0 ? .connecting : .reconnecting(attempt: attempt))
                await setFailureNeedsCredentials(false)
                if attempt > 0 {
                    await resetConnectTraceForRetry()
                    await recordConnectLog("第 \(attempt) 次重连，等待 \(Int(min(pow(2.0, Double(attempt)), 30.0))) 秒后重试…")
                } else {
                    await recordStep(.starting)
                    await recordConnectLog("连接开始 → \(self.config.host):\(self.config.port)")
                }
                Self.log.notice("连接开始 → \(self.config.host, privacy: .public):\(self.config.port)")

                let targetHop = SSHHop(config: config, credentials: credentials, hostKeyDecider: hostKeyDecider)
                await recordStep(.connecting)
                await recordConnectLog("TCP 连接与 SSH 协议协商中…（首次可能需确认主机密钥）")
                let conn = try await SSHConnectionFactory.connect(target: targetHop, plan: jumpPlan)
                activeConnection = conn
                Self.log.notice("TCP+认证成功，请求 PTY")
                await recordStep(.authenticated)
                await recordConnectLog("SSH 连接建立，身份认证成功", level: .success)
                await recordStep(.launchingShell)
                await recordConnectLog("请求 PTY 并启动 Shell…")

                guard await shouldContinue() else {
                    try? await conn.close()
                    return conn
                }

                let size = pump.size
                let request = SSHChannelRequestEvent.PseudoTerminalRequest(
                    wantReply: true,
                    term: "xterm-256color",
                    terminalCharacterWidth: size.cols,
                    terminalRowHeight: size.rows,
                    terminalPixelWidth: 0,
                    terminalPixelHeight: 0,
                    terminalModes: SSHTerminalModes([:])
                )

                await setPhase(.connected)
                attempt = 0

                // P5：连接存续期内登记 exec 客户端（代理闭包常量在 init 构造，
                // 经句柄动态读取；退出路径统一置空）
                execHandle.client = conn.client

                // COLORTERM 走 SSH env 请求（需服务器 AcceptEnv/PermitUserEnvironment 才会生效，
                // 不生效也不影响 256 色；TrueColor 的实际能力由 SwiftTerm 渲染器保证）。
                try await conn.client.withPTY(
                    request,
                    environment: [
                        SSHChannelRequestEvent.EnvironmentRequest(
                            wantReply: false, name: "COLORTERM", value: "truecolor"
                        ),
                        SSHChannelRequestEvent.EnvironmentRequest(
                            wantReply: false, name: "TERM_PROGRAM", value: "TermFlow"
                        ),
                    ]
                ) { inbound, outbound in
                    // attach writer 并 flush 连接期间暂存的输入/尺寸
                    let (cols, rows, pending) = self.pump.attach(outbound)
                    if cols != size.cols || rows != size.rows {
                        try? await outbound.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
                    }
                    if !pending.isEmpty {
                        try? await outbound.write(ByteBuffer(bytes: pending))
                    }
                    // v0.25.0：登录后执行命令（同一会话实例仅在首连成功时执行一次；
                    // 自动重连 / 手动重启由闸门拦住，不重复执行）
                    if let loginCommand = self.loginCommandGate.take(self.config.loginCommand) {
                        try? await outbound.write(ByteBuffer(string: loginCommand + "\n"))
                        Self.log.notice("已发送登录后命令（\(loginCommand.count, privacy: .public) 字符）")
                    }
                    Self.log.notice("PTY 已建立，进入输出泵")
                    var receivedBytes = 0
                    var connectReadyReported = false
                    for try await output in inbound {
                        switch output {
                        case .stdout(let buffer), .stderr(let buffer):
                            let bytes = [UInt8](buffer.readableBytesView)
                            guard !bytes.isEmpty else { continue }
                            if receivedBytes == 0 {
                                Self.log.notice("收到首包输出 \(bytes.count, privacy: .public) 字节")
                            }
                            if !connectReadyReported {
                                connectReadyReported = true
                                await recordStep(.ready)
                                await recordConnectLog("[OK] Shell 已启动，连接就绪", level: .success)
                            }
                            receivedBytes += bytes.count
                            await self.emit(bytes)
                        }
                    }
                    Self.log.notice("输出泵结束，共 \(receivedBytes, privacy: .public) 字节")
                }

                // withPTY 正常返回 = 远端 shell 退出（exit/logout）
                pump.clearWriter()
                execHandle.client = nil
                try? await conn.close()
                await setPhase(.closed)
                await fireEnded()
                return nil
            } catch {
                pump.clearWriter()
                execHandle.client = nil
                Self.log.error("连接失败: \(String(describing: error), privacy: .public)")
                let message = Self.userFacingMessage(for: error)
                await recordConnectLog("连接失败：\(message)", level: .failure)

                // PTY/shell 被服务器明确拒绝（审计代理、PermitTTY no 等）：不重连，直接报明确错误
                if let citadelError = error as? CitadelError, case .channelFailure = citadelError {
                    await setPhase(.failed("服务器拒绝了 PTY/shell 请求（可能启用了命令审计或禁用 PTY）"))
                    await fireEnded()
                    return activeConnection
                }

                // 主机密钥被拒（用户拒绝确认 / 不支持类型）：不重连，直接报明确错误
                if error is HostKeyRejected {
                    await setPhase(.failed("主机密钥校验失败：连接被拒绝"))
                    await fireEnded()
                    return activeConnection
                }

                if await isUserClosed() || Task.isCancelled {
                    await setPhase(.closed)
                    await fireEnded()
                    return activeConnection
                }

                guard shouldRetry(error) else {
                    // v0.28.92：凭据被拒 → 弹窗提供「重新输入密码」，而不是让用户空点重试
                    await setFailureNeedsCredentials(Self.isCredentialFailure(error))
                    await setPhase(.failed(message))
                    await fireEnded()
                    return activeConnection
                }

                attempt += 1
                let delay = min(pow(2.0, Double(attempt)), 30.0) // 2s,4s,8s,16s,30s 封顶
                await setPhase(.reconnecting(attempt: attempt))
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    await setPhase(.closed)
                    await fireEnded()
                    return activeConnection
                }
            }
        }
        await setPhase(.closed)
        return activeConnection
    }

    /// 认证类错误不重试（重试也没用），网络类错误重试；跳板包装错误先解包再判定
    /// （internal：SSHConnectionFactory 的重试判定扩展复用）
    nonisolated func shouldRetry(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if error is HostKeyRejected { return false }
        if let jumpVerdict = shouldRetryJumpError(error) { return jumpVerdict }
        if let sshError = error as? SSHClientError {
            switch sshError {
            case .allAuthenticationOptionsFailed,
                 .unsupportedPasswordAuthentication,
                 .unsupportedPrivateKeyAuthentication,
                 .unsupportedHostBasedAuthentication:
                return false
            case .channelCreationFailed:
                return true
            }
        }
        return true
    }

    // MARK: - 错误文案（v0.28.92）

    /// Citadel 原始错误（如「未能完成操作。(Citadel.SSHClientError错误4。)」）对用户无意义，
    /// 统一翻译成可操作的中文说明。
    nonisolated static func userFacingMessage(for error: Error) -> String {
        if let sshError = error as? SSHClientError {
            switch sshError {
            case .allAuthenticationOptionsFailed:
                return "认证失败：服务器拒绝了当前用户名/密码（或公钥）——请核对凭据后重试"
            case .unsupportedPasswordAuthentication:
                return "认证失败：服务器未启用密码登录，请改用公钥密钥认证"
            case .unsupportedPrivateKeyAuthentication:
                return "认证失败：服务器未启用公钥登录，请改用密码认证"
            case .unsupportedHostBasedAuthentication:
                return "认证失败：服务器不支持基于主机的认证方式"
            case .channelCreationFailed:
                return "SSH 通道创建失败：服务器可能限制了会话数量"
            }
        }
        return error.localizedDescription
    }

    /// 凭据类失败（可经「重新输入密码」恢复）：认证被拒 / 认证方式不受支持
    nonisolated static func isCredentialFailure(_ error: Error) -> Bool {
        guard let sshError = error as? SSHClientError else { return false }
        switch sshError {
        case .allAuthenticationOptionsFailed,
             .unsupportedPasswordAuthentication,
             .unsupportedPrivateKeyAuthentication,
             .unsupportedHostBasedAuthentication:
            return true
        case .channelCreationFailed:
            return false
        }
    }

    // MARK: - MainActor 桥（后台流程 → UI 状态）

    private func setPhase(_ newPhase: Phase) { phase = newPhase }
    private func setFailureNeedsCredentials(_ value: Bool) { failureNeedsCredentials = value }
    private func shouldContinue() -> Bool { !userClosed }
    private func isUserClosed() -> Bool { userClosed }
    private func emit(_ bytes: [UInt8]) {
        guard !outputSinks.isEmpty else {
            // 无订阅者（Surface 尚未挂载/全部释放）：缓存 head 输出（上限 2000 段防内存失控）
            if outputBacklog.count > 2000 { outputBacklog.removeFirst(outputBacklog.count - 2000) }
            outputBacklog.append(bytes)
            return
        }
        // 快照遍历：分发期间即使有订阅增删也不会漏发/重发本段
        for subscription in outputSinks {
            subscription.sink(bytes[...])
        }
    }
    private func fireEnded() {
        runTask = nil
        onEnded?(self)
    }
}

// MARK: - 跨隔离共享的泵状态（NSLock 保护；TTYStdinWriter 底层是 NIO channel，线程安全）

private final class PumpState: @unchecked Sendable {
    private let lock = NSLock()
    private var writer: TTYStdinWriter?
    private var cols = 100
    private var rows = 30
    private var pending = [UInt8]()

    var size: (cols: Int, rows: Int) {
        lock.lock(); defer { lock.unlock() }
        return (cols, rows)
    }

    /// attach writer，取回连接期间暂存的尺寸与输入
    func attach(_ newWriter: TTYStdinWriter) -> (cols: Int, rows: Int, pending: [UInt8]) {
        lock.lock(); defer { lock.unlock() }
        writer = newWriter
        let flushed = pending
        pending = []
        return (cols, rows, flushed)
    }

    func write(_ data: [UInt8]) async {
        let target = lock.withLock { () -> TTYStdinWriter? in
            if let writer { return writer }
            if pending.count + data.count <= 64 * 1024 {
                pending += data
            }
            return nil
        }
        if let target {
            try? await target.write(ByteBuffer(bytes: data))
        }
    }

    func resize(cols newCols: Int, rows newRows: Int) async {
        let target = lock.withLock { () -> TTYStdinWriter? in
            cols = newCols
            rows = newRows
            return writer
        }
        if let target {
            try? await target.changeSize(cols: newCols, rows: newRows, pixelWidth: 0, pixelHeight: 0)
        }
    }

    func clearWriter() {
        lock.lock(); defer { lock.unlock() }
        writer = nil
    }
}

// MARK: - P5：远程补全 exec 句柄

/// SSHClient 引用的最小共享容器：
/// 补全代理闭包是 @Sendable，不能捕获非 Sendable 的 SSHClient/Session 本体，
/// 经此句柄（@unchecked Sendable，仅存一个引用、读写由生命周期顺序保证）间接存取；
/// 引用置空由 TerminalSession 退出路径统一执行（clearWriter 旁），与 remoteExecProxy 同步。
final class RemoteExecHandle: @unchecked Sendable {
    nonisolated(unsafe) var client: SSHClient?
}
