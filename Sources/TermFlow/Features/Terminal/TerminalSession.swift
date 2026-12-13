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
        /// TF-OPS-WORKBENCH-02 §5.3：OpenSSH 证书认证。
        /// 私钥仍然来自文件；证书提供公钥侧（由 CA 签名）。
        /// - Parameters:
        ///   - keyPath: 私钥文件路径
        ///   - passphrase: 加密私钥口令
        ///   - certificateText: `*-cert-v01@openssh.com AAAA... [comment]`
        case certificate(keyPath: String, passphrase: String?, certificateText: String)
        /// TF-OPS-WORKBENCH-02 §5.2：由 ssh-agent 完成签名（进程内不落私钥）。
        /// - Parameter identityBlob: agent 身份的 base64 wire blob
        case agent(identityBlob: String)
        /// 会话引用了身份，但身份凭据无法解析（缺密码 / 私钥缺失 / 未选 agent 身份）。
        /// 保留原因让握手前就明确失败：绝不静默改走会话密码，否则用户以为在用身份，
        /// 实际仍在用旧密码（还会反复弹密码框）。
        case unresolvedIdentity(reason: String)

        /// 展示用名称（连接日志 / 错误提示）。
        var displayName: String {
            switch self {
            case .password: return "密码"
            case .keyFile: return "SSH Key"
            case .certificate: return "SSH Certificate"
            case .agent: return "SSH Agent"
            case .unresolvedIdentity: return "身份凭据不可用"
            }
        }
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
    /// TF-OPS-01 Phase 3：目标会话的代理路由（跳板链存在时仅最外层跳板使用代理）
    nonisolated let proxyRoute: SSHProxyRoute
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
    /// 终端是否处于备用屏（vim/top/less 等全屏程序）。
    /// 由 SwiftTerm 通用 VT 状态驱动，与远端 Shell Integration 无关；
    /// 本地命令编辑器据此让出键盘焦点，避免按键进入编辑器而不是交互程序。
    @Published private(set) var isAlternateScreen = false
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
        /// 每个 Surface 独立维护行首状态：多窗口订阅同一会话时互不影响
        let timestamps = LineTimestampDecorator()
    }
    private var outputSinks: [OutputSubscription] = []
    /// 无任何订阅者时的 head 输出缓存（避免连接先于视图挂载导致黑屏）
    /// 双重上限（TF-CODE-QUALITY Phase 4）：片段数 2000 段 + 总字节 8MB，
    /// 超限从最旧丢弃；丢弃量累计到 droppedBacklogBytes（DEBUG 可观测）
    private var outputBacklog: [[UInt8]] = []
    private var outputBacklogBytes = 0
    /// 因超限被丢弃的累计字节数（诊断用：dropped + 当前缓存 ≈ 无订阅期总输出）
    private var droppedBacklogBytes = 0
    private static let maxBacklogSegments = 2000
    private static let maxBacklogBytes = 8 << 20
    // MARK: 空闲自动断开（TF-CODE-QUALITY Phase 2）
    /// 最后一次**用户活动**时刻（send = 键盘/粘贴；emit（服务器输出）不重置）
    private var lastUserActivityAt = Date()
    /// 空闲监控循环（connected 期间运行；相位离开 connected 自动退出）
    private var idleMonitorTask: Task<Void, Never>?
    /// 空闲预警（非 nil 时 pane 显示「即将断开」卡片；用户输入立即清除）
    @Published private(set) var idleWarningMessage: String?
    /// 空闲超时自动断开后的说明（stateOverlay 已结束卡片显示；restart 时清除）
    @Published private(set) var idleDisconnectedMessage: String?
    /// 会话彻底结束（正常退出/失败且不重连）
    var onEnded: ((TerminalSession) -> Void)?
    /// 多行本地命令编辑（按会话开关，默认关闭；开启时输入先进入本地编辑器）
    @Published var commandEditorEnabled = false
    /// 终端输出每行时间戳（本地渲染，不写入远端；按会话配置 ID 记忆）
    @Published var showLineTimestamps: Bool {
        didSet {
            UserDefaults.standard.set(showLineTimestamps,
                                      forKey: Self.lineTimestampDefaultsKey(config.id))
        }
    }
    private static func lineTimestampDefaultsKey(_ id: UUID) -> String {
        "termflow.terminal.lineTimestamps.\(id.uuidString)"
    }
    /// 命令编辑器可见时由视图注册：快捷命令等入口应先插入编辑器，而不是直写远端
    var commandEditorInsertHandler: ((String) -> Bool)?

    // MARK: - 会话文本日志（TF-SESSION-LOGS）

    /// 本次（或最近一次）日志文件；停止记录后仍保留，供访达定位。
    @Published private(set) var sessionLogURL: URL?
    @Published private(set) var sessionLogError: String?
    private var sessionLogger: SessionTextLogger?
    /// 本次连接是否已尝试过自动记录（避免重连时重复启动）。
    private var sessionLogAutoStarted = false

    /// SSHClient 的生命周期完全由 run() 循环管理（局部变量，所有退出路径统一 close），
    /// 避免 non-Sendable 类型跨隔离域传递
    private var userClosed = false
    private var runTask: Task<Void, Never>?
    /// 用户主动停止自动重连（TF-CODE-QUALITY Phase 2）：
    /// 置位后本轮不再自动重试（restart 手动重连会清零）；与 userClosed 区分
    private var reconnectStopped = false
    /// 最大自动重连次数覆盖（测试注入；nil = 跟随 TerminalSettings.sshMaxReconnectAttempts，0 = 不限）
    var maxReconnectAttemptsOverride: Int?
    /// 空闲自动断开分钟数覆盖（测试注入；nil = 跟随 TerminalSettings.sshIdleDisconnectMinutes）
    var idleDisconnectMinutesOverride: Int?
    /// 受保护前台任务探针（AppState 注入：AI 运维任务进行中 / 待审批返回 true）
    /// ——空闲断开在受保护任务期间暂缓
    var protectedActivityChecker: (() -> Bool)?

    /// P5：远程补全 exec 代理（只读命令）。
    /// 常量闭包（init 一次构造）：连接状态由 execHandle.client 动态表达——
    /// nil = 无活跃连接；连接关闭后 in-flight 请求自然抛错返回 nil，无悬挂访问。
    nonisolated let remoteExecProxy: @Sendable (_ command: String) async -> String?
    /// exec 客户端句柄（独立小对象：@Sendable 代理闭包只捕获它，避免跨域捕获 SSHClient/Session）
    nonisolated let execHandle = RemoteExecHandle()

    init(config: SessionConfig, credentials: Credentials,
         hostKeyDecider: @Sendable @escaping (HostKeyChallenge) async -> Bool,
         jumpPlan: SSHJumpPlan = .direct,
         proxyRoute: SSHProxyRoute = .direct) {
        self.config = config
        self.credentials = credentials
        self.hostKeyDecider = hostKeyDecider
        self.jumpPlan = jumpPlan
        self.proxyRoute = proxyRoute
        self.title = config.displayName
        self.showLineTimestamps = UserDefaults.standard.object(
            forKey: Self.lineTimestampDefaultsKey(config.id)) as? Bool ?? false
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
        outputBacklogBytes = 0
        guard !pending.isEmpty else { return }
        Self.log.notice("flush \(pending.count, privacy: .public) 段缓存输出到 token=\(token.uuidString, privacy: .public)")
        let decorate = showLineTimestamps && !isAlternateScreen
        let decorator = outputSinks.first(where: { $0.token == token })?.timestamps
        for chunk in pending {
            let payload: [UInt8]
            if decorate, let decorator {
                payload = decorator.decorate(chunk)
            } else {
                payload = chunk
            }
            sink(payload[...])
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
        outputBacklogBytes = 0
    }

    #if DEBUG
    /// 测试注入：直接产生一段输出（走与 SSH 泵相同的 emit 分发路径）
    func debugEmitOutput(_ bytes: [UInt8]) { emit(bytes) }
    /// 测试观测：当前订阅数量
    var debugOutputSubscriptionCount: Int { outputSinks.count }
    /// 测试观测：backlog 双重上限状态（Phase 4）
    var debugBacklogSegments: Int { outputBacklog.count }
    var debugBacklogBytes: Int { outputBacklogBytes }
    var debugDroppedBacklogBytes: Int { droppedBacklogBytes }
    // MARK: 生命周期测试钩子（TF-CODE-QUALITY Phase 2；仅 DEBUG）
    /// 测试观测：最后一次用户活动时刻（验证 emit 不重置 / send 重置）
    var debugLastUserActivityAt: Date { lastUserActivityAt }
    /// 测试注入：直接改写用户活动时刻（模拟空闲时长）
    func debugSetLastUserActivity(_ date: Date) { lastUserActivityAt = date }
    /// 测试注入：直接置相位（空闲评估需要 connected 前提）
    func debugSetPhaseForTest(_ newPhase: Phase) { phase = newPhase }
    /// 测试入口：手动触发一次空闲评估（绕过 5 秒轮询与时钟等待）
    func debugCheckIdleTimeout() { checkIdleTimeout() }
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
        reconnectStopped = false
        idleDisconnectedMessage = nil
        phase = .idle
        beginConnectTrace()
        runTask = Task { await run() }
    }

    /// 用户主动停止自动重连（TF-CODE-QUALITY Phase 2）：
    /// 仅在 connecting / reconnecting 相位有效。停止后不再自动重试
    /// （重启走 restart 手动路径）；与 disconnect（关标签）不同，不置 userClosed。
    func stopReconnecting() {
        guard runTask != nil, !userClosed else { return }
        switch phase {
        case .connecting, .reconnecting: break
        default: return
        }
        reconnectStopped = true
        runTask?.cancel()
    }

    /// 用户主动关闭标签（连同全部分屏 pane）
    func disconnect() {
        userClosed = true
        runTask?.cancel()
        pump.clearWriter()
        execHandle.client = nil
        idleMonitorTask?.cancel()
        idleMonitorTask = nil
        idleWarningMessage = nil
        phase = .closed
        stopSessionLogging()
        DiagnosticLog.notice(.ssh, event: "ssh_disconnected_by_user",
                             message: "SSH session closed by user",
                             correlation: config.id)
        for pane in panes {
            pane.disconnect()
        }
        panes.removeAll()
    }

    // MARK: - 终端交互（MainActor 入口）

    func send(_ data: [UInt8]) {
        guard !data.isEmpty else { return }
        // 用户活动（键盘/粘贴）：重置空闲计时并清除预警（服务器输出 emit 不走这里）
        lastUserActivityAt = Date()
        idleWarningMessage = nil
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

    /// Surface 上报通用备用屏状态（SwiftTerm VT 能力；不依赖 Shell Integration）
    func setAlternateScreen(_ active: Bool) {
        guard isAlternateScreen != active else { return }
        isAlternateScreen = active
    }

    /// 若多行编辑器处于可见/可用状态，把文本插入编辑器并返回 true
    func insertIntoCommandEditor(_ text: String) -> Bool {
        guard commandEditorEnabled, let handler = commandEditorInsertHandler else { return false }
        return handler(text)
    }

    // MARK: - 主流程（nonisolated，SSH 网络域）

    /// 开始记录连接过程（start/restart 入口；日志保留旧内容供重试时回看）
    private func beginConnectTrace() {
        connectStep = .starting
        connectStartedAt = Date()
        // 新连接从主屏开始：清掉上一轮可能残留的备用屏状态
        isAlternateScreen = false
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
                let attemptStartedAt = Date()
                DiagnosticLog.info(.ssh, event: "ssh_connect_started",
                                   message: "SSH connection started",
                                   correlation: self.config.id,
                                   fields: [.count("attempt", attempt)])

                let targetHop = SSHHop(config: config, credentials: credentials,
                                       hostKeyDecider: hostKeyDecider, proxy: proxyRoute)
                await recordStep(.connecting)
                await recordConnectLog("TCP 连接与 SSH 协议协商中…（首次可能需确认主机密钥）")
                let conn = try await SSHConnectionFactory.connect(target: targetHop, plan: jumpPlan)
                activeConnection = conn
                Self.log.notice("TCP+认证成功，请求 PTY")
                DiagnosticLog.info(.ssh, event: "ssh_connected",
                                   message: "SSH connection established",
                                   correlation: self.config.id,
                                   fields: [.duration("duration",
                                                      milliseconds: Int(Date().timeIntervalSince(attemptStartedAt) * 1000))])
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
                // TF-CODE-QUALITY Phase 2：进入 connected 后启动空闲监控
                // （仅用户活动重置计时；服务器输出/监控轮询不重置；相位离开自动退出循环）
                await startIdleMonitor()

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
                DiagnosticLog.notice(.ssh, event: "ssh_disconnected",
                                     message: "SSH session closed",
                                     correlation: self.config.id)
                return nil
            } catch {
                pump.clearWriter()
                execHandle.client = nil
                Self.log.error("连接失败: \(String(describing: error), privacy: .public)")
                DiagnosticLog.error(.ssh,
                                    event: Self.isCredentialFailure(error)
                                        ? "ssh_auth_failed" : "ssh_connection_failed",
                                    message: "SSH connection failed",
                                    errorCode: Self.diagnosticErrorCode(for: error),
                                    correlation: self.config.id)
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
                    if await wasReconnectStopped() {
                        await setPhase(.failed("已停止自动重连"))
                    } else {
                        await setPhase(.closed)
                    }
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
                // TF-CODE-QUALITY Phase 2：达到最大重连次数 → 明确失败态（可手动重连），
                // 不再无限循环重试；0 = 不限（默认，保持既有行为）
                if let cap = await currentMaxReconnectAttempts(), cap > 0, attempt >= cap {
                    await setPhase(.failed("重连失败：已自动重试 \(attempt) 次（达到上限），可手动重连"))
                    await fireEnded()
                    return activeConnection
                }
                let delay = min(pow(2.0, Double(attempt)), 30.0) // 2s,4s,8s,16s,30s 封顶
                await setPhase(.reconnecting(attempt: attempt))
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    // 用户主动停止重连（stopReconnecting 取消退避等待）→ 明确失败态；
                    // 其余取消（关标签）→ 已结束
                    if await wasReconnectStopped() {
                        await setPhase(.failed("已停止自动重连"))
                    } else {
                        await setPhase(.closed)
                    }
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
        // 凭据/身份不可用是配置问题（私钥缺失、口令错误、证书无效、agent 不可用）：
        // 重试只会拿同一份坏配置再撞一次，直接在弹窗里给出原因
        if error is SSHCredentialError { return false }
        if error is OpenSSHKeyError { return false }
        if error is OpenSSHCertificateError { return false }
        if error is SSHAgentError { return false }
        if let jumpVerdict = shouldRetryJumpError(error) { return jumpVerdict }
        if let proxyError = error as? SSHProxyError {
            switch proxyError {
            case .invalidRoute, .httpRejected, .socksRejected, .authenticationRequired, .commandFailed:
                return false
            case .connectFailed, .timedOut:
                return true
            }
        }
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

    /// 诊断日志错误码：只给稳定分类，不记录原始错误文本（可能包含主机/用户名）。
    nonisolated static func diagnosticErrorCode(for error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        if error is HostKeyRejected { return "host_key_rejected" }
        if let sshError = error as? SSHClientError {
            switch sshError {
            case .allAuthenticationOptionsFailed:
                return "authentication_failed"
            case .unsupportedPasswordAuthentication:
                return "unsupported_password_auth"
            case .unsupportedPrivateKeyAuthentication:
                return "unsupported_private_key_auth"
            case .unsupportedHostBasedAuthentication:
                return "unsupported_host_based_auth"
            case .channelCreationFailed:
                return "channel_creation_failed"
            @unknown default:
                return "ssh_protocol_error"
            }
        }
        return "connection_error"
    }

    private func setPhase(_ newPhase: Phase) {
        phase = newPhase
        if newPhase == .connected {
            startSessionLoggingIfNeeded()
        } else if newPhase == .closed {
            stopSessionLogging()
        }
    }
    private func setFailureNeedsCredentials(_ value: Bool) { failureNeedsCredentials = value }
    private func shouldContinue() -> Bool { !userClosed }
    private func isUserClosed() -> Bool { userClosed }
    private func wasReconnectStopped() -> Bool { reconnectStopped }

    /// 最大自动重连次数（MainActor 桥；override 优先，其次全局设置；<=0 = 不限）
    private func currentMaxReconnectAttempts() -> Int? {
        if let maxReconnectAttemptsOverride { return maxReconnectAttemptsOverride }
        let value = TerminalSettings.shared.sshMaxReconnectAttempts
        return value > 0 ? value : 0
    }

    // MARK: 空闲自动断开（TF-CODE-QUALITY Phase 2）

    /// connected 期间的空闲监控循环：每 5 秒评估一次；相位离开 connected / 会话关闭自动退出
    private func startIdleMonitor() {
        guard idleMonitorTask == nil else { return }
        idleMonitorTask = Task { [weak self] in
            while let self, self.phase == .connected, !self.userClosed {
                try? await Task.sleep(for: .seconds(5))
                guard self.phase == .connected, !self.userClosed else { break }
                self.checkIdleTimeout()
            }
            self?.idleMonitorTask = nil
        }
    }

    /// 单次空闲评估：受保护任务暂缓断开；预警/断开见 IdleDisconnectPolicy
    private func checkIdleTimeout() {
        let minutes: Int
        if let idleDisconnectMinutesOverride {
            minutes = idleDisconnectMinutesOverride
        } else {
            minutes = TerminalSettings.shared.sshIdleDisconnectMinutes
        }
        let timeoutSeconds = minutes * 60
        guard timeoutSeconds > 0 else { return }
        let policy = IdleDisconnectPolicy(
            timeoutSeconds: timeoutSeconds,
            warningLeadSeconds: 30,
            protectedTaskRunning: protectedActivityChecker?() ?? false
        )
        switch policy.evaluate(lastUserActivity: lastUserActivityAt, now: Date()) {
        case .none:
            idleWarningMessage = nil
        case .warn(let remaining):
            idleWarningMessage = "已空闲超过 \(timeoutSeconds - remaining) 秒；\(remaining) 秒后自动断开（输入任意内容取消）"
        case .disconnect:
            idleWarningMessage = nil
            disconnectForIdleTimeout()
        }
    }

    /// 空闲超时安全断开：不置 userClosed（之后可手动重连恢复）；
    /// 相位由 runLoop 取消路径收敛为 closed；断开说明在状态浮层展示
    func disconnectForIdleTimeout() {
        guard runTask != nil || phase == .connected, !userClosed else { return }
        let minutes: Int
        if let idleDisconnectMinutesOverride {
            minutes = idleDisconnectMinutesOverride
        } else {
            minutes = TerminalSettings.shared.sshIdleDisconnectMinutes
        }
        idleDisconnectedMessage = "空闲超时（\(max(minutes, 1)) 分钟无输入），已自动断开"
        recordConnectLog("空闲超时，已自动断开连接", level: .failure)
        Self.log.notice("空闲自动断开 \(self.config.host, privacy: .public)")
        DiagnosticLog.notice(.ssh, event: "ssh_idle_timeout",
                             message: "SSH session disconnected after idle timeout",
                             correlation: config.id,
                             fields: [.count("idle_minutes", max(minutes, 1))])
        runTask?.cancel()
        pump.clearWriter()
        execHandle.client = nil
        idleMonitorTask?.cancel()
        idleMonitorTask = nil
        // runTask 为空（测试/未连接场景）时取消路径不会执行 → 直接收敛相位
        if runTask == nil {
            phase = .closed
            fireEnded()
        }
    }
    private func emit(_ bytes: [UInt8]) {
        // 会话日志记录服务器原始输出（含 ANSI），与终端展示同一份字节流。
        sessionLogger?.append(bytes)
        guard !outputSinks.isEmpty else {
            // 无订阅者（Surface 尚未挂载/全部释放）：缓存 head 输出
            //（片段数 + 字节数双重上限，防高频 cat 大文件等场景内存失控）
            outputBacklog.append(bytes)
            outputBacklogBytes += bytes.count
            trimBacklogIfNeeded()
            return
        }
        // 快照遍历：分发期间即使有订阅增删也不会漏发/重发本段
        let decorate = showLineTimestamps && !isAlternateScreen
        for index in outputSinks.indices {
            let payload: [UInt8]
            if decorate {
                payload = outputSinks[index].timestamps.decorate(bytes)
            } else {
                outputSinks[index].timestamps.reset()
                payload = bytes
            }
            outputSinks[index].sink(payload[...])
        }
    }

    /// Phase 4：backlog 双重上限裁剪——超限从最旧丢弃，丢弃量计入 droppedBacklogBytes。
    /// 每次 append 后调用，保证缓存始终有界（≤ 2000 段且 ≤ 8MB）。
    private func trimBacklogIfNeeded() {
        let segmentExcess = outputBacklog.count - Self.maxBacklogSegments
        let byteExcess = outputBacklogBytes - Self.maxBacklogBytes
        guard segmentExcess > 0 || byteExcess > 0 else { return }
        // 片段数超限：至少裁 segmentExcess 段；字节超限：从最旧累加找到越界位置
        var dropCount = max(segmentExcess, 0)
        if byteExcess > 0 {
            var acc = 0
            var index = 0
            while index < outputBacklog.count && acc < byteExcess {
                acc += outputBacklog[index].count
                index += 1
            }
            dropCount = max(dropCount, index)
        }
        let droppedBytes = outputBacklog.prefix(dropCount).reduce(0) { $0 + $1.count }
        droppedBacklogBytes += droppedBytes
        outputBacklogBytes -= droppedBytes
        outputBacklog.removeFirst(dropCount)
    }

    // MARK: - 会话文本日志

    /// 自动记录：仅在设置中开启 SSH 会话日志时尝试一次。
    private func startSessionLoggingIfNeeded() {
        guard !sessionLogAutoStarted,
              TerminalSettings.shared.sessionLogsEnabled,
              sessionLogger == nil else { return }
        sessionLogAutoStarted = true
        startSessionLogging()
    }

    func startSessionLogging() {
        guard sessionLogger == nil, !isEnded else { return }
        let store = ConnectionLogStore.shared
        let url = store.newLogURL(kind: .ssh, config: config, ext: "log")
        do {
            try store.ensureDirectory(url.deletingLastPathComponent())
            let logger = try SessionTextLogger(url: url)
            logger.onError = { [weak self] error in
                self?.sessionLogError = "会话日志写入失败：\(error.localizedDescription)"
            }
            sessionLogger = logger
            sessionLogURL = url
            sessionLogError = nil
            let startedAt = Date()
            ConnectionLogArchive.writeSessionMetadata(for: url, config: config, startedAt: startedAt)
            store.registerActive(url)
            DiagnosticLog.notice(.ssh, event: "session_log_started",
                                 message: url.path, correlation: config.id)
        } catch {
            sessionLogError = "无法开始会话日志：\(error.localizedDescription)"
        }
    }

    func stopSessionLogging() {
        guard let logger = sessionLogger else { return }
        sessionLogger = nil
        let url = logger.url
        let endedAt = Date()
        ConnectionLogStore.shared.unregisterActive(url)
        logger.finish { [weak self] in
            ConnectionLogArchive.finalizeSessionMetadata(for: url, endedAt: endedAt)
            guard let self else { return }
            DiagnosticLog.notice(.ssh, event: "session_log_finished",
                                 message: url.path, correlation: self.config.id)
            ConnectionLogStore.shared.pruneInBackground()
        }
    }

    /// 在访达中定位日志；尚未生成时打开该会话的日志目录。
    func revealSessionLog() {
        if let sessionLogURL {
            ConnectionLogStore.shared.reveal(sessionLogURL)
        } else {
            ConnectionLogStore.shared.openSessionDirectory(kind: .ssh, config: config)
        }
    }

    private func fireEnded() {
        runTask = nil
        stopSessionLogging()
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

// MARK: - 终端输出行时间戳（本地渲染）

/// 在每个输出行首插入暗色 `[HH:mm:ss]`。
/// - 只改本地显示字节流，不写入远端、不进入会话日志；
/// - 独立于每个 Surface，多个窗口订阅同一会话互不影响；
/// - 跳过 ANSI 序列内部，避免把时间戳插进 CSI/OSC 控制串；
/// - 备用屏（vim/top 等）由 TerminalSession 直接旁路，防止破坏全屏程序。
final class LineTimestampDecorator {
    private enum AnsiState { case normal, escape, csi, osc, oscEscape }

    private var atLineStart = true
    private var ansiState: AnsiState = .normal
    private var cachedSecond = -1
    private var cachedPrefix: [UInt8] = []

    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// 关闭时间戳后等待下一次换行，避免在行中间突然插入标记
    func reset() {
        atLineStart = false
        ansiState = .normal
    }

    func decorate(_ bytes: [UInt8]) -> [UInt8] {
        guard !bytes.isEmpty else { return bytes }
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + 24)

        for byte in bytes {
            switch ansiState {
            case .normal:
                // 换行 / 回车无论当前是否在行首都要更新状态
                if byte == 0x0A {
                    output.append(byte)
                    atLineStart = true
                    continue
                }
                if byte == 0x0D {
                    // 回车重绘（进度条等）不重复打时间戳
                    output.append(byte)
                    atLineStart = false
                    continue
                }
                if byte == 0x1B {
                    if atLineStart {
                        output.append(contentsOf: timestampPrefix())
                        atLineStart = false
                    }
                    output.append(byte)
                    ansiState = .escape
                    continue
                }
                if atLineStart, byte >= 0x20, byte != 0x7F {
                    output.append(contentsOf: timestampPrefix())
                    atLineStart = false
                }
                output.append(byte)

            case .escape:
                output.append(byte)
                if byte == 0x5B { ansiState = .csi }
                else if byte == 0x5D { ansiState = .osc }
                else { ansiState = .normal }

            case .csi:
                output.append(byte)
                // CSI 终止字节：0x40...0x7E
                if byte >= 0x40, byte <= 0x7E { ansiState = .normal }

            case .osc:
                output.append(byte)
                if byte == 0x07 { ansiState = .normal }
                else if byte == 0x1B { ansiState = .oscEscape }

            case .oscEscape:
                output.append(byte)
                ansiState = (byte == 0x5C) ? .normal : .osc
            }
        }
        return output
    }

    private func timestampPrefix() -> [UInt8] {
        let now = Date()
        let second = Int(now.timeIntervalSince1970)
        if second != cachedSecond {
            cachedSecond = second
            let stamp = "\u{1B}[2m[\(formatter.string(from: now))]\u{1B}[0m "
            cachedPrefix = Array(stamp.utf8)
        }
        return cachedPrefix
    }
}
