import SwiftUI
import Combine
import Darwin
import os
import TermFlowIronRDPAdapter

/// 打开的标签：终端 / 文件管理 / RDP / VNC / Telnet / 串口
/// v0.33.0：VNC、Telnet、串口与 RDP 同构——统一入主工作区标签，不再弹独立窗口
enum OpenTab: Identifiable {
    case terminal(TerminalSession)
    case files(SFTPSession)
    case rdp(RDPNativeSession)
    case vnc(VNCWindowModel)
    case telnet(TelnetSession)
    case serial(SerialSession)

    var id: UUID {
        switch self {
        case .terminal(let s): return s.id
        case .files(let s): return s.id
        case .rdp(let s): return s.id
        case .vnc(let s): return s.id
        case .telnet(let s): return s.id
        case .serial(let s): return s.id
        }
    }

    @MainActor
    var title: String {
        switch self {
        case .terminal(let s): return s.title
        case .files(let s): return "文件 · \(s.config.displayName)"
        case .rdp(let s): return "远程桌面 · \(s.config.displayName)"
        case .vnc(let s): return "VNC · \(s.config.displayName)"
        case .telnet(let s): return "Telnet · \(s.config.displayName)"
        case .serial(let s): return "串口 · \(s.config.displayName)"
        }
    }

    /// 一级标签显示名：所有协议统一只用会话名（协议由前置图标表达），
    /// 避免出现 “VNC · xxx / xxx / 远程桌面 · xxx” 混杂。
    @MainActor
    var tabLabel: String {
        switch self {
        case .terminal(let s): return s.title
        case .files(let s): return s.config.displayName
        case .rdp(let s): return s.config.displayName
        case .vnc(let s): return s.config.displayName
        case .telnet(let s): return s.config.displayName
        case .serial(let s): return s.config.displayName
        }
    }

    var configID: UUID {
        switch self {
        case .terminal(let s): return s.config.id
        case .files(let s): return s.config.id
        case .rdp(let s): return s.config.id
        case .vnc(let s): return s.config.id
        case .telnet(let s): return s.config.id
        case .serial(let s): return s.config.id
        }
    }

    /// 一级标签行图标（终端/文件用默认图；显式指定目标系统后改用系统图标）
    var systemImage: String? {
        switch self {
        case .rdp(let s):
            return s.config.sessionIconSymbol
        case .vnc(let s):
            return s.config.sessionIconSymbol
        case .terminal(let s):
            return s.config.targetPlatform == .auto ? nil : s.config.sessionIconSymbol
        case .files(let s):
            return s.config.targetPlatform == .auto ? nil : s.config.sessionIconSymbol
        case .telnet:
            return "network"
        case .serial:
            return "cable.connector"
        }
    }
}

/// App 全局状态
@MainActor
final class AppState: ObservableObject {

    let store: SessionStore
    let knownHosts: KnownHostsStore
    /// 自管加密凭据库（v0.18.0：替代每条密码一个钥匙串条目；测试可注入隔离实例）
    let secretVault: SecretVault
    /// 运维工作台资源仓储（TF-OPS-01 Phase 1：与 session 表同库）
    private(set) lazy var workbenchRepository = WorkbenchRepository(db: store.database)
    /// 钥匙串（TF-OPS-01 Phase 2）：Identity / SSH Key / Credential
    private(set) lazy var keychain = WorkbenchKeyStore(repository: workbenchRepository,
                                                       vault: secretVault)
    /// 端口转发规则与运行实例（TF-OPS-01 Phase 4）
    private(set) lazy var tunnels = makeTunnelManager()
    /// 笔记库（TF-OPS-01 Phase 6）
    private(set) lazy var notes = NotesStore(repository: workbenchRepository)
    /// 自定义命令库（v0.31.0 命令中心：Telnet/串口独立窗口快捷栏需要；
    /// 由 TermFlowApp 启动时注入同一实例，与主工作区联动；测试可注入隔离实例）
    var snippetStore: SnippetStore?
    /// 应用级监控生命周期管理器（V2.0 阶段 2：监控属于具体 SSH 连接，
    /// 不随面板折叠 / 标签切换 / 窗口关闭停止；多窗口共享同一实例，天然去重）
    let monitor = MonitorManager()
    /// 右侧功能面板三层状态机（D9/D10）：导航恒显、内容默认收起、监控仅首次显式连接自动展开
    let rightSidebar = RightSidebarState()
    /// AI 助手应用级状态：对话、草稿与任务在页面切换/视图重建后保持
    let aiAssistant: AIAssistantStore
    /// AI Provider 配置（不含密钥；密钥只在 SecretVault）
    let aiProviders: AIProviderStore
    /// AI 运维任务协调器（Phase 7）：工具循环、审批、执行记录（不重写聊天/Provider/连接层）
    let aiOps: AIOpsCoordinator
    /// 运维中心（Phase 8）：主产品已撤下（TF-OPS-PARK）。
    /// 代码、模型与数据库表完整保留在独立支线；主产品不再构造或启动它，
    /// 因此启动时不会加载告警、调度任务、采集定时器，也不会解密部署命令。
    /// 未来恢复时访问此惰性入口即可（恢复步骤见 docs/audit）。
    private(set) lazy var ops: OpsCenterStore = self.makeOpsCenterStore()
    /// 是否因显式访问而初始化过运维中心（仅用于退出时安全收尾）
    private var didInitializeOps = false
    /// Workspace Shell Registry（TF-WORKSPACE-MULTISESSION Phase 2）：
    /// ShellID → Session 归属 / Workspace 占用 / 展示顺序的弱引用索引。
    /// 索引变更经 onMutate 转发本对象 objectWillChange（init 接线）。
    let shellRegistry = WorkspaceShellRegistry()
    /// AI 服务器上下文生命周期（仅内存；身份校验与严格失效，不含 UI/注入）
    let aiServerContext = AIServerContextController()
    /// 独立只读探针（复用第二阶段实现；与终端/监控连接隔离）
    private(set) lazy var aiProbe = AIReadOnlyProbe()
    /// Phase 12-D：用户在工作区明确选中的服务器（当前激活的 SSH 标签）。
    /// 仅用于目标解析优先级与状态展示，不代表身份绑定或读取授权。
    @Published private(set) var aiWorkspaceSelectionID: UUID?
    /// 自动上下文协调器（Phase 11）：探针 → 身份绑定 → 内部授权（无人工确认）
    private(set) lazy var aiContext = AIServerContextCoordinator(        controller: aiServerContext,
        probe: aiProbe,
        monitor: monitor,
        knownFingerprint: { [weak self] config in
            self?.knownHosts.known(host: config.host, port: config.port)?.fingerprint
        }
    )
    /// 服务器 TCP 探活（左栏在线点与中央表格共用同一实例与结果缓存，
    /// 保证两处「在线/离线」口径一致；v0.28.61）
    let reachability = ServerReachability()
    /// 探活结果转发到 AppState.objectWillChange——左栏在线点由外层
    /// MainWorkspaceView 统一计算后下发，确保与中央表格同步刷新
    private var reachabilityCancellable: AnyCancellable?
    /// 右侧状态变化转发（右侧内容区的独立 ObservableObject 需驱动主工作台重绘）
    private var rightSidebarCancellable: AnyCancellable?
    /// 传输任务终态 → 重试释放无主文件会话（D-5）
    private var transferJobCancellable: AnyCancellable?
    private var aiAssistantCancellable: AnyCancellable?
    private var aiProvidersCancellable: AnyCancellable?
    /// 绑定失效时取消仍在使用该上下文的流式生成
    private var aiContextBindingCancellable: AnyCancellable?
    /// 显式连接尝试：configID → 待消费的 attemptID 队列（FIFO，重连/恢复不入队）
    private var autoExpandAttempts: [UUID: [UUID]] = [:]

    @Published var openTabs: [OpenTab] = [] {
        didSet {
            saveWorkspaceSnapshot()
            pruneAIConnections()
            // Workspace Shell Registry（TF-WORKSPACE-MULTISESSION Phase 2）：
            // 标签增删 → 重建 Shell 身份索引（弱引用，不管理生命周期）
            shellRegistry.sync(from: terminalSessions)
        }
    }
    @Published var activeTabID: UUID? {
        didSet {
            saveWorkspaceSnapshot()
            syncAIActiveSSH()
        }
    }

    /// 当前活跃 Sheet（单一枚举，避免多 sheet 修饰符冲突）
    @Published var activeSheet: ActiveSheet? { didSet { handleSheetDismiss(oldValue) } }
    /// 进行中的连接过程（v0.28.1：连接弹窗数据源；nil = 无弹窗）
    /// 与 activeSheet 独立——连接卡片用 overlay 浮层，避免与凭据/TOFU sheet 冲突
    @Published private(set) var activeConnect: ConnectFlowState?

    /// 退出通知观察者（v0.28.39：App 退出统一断开 RDP 原生引擎——保证线程 join，
    /// 独立窗口不把会话误归还工作区）。nonisolated(unsafe)：deinit 兜底移除。
    private nonisolated(unsafe) var terminationObserver: NSObjectProtocol?

    init(store: SessionStore = SessionStore(),
         knownHosts: KnownHostsStore = KnownHostsStore(),
         secretVault: SecretVault = SecretStore.shared,
         aiProviders: AIProviderStore? = nil,
         aiAssistant: AIAssistantStore? = nil,
         aiOps: AIOpsCoordinator? = nil) {
        DiagnosticLog.appLaunch()
        // TF-AUTO-UPDATE-01：应用一启动就交给 Sparkle 在后台调度检查，不依赖任何窗口出现，
        // 也不阻塞主界面；开发构建（无 SUFeedURL/SUPublicEDKey）会直接跳过。
        UpdateManager.shared.startIfNeeded()
        self.store = store
        self.knownHosts = knownHosts
        self.secretVault = secretVault
        self.aiProviders = aiProviders ?? AIProviderStore.shared
        self.aiAssistant = aiAssistant ?? AIAssistantStore()
        self.aiOps = aiOps ?? AIOpsCoordinator.shared
        // Workspace Shell Registry：索引变更 → AppState objectWillChange（驱动选择器/面板刷新）
        shellRegistry.onMutate = { [weak self] in self?.objectWillChange.send() }
        // 广播状态机按 Workspace 隔离（TF-CODE-QUALITY Phase 1）：实例由窗口宿主持有并
        // 经 registerWorkspaceBroadcast 注册，AppState 不再持有全局实例
        // TF-FMTS：传输任务权威初始化（加载历史；上次未收尾任务标记 interrupted）
        // 仓储必须与 AppState 自己的库一致：测试用临时库创建 AppState 时，
        // 共享传输管理器只写临时库，避免测试任务落进用户正式库（历史缺陷）。
        TransferManager.shared.bootstrap(repository: TransferRepository(db: store.database))
        // TF-NETCATTY-01：让「最大并发上传数」设置真正作用于调度器（此前无调用点）。
        TransferManager.shared.applyMaxConcurrentUploads(TerminalSettings.shared.sftpMaxConcurrentUploads)
        // TF-FMTS：重启后恢复中断任务时按 configID 重建文件会话（等待连接就绪再交给传输层）
        TransferManager.shared.sessionProvider = { [weak self] configID in
            guard let self else { return nil }
            guard let session = await self.windowFiles(for: configID) else { return nil }
            let deadline = Date().addingTimeInterval(10)
            while session.phase == .idle || session.phase == .connecting {
                if Date() > deadline { return nil }
                try? await Task.sleep(for: .milliseconds(50))
            }
            if case .failed = session.phase { return nil }
            return session
        }
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdownForTermination() }
        }
        monitor.makeSession = { [weak self] config, credentials in
            guard let self else { return nil }
            return await self.makeMonitorSession(config, credentials: credentials)
        }
        // 自定义监控面板：没有终端凭据时由 AppState 自行解析
        monitor.makeSessionForConfig = { [weak self] config in
            guard let self else { return nil }
            return await self.makeMonitorSession(config, credentials: nil)
        }
        monitor.onHostSpecCaptured = { [weak self] configID, cores, mem, osName, initSystem, loginShell in
            self?.updateSessionHostSpec(configID: configID, cpuCores: cores,
                                        memTotalBytes: mem, osName: osName,
                                        initSystem: initSystem, loginShell: loginShell)
        }
        // TF-OPS-01 Phase 4：启动时自动启动标记 autoStart 的端口转发规则
        Task { [weak self] in
            guard let self else { return }
            await self.tunnels.autoStartRules()
        }
        // 探活结果（willSet 语义）延后一拍转发，订阅方读到的已是新结果
        reachabilityCancellable = reachability.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        rightSidebarCancellable = rightSidebar.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        // 任务进入终态后可能不再有「活跃任务」阻止释放，延迟一拍再判断，
        // 避免与状态迁移本身（还在主线程上）抢同一帧。
        transferJobCancellable = TransferManager.shared.$jobs
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.pruneIdleFileSessions()
            }
        aiAssistantCancellable = self.aiAssistant.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        aiProvidersCancellable = self.aiProviders.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
        // 上下文注入：Store 只依赖协议，不直接持有控制器
        self.aiAssistant.contextProvider = aiContext
        // Phase 7：工具执行入口（仍复用当前对话/流式/持久化）
        // 注意：这里必须用 self.aiOps——init 参数 aiOps 是可选类型，
        // 直接写 aiOps 会把 nil 赋给 weak taskRunner，导致工具执行永远不可用。
        self.aiAssistant.taskRunner = self.aiOps
        // Phase 11：发送前自动解析目标（无人工附加流程）
        self.aiAssistant.resolveTarget = { [weak self] conversationID in
            self?.resolveAITarget(conversationID: conversationID) ?? .none
        }
        // RDP 视觉目标：发送时抓取当前画面（SSH 等目标不参与）
        self.aiAssistant.captureTargetVision = { [weak self] configID in
            self?.captureTargetVision(for: configID) ?? .notApplicable
        }
        // Phase 12-C：把真实任务摘要注入上下文（单独注入，不参与压缩）
        self.aiAssistant.taskDigestProvider = { [weak self] conversationID in
            self?.aiOps.contextDigest(conversationID: conversationID)
        }
        // 同步可用性检查：只要目标能自动解析即可进入工具路径，绑定在 run 内自动建立
        self.aiOps.targetBlockingReason = { [weak self] conversationID in
            self?.aiTargetBlockingReason(conversationID: conversationID)
        }
        self.aiOps.prepareExecution = { [weak self] conversationID in
            guard let self else { return .blocked(reason: "服务器上下文不可用") }
            return await self.prepareAIExecution(conversationID: conversationID)
        }
        // Phase 10：工具执行未启动时必须能说明具体原因（不允许静默降级）
        self.aiAssistant.toolBlockingReason = { [weak self] conversationID in
            self?.toolBlockingReason(conversationID: conversationID)
        }
        // 计划模式：只读分析 + 输出方案，执行前由协调器阻断所有变更
        self.aiOps.isPlanningMode = { [weak self] conversationID in
            self?.aiAssistant.isPlanningMode(for: conversationID) ?? false
        }
        self.aiOps.onBindingLost = { [weak self] conversationID in
            self?.aiAssistant.cancelGenerationForContextLoss(in: conversationID)
        }
        self.aiAssistant.onConversationDeleted = { [weak self] conversationID in
            self?.aiOps.deleteTasks(conversationID: conversationID)
        }
        self.aiAssistant.onApprovalModeChanged = { [weak self] conversationID, mode in
            guard let self, mode == .readOnly else { return }
            self.aiOps.cancelForContextChange(conversationID: conversationID,
                                              reason: "访问模式切换为只读，进行中的执行已终止")
        }
        // 绑定失效（断开/重连/身份冲突/解除/换目标）→ 取消使用该上下文的生成
        aiContextBindingCancellable = aiServerContext.$bindings
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                for conversationID in self.aiAssistant.conversationsWithInjectedContext {
                    if !self.aiServerContext.isInjectionReady(conversationID: conversationID) {
                        self.aiAssistant.cancelGenerationForContextLoss(in: conversationID)
                    }
                }
                // 工具任务：任何对话的绑定失效都要终止对应执行（不只活动对话）
                for conversationID in self.aiOps.runningConversationIDs
                where !self.aiServerContext.isInjectionReady(conversationID: conversationID) {
                    self.aiOps.cancelForContextChange(
                        conversationID: conversationID,
                        reason: "服务器上下文已失效，执行已终止"
                    )
                }
            }
#if DEBUG
        self.aiAssistant.seedDemoIfRequested()
#endif
        // TF-OPS-PARK：运维中心不再在启动时构造/配置/启动。
        // 其解析闭包迁移到 makeOpsCenterStore()，只有未来显式访问 ops 时才生效。
    }

    /// 运维中心的惰性构造（TF-OPS-PARK）：保留完整接线，主产品默认不触发。
    private func makeOpsCenterStore() -> OpsCenterStore {
        let store = OpsCenterStore(monitor: monitor,
                                   database: try? AppDatabase.shared())
        store.configure(
            resolveConfig: { [weak self] configID in
                self?.store.sessions.first { $0.id == configID }
            },
            makeTarget: { [weak self] config in
                await self?.makeOpsExecutionTarget(config: config)
            },
            expectedFingerprint: { [weak self] configID in
                guard let self,
                      let config = self.store.sessions.first(where: { $0.id == configID }) else { return nil }
                return self.knownHosts.known(host: config.host, port: config.port)?.fingerprint
            },
            sshConfigs: { [weak self] in
                (self?.store.sessions ?? [])
                    .filter { $0.proto == .ssh }
                    .map { (id: $0.id, name: $0.displayName, host: $0.host, group: $0.group) }
            },
            configName: { [weak self] configID in
                self?.store.sessions.first { $0.id == configID }?.displayName
            },
            providerStore: self.aiProviders
        )
        didInitializeOps = true
        return store
    }

    deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
    }

    /// 会话凭据账号（与旧 KeychainStore 同规则，迁移才能对上号）
    private func sessionAccount(_ id: UUID) -> String {
        SecretStore.sessionAccount(id)
    }

    var activeTab: OpenTab? {
        openTabs.first { $0.id == activeTabID }
    }

    // MARK: - 连接管理

    /// 从侧栏发起连接：全部协议统一入主工作区标签
    /// （SSH 走终端标签；Telnet/串口/VNC/RDP 走各自会话标签，不再弹独立窗口）
    func connect(_ config: SessionConfig) {
        switch config.proto {
        case .ssh:
            registerAutoExpandAttempt(configID: config.id)
            Task { await connectFlow(config, intent: .terminal, overridePassword: nil) }
        case .telnet:
            Task { await openTelnetTab(config) }
        case .serial:
            openSerialTab(config)
        case .vnc:
            Task { await openVNCTab(config) }
        case .rdp:
            // 设置「RDP → 打开方式」为 Windows App 时，直接交给系统客户端；
            // 未安装则静默回落到内置远程桌面，避免连接入口失效。
            if TerminalSettings.shared.rdpOpenMode == "windowsApp",
               let appURL = RDPWindowsAppLauncher.installedApplicationURL() {
                openRDPInWindowsApp(config, applicationURL: appURL)
                return
            }
            Task { await openRDPWindow(config) }
        }
    }

    // MARK: - 右侧面板自动展开：显式连接尝试 ID

    /// 只有用户显式点击「连接」才登记尝试；重连 / 恢复标签不走此入口
    private func registerAutoExpandAttempt(configID: UUID) {
        let attemptID = UUID()
        autoExpandAttempts[configID, default: []].append(attemptID)
#if DEBUG
        NSLog("SIDEBAR_ATTEMPT create attempt=%@ config=%@ at=%@",
              attemptID.uuidString, configID.uuidString,
              ISO8601DateFormatter().string(from: Date()))
#endif
    }

    /// 首次 connected 消费一次；失败/关闭时丢弃，避免污染后续连接
    private func consumeAutoExpandAttempt(configID: UUID) -> UUID? {
        guard var queue = autoExpandAttempts[configID], !queue.isEmpty else { return nil }
        let attemptID = queue.removeFirst()
        autoExpandAttempts[configID] = queue.isEmpty ? nil : queue
        return attemptID
    }

    // MARK: - 非 SSH 会话标签（v0.33.0：与 RDP 同构，统一入主工作区）

    /// Telnet 标签（同配置已存在则直接激活，不重复建连）
    private func openTelnetTab(_ config: SessionConfig) async {
        if let existing = openTabs.first(where: { tab in
            if case .telnet(let s) = tab { return s.config.id == config.id }
            return false
        }) {
            activeTabID = existing.id
            return
        }
        let password = await secretVault.readSecretAsync(account: sessionAccount(config.id))
        let session = TelnetSession(config: config, password: password)
        openTabs.append(.telnet(session))
        activeTabID = session.id
        session.start()
    }

    /// 串口标签（同配置已存在则直接激活）
    private func openSerialTab(_ config: SessionConfig) {
        if let existing = openTabs.first(where: { tab in
            if case .serial(let s) = tab { return s.config.id == config.id }
            return false
        }) {
            activeTabID = existing.id
            return
        }
        let session = SerialSession(config: config)
        openTabs.append(.serial(session))
        activeTabID = session.id
        session.start()
    }

    /// RDP 原生认证窗口（按会话隔离）
    private var rdpAuthWindows: [UUID: RDPAuthenticationWindow] = [:]
    /// RDP 证书确认窗口（证书指纹探针后由用户决策信任，需求 §3.5）
    private var rdpCertWindows: [UUID: RDPCertificateWindow] = [:]
    /// 证书探针在飞标记：防止探针期间重复点击连接造成双连
    private var rdpConnectInFlight: Set<UUID> = []
    /// RDP 服务器证书信任库（host:port → SHA256 指纹；真实会话钉死用）
    private let rdpCertTrustStore = RDPCertificateTrustStore()

    /// VNC 独立窗口（v0.33.1：可选承载；默认仍在主工作区标签，按会话 id 管理）
    private var vncDetachedWindows: [UUID: VNCDetachedWindowController] = [:]

    /// VNC 标签（RoyalVNCKit / RFB）：同配置已存在则直接激活
    private func openVNCTab(_ config: SessionConfig) async {
        // 已弹出为独立窗口：前置该窗口，避免重复建连
        if let detached = vncDetachedWindows.values.first(where: { $0.configID == config.id }) {
            detached.window?.makeKeyAndOrderFront(nil)
            return
        }
        if let existing = openTabs.first(where: { tab in
            if case .vnc(let model) = tab { return model.config.id == config.id }
            return false
        }) {
            activeTabID = existing.id
            return
        }
        var password = await secretVault.readSecretAsync(account: sessionAccount(config.id)) ?? ""
        if password.isEmpty {
            guard let typed = SessionPasswordPrompt.ask(
                title: "VNC 认证",
                message: "请输入 \(config.host) 的密码（macOS 屏幕共享通常要该账户的登录密码，用户名取自会话配置）",
                confirmTitle: "连接"
            ) else { return }
            password = typed
            if !typed.isEmpty {
                try? await secretVault.saveAsync(typed, account: sessionAccount(config.id))
            }
        }
        let model = VNCWindowModel(config: config, password: password)
        configureVNC(model)
        openTabs.append(.vnc(model))
        activeTabID = model.id
    }

    /// VNC 会话级设置回写（桌面环境 / 本地缩放模式）
    private func configureVNC(_ model: VNCWindowModel) {
        // 在模型创建时就绑定，避免依赖某个视图的 onAppear（独立窗口切换后仍可用）
        model.toggleFullScreenHandler = { [weak model] in
            guard let model else { return }
            VNCFullScreenController.shared.toggle(model: model)
        }
        model.onEnvironmentChange = { [weak self] raw in
            self?.persistSession(id: model.config.id) { config in
                config.protoSettings.commandEnvironment = raw
            }
        }
        model.onDisplayScaleChange = { [weak self] mode in
            self?.persistSession(id: model.config.id) { config in
                config.protoSettings.displayMode = mode
            }
        }
        model.onResolutionPolicyChange = { [weak self] policy in
            self?.persistSession(id: model.config.id) { config in
                config.protoSettings.vncResolutionPolicy = policy
            }
        }
        // 画质运行时切换（工具栏）：写回协议配置，下次建连沿用
        model.onQualityChange = { [weak self] quality in
            self?.persistSession(id: model.config.id) { config in
                config.protoSettings.quality = quality
            }
        }
        // D5：文件传输（SFTP）关联回写；与 SSH 配置同一存储，不复制凭证
        model.onFileFallbackChange = { [weak self] linkedID in
            self?.persistSession(id: model.config.id) { config in
                config.protoSettings.fileFallbackSessionID = linkedID
            }
        }
        model.fallbackSessionsProvider = { [weak self] in
            self?.store.sessions ?? []
        }
        model.updateFallbackSessions(store.sessions)
    }

    /// 以内存配置为准更新单个会话并落库（不改变连接顺序）
    private func persistSession(id: UUID, mutate: (inout SessionConfig) -> Void) {
        guard var config = store.sessions.first(where: { $0.id == id }) else { return }
        mutate(&config)
        store.upsert(config)
    }

    // MARK: - VNC 独立窗口（v0.33.1）

    /// 把 VNC 标签弹出为独立窗口；连接与画面容器原样迁移，不重连
    func detachVNCTab(model: VNCWindowModel) {
        guard vncDetachedWindows[model.id] == nil else {
            vncDetachedWindows[model.id]?.window?.makeKeyAndOrderFront(nil)
            return
        }
        openTabs.removeAll { tab in
            if case .vnc(let m) = tab { return m.id == model.id }
            return false
        }
        if activeTabID == model.id {
            activeTabID = openTabs.last?.id
        }
        let controller = VNCDetachedWindowController(
            model: model,
            onReattach: { [weak self] in self?.attachVNCTab(model: model) },
            onUserClose: { [weak self] in self?.handleDetachedVNCClosed(model: model) },
            fallbackSessions: store.sessions,
            onOpenFallback: { configID in
                NotificationCenter.default.post(name: .termFlowOpenSFTPBrowserFromVNC,
                                                object: configID)
            }
        )
        vncDetachedWindows[model.id] = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    /// 把独立窗口收回主工作区标签（连接保持）
    func attachVNCTab(model: VNCWindowModel) {
        guard let controller = vncDetachedWindows.removeValue(forKey: model.id) else { return }
        VNCFullScreenController.shared.exitIfActive(model: model)
        controller.closeForReattach()
        guard !openTabs.contains(where: { $0.id == model.id }) else { return }
        openTabs.append(.vnc(model))
        activeTabID = model.id
    }

    /// 用户直接关闭独立窗口：停止连接并清理承载
    private func handleDetachedVNCClosed(model: VNCWindowModel) {
        vncDetachedWindows[model.id] = nil
        VNCFullScreenController.shared.exitIfActive(model: model)
        model.stop()
    }

    /// 设置默认打开方式为 Windows App 时，生成 `.rdp` 并交给系统客户端。
    private func openRDPInWindowsApp(_ config: SessionConfig, applicationURL: URL) {
        let settings = TerminalSettings.shared
        do {
            let prepared = try RDPWindowsAppLauncher.prepareSession(
                config: config,
                audioEnabled: settings.rdpAudioOutputEnabled,
                clipboardEnabled: settings.rdpClipboardSync)
            RDPWindowsAppLauncher.open(prepared, applicationURL: applicationURL) { error in
                guard let error else { return }
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    alert.messageText = "打开 Windows App 失败"
                    alert.informativeText = error.localizedDescription
                    alert.addButton(withTitle: "好")
                    alert.runModal()
                }
            }
        } catch {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "生成远程桌面配置失败"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "好")
            alert.runModal()
        }
    }

    private func openRDPWindow(_ config: SessionConfig) async {
        // 认证卡已在显示：前置（用户可能切走了焦点）
        if let authWindow = rdpAuthWindows[config.id], !authWindow.isClosed {
            authWindow.show()
            return
        }
        // 证书卡已在显示：前置
        if let certWindow = rdpCertWindows[config.id], !certWindow.isClosed {
            certWindow.show()
            return
        }
        // 证书探针在飞（双击防护）：等本次流程出结果
        if rdpConnectInFlight.contains(config.id) { return }

        // RDP 凭据读写经统一抽象（CredentialStoring → 当前 SecretVault 实现）
        // TF-OPS-01 Phase 2：若会话引用 RDP Credential，则读写该 Credential 的安全存储账号
        let saved = await rdpStoredPassword(for: config) ?? ""

        if saved.isEmpty || config.username.isEmpty {
            // 无凭据/无用户名：弹 TermFlow 原生认证卡
            presentRDPAuthentication(config: config, initialOutcome: nil)
            return
        }

        let port = config.port == 0 ? 3389 : config.port
        if let trusted = rdpCertTrustStore.trusted(host: config.host, port: port) {
            // 快速路径：证书已信任 → 直接打开原生 Tab 并释放启动闸门。
            // 凭据由真实 IronRDP 会话的 NLA 校验，不再额外登录一次远端会话。
            rdpLaunchRealSession(config, password: saved,
                                 pinnedFingerprintSHA256: trusted.fingerprintSHA256)
        } else {
            // 无信任记录/证书变更：仅做 TLS 握手取指纹，再决定直连或弹信任卡。
            rdpConnectInFlight.insert(config.id)
            await rdpBeginConnection(config, password: saved, hasAuthCard: false)
        }
    }

    // MARK: RDP 凭据适配（TF-OPS-01 Phase 2）

    /// RDP 凭据账号：显式引用 Credential 时用其安全账号，否则沿用旧 session 账号
    private func rdpCredentialAccount(for config: SessionConfig) -> String {
        if let credentialID = config.rdpCredentialID,
           let credential = try? workbenchRepository.credential(id: credentialID),
           !credential.secretAccount.isEmpty {
            return credential.secretAccount
        }
        return sessionAccount(config.id)
    }

    private func rdpStoredPassword(for config: SessionConfig) async -> String? {
        await secretVault.readSecretAsync(account: rdpCredentialAccount(for: config))
    }

    private func rdpHasStoredPassword(for config: SessionConfig) -> Bool {
        secretVault.has(account: rdpCredentialAccount(for: config))
    }

    private func rdpSavePassword(_ password: String, for config: SessionConfig) {
        do {
            try secretVault.save(password, account: rdpCredentialAccount(for: config))
        } catch {
            NSLog("TermFlow：RDP 凭据保存失败（会话 %@）：%@",
                  config.id.uuidString, String(describing: error))
        }
    }

    // MARK: RDP 证书探针与连接编排

    /// 轻量 TLS 握手探针：只取服务器叶子证书 SHA-256 指纹，
    /// 不发送任何 RDP/凭据数据、不建立会话（凭据由真实会话的 NLA 校验）。
    private func rdpProbeCertificate(_ config: SessionConfig) async -> String? {
        let port = UInt16(config.port == 0 ? 3389 : config.port)
        let host = config.host
        let started = Date()
        let fingerprint = await Task.detached(priority: .userInitiated) {
            RDPIronCertificateProbe.certificateSHA256(host: host, port: port, timeout: 5)
        }.value
        NSLog("TermFlow RDP：证书探针完成 host=%@ 用时=%dms fingerprint=%@",
              config.host,
              Int(Date().timeIntervalSince(started) * 1000),
              fingerprint ?? "nil")
        return fingerprint
    }

    /// 证书判定 → 直连或弹首次信任/变更卡。调用方负责维护 `rdpConnectInFlight`。
    private func rdpBeginConnection(_ config: SessionConfig,
                                    password: String,
                                    hasAuthCard: Bool) async {
        defer { rdpConnectInFlight.remove(config.id) }
        let port = config.port == 0 ? 3389 : config.port

        // 已有信任记录：直接以钉死指纹拉起真实会话（不再二次登录）。
        if let trusted = rdpCertTrustStore.trusted(host: config.host, port: port) {
            rdpLaunchRealSession(config, password: password,
                                 pinnedFingerprintSHA256: trusted.fingerprintSHA256)
            return
        }

        guard let fingerprint = await rdpProbeCertificate(config) else {
            // TLS 握手失败：无法确认服务器身份，按连接失败展示（不归因密码）。
            rdpPresentFailure(config, outcome: .securityNegotiationFailed)
            return
        }
        let cert = RDPServerCertificate(
            fingerprintSHA256: fingerprint,
            subjectSummary: "\(config.host):\(port)"
        )
        if let record = rdpCertTrustStore.trusted(host: config.host, port: port) {
            if record.fingerprintSHA256.lowercased() == fingerprint.lowercased() {
                // 探针期间信任库恰好写入且一致 → 静默直连（指纹钉死）
                rdpLaunchRealSession(config, password: password,
                                     pinnedFingerprintSHA256: fingerprint)
            } else {
                // §3.5：已信任证书变化不得自动放行——变更警告卡
                rdpAuthWindows[config.id]?.dismiss()
                presentRDPCertificateCard(config, cert: cert, hasAuthCard: hasAuthCard,
                                          mode: .changed(oldFingerprint: record.fingerprintSHA256),
                                          password: password)
            }
        } else {
            // 首次遇到：信任确认卡（认证卡让位）
            rdpAuthWindows[config.id]?.dismiss()
            presentRDPCertificateCard(config, cert: cert, hasAuthCard: hasAuthCard,
                                      mode: .firstUse, password: password)
        }
    }

    /// 失败回执统一路由：在屏认证卡 → 原卡错误展示；否则新弹带错误分类
    private func rdpPresentFailure(_ config: SessionConfig, outcome: RDPConnectionOutcome) {
        if let authWindow = rdpAuthWindows[config.id], !authWindow.isClosed {
            authWindow.presentFailure(outcome)
        } else {
            presentRDPAuthentication(config: config, initialOutcome: outcome)
        }
    }

    /// 拉起真实原生会话（证书已判定）：连接过程 Tab 先出现，随后立即启动引擎；
    /// 凭据由 IronRDP 会话的 NLA 校验，失败会在 Tab 内展示。
    private func rdpLaunchRealSession(_ config: SessionConfig,
                                      password: String,
                                      pinnedFingerprintSHA256: String?) {
        let domain = config.protoSettings.domain.isEmpty ? nil : config.protoSettings.domain
        var opened: RDPNativeSession?
        if let error = RDPNativeBridge.openNativeTab(
            appState: self, config: config, username: config.username,
            domain: domain, password: password, fingerprint: pinnedFingerprintSHA256,
            holdStart: true,
            onSession: { opened = $0 }) {
            // 引擎启动即失败（创建/线程）：上屏错误（原生 Tab 卡内展示失败态）
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "RDP 原生连接启动失败"
            alert.informativeText = error
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }
        // 启动闸门在屏后立刻释放：证书已确认，无需再等待任何登录探针。
        opened?.releaseHeldStart()
        rdpAuthWindows[config.id]?.closeAsSuccess()
    }

    /// 证书确认卡（P2 需求 §3.5：首连信任/变更警告两态；信任 → 记库 → 真启动）
    private func presentRDPCertificateCard(_ config: SessionConfig,
                                            cert: RDPServerCertificate,
                                            hasAuthCard: Bool,
                                            mode: RDPCertCardModel.Mode,
                                            password: String) {
        let port = config.port == 0 ? 3389 : config.port
        let cardModel = RDPCertCardModel(
            mode: mode,
            hostDisplay: "\(config.host):\(port)",
            cert: cert
        )
        let window = RDPCertificateWindow(
            model: cardModel,
            onTrustRequest: { [weak self] in
                // 信任并记住（首连）/ 信任新证书（变更）：覆盖式记库 → 真实会话
                self?.rdpCertTrustStore.trust(
                    host: config.host,
                    port: port,
                    fingerprintSHA256: cert.fingerprintSHA256,
                    subjectSummary: cert.subjectSummary
                )
                self?.rdpLaunchRealSession(config, password: password,
                                            pinnedFingerprintSHA256: cert.fingerprintSHA256)
            },
            onDenyRequest: {
                // 不信任/中止：证书探针已完成、真实会话未拉起——无进程需清理；
                // 认证卡已被证书卡取代（dismiss），用户可重新发起连接
            },
            onClosed: { [weak self] in
                self?.rdpCertWindows[config.id] = nil
            }
        )
        rdpCertWindows[config.id] = window
        window.show()
    }

    /// 弹出（或重弹）原生认证卡
    private func presentRDPAuthentication(config: SessionConfig, initialOutcome: RDPConnectionOutcome?) {
        let credentials: CredentialStoring = secretVault
        let authWindow = RDPAuthenticationWindow(
            config: config,
            savedCredentialExists: rdpHasStoredPassword(for: config),
            initialOutcome: initialOutcome,
            onSubmitRequest: { [weak self] username, domain, password, remember in
                self?.rdpHandleAuthenticationSubmit(
                    config, username: username, domain: domain,
                    password: password, remember: remember
                )
            },
            onCancelRequest: { [weak self] in
                self?.rdpHandleAuthenticationCancel(configID: config.id)
            },
            onClosed: { [weak self] in
                self?.rdpAuthWindows[config.id] = nil
            }
        )
        rdpAuthWindows[config.id] = authWindow
        authWindow.show()
    }

    /// 认证卡提交：写回用户名/域（非机密配置项）→ 按勾选保存/删除凭据 →
    /// 证书判定后拉起真实会话（凭据由 NLA 校验）。
    private func rdpHandleAuthenticationSubmit(_ originalConfig: SessionConfig,
                                               username: String,
                                               domain: String,
                                               password: String,
                                               remember: Bool) {
        // 需求 六：支持修改用户名、域（持久化到会话配置）
        var config = originalConfig
        if config.username != username {
            config.username = username
        }
        if config.protoSettings.domain != domain {
            config.protoSettings.domain = domain
        }
        if config != originalConfig {
            store.upsert(config)
        }

        let credentials: CredentialStoring = secretVault
        if remember {
            // 勾选：保存（与既有路径行为一致——提交即存；若密码有误，失败回卡
            // 修正后重存覆盖，最终留存的是最后提交值）
            Task { @MainActor in
                rdpSavePassword(password, for: config)
            }
        } else if config.rdpCredentialID == nil {
            // 未勾选：不得擅自保留旧凭据（需求 3.2）——删除已存，下次连接重新询问。
            // 共享的 RDP Credential 属于其他会话的引用，不因单会话取消勾选而删除。
            credentials.deleteCredential(sessionID: config.id)
        }

        rdpConnectInFlight.insert(config.id)
        Task { @MainActor in
            await self.rdpBeginConnection(config, password: password, hasAuthCard: true)
        }
    }

    /// 认证卡取消：仅关闭认证窗口；真实会话尚未启动，无需清理进程。
    private func rdpHandleAuthenticationCancel(configID: UUID) { }

    /// 打开文件管理（SFTP）
    func openFileBrowser(_ config: SessionConfig) {
        Task { await connectFlow(config, intent: .files, overridePassword: nil) }
    }

    /// 恢复标签点击"连接"：占位标签原位替换为真实会话（凭据此时才解析，避免启动时触碰加密库）
    /// 分屏 pane 数随占位会话带入，重连时统一重建（凭据一次解析复用）
    func startRestoredTerminal(_ restored: TerminalSession) {
        Task { await connectFlow(restored.config, intent: .terminal, overridePassword: nil,
                                 replaceID: restored.id, paneCount: min(restored.panes.count, SSHWorkspaceLayout.maxPanes - 1)) }
    }

    /// 恢复的 SFTP 标签点击"连接"（同 startRestoredTerminal）
    func startRestoredFileBrowser(_ restored: SFTPSession) {
        Task { await connectFlow(restored.config, intent: .files, overridePassword: nil, replaceID: restored.id) }
    }

    // MARK: - 侧栏文件会话与 SFTP 双栏窗口（v0.13.0）

    /// SFTP 双栏窗口目标配置（工具栏/文件栏入口写入；窗口按 id 自行取会话）
    /// 侧栏文件会话缓存（文件栏"默认展示当前服务器文件"用；不占 openTabs、不显示标签）
    @Published private(set) var sidebarFileSessions: [UUID: SFTPSession] = [:]

    func sidebarFiles(for configID: UUID) -> SFTPSession? {
        sidebarFileSessions[configID]
    }

    /// 文件栏默认展示：复用活跃终端的凭据/跳板计划建立（或复用）侧栏 SFTP 会话——
    /// 不触发额外加密库读取（终端刚连接过，凭据已在手）
    @discardableResult
    func ensureSidebarFiles(for terminal: TerminalSession) async -> SFTPSession? {
        if let existing = sidebarFileSessions[terminal.config.id], !existing.isEnded {
            existing.preferredInitialPath = terminal.currentDirectory
            return existing
        }
        guard !terminal.isEnded else { return nil }
        let session = SFTPSession(
            config: terminal.config,
            credentials: terminal.credentials,
            hostKeyDecider: makeHostKeyDecider(config: terminal.config),
            jumpPlan: terminal.jumpPlan,
            proxyRoute: terminal.proxyRoute
        )
        session.preferredInitialPath = terminal.currentDirectory
        sidebarFileSessions[terminal.config.id] = session
        session.connect()
        return session
    }

    /// SFTP 双栏窗口：取（或创建）该配置的文件会话；
    /// 无活跃终端时自行解析凭据（可能触发钥匙串读取，属用户主动开窗的预期交互）
    func windowFiles(for configID: UUID) async -> SFTPSession? {
        if let existing = sidebarFileSessions[configID], !existing.isEnded { return existing }
        guard let config = store.sessions.first(where: { $0.id == configID }) else { return nil }
        if let tab = openTabs.first(where: { $0.configID == configID }),
           case .terminal(let term) = tab, !term.isEnded {
            return await ensureSidebarFiles(for: term)
        }
        let credentials = await resolveCredentials(config, overridePassword: nil)
        if isEmptyRequiredCredential(config, credentials) { return nil }
        let jumpPlan = await resolveJumpPlanAsync(for: config)
        let session = SFTPSession(
            config: config,
            credentials: credentials,
            hostKeyDecider: makeHostKeyDecider(config: config),
            jumpPlan: jumpPlan,
            proxyRoute: resolveProxyRoute(for: config)
        )
        sidebarFileSessions[configID] = session
        session.connect()
        return session
    }

    /// 配置被删除时联动关闭侧栏文件会话
    func closeSidebarFiles(configID: UUID) {
        sidebarFileSessions[configID]?.disconnect()
        sidebarFileSessions[configID] = nil
        fileWindowRefCounts[configID] = nil
    }

    // MARK: - 文件窗口与会话所有权（TF-FMTS Phase 7-3 / D-5）
    //
    // 所有权模型：
    //  - SFTPSession 是「每配置一份」的共享资源（侧栏文件栏与所有双栏窗口共用）；
    //  - 窗口只持有**引用计数**，不拥有会话的生死；
    //  - 关闭窗口绝不取消传输任务：只要还有未结束的任务，会话就保持；
    //  - 引用归零、无活跃标签、无未结束任务时，才断开并释放会话（不允许无主会话常驻）。

    /// 每个配置当前打开了多少个文件窗口（双栏窗口）
    private(set) var fileWindowRefCounts: [UUID: Int] = [:]

    func retainFileWindow(_ configID: UUID) {
        fileWindowRefCounts[configID, default: 0] += 1
    }

    /// 关闭一个文件窗口：只减引用，是否释放会话交给 `releaseFileSessionIfIdle` 判断
    func releaseFileWindow(_ configID: UUID) {
        let count = (fileWindowRefCounts[configID] ?? 1) - 1
        if count <= 0 {
            fileWindowRefCounts[configID] = nil
        } else {
            fileWindowRefCounts[configID] = count
        }
        releaseFileSessionIfIdle(configID)
    }

    /// 没有引用、没有活跃标签、没有未结束任务 → 释放会话。
    /// 任何一条不满足都保留：用户可能明确要求传输在后台继续。
    func releaseFileSessionIfIdle(_ configID: UUID) {
        guard (fileWindowRefCounts[configID] ?? 0) == 0 else { return }
        guard !openTabs.contains(where: { $0.configID == configID }) else { return }
        guard let session = sidebarFileSessions[configID] else { return }
        guard !TransferManager.shared.hasActiveJobs(sessionID: configID) else { return }
        session.disconnect()
        sidebarFileSessions[configID] = nil
    }

    /// 传输任务终态后重试一次释放（组合订阅里调用）
    func pruneIdleFileSessions() {
        for configID in sidebarFileSessions.keys {
            releaseFileSessionIfIdle(configID)
        }
    }

    /// 测试/预览用：登记一个已建立的文件会话（生产由 windowFiles / ensureSidebarFiles 创建）
    func attachFileSessionForTesting(_ session: SFTPSession, for configID: UUID) {
        sidebarFileSessions[configID] = session
    }

    /// 凭据弹窗确认：保存密码（失败也用刚输入的密码连本次）→ 异步连接流
    func confirmCredential() {
        guard case .credentials(let model)? = activeSheet else { return }
        let password = model.password
        let persist = model.saveToKeychain
        let config = model.config
        let intent = model.intent
        activeSheet = nil

        Task {
            var savedToVault = false
            if persist {
                // 写加密库（主密钥加载在后台线程，不占主线程）
                do {
                    try await secretVault.saveAsync(password, account: sessionAccount(config.id))
                    savedToVault = true
                } catch {
                    NSLog("TermFlow：密码写入加密库失败（账号 session:%@）：%@",
                          config.id.uuidString, String(describing: error))
                }
            }
            // 未保存（不勾选 / 写入失败）→ 本次用刚输入的密码直连，不依赖加密库
            // v0.28.92：认证失败重录场景带回 replaceID —— 原失败标签原位替换
            let override = savedToVault ? nil : password
            await connectFlow(config, intent: intent, overridePassword: override,
                              replaceID: model.replaceID)
        }
    }

    /// 统一异步连接流（侧栏 / 恢复标签 / 凭据弹窗共用；测试直调用）：
    /// 1. 恢复标签原位重连：先移除占位标签并记下原位置
    /// 2. 终端意图：已有活跃同配置标签 → 直接激活（await 后再查一次，防并发重复开）
    /// 3. 凭据缺失 → 弹凭据框（hasCredential 静默探测，不触发授权 UI）
    /// 4. 解析凭据（读取加密库）→ 必填凭据为空（库中未存）→ 转手动输入
    /// 5. 安装标签并启动
    func connectFlow(_ config: SessionConfig, intent: CredentialPromptModel.Intent,
                     overridePassword: String?, replaceID: UUID? = nil, paneCount: Int = 0,
                     showProgress: Bool = true) async {
        var insertIndex: Int? = nil
        if let replaceID {
            if let at = openTabs.firstIndex(where: { $0.id == replaceID }) {
                // 方案 A / A3：占位/失败会话被原位替换 → 释放其 Surface 与输出订阅
                if case .terminal(let replaced) = openTabs[at] {
                    TerminalSurfaceRegistry.shared.purge(session: replaced)
                }
                insertIndex = at
                openTabs.remove(at: at)
            }
        }
        if intent == .terminal, replaceID == nil, activateExistingTerminal(of: config) { return }

        // 旧会话凭据缺失预检：只在「本会话直接配置凭据」时适用。
        // 选择 Identity 的会话，凭据来自钥匙串（按 credential/key 的账号存放），
        // 会话账号下本来就没有秘密——这里若照旧预检会无条件弹「需要密码」。
        if overridePassword == nil, config.identityID == nil {
            // 一次性旧钥匙串迁移（全静默，后台线程；幂等）
            await secretVault.ensureMigrated(sessionIDs: store.sessions.map(\.id))
            let missing = config.auth == .password
                ? !secretVault.has(account: sessionAccount(config.id))
                : needsKeyPassphrase(config)
            if missing {
                activeSheet = .credentials(CredentialPromptModel(config: config, intent: intent, kind: credentialKind(for: config)))
                return
            }
        }

        let credentials = await resolveCredentials(config, overridePassword: overridePassword)
        if intent == .terminal, replaceID == nil, activateExistingTerminal(of: config) { return }
        if config.identityID == nil, isEmptyRequiredCredential(config, credentials) {
            // 加密库读取失败 → 转手动输入而不是拿空密码硬连
            activeSheet = .credentials(CredentialPromptModel(config: config, intent: intent, kind: credentialKind(for: config)))
            return
        }
        let jumpPlan = await resolveJumpPlanAsync(for: config)
        let proxyRoute = resolveProxyRoute(for: config)

        switch intent {
        case .terminal:
            let session = installTerminal(config, credentials: credentials, restored: false,
                                          insertAt: insertIndex, jumpPlan: jumpPlan,
                                          proxyRoute: proxyRoute)
            attachPanes(to: session, count: paneCount, credentials: credentials,
                        jumpPlan: jumpPlan, proxyRoute: proxyRoute)
            if showProgress { beginConnectFlow(for: session) }
            session.start()
        case .files:
            installFileBrowser(config, credentials: credentials, restored: false,
                               insertAt: insertIndex, jumpPlan: jumpPlan,
                               proxyRoute: proxyRoute).connect()
        }
    }

    /// 批量连接（v0.28.2：中央服务器表格多选后发起）——逐台连接不逐个弹过程窗，
    /// 凭据缺失/首连 TOFU 仍按各自 sheet 流程处理
    func connectBatch(_ configs: [SessionConfig]) {
        for config in configs where config.proto == .ssh {
            registerAutoExpandAttempt(configID: config.id)
        }
        for config in configs {
            switch config.proto {
            case .ssh:
                Task { await connectFlow(config, intent: .terminal, overridePassword: nil, showProgress: false) }
            default:
                connect(config)
            }
        }
    }

    /// 批量删除本地会话（v0.28.63）：先关闭标签与独立会话窗口，再移除配置。
    /// 不触碰远端文件或服务。
    func deleteLocalSessions(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        for tab in openTabs where ids.contains(tab.configID) {
            close(tab)
        }
        // VNC 独立窗口不在 openTabs 内，需单独关闭并停止连接
        let detachedIDs = vncDetachedWindows
            .filter { ids.contains($0.value.configID) }
            .map(\.key)
        for modelID in detachedIDs {
            guard let controller = vncDetachedWindows[modelID] else { continue }
            VNCFullScreenController.shared.exitIfActive(model: controller.model)
            controller.shutdown()
            controller.model.stop()
            vncDetachedWindows[modelID] = nil
        }
        for id in ids {
            rdpAuthWindows[id]?.close()
            rdpAuthWindows[id] = nil
            rdpCertWindows[id]?.close()
            rdpCertWindows[id] = nil
            // TF-OPS-01 Phase 8：会话整合——停止并清理其监控 / 转发 / 笔记关联
            monitor.purge(configID: id)
            tunnels.stopSession(id)
            try? workbenchRepository.deleteForwardRules(sessionID: id)
            // 同时清理笔记关联与监控面板关联（removeHostLinks 覆盖两张关联表）
            try? workbenchRepository.removeHostLinks(sessionID: id)
            store.delete(id: id)
        }
        tunnels.reload()
    }

    /// 单条删除入口：统一清理监控 / 转发 / 笔记关联后再移除配置。
    func deleteSession(_ id: UUID) {
        deleteLocalSessions([id])
    }

    /// 主机规格回写（v0.28.2：MonitorSession 采集 → SessionStore，表格缓存展示；
    /// v0.28.5：osName 同步回写——表格名称列 OS 图标数据源）
    func updateSessionHostSpec(configID: UUID, cpuCores: Int, memTotalBytes: UInt64, osName: String?,
                                initSystem: String? = nil, loginShell: String? = nil) {
        store.updateHostSpec(id: configID, cpuCores: cpuCores, memTotalBytes: memTotalBytes, osName: osName,
                             initSystem: initSystem, loginShell: loginShell)
    }

    // MARK: - 连接过程可视化（v0.28.1：connectFlow → 弹窗 → 就绪自动关/失败重试）

    /// 连接过程状态：引用首个新建的终端会话（分屏 pane 的连接不单独弹窗）
    @MainActor
    final class ConnectFlowState: ObservableObject, Identifiable {
        let id = UUID()
        let session: TerminalSession
        let startedAt = Date()
        init(session: TerminalSession) { self.session = session }
    }

    /// 弹窗跟随的会话；就绪自动关闭
    private func beginConnectFlow(for session: TerminalSession) {
        activeConnect = ConnectFlowState(session: session)
    }

    /// 连接过程弹窗主动关闭（用户点「取消」/「关闭」）
    /// - Parameter abort: true = 中断连接并移除标签；false = 仅关弹窗（连接继续后台进行）
    func endConnectFlow(abort: Bool) {
        guard let flow = activeConnect else { return }
        activeConnect = nil
        guard abort else { return }
        flow.session.disconnect()
        closeTab(id: flow.session.id)
    }

    /// 失败后原位重试：断开旧会话、移除旧标签，重新走 connectFlow（replaceID 原位）
    func retryConnectFlow() {
        guard let flow = activeConnect else { return }
        let config = flow.session.config
        let replaceID = flow.session.id
        activeConnect = nil
        flow.session.disconnect()
        Task {
            await connectFlow(config, intent: .terminal, overridePassword: nil, replaceID: replaceID)
        }
    }

    /// v0.28.92：认证失败（服务器拒绝已保存密码/公钥）后「重新输入密码」——
    /// 关闭失败弹窗、断开失败标签，弹凭据框；确认后原位替换该标签。
    /// 不静默删除加密库里的旧密码：用户取消输入时仍可回到会话重试。
    func reenterCredentialsForFailedConnect() {
        guard let flow = activeConnect else { return }
        let config = flow.session.config
        // Identity 会话的密码/口令在「钥匙串」里，会话账号下的输入不会参与认证：
        // 不提供「重新输入密码」（否则录完仍用身份凭据，等于空操作）。
        guard config.identityID == nil else { return }
        let failedID = flow.session.id
        activeConnect = nil
        flow.session.disconnect()
        let model = CredentialPromptModel(config: config, intent: .terminal,
                                          kind: credentialKind(for: config))
        model.replaceID = failedID
        activeSheet = .credentials(model)
    }

    #if DEBUG
    /// 快照测试注入（渲染验证用）：为给定会话构造连接过程状态（不触碰真实连接）
    func makeDebugConnectFlow(session: TerminalSession) -> ConnectFlowState {
        ConnectFlowState(session: session)
    }
    #endif

    /// v0.28.4：终端会话相位变化转发到 AppState.objectWillChange（去重；延后一拍读新值）。
    /// 让仅观察 AppState 的外层视图能感知连接建立/断开（右栏监控展开权限、
    /// 表格 isLive 徽标等）；发布频率 = 相位翻转次数，极低。订阅存在会话上，
    /// 会话释放时自动取消，无泄漏。
    private func forwardPhaseChanges(of session: TerminalSession) {
        session.phaseForwarding = session.$phase
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in
                guard let self else { return }
                self.objectWillChange.send()
                self.handleTerminalPhaseChange(of: session, phase: phase)
                // 分屏 pane 不满足 handleTerminalPhaseChange 的 openTabs 前提，
                // 广播目标失效收敛必须在这里统一做（广播关闭时零成本返回）
                self.reconcileBroadcastAfterPhaseChange()
            }
    }

    /// SFTP 会话相位转发到 AppState.objectWillChange（会话列表在线状态）。
    /// 订阅存在会话上，会话释放时自动取消，无泄漏
    private func forwardPhaseChanges(of session: SFTPSession) {
        session.phaseForwarding = session.$phase
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }

    /// RDP 会话相位转发（openNativeTab 装配时调用；同上）
    func forwardRDPPhaseChanges(of session: RDPNativeSession) {
        session.phaseForwarding = session.$phase
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }

    /// 该配置当前是否有已建立的连接：终端 / SFTP / RDP 标签。
    /// 会话列表在线点与中央表格 isLive 共用同一口径——不能只看终端标签
    func isConfigOnline(_ configID: UUID) -> Bool {
        openTabs.contains(where: { $0.configID == configID && $0.isConnected })
    }

    /// 终端相位 → 监控 Provider 生命周期（V2.0 阶段 2）。
    /// 只关注主标签会话：分屏 pane 与主会话同配置，不得再建第二个 Provider。
    private func handleTerminalPhaseChange(of session: TerminalSession,
                                           phase: TerminalSession.Phase) {
        guard openTabs.contains(where: { $0.id == session.id }) else { return }
        let configID = session.config.id
        switch phase {
        case .connected:
            // 只有显式连接尝试才可能触发监控自动展开（每个尝试一次）
            rightSidebar.monitorConnected(attemptID: consumeAutoExpandAttempt(configID: configID),
                                          runtimeSessionID: session.id)
            let config = session.config
            let credentials = session.credentials
            let runtimeID = session.id
            Task { [weak self] in
                await self?.monitor.attach(config: config, credentials: credentials,
                                           runtimeSessionID: runtimeID)
            }
        case .reconnecting:
            monitor.connectionLost(configID: configID, reason: "SSH 连接中断，正在重连")
        case .failed(let message):
            _ = consumeAutoExpandAttempt(configID: configID)
            rightSidebar.connectionEnded(runtimeSessionID: session.id)
            monitor.connectionLost(configID: configID, reason: message)
        case .closed:
            _ = consumeAutoExpandAttempt(configID: configID)
            rightSidebar.connectionEnded(runtimeSessionID: session.id)
            monitor.connectionLost(configID: configID, reason: "SSH 连接已断开")
        case .idle, .connecting:
            break
        }
        syncAIConnectionLifecycle(for: session, phase: phase)
    }

    // MARK: - AI 服务器上下文生命周期（第三阶段：身份与严格失效）

    /// 终端相位 → AI 上下文连接实例。仅观察，不改变终端/监控行为。
    private func syncAIConnectionLifecycle(for session: TerminalSession,
                                           phase: TerminalSession.Phase) {
        guard session.config.proto == .ssh else { return }
        switch phase {
        case .connected:
            aiServerContext.connectionEstablished(
                runtimeSessionID: session.id,
                config: session.config,
                isActive: session.id == activeTabID
            )
        case .reconnecting, .failed, .closed:
            aiServerContext.connectionLost(runtimeSessionID: session.id)
        case .idle, .connecting:
            break
        }
    }

    /// 活动标签 → 当前活动 SSH；非 SSH / 未连接标签只让绑定 inactive，不失效。
    private func syncAIActiveSSH() {
        guard let tab = activeTab, case .terminal(let session) = tab,
              session.config.proto == .ssh, session.phase == .connected else {
            aiServerContext.setActiveSSH(runtimeSessionID: nil)
            aiWorkspaceSelectionID = nil
            return
        }
        aiServerContext.setActiveSSH(runtimeSessionID: session.id)
        // 用户切换到某台 SSH 标签即为「工作区明确选中」，用于目标解析优先级
        aiWorkspaceSelectionID = session.config.id
    }

    /// 标签关闭后清理不再存在的连接实例（幂等）。
    private func pruneAIConnections() {
        let terminalIDs = Set(openTabs.compactMap { tab -> UUID? in
            if case .terminal(let session) = tab { return session.id }
            return nil
        })
        aiServerContext.pruneConnections(keeping: terminalIDs)
    }

    /// 指定配置对应的已连接 SSH 终端（仅 connected；分屏 pane 不参与）。
    /// 与左侧当前活动标签无关：AI 目标服务器可以独立于活动标签。
    func aiSSHTerminal(for configID: UUID) -> TerminalSession? {
        for tab in openTabs {
            guard case .terminal(let session) = tab,
                  session.config.proto == .ssh,
                  session.config.id == configID,
                  session.phase == .connected else {
                continue
            }
            return session
        }
        return nil
    }

    /// RDP 视觉目标：发送前抓取该会话当前画面；非 RDP 目标返回 .notApplicable。
    private func captureTargetVision(for configID: UUID) -> AIAssistantStore.TargetVisionCapture {
        guard let config = store.sessions.first(where: { $0.id == configID }),
              config.proto == .rdp else {
            return .notApplicable
        }
        guard let tab = openTabs.first(where: { $0.configID == configID }),
              case .rdp(let session) = tab else {
            return .failed(reason: "该 RDP 会话尚未打开，请先连接")
        }
        guard session.phase == .connected else {
            return .failed(reason: "该 RDP 会话未连接，请先连接")
        }
        guard let png = session.capture.snapshotPNG(), !png.isEmpty else {
            return .failed(reason: "当前没有可截取的远程画面")
        }
        return .captured(imagePNG: png,
                         sessionID: session.id,
                         sessionTitle: config.displayName)
    }

    /// 切换 AI 目标服务器：先失效本对话旧绑定与附加状态，再保存选择。
    /// 不自动切换左侧活动标签，也不复用旧目标授权。
    func setAITargetServer(_ configID: UUID?) {
        setAITargetServers([configID].compactMap { $0 })
    }

    /// 多服务器选择：首项为主执行目标。切换选择会终止旧任务与上下文绑定。
    func setAITargetServers(_ configIDs: [UUID]) {
        let conversationID = aiAssistant.activeConversationID
        // 选择未变化时不做无意义的解绑与任务取消
        guard configIDs != aiAssistant.activeTargetConfigIDs else { return }
        aiOps.cancelForContextChange(conversationID: conversationID,
                                     reason: "AI 目标服务器已切换，旧任务已终止")
        aiContext.changeTarget(conversationID: conversationID)
        aiAssistant.setTargetServers(configIDs)
    }

    // MARK: - 自动目标解析（Phase 11）

    /// 工作区中已连接的 SSH 目标（同一配置只取首个已连接终端）
    private func connectedAITargets() -> [AIResolvedTarget] {
        var seen = Set<UUID>()
        var result: [AIResolvedTarget] = []
        for tab in openTabs {
            guard case .terminal(let session) = tab,
                  session.config.proto == .ssh,
                  session.phase == .connected,
                  seen.insert(session.config.id).inserted else { continue }
            result.append(AIResolvedTarget(configID: session.config.id,
                                           runtimeSessionID: session.id,
                                           displayName: session.config.displayName,
                                           source: .soleConnection))
        }
        return result
    }

    /// 当前活动标签的 SSH 运行时连接（非 SSH / 未连接时为 nil）
    private func activeAIRuntimeSessionID() -> UUID? {
        guard let tab = activeTab, case .terminal(let session) = tab,
              session.config.proto == .ssh, session.phase == .connected else {
            return nil
        }
        return session.id
    }

    /// 按产品优先级解析目标：对话关联 > 唯一连接 > 活动 SSH；多候选则要求选择。
    func resolveAITarget(conversationID: UUID) -> AITargetResolution {
        let all = store.sessions
        return AIServerTargetResolver.resolve(
            AIServerTargetResolver.Input(
                conversationTargetIDs: aiAssistant.targetConfigIDs(for: conversationID),
                sessionIDs: Set(all.map(\.id)),
                sshSessionIDs: Set(all.filter { $0.proto == .ssh }.map(\.id)),
                connected: connectedAITargets(),
                activeRuntimeSessionID: activeAIRuntimeSessionID(),
                workspaceSelectedConfigID: aiWorkspaceSelectionID
            )
        )
    }

    /// 目标不可自动确定时的原因（nil = 可以进入工具执行路径）
    private func aiTargetBlockingReason(conversationID: UUID) -> String? {
        if aiOps.runningConversationIDs.contains(conversationID) {
            return "该对话已有任务正在执行"
        }
        switch resolveAITarget(conversationID: conversationID) {
        case .resolved:
            return nil
        case .needsChoice(let candidates):
            let names = candidates.prefix(3).map(\.displayName).joined(separator: "、")
            return "检测到多台已连接的服务器（\(names)），请先明确要操作哪一台"
        case .conversationTargetUnavailable(let reason):
            return reason
        case .none:
            return "未检测到已连接的 SSH 服务器，请先连接服务器"
        }
    }

    /// 自动准备执行上下文：解析目标 → 校验连接 → 身份探针 → 绑定与内部授权。
    /// 多服务器仅在用户已明确选择多台时启用，且只允许只读诊断（由协调器强制）。
    private func prepareAIExecution(conversationID: UUID) async -> AIExecutionPreparation {
        let selected = aiAssistant.targetConfigIDs(for: conversationID)
        var targets: [AIResolvedTarget] = []

        if !selected.isEmpty {
            for configID in selected {
                guard let config = store.sessions.first(where: { $0.id == configID }) else {
                    return .blocked(reason: "目标服务器已删除，请重新选择")
                }
                guard config.proto == .ssh else {
                    return .blocked(reason: "「\(config.displayName)」不是 SSH 服务器，无法执行服务器操作")
                }
                guard let terminal = aiSSHTerminal(for: configID) else {
                    return .blocked(reason: "「\(config.displayName)」未连接，请先连接该 SSH 会话")
                }
                targets.append(AIResolvedTarget(configID: configID,
                                                runtimeSessionID: terminal.id,
                                                displayName: config.displayName,
                                                source: .conversation))
            }
        } else {
            switch resolveAITarget(conversationID: conversationID) {
            case .resolved(let target):
                targets = [target]
                // 自动采用：写入对话关联，后续提问优先使用同一服务器
                aiAssistant.setTargetServers([target.configID])
            case .needsChoice:
                return .blocked(reason: "检测到多台已连接的服务器，请先明确要操作哪一台")
            case .conversationTargetUnavailable(let reason):
                return .blocked(reason: reason)
            case .none:
                return .blocked(reason: "未检测到已连接的 SSH 服务器，请先连接服务器")
            }
        }

        guard let primaryTarget = targets.first,
              let primaryConfig = store.sessions.first(where: { $0.id == primaryTarget.configID }),
              let primaryTerminal = aiSSHTerminal(for: primaryTarget.configID) else {
            return .blocked(reason: "目标服务器当前不可用")
        }

        // 主目标：探针 + 身份复核 + 绑定 + 内部授权
        let prepared = await aiContext.prepare(conversationID: conversationID,
                                               target: primaryConfig,
                                               terminal: primaryTerminal)
        if case .failed(let failure) = prepared {
            return .blocked(reason: failure.message)
        }
        guard let primaryResolution = makeExecutionResolution(
            conversationID: conversationID,
            target: primaryTarget,
            config: primaryConfig,
            terminal: primaryTerminal
        ) else {
            return .blocked(reason: "服务器上下文校验失败，请重试")
        }

        var resolutions: [AIExecutionResolution] = [primaryResolution]
        // 多服务器：仅验证其余目标的连接与 Host Key，不共享主目标授权
        for target in targets.dropFirst() {
            guard let config = store.sessions.first(where: { $0.id == target.configID }),
                  let terminal = aiSSHTerminal(for: target.configID) else {
                return .blocked(reason: "「\(target.displayName)」未连接，请先连接该 SSH 会话")
            }
            let check = await aiContext.verifyIdentityOnly(target: config, terminal: terminal)
            if case .failed(let failure) = check {
                return .blocked(reason: "「\(target.displayName)」\(failure.message)")
            }
            let confidence: ServerIdentityConfidence
            if case .ready(let value) = check { confidence = value } else { confidence = .degraded }
            guard let resolution = makeExecutionResolution(
                conversationID: conversationID,
                target: target,
                config: config,
                terminal: terminal,
                identityConfidence: confidence
            ) else {
                return .blocked(reason: "「\(target.displayName)」连接实例已失效")
            }
            resolutions.append(resolution)
        }

        return .ready(targets: resolutions,
                      contextPayload: aiContext.contextPayload(conversationID: conversationID),
                      multiServer: resolutions.count > 1)
    }

    /// 构造可执行目标；主目标要求与当前绑定完全一致，副目标使用已验证的连接实例。
    private func makeExecutionResolution(conversationID: UUID,
                                         target: AIResolvedTarget,
                                         config: SessionConfig,
                                         terminal: TerminalSession,
                                         identityConfidence: ServerIdentityConfidence? = nil) -> AIExecutionResolution? {
        guard let instanceID = aiServerContext.liveConnectionInstance(for: terminal.id) else {
            return nil
        }
        let confidence: ServerIdentityConfidence
        if let identityConfidence {
            confidence = identityConfidence
        } else {
            guard let binding = aiServerContext.binding(for: conversationID),
                  binding.configID == config.id,
                  binding.runtimeSessionID == terminal.id,
                  binding.connectionInstanceID == instanceID,
                  aiServerContext.isInjectionReady(conversationID: conversationID) else {
                return nil
            }
            confidence = binding.confidence
        }
        let executionTarget = AIExecutionTarget(
            configID: config.id,
            runtimeSessionID: terminal.id,
            connectionInstanceID: instanceID,
            displayName: config.displayName,
            config: config,
            credentials: terminal.credentials,
            hostKeyDecider: makeHostKeyDecider(config: config),
            jumpPlan: terminal.jumpPlan
        )
        let snapshot = AIExecutionBindingSnapshot(
            conversationID: conversationID,
            targetConfigID: config.id,
            runtimeSessionID: terminal.id,
            connectionInstanceID: instanceID,
            serverName: config.displayName,
            host: config.host
        )
        return AIExecutionResolution(target: executionTarget,
                                     binding: snapshot,
                                     identityConfidence: confidence)
    }

    /// 工具执行不可用的原因（按自动解析结果给出可操作提示）
    private func toolBlockingReason(conversationID: UUID) -> String? {
        aiTargetBlockingReason(conversationID: conversationID)
    }

    /// 给终端标签附加分屏 pane 并启动（重连/分屏共用；凭据与跳板计划复用主会话已解析的）
    private func attachPanes(to session: TerminalSession, count: Int,
                             credentials: TerminalSession.Credentials, jumpPlan: SSHJumpPlan,
                             proxyRoute: SSHProxyRoute) {
        guard count > 0 else { return }
        for _ in 0..<min(count, 8) {
            let pane = TerminalSession(
                config: session.config,
                credentials: credentials,
                hostKeyDecider: makeHostKeyDecider(config: session.config),
                jumpPlan: jumpPlan,
                proxyRoute: proxyRoute
            )
            forwardPhaseChanges(of: pane)
            wireSessionLifecycle(pane)
            session.panes.append(pane)
            pane.start()
        }
    }

    /// TF-CODE-QUALITY Phase 2：会话级生命周期接线（空闲自动断开的前台任务保护探针）
    private func wireSessionLifecycle(_ session: TerminalSession) {
        let configID = session.config.id
        session.protectedActivityChecker = { [weak self] in
            self?.hasProtectedForegroundTask(forConfigID: configID) ?? false
        }
    }

    /// 该配置是否存在受保护的前台任务（AI 运维任务进行中 / 有待审批请求）——
    /// 空闲自动断开在保护期间暂缓。监控轮询与文件传输使用独立连接，不在此列。
    func hasProtectedForegroundTask(forConfigID configID: UUID) -> Bool {
        for conversation in aiAssistant.conversations {
            guard conversation.targetConfigIDs.contains(configID) else { continue }
            if aiOps.isRunning(conversationID: conversation.id) { return true }
            if !aiOps.pendingApprovals(conversationID: conversation.id).isEmpty { return true }
        }
        return false
    }

    /// 已打开且未结束的同配置终端标签 → 激活它（返回 true 表示已激活，调用方应终止流程）
    private func activateExistingTerminal(of config: SessionConfig) -> Bool {
        if let existing = openTabs.first(where: {
            $0.configID == config.id && !$0.isEnded
        }), case .terminal = existing {
            activeTabID = existing.id
            return true
        }
        return false
    }

    /// 密钥认证会话：私钥文件带口令加密且加密库无记录 → 需先取口令
    private func needsKeyPassphrase(_ config: SessionConfig) -> Bool {
        guard config.auth == .key,
              OpenSSHKeyParser.isEncryptedFile(at: config.keyPath) == true,
              !secretVault.has(account: sessionAccount(config.id)) else { return false }
        return true
    }

    /// 解析出的凭据缺"必填项"（加密库读取失败）→ 转手动输入
    private func isEmptyRequiredCredential(_ config: SessionConfig, _ credentials: TerminalSession.Credentials) -> Bool {
        switch (config.auth, credentials) {
        case (.password, .password(let pw)):
            return pw.isEmpty
        case (.key, .keyFile(_, let passphrase)):
            // 未加密私钥本来就不需要口令
            guard OpenSSHKeyParser.isEncryptedFile(at: config.keyPath) == true else { return false }
            return (passphrase ?? "").isEmpty
        default:
            return false
        }
    }

    /// 凭据弹窗类型：密钥认证会话缺的是私钥口令，其余是密码
    private func credentialKind(for config: SessionConfig) -> CredentialPromptModel.Kind {
        config.auth == .key ? .keyPassphrase : .password
    }

    // MARK: - 标签安装（入列 / 激活 / touch）

    /// 创建终端会话并入列（insertAt 用于恢复标签原位重连）
    @discardableResult
    private func installTerminal(_ config: SessionConfig, credentials: TerminalSession.Credentials,
                                 restored: Bool, insertAt: Int? = nil,
                                 jumpPlan: SSHJumpPlan = .direct,
                                 proxyRoute: SSHProxyRoute = .direct) -> TerminalSession {
        let session = TerminalSession(config: config, credentials: credentials,
                                      hostKeyDecider: makeHostKeyDecider(config: config),
                                      jumpPlan: jumpPlan, proxyRoute: proxyRoute)
        session.isRestored = restored
        forwardPhaseChanges(of: session)
        wireSessionLifecycle(session)
        if let idx = insertAt, openTabs.indices.contains(idx) {
            openTabs.insert(.terminal(session), at: idx)
        } else {
            openTabs.append(.terminal(session))
        }
        activeTabID = session.id
        store.touch(config.id)
        return session
    }

    /// 创建 SFTP 会话并入列（起始目录优先取同配置活跃终端的 OSC 7 目录）
    @discardableResult
    private func installFileBrowser(_ config: SessionConfig, credentials: TerminalSession.Credentials,
                                    restored: Bool, insertAt: Int? = nil,
                                    jumpPlan: SSHJumpPlan = .direct,
                                    proxyRoute: SSHProxyRoute = .direct) -> SFTPSession {
        let session = SFTPSession(config: config, credentials: credentials,
                                  hostKeyDecider: makeHostKeyDecider(config: config),
                                  jumpPlan: jumpPlan, proxyRoute: proxyRoute)
        session.isRestored = restored
        forwardPhaseChanges(of: session)
        // 若同配置有活跃终端，用它的 OSC 7 目录作起始目录
        for tab in openTabs {
            if case .terminal(let term) = tab, term.config.id == config.id,
               let cwd = term.currentDirectory, !cwd.isEmpty {
                session.preferredInitialPath = cwd
                break
            }
        }
        if let idx = insertAt, openTabs.indices.contains(idx) {
            openTabs.insert(.files(session), at: idx)
        } else {
            openTabs.append(.files(session))
        }
        activeTabID = session.id
        store.touch(config.id)
        return session
    }

    /// 打开新终端标签（同步凭据解析，只用内存缓存）。
    /// 用户连接流程走 connectFlow（含加密库读取与缺凭据防护）；
    /// 本方法保留给测试与工作区恢复（restored:true → 占位凭据，点击连接时再解析）。
    func openNewTerminal(_ config: SessionConfig, overridePassword: String? = nil,
                         restored: Bool = false, restoredPaneCount: Int = 0) {
        let credentials = restored
            ? placeholderCredentials(for: config)
            : resolveCredentialsSync(config, overridePassword: overridePassword)
        let session = installTerminal(config, credentials: credentials, restored: restored,
                                      jumpPlan: resolveJumpPlanSync(for: config),
                                      proxyRoute: resolveProxyRoute(for: config))
        if restored {
            // 恢复的分屏 pane：占位态不连接，点击"连接"时与主会话一起重建
            for _ in 0..<min(restoredPaneCount, SSHWorkspaceLayout.maxPanes - 1) {
                let pane = TerminalSession(
                    config: config,
                    credentials: placeholderCredentials(for: config),
                    hostKeyDecider: makeHostKeyDecider(config: config),
                    proxyRoute: resolveProxyRoute(for: config)
                )
                pane.isRestored = true
                forwardPhaseChanges(of: pane)
                wireSessionLifecycle(pane)
                session.panes.append(pane)
            }
        }
        if !restored { session.start() }
    }

    /// 打开新 SFTP 标签（同步凭据解析；语义同 openNewTerminal）
    func openNewFileBrowser(_ config: SessionConfig, overridePassword: String? = nil, restored: Bool = false) {
        let credentials = restored
            ? placeholderCredentials(for: config)
            : resolveCredentialsSync(config, overridePassword: overridePassword)
        let session = installFileBrowser(config, credentials: credentials, restored: restored,
                                         jumpPlan: resolveJumpPlanSync(for: config),
                                         proxyRoute: resolveProxyRoute(for: config))
        if !restored { session.connect() }
    }

    /// 工作区恢复标签的占位凭据（真实凭据在点击"连接"时解析）
    private func placeholderCredentials(for config: SessionConfig) -> TerminalSession.Credentials {
        switch config.auth {
        case .password: return .password("")
        case .key: return .keyFile(config.keyPath, passphrase: nil)
        }
    }

    func close(_ tab: OpenTab) {
        switch tab {
        case .terminal(let s):
            rightSidebar.connectionEnded(runtimeSessionID: s.id)
            // 方案 A / A3：先释放该会话（含分屏 pane）的全部 Surface 与输出订阅，
            // 再断开 SSH——避免 Registry 长期持有已关闭标签的 NSView
            TerminalSurfaceRegistry.shared.purge(session: s)
            s.disconnect()
            // 该配置已无其他终端标签 → 一并释放侧栏文件会话，避免连接泄漏
            let stillUsed = openTabs.contains { $0.id != tab.id && $0.configID == s.config.id }
            if !stillUsed { closeSidebarFiles(configID: s.config.id) }
        case .files(let s): s.disconnect()
        case .rdp(let s): s.close()   // 引擎优雅断开（RDP 线程收尾后自动销毁）
        case .vnc(let model):
            VNCFullScreenController.shared.exitIfActive(model: model)
            model.stop()
        case .telnet(let s):
            RawSurfaceRegistry.shared.purge(sessionID: s.id)
            s.disconnect()
        case .serial(let s):
            RawSurfaceRegistry.shared.purge(sessionID: s.id)
            s.disconnect()
        }
        if activeTabID == tab.id {
            activeTabID = openTabs.last(where: { $0.id != tab.id })?.id
        }
        openTabs.removeAll { $0.id == tab.id }
        // 重负载会话（RDP 帧缓冲 / SSH 终端）关闭后归还 malloc 空闲页：
        // Darwin 默认保留脏页，关闭后 footprint 可长期高出数十 MB。
        scheduleAllocatorPressureRelief()
        // 广播目标：被关闭标签下的全部 Shell（主会话 + pane）退出目标集合；
        // 是否退出广播由 reconcile 统一裁决——目标未全失效就不关
        //（v0.11.0 的「连接数 ≤ 1 强制关」在 Workspace 模型下不成立：单一有效目标
        // 仍有意义，如焦点 Shell 不在目标集时的同步输入。任务书 §4.2）
        reconcileBroadcastTargets(reason: "close-tab")
        // 监控属于连接：该配置已无终端标签 → 释放独立监控连接
        if case .terminal(let s) = tab {
            let stillHasTerminal = openTabs.contains {
                if case .terminal(let other) = $0 { return other.config.id == s.config.id }
                return false
            }
            if !stillHasTerminal { monitor.detach(configID: s.config.id) }
        }
    }

    func closeTab(id: UUID) {
        guard let tab = openTabs.first(where: { $0.id == id }) else { return }
        close(tab)
    }

    /// 分配器空闲页归还（合并 2s 内的连续关闭，后台执行不阻塞 UI）。
    /// 仅释放已 free 的页，不影响仍在使用的会话内存。
    private var allocatorReliefTask: Task<Void, Never>?

    private func scheduleAllocatorPressureRelief() {
        allocatorReliefTask?.cancel()
        allocatorReliefTask = Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            malloc_zone_pressure_relief(nil, 0)
        }
    }

    /// 一级标签拖动排序：把 `id` 插到 `targetID` 之前（顺序随 openTabs 持久化到工作区快照）
    func moveTab(id: UUID, before targetID: UUID) {
        let oldOrder = openTabs.map(\.id)
        let newOrder = Self.reorderedIDs(oldOrder, moving: id, before: targetID)
        guard newOrder != oldOrder else { return }
        let lookup = Dictionary(uniqueKeysWithValues: openTabs.map { ($0.id, $0) })
        openTabs = newOrder.compactMap { lookup[$0] }
    }

    /// 拖到标签栏末尾
    func moveTabToEnd(id: UUID) {
        guard let from = openTabs.firstIndex(where: { $0.id == id }),
              from != openTabs.count - 1 else { return }
        let tab = openTabs.remove(at: from)
        openTabs.append(tab)
    }

    /// 纯排序计算（便于单测）：把 moving 移到 target 之前。
    /// target 不存在 / 两者相同 / moving 不存在时原样返回。
    static func reorderedIDs(_ ids: [UUID], moving id: UUID, before targetID: UUID) -> [UUID] {
        guard id != targetID,
              let from = ids.firstIndex(of: id),
              let to = ids.firstIndex(of: targetID) else { return ids }
        var result = ids
        let item = result.remove(at: from)
        result.insert(item, at: from < to ? to - 1 : to)
        return result
    }

    /// 关闭除指定标签外的所有标签（会话标签右键「关闭其他标签」）
    func closeOtherTabs(keeping id: UUID) {
        for tab in openTabs where tab.id != id {
            close(tab)
        }
    }

    /// 关闭同一服务器配置的所有终端标签（右键「关闭服务器所有终端」）
    func closeTerminalTabs(forConfig configID: UUID) {
        for tab in openTabs where tab.configID == configID {
            if case .terminal = tab { close(tab) }
        }
    }

    // MARK: - 退出收尾（v0.28.39）

    /// App 正在退出：视图 onDisappear 不得再触发会话归还等窗口迁移逻辑，
    /// 由 shutdownForTermination 统一断开（保证 RDP 线程 join、不留后台线程）。
    private(set) var isTerminating = false

    /// 退出收尾：断开全部 RDP 引擎（工作区标签），清空登记。
    /// 幂等；仅由 willTerminate 通知调用。
    func shutdownForTermination() {
        guard !isTerminating else { return }
        isTerminating = true
        // 正常退出前 flush 流式节流窗口内的聊天内容（重启后仍会按 interrupted 恢复）
        aiAssistant.flushPendingWrites()
        monitor.shutdown()
        // TF-OPS-01 Phase 4：退出前统一停止端口转发（监听器、自动恢复任务与代理桥）。
        tunnels.stopAllSessions()
        // TF-OPS-WORKBENCH-02 §6.3：ProxyCommand 子进程兜底回收，保证退出后无代理进程残留。
        ProxyCommandProcessRegistry.terminateAll()
        // TF-OPS-PARK：未初始化过运维中心时不做任何收尾（也不触发其惰性构造）
        if didInitializeOps {
            ops.stop()
        }
        // TF-FMTS D-4：传输管理器的所有者是 AppState（应用级），**只在这里**停机。
        // 关窗/关标签都不调用它 —— 否则会误停其他窗口正在用的共享管理器。
        // 语义：停止接收新任务 + 运行中任务落库为 interrupted（下次启动可续），
        // 隔离记录保持并落盘（退出不能当作「旧请求已终止」的证据）。
        TransferManager.shared.shutdown()
        // 方案 A / A3：退出前统一释放 Surface 登记与输出订阅（进程结束兜底）
        TerminalSurfaceRegistry.shared.purgeAll()
        for tab in openTabs {
            if case .rdp(let session) = tab { session.close() }
        }
    }

    // MARK: - 工作区（Phase 1 骨架：恢复标签结构，不自动重连）

    private var didRestoreWorkspace = false
    /// 恢复过程中暂停自动保存，避免逐标签反复写盘
    private var isRestoringWorkspace = false

    /// 保存工作区快照（标签变化时自动触发；进后台/退出时兜底）
    func saveWorkspaceSnapshot() {
        guard !isRestoringWorkspace else { return }
        // 已结束的标签不写入快照，避免下次恢复带出失效会话
        WorkspaceService.save(
            tabs: openTabs.filter { !$0.isEnded },
            activeConfigID: activeTab?.configID
        )
    }

    /// 启动时恢复上次工作区：仅恢复标签结构，不自动重连（由用户逐个点击“连接”）
    func restoreWorkspaceIfAvailable() {
        guard !didRestoreWorkspace else { return }
        didRestoreWorkspace = true
        guard let snapshot = WorkspaceService.load(), !snapshot.tabs.isEmpty else { return }

        isRestoringWorkspace = true
        for tab in snapshot.tabs {
            // 会话库中已删除的配置不再恢复
            guard let config = store.sessions.first(where: { $0.id == tab.configID }) else { continue }
            switch tab.kind {
            case "terminal": openNewTerminal(config, restored: true, restoredPaneCount: tab.paneCount)
            case "files": openNewFileBrowser(config, restored: true)
            default: break
            }
        }
        if let activeID = snapshot.activeConfigID,
           let tab = openTabs.last(where: { $0.configID == activeID }) {
            activeTabID = tab.id
        }
        isRestoringWorkspace = false
        // 恢复后立即规范化快照（清理引用已删除会话的失效条目）
        saveWorkspaceSnapshot()
    }

    /// 异步凭据解析（用户连接流程）：后台读取加密库，不阻塞 UI
    private func resolveCredentials(_ config: SessionConfig, overridePassword: String?) async -> TerminalSession.Credentials {
        // override 优先（弹窗刚输入 / 测试注入），否则读加密库
        if let overridePassword {
            switch config.auth {
            case .password: return .password(overridePassword)
            case .key: return .keyFile(config.keyPath, passphrase: overridePassword)
            }
        }
        // TF-OPS-01 Phase 2：Identity 引用即认证来源。解析失败必须明确报错——
        // 不能回退到会话密码：那会让用户以为在用身份，实际仍在用旧密码/空密码，
        // 还会反复弹密码框（弹窗写入的会话密码永远敌不过 Identity 优先级）。
        if let identityID = config.identityID {
            switch await keychain.resolveIdentity(identityID: identityID) {
            case .resolved(let credentials):
                return credentials
            case .identityMissing:
                return .unresolvedIdentity(reason: "会话引用的身份不存在（可能已被删除），请重新选择身份")
            case .unavailable(let reason):
                return .unresolvedIdentity(reason: reason)
            }
        }
        let secret = await secretVault.readSecretAsync(account: sessionAccount(config.id))
        switch config.auth {
        case .password:
            return .password(secret ?? "")
        case .key:
            // 加密库里的“会话凭据”对密钥认证会话即私钥口令
            return .keyFile(config.keyPath, passphrase: secret)
        }
    }

    /// 同步凭据解析（快速路径：只用内存缓存的主密钥，不碰磁盘；测试与占位标签用）
    private func resolveCredentialsSync(_ config: SessionConfig, overridePassword: String?) -> TerminalSession.Credentials {
        // 同步快速路径无法安全解密 Identity 凭据时回退旧逻辑；真实连接走异步解析
        let stored = secretVault.read(account: sessionAccount(config.id), allowKeychainLoad: false)
        switch config.auth {
        case .password:
            return .password(overridePassword ?? stored ?? "")
        case .key:
            // override 覆盖：凭据弹窗刚输入但未保存的口令也要生效
            return .keyFile(config.keyPath, passphrase: overridePassword ?? stored)
        }
    }

    // MARK: - 主机密钥信任（TOFU）

    private struct PendingHostKey {
        let host: String
        let port: Int
        let challenge: HostKeyChallenge
        let continuation: CheckedContinuation<Bool, Never>
    }

    /// 排队中的主机密钥确认（多个标签并发连接时依次弹窗）
    private var hostKeyPending: [PendingHostKey] = []

    /// 为某个会话生成主机密钥决策闭包（绑定该会话的 host:port）
    private func makeHostKeyDecider(config: SessionConfig) -> @Sendable (HostKeyChallenge) async -> Bool {
        let host = config.host
        let port = config.port
        return { [weak self] challenge in
            guard let self else { return false }
            return await self.decideHostKey(host: host, port: port, challenge: challenge)
        }
    }

    /// 主机密钥决策：已信任且匹配 → 静默放行；否则弹确认（首次信任/变更警告）
    func decideHostKey(host: String, port: Int, challenge: HostKeyChallenge) async -> Bool {
        if let record = knownHosts.known(host: host, port: port),
           knownHosts.matches(record: record, challenge: challenge) {
            return true
        }
        return await withCheckedContinuation { continuation in
            hostKeyPending.append(
                PendingHostKey(host: host, port: port, challenge: challenge, continuation: continuation)
            )
            pumpHostKeyQueue()
        }
    }

    /// 弹下一个待确认的主机密钥（已有主机密钥弹窗时等待）
    private func pumpHostKeyQueue() {
        if case .hostKey? = activeSheet { return }
        guard let pending = hostKeyPending.first else { return }
        hostKeyPending.removeFirst()

        let model = HostKeyPromptModel(
            host: pending.host,
            port: pending.port,
            challenge: pending.challenge,
            existing: knownHosts.known(host: pending.host, port: pending.port),
            continuation: pending.continuation
        ) { [weak self] accepted in
            guard let self else { return }
            if accepted {
                self.knownHosts.trust(host: pending.host, port: pending.port, challenge: pending.challenge)
            }
            self.activeSheet = nil
            self.pumpHostKeyQueue()
        }
        activeSheet = .hostKey(model)
    }

    /// 弹窗被关闭而未决策（ESC 等）→ 默认拒绝（安全）；并继续处理队列
    private func handleSheetDismiss(_ oldSheet: ActiveSheet?) {
        guard let old = oldSheet else { return }
        guard case .hostKey(let model) = old else { return }
        model.resolve(false)
        pumpHostKeyQueue()
    }

    // MARK: - 跳板计划解析（MainActor：凭据与 TOFU 决策在此解析，SSHHop Sendable 传入会话）

    /// 解析目标的跳板连接计划（异步凭据解析：不阻塞 UI；连接流用）
    private func resolveJumpPlanAsync(for config: SessionConfig) async -> SSHJumpPlan {
        guard let chain = SSHHopChain.resolve(allSessions: store.sessions, target: config) else {
            return .broken("跳板链成环，或引用的跳板会话已被删除")
        }
        guard !chain.isEmpty else { return .direct }
        var hops: [SSHHop] = []
        for bastion in chain {
            hops.append(SSHHop(
                config: bastion,
                credentials: await resolveCredentials(bastion, overridePassword: nil),
                hostKeyDecider: makeHostKeyDecider(config: bastion),
                proxy: resolveProxyRoute(for: bastion)
            ))
        }
        return .via(hops)
    }

    /// 同步版（测试 / 调试直连路径；只用缓存密钥）
    private func resolveJumpPlanSync(for config: SessionConfig) -> SSHJumpPlan {
        guard let chain = SSHHopChain.resolve(allSessions: store.sessions, target: config) else {
            return .broken("跳板链成环，或引用的跳板会话已被删除")
        }
        guard !chain.isEmpty else { return .direct }
        let hops = chain.map { bastion in
            SSHHop(
                config: bastion,
                credentials: resolveCredentialsSync(bastion, overridePassword: nil),
                hostKeyDecider: makeHostKeyDecider(config: bastion),
                proxy: resolveProxyRoute(for: bastion)
            )
        }
        return .via(hops)
    }

    // MARK: - 端口转发（TF-OPS-01 Phase 4）

    private func makeTunnelManager() -> TunnelManager {
        let manager = TunnelManager(repository: workbenchRepository)
        manager.configProvider = { [weak self] id in
            self?.store.sessions.first { $0.id == id }
        }
        // TF-OPS-WORKBENCH-02 §7.4：`-D` SOCKS5 密码按凭据引用从 SecretStore 读取（不落库、不进日志）。
        manager.socksSecretProvider = { [weak self] credentialID in
            guard let self,
                  let credential = try? self.workbenchRepository.credential(id: credentialID) else {
                return nil
            }
            return self.secretVault.read(account: credential.secretAccount)
        }
        manager.makeSession = { [weak self] config, rules in
            guard let self else { return nil }
            let credentials = await self.resolveCredentials(config, overridePassword: nil)
            return TunnelSession(
                config: config,
                credentials: credentials,
                hostKeyDecider: self.makeHostKeyDecider(config: config),
                jumpPlan: await self.resolveJumpPlanAsync(for: config),
                proxyRoute: self.resolveProxyRoute(for: config),
                rules: rules
            )
        }
        return manager
    }

    // MARK: - 代理路由解析（TF-OPS-01 Phase 3）
    /// 把会话配置解析为可直接跨域传输的代理路由。
    /// 配置不可用（引用缺失 / 已禁用 / 参数非法）时返回 `.broken`：连接明确失败，
    /// 绝不静默降级为直连（避免用户以为流量经过了代理）。
    private func resolveProxyRoute(for config: SessionConfig) -> SSHProxyRoute {
        guard config.proxyMode == .profile else { return .direct }
        guard let profileID = config.proxyProfileID else {
            return .broken("已启用代理模式，但没有选择代理配置")
        }
        guard let profile = try? workbenchRepository.proxyProfile(id: profileID) else {
            return .broken("引用的代理配置不存在（可能已被删除）")
        }
        guard profile.enabled else {
            return .broken("代理配置「\(profile.name)」已禁用")
        }
        let issues = profile.validationIssues()
        guard issues.isEmpty else {
            return .broken(issues.joined(separator: "；"))
        }
        switch profile.kind {
        case .http, .socks5:
            var username = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
            var password: String?
            if let credentialID = profile.credentialID,
               let credential = try? workbenchRepository.credential(id: credentialID) {
                if username.isEmpty {
                    username = (credential.username ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                }
                password = secretVault.read(account: credential.secretAccount)
            }
            let endpoint = SSHProxyEndpoint(host: profile.host,
                                            port: profile.port,
                                            username: username.isEmpty ? nil : username,
                                            password: password)
            return profile.kind == .http ? .http(endpoint) : .socks5(endpoint)
        case .command:
            return .command(profile.command)
        }
    }

    /// 编辑器过滤：candidate 能否作为 target 的跳板（排除自身 + 经 candidate 链路回到 target 的环）
    func canJump(via candidate: SessionConfig, to target: SessionConfig) -> Bool {
        SSHHopChain.canJump(via: candidate, to: target, allSessions: store.sessions)
    }

    // MARK: 广播输入（v0.11.0 起；TF-BROADCAST-MULTISHELL 收敛为 Shell 级目标；
    // TF-WORKSPACE-MULTISESSION Phase 4 状态机抽入 BroadcastManager；
    // TF-CODE-QUALITY Phase 1 状态机按 Workspace 隔离：每窗口一份实例，AppState 只做登记与路由）

    /// workspaceID → 广播状态机。实例由 Workspace 宿主（MainWorkspaceView）持有并注册，
    /// AppState 不负责其生命周期；窗口关闭时注销，目标集合随之消亡。
    /// 两个 Workspace 的开关 / 目标集合 / Shell 列表完全独立（互不可见、互不可改）。
    private(set) var workspaceBroadcasts: [UUID: BroadcastManager] = [:]

    /// Workspace 宿主注册自己的广播状态机（接线 Shell 枚举源：只暴露本 Workspace 占用的 Shell）
    func registerWorkspaceBroadcast(_ manager: BroadcastManager, for workspaceID: UUID) {
        manager.shellsProvider = { [weak self] in
            self?.broadcastRecords(for: workspaceID) ?? []
        }
        workspaceBroadcasts[workspaceID] = manager
    }

    /// 窗口 / Workspace 关闭：只清理该 Workspace 的广播状态
    func unregisterWorkspaceBroadcast(for workspaceID: UUID) {
        guard let manager = workspaceBroadcasts.removeValue(forKey: workspaceID) else { return }
        // 注销即清理：关闭的 Workspace 不得保留开关、目标或 Shell 枚举源
        manager.detachWorkspace()
    }

    /// 本 Workspace 有权使用的 Shell = 被**本 Workspace 占用**的 Shell
    /// （WorkspaceShellRegistry 独占语义）。禁止从全部 openTabs 无差别聚合。
    private func broadcastRecords(for workspaceID: UUID) -> [(shell: BroadcastShell, session: TerminalSession)] {
        var records: [(shell: BroadcastShell, session: TerminalSession)] = []
        for shellID in shellRegistry.shellIDs {
            guard let entry = shellRegistry.entry(shellID),
                  entry.workspaceID == workspaceID,
                  let shell = entry.shell else { continue }
            let phase = shell.phase
            let dead: Bool = {
                if case .failed = phase { return true }
                return phase == .closed
            }()
            records.append((
                BroadcastShell(id: shell.id,
                               sessionID: entry.sessionID,
                               sessionName: entry.sessionName,
                               shellIndex: entry.shellIndex,
                               oscTitle: shell.title,
                               isConnected: phase == .connected,
                               isTerminallyDead: dead),
                shell
            ))
        }
        return records
    }

    /// 广播输入入口：来源 Shell → 所属 Workspace → 该 Workspace 的广播分发。
    /// 未注册 / 未被任何 Workspace 占用的 Shell 不参与广播（跨窗口输入天然隔离）。
    @discardableResult
    func broadcastInput(_ data: [UInt8], from sourceShellID: UUID) -> Int {
        guard !data.isEmpty,
              let workspaceID = shellRegistry.workspaceID(occupying: sourceShellID),
              let manager = workspaceBroadcasts[workspaceID] else { return 0 }
        return manager.dispatch(data, excluding: sourceShellID)
    }

    /// 生命周期收敛：遍历全部已注册 Workspace
    /// （close-tab 等事件后统一裁决；广播关闭的 Manager 只做零成本裁剪）
    func reconcileBroadcastTargets(reason: String = "lifecycle") {
        for manager in workspaceBroadcasts.values {
            manager.reconcile(reason: reason)
        }
    }

    /// 相位变化后的轻量收敛（广播关闭的 Manager 零成本返回）
    func reconcileBroadcastAfterPhaseChange() {
        for manager in workspaceBroadcasts.values {
            manager.reconcileAfterPhaseChange()
        }
    }

    /// 当前激活终端标签添加分屏（同一配置新开连接，最多 3 个附加格）
    /// 返回 false = 当前标签不是终端 / 已达上限
    @discardableResult
    func splitActiveTerminal() -> Bool {
        guard case .terminal(let session)? = activeTab,
              session.panes.count < 8,
              !session.isEnded else { return false }
        let pane = TerminalSession(
            config: session.config,
            credentials: session.credentials,
            hostKeyDecider: makeHostKeyDecider(config: session.config),
            jumpPlan: session.jumpPlan,
            proxyRoute: session.proxyRoute
        )
        // 新 Shell 不自动加入广播目标（任务书 §5 默认规则）；相位转发用于目标失效收敛
        forwardPhaseChanges(of: pane)
        wireSessionLifecycle(pane)
        session.panes.append(pane)
        pane.start()
        return true
    }

    /// 给指定终端会话添加分屏 pane（Phase 3 工作台二级标签"+"入口；作用于指定会话而非激活标签）
    /// 仅已连接会话可分屏（恢复占位/失败会话先重连）；凭据与跳板计划复用主会话已解析的
    @discardableResult
    func splitTerminal(_ session: TerminalSession) -> Bool {
        guard session.phase == .connected,
              session.panes.count < 8 else { return false }
        let pane = TerminalSession(
            config: session.config,
            credentials: session.credentials,
            hostKeyDecider: makeHostKeyDecider(config: session.config),
            jumpPlan: session.jumpPlan,
            proxyRoute: session.proxyRoute
        )
        // 同上：新 Shell 不进广播目标，只订阅相位变化
        forwardPhaseChanges(of: pane)
        wireSessionLifecycle(pane)
        session.panes.append(pane)
        pane.start()
        return true
    }

    /// 全部终端 Session（一级标签；主会话承载其 panes）——Registry 同步数据源
    var terminalSessions: [TerminalSession] {
        openTabs.compactMap { if case .terminal(let s) = $0 { return s }; return nil }
    }

    /// 关闭指定分屏 pane（关闭整个标签走 close(tab:)）
    func closePane(of owner: TerminalSession, paneID: UUID) {
        // 关闭的 Shell 退出其所在 Workspace 的广播目标（占用关系在 sync 前仍可查；
        // 只关非目标 Shell 时其余目标不受影响，是否退出广播由 reconcile 统一裁决）
        if let workspaceID = shellRegistry.workspaceID(occupying: paneID) {
            workspaceBroadcasts[workspaceID]?.noteShellsLeftWorkspace([paneID])
        }
        if let idx = owner.panes.firstIndex(where: { $0.id == paneID }) {
            // 方案 A / A3：分屏 pane 关闭 → 释放其 Surface 与输出订阅
            TerminalSurfaceRegistry.shared.purge(session: owner.panes[idx])
            owner.panes[idx].disconnect()
            owner.panes.remove(at: idx)
        }
        // pane 增删不触发 openTabs didSet → 显式刷新 Shell 索引（含占用清理）
        shellRegistry.sync(from: terminalSessions)
    }

    /// 把命令文本发送到当前激活的终端标签（片段面板用）；无终端标签返回 false
    @discardableResult
    func sendToActiveTerminal(_ text: String) -> Bool {
        guard case .terminal(let session)? = activeTab,
              session.phase == .connected else { return false }
        session.send(Array((text + "\n").utf8))
        return true
    }

    /// 构造监控会话（异步凭据解析，不阻塞 UI）。
    /// 优先复用终端会话已解析好的凭据（避免再次读加密库，
    /// 也避免“终端用本次输入密码连上、监控却拿不到密码”导致永久连接中）。
    func makeMonitorSession(
        _ config: SessionConfig,
        credentials: TerminalSession.Credentials? = nil
    ) async -> MonitorSession {
        let resolved: TerminalSession.Credentials
        if let credentials {
            resolved = credentials
        } else {
            resolved = await resolveCredentials(config, overridePassword: nil)
        }
        return MonitorSession(
            config: config,
            credentials: resolved,
            hostKeyDecider: makeHostKeyDecider(config: config),
            jumpPlan: await resolveJumpPlanAsync(for: config),
            proxyRoute: resolveProxyRoute(for: config)
        )
    }

    /// Phase 8：为运维自动化/部署/巡检构造独立执行目标。
    /// 不打开终端标签、不影响用户交互 PTY；身份校验仍走 Host Key 决策与网关绑定校验。
    func makeOpsExecutionTarget(config: SessionConfig) async -> AIExecutionTarget? {
        guard config.proto == .ssh else { return nil }
        let credentials = await resolveCredentials(config, overridePassword: nil)
        return AIExecutionTarget(
            configID: config.id,
            runtimeSessionID: UUID(),
            connectionInstanceID: UUID(),
            displayName: config.displayName,
            config: config,
            credentials: credentials,
            hostKeyDecider: makeHostKeyDecider(config: config),
            jumpPlan: await resolveJumpPlanAsync(for: config)
        )
    }

    /// 构造端口转发会话（异步凭据解析，不阻塞 UI）
    func makeTunnelSession(_ config: SessionConfig) async -> TunnelSession {
        TunnelSession(
            config: config,
            credentials: await resolveCredentials(config, overridePassword: nil),
            hostKeyDecider: makeHostKeyDecider(config: config),
            jumpPlan: await resolveJumpPlanAsync(for: config),
            proxyRoute: resolveProxyRoute(for: config)
        )
    }

    // MARK: - 调试：环境变量自动连接（TERMFLOW_AUTOCONNECT="host|port|user|password"）

    private var didAutoConnect = false

    func autoConnectForDebugIfRequested() {
        guard !didAutoConnect else { return }
        didAutoConnect = true
        guard let spec = ProcessInfo.processInfo.environment["TERMFLOW_AUTOCONNECT"] else { return }
        // 不打 spec 原文（含密码），只确认通道触发（真机排查观测点）
        NSLog("TermFlow 调试：TERMFLOW_AUTOCONNECT 已触发（段数=%d）", spec.split(separator: "|").count)
        let parts = spec.split(separator: "|").map(String.init)
        guard parts.count >= 4, let port = Int(parts[1]) else {
            NSLog("TermFlow 调试：TERMFLOW_AUTOCONNECT 格式应为 host|port|user|password[|proto]")
            return
        }
        var config = SessionConfig()
        config.host = parts[0]
        config.port = port
        config.username = parts[2]
        config.name = "调试自动连接"
        config.group = "调试"
        config.auth = .password
        // 可选第 5 段：协议（rdp/vnc/ssh…）——RDP 走探针/证书/askpass 全链路（真机排查用）
        if parts.count >= 5, let proto = SessionProtocol(rawValue: parts[4]) {
            config.proto = proto
            if proto.defaultPort == port { config.port = port } else if port == 0, let def = proto.defaultPort {
                config.port = def
            }
        }
        // 注意：调试通道不落库（debug 裸二进制与打包版共享 ~/…/TermFlow/termflow.sqlite，
        // upsert 会污染用户真实会话列表）——凭据写 SecretStore（debug 进程 UserDefaults
        // 域与打包版相互独立，不触用户域）
        try? secretVault.save(parts[3], account: sessionAccount(config.id))
        connect(config)
    }

    // MARK: - 会话库操作（侧栏调用）

    func createSession() {
        // v0.28.14：连接默认值——设置「连接」页（SSH 建连超时 / VNC 画质）
        // 预填新会话初始值；编辑器内仍可单独调整（applyProtocolChange 只换协议与端口，
        // 不重置 protoSettings，预置值可安全存活），已有会话不受影响。
        // RDP 分辨率/缩放由连接后的「显示」面板与全局设置接管，不再在会话里预填。
        var config = SessionConfig()
        let settings = TerminalSettings.shared
        config.connectTimeoutSeconds = settings.sshConnectTimeoutSeconds
        config.protoSettings.quality = settings.vncDefaultQuality
        activeSheet = .editor(SessionEditorModel(config: config, isNew: true))
    }

    func editSession(_ config: SessionConfig) {
        activeSheet = .editor(SessionEditorModel(config: config, isNew: false))
    }

    /// 编辑器"保存并连接"
    func saveAndConnect(_ model: SessionEditorModel) {
        let saved = model.save(store: store, vault: secretVault, keychain: keychain)
        activeSheet = nil
        connect(saved)
    }

    /// 编辑器"保存"
    func saveEditor(_ model: SessionEditorModel) {
        model.save(store: store, vault: secretVault, keychain: keychain)
        activeSheet = nil
    }
}

extension OpenTab {
    @MainActor
    var isEnded: Bool {
        switch self {
        case .terminal(let s): return s.isEnded
        case .files(let s): return s.isEnded
        case .rdp(let s): return s.isTerminalState   // 断开/失败为终态（快照不再恢复）
        case .vnc(let model):
            switch model.phase {
            case .disconnected, .failed: return true
            case .connecting, .connected: return false
            }
        case .telnet(let s):
            if case .closed = s.phase { return true }
            if case .failed = s.phase { return true }
            return false
        case .serial(let s):
            if case .closed = s.phase { return true }
            if case .failed = s.phase { return true }
            return false
        }
    }

    /// 真实在线（connected 态）——恢复态标签（idle 未连接）不得显示为已连接
    @MainActor
    var isConnected: Bool {
        switch self {
        case .terminal(let s): return s.phase == .connected
        case .files(let s): return s.phase == .connected
        case .rdp(let s): return s.phase == .connected
        case .vnc(let model): return model.phase == .connected
        case .telnet(let s):
            if case .connected = s.phase { return true }
            return false
        case .serial(let s):
            if case .connected = s.phase { return true }
            return false
        }
    }
}
