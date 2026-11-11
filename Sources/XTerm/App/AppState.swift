import SwiftUI
import Combine

/// 打开的标签：终端 or 文件管理 or RDP 远程桌面（Phase 2 原生）
enum OpenTab: Identifiable {
    case terminal(TerminalSession)
    case files(SFTPSession)
    case rdp(RDPNativeSession)

    var id: UUID {
        switch self {
        case .terminal(let s): return s.id
        case .files(let s): return s.id
        case .rdp(let s): return s.id
        }
    }

    @MainActor
    var title: String {
        switch self {
        case .terminal(let s): return s.title
        case .files(let s): return "文件 · \(s.config.displayName)"
        case .rdp(let s): return "远程桌面 · \(s.config.displayName)"
        }
    }

    var configID: UUID {
        switch self {
        case .terminal(let s): return s.config.id
        case .files(let s): return s.config.id
        case .rdp(let s): return s.config.id
        }
    }

    /// RDP Tab 的图标（一级标签行；终端/文件用默认图）
    var systemImage: String? {
        if case .rdp = self { return "rectangle.on.rectangle" }
        return nil
    }
}

/// App 全局状态
@MainActor
final class AppState: ObservableObject {

    let store: SessionStore
    let knownHosts: KnownHostsStore
    /// 自管加密凭据库（v0.18.0：替代每条密码一个钥匙串条目；测试可注入隔离实例）
    let secretVault: SecretVault

    @Published var openTabs: [OpenTab] = [] { didSet { saveWorkspaceSnapshot() } }
    @Published var activeTabID: UUID? { didSet { saveWorkspaceSnapshot() } }

    /// RDP 拖出独立窗口会话登记（Phase 4）：从 openTabs 移除的运行时 RDP 会话
    /// 引擎不销毁，由 RDPStandaloneWindow 接管（移动语义——单渲染路径，避免
    /// 双视图抢占 engine.onFrameReady）。窗口关闭时 close+移除；不持久化
    ///（与 RDP Tab 快照语义一致：远程会话不自动重连）。
    @Published var rdpDetachedSessions: [UUID: RDPNativeSession] = [:]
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
         secretVault: SecretVault = SecretStore.shared) {
        self.store = store
        self.knownHosts = knownHosts
        self.secretVault = secretVault
        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.shutdownForTermination() }
        }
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

    /// 从侧栏发起连接：按协议分派（SSH 走标签页终端；Telnet/串口/VNC/RDP 走独立会话窗口）
    func connect(_ config: SessionConfig) {
        switch config.proto {
        case .ssh:
            Task { await connectFlow(config, intent: .terminal, overridePassword: nil) }
        case .telnet:
            Task { await openTelnetWindow(config) }
        case .serial:
            openSerialWindow(config)
        case .vnc:
            Task { await openVNCWindow(config) }
        case .rdp:
            Task { await openRDPWindow(config) }
        }
    }

    // MARK: - 非 SSH 会话窗口（v0.26.0）

    /// Telnet / 串口会话窗口（按配置 id 复用；重复双击只前置）
    private var rawSessionWindows: [UUID: RawSessionWindowController] = [:]

    private func openTelnetWindow(_ config: SessionConfig) async {
        if let existing = rawSessionWindows[config.id] {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let password = await secretVault.readSecretAsync(account: sessionAccount(config.id))
        let session = TelnetSession(config: config, password: password)
        let controller = RawSessionWindowController(title: config.displayName) {
            RawTerminalHostView(session: session)
        } onClose: { [weak self] in
            self?.rawSessionWindows[config.id] = nil
        }
        rawSessionWindows[config.id] = controller
        session.start()
    }

    private func openSerialWindow(_ config: SessionConfig) {
        if let existing = rawSessionWindows[config.id] {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        let session = SerialSession(config: config)
        let controller = RawSessionWindowController(title: config.displayName) {
            RawTerminalHostView(session: session)
        } onClose: { [weak self] in
            self?.rawSessionWindows[config.id] = nil
        }
        rawSessionWindows[config.id] = controller
        session.start()
    }

    /// VNC 会话窗口（v0.26.0，RoyalVNCKit / RFB）
    private var vncWindows: [UUID: VNCWindowController] = [:]
    /// RDP 外部进程（FreeRDP SDL 客户端，独立窗口）
    private var rdpLaunchers: [UUID: RDPLauncher] = [:]
    /// RDP 原生认证窗口（v0.28.12 P1：按会话隔离；与 rdpLaunchers 同键）
    private var rdpAuthWindows: [UUID: RDPAuthenticationWindow] = [:]
    /// RDP 证书确认窗口（v0.28.13 P2：探针收割证书后由用户决策信任，需求 §3.5）
    private var rdpCertWindows: [UUID: RDPCertificateWindow] = [:]
    /// RDP 探针进程（P2：+auth-only 凭据验证 + 证书收割；与真实会话分离管理）
    private var rdpProbeLaunchers: [UUID: RDPLauncher] = [:]
    /// 探针在飞标记：防止探针期间重复点击连接造成双连
    private var rdpConnectInFlight: Set<UUID> = []
    /// RDP 服务器证书信任库（P2：host:port → SHA256 指纹；真实会话钉死用）
    private let rdpCertTrustStore = RDPCertificateTrustStore()

    private func openVNCWindow(_ config: SessionConfig) async {
        if let existing = vncWindows[config.id] {
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        var password = await secretVault.readSecretAsync(account: sessionAccount(config.id)) ?? ""
        if password.isEmpty {
            guard let typed = SessionPasswordPrompt.ask(
                title: "VNC 认证",
                message: "请输入 \(config.host) 的 VNC 密码",
                confirmTitle: "连接"
            ) else { return }
            password = typed
            if !typed.isEmpty {
                try? await secretVault.saveAsync(typed, account: sessionAccount(config.id))
            }
        }
        let model = VNCWindowModel(config: config, password: password)
        let controller = VNCWindowController(model: model) { [weak self] in
            self?.vncWindows[config.id] = nil
        }
        vncWindows[config.id] = controller
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
    }

    private func openRDPWindow(_ config: SessionConfig) async {
        guard RDPLauncher.isEngineAvailable else {
            RDPLauncher.presentMissingEngineAlert(host: config.host)
            return
        }
        if let running = rdpLaunchers[config.id], running.isRunning {
            return
        }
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
        // 探针在飞（双击防护）：等本次流程出结果
        if rdpConnectInFlight.contains(config.id) { return }

        // v0.28.10 P0：RDP 凭据读写经统一抽象（CredentialStoring → 当前 SecretVault 实现）
        let credentials: CredentialStoring = secretVault
        let saved = await credentials.readCredential(sessionID: config.id) ?? ""

        if RDPLauncher.isLegacyModeEnabled {
            // P2 回退开关（TERMFLOW_RDP_LEGACY=1）：严格 P0/P1 行为——无探针、无证书卡，
            // 直接拉起真实会话（/cert:tofu + 纯 stdin）
            if saved.isEmpty {
                presentRDPAuthentication(config: config, initialOutcome: nil)
            } else {
                rdpLaunchRealSession(config, password: saved, pinnedFingerprintSHA256: nil)
            }
            return
        }

        if saved.isEmpty || config.username.isEmpty {
            // 无凭据/无用户名：弹 TermFlow 原生认证卡（探针需用户名 + settings 密码）
            presentRDPAuthentication(config: config, initialOutcome: nil)
        } else {
            // P2：已存凭据也先探针——凭据确定性验证 + 证书变更检测（成功判定事件化的
            // 基石：验证通过才拉起真实会话，不再依赖 P1 的 10s 启发式）
            rdpConnectInFlight.insert(config.id)
            await rdpProbeAndConnect(config, password: saved, hasAuthCard: false)
        }
    }

    // MARK: RDP 原生认证编排（P1 布局 → P2 探针事件化）

    /// 探针验证凭据 → 证书判定 → 真启动。失败按来源回卡/弹卡；取消静默。
    private func rdpProbeAndConnect(_ config: SessionConfig, password: String, hasAuthCard: Bool) async {
        defer { rdpConnectInFlight.remove(config.id) }
        let probe = RDPLauncher(config: config)
        rdpProbeLaunchers[config.id] = probe
        defer { rdpProbeLaunchers[config.id] = nil }
        let result = await probe.runProbe(password: password)

        switch result.outcome {
        case .exitedCleanly:
            // 凭据验证通过（auth-only 确定性退出码 + stderr 无错误标记）→ 证书判定
            guard let pem = result.harvestedPEM,
                  let cert = RDPServerCertificate(pemData: pem) else {
                // 无 PEM = 证书经系统信任链验证通过（tls.c:1881，未写 store）→ 直连
                rdpLaunchRealSession(config, password: password, pinnedFingerprintSHA256: nil)
                return
            }
            let port = config.port == 0 ? 3389 : config.port
            let record = rdpCertTrustStore.trusted(host: config.host, port: port)
            if let record, record.fingerprintSHA256 == cert.fingerprintSHA256 {
                // 已信任且指纹一致 → 静默直连（指纹钉死）
                rdpLaunchRealSession(config, password: password,
                                     pinnedFingerprintSHA256: cert.fingerprintSHA256)
            } else if let record {
                // §3.5：已信任证书变化不得自动放行——变更警告卡（认证卡让位）
                rdpAuthWindows[config.id]?.dismiss()
                presentRDPCertificateCard(config, cert: cert, hasAuthCard: hasAuthCard,
                                          mode: .changed(oldFingerprint: record.fingerprintSHA256),
                                          password: password)
            } else {
                // 首次遇到：信任确认卡（认证卡让位）
                rdpAuthWindows[config.id]?.dismiss()
                presentRDPCertificateCard(config, cert: cert, hasAuthCard: hasAuthCard,
                                          mode: .firstUse, password: password)
            }
        case .credentialsRejected, .securityNegotiationFailed, .connectFailed:
            // 失败上卡：在屏原卡回错误，否则新弹（覆盖已存凭据直连/提交重试两路）
            rdpPresentFailure(config, outcome: result.outcome)
        case .cancelled:
            break   // 用户取消（关卡/杀探针）：不再回弹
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

    /// 拉起真实会话并挂失败回执路由（P2：探针验证后调用；askpass 通道随进程创建）。
    /// Phase 2（v0.28.18）：默认走**原生 Tab 渲染**（TERMFLOW_RDP_NATIVE=0 回退旧
    /// sdl-freerdp 子进程路径）——探针/证书/凭据编排零改动，仅真连落点分流。
    private func rdpLaunchRealSession(_ config: SessionConfig,
                                      password: String,
                                      pinnedFingerprintSHA256: String?) {
        if RDPNativeBridge.isNativeEnabled {
            let domain = config.protoSettings.domain.isEmpty ? nil : config.protoSettings.domain
            if let error = RDPNativeBridge.openNativeTab(
                appState: self, config: config, username: config.username,
                domain: domain, password: password, fingerprint: pinnedFingerprintSHA256) {
                // 引擎启动即失败（创建/线程）：上屏错误（原生 Tab 卡内展示失败态）
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "RDP 原生连接启动失败"
                alert.informativeText = error
                alert.addButton(withTitle: "好")
                alert.runModal()
            } else {
                rdpAuthWindows[config.id]?.closeAsSuccess()
            }
            return
        }
        let launcher = RDPLauncher(config: config)
        launcher.onOutcome = { [weak self] outcome in
            guard let self, outcome != .exitedCleanly, outcome != .cancelled else { return }
            self.rdpPresentFailure(config, outcome: outcome)
        }
        if let error = launcher.launch(password: password,
                                        mode: .session(pinnedFingerprintSHA256: pinnedFingerprintSHA256)) {
            // 认证卡在屏时错误上卡（如引擎启动失败），否则 NSAlert 兜底
            if let authWindow = rdpAuthWindows[config.id], !authWindow.isClosed {
                authWindow.presentFailure(.connectFailed)
                authWindow.show()
            } else {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "RDP 启动失败"
                alert.informativeText = error
                alert.addButton(withTitle: "好")
                alert.runModal()
            }
            return
        }
        rdpLaunchers[config.id] = launcher
        // P2：askpass 第 2+ 次请求 → 原生重认证卡（上游门闩限制见 P2 报告；
        // 机制就绪，上游放开即生效）
        launcher.askpassServer?.onReauthRequest = { [weak self] prompt in
            guard let self else { return .deny }
            return await self.rdpServeReauthRequest(sessionID: config.id, prompt: prompt)
        }
        // P2 事件化成功判定：探针已确定性验证凭据，真实会话已拉起 → 关卡退场
        //（P1 的 10s 无失败启发式已移除）
        rdpAuthWindows[config.id]?.closeAsSuccess()
    }

    /// askpass 第 2+ 次凭据请求：呈原生重认证卡（区分网关/主机目标），
    /// 提交 → 应答密码；取消 → 应答 DENY（进程认证失败退出）
    private func rdpServeReauthRequest(sessionID: UUID, prompt: String) async -> RDPAskpassDecision {
        guard let launcher = rdpLaunchers[sessionID] else { return .deny }
        let config = launcher.config
        let target = RDPAskpassProtocol.target(from: prompt)
        return await withCheckedContinuation { (cont: CheckedContinuation<RDPAskpassDecision, Never>) in
            rdpAuthWindows[sessionID]?.dismiss()
            let window = RDPAuthenticationWindow(
                config: config,
                savedCredentialExists: false,
                reauthTarget: target.isEmpty ? prompt : target,
                onSubmitRequest: { [weak self] _, _, password, _ in
                    cont.resume(returning: .password(password))
                    self?.rdpAuthWindows[sessionID]?.dismiss()
                },
                onCancelRequest: {
                    cont.resume(returning: .deny)   // 窗口自行走取消关闭路径
                },
                onClosed: { [weak self] in
                    self?.rdpAuthWindows[sessionID] = nil
                }
            )
            rdpAuthWindows[sessionID] = window
            window.show()
        }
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
                // 不信任/中止：探针已退出、真实会话未拉起——无进程需清理；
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
            savedCredentialExists: credentials.hasCredential(sessionID: config.id),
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

    /// 认证卡提交：写回用户名/域（非机密配置项）→ 按勾选保存/删除凭据 → 探针流程
    ///（P2：提交后先探针验证，验证通过才拉起真实会话；回退开关则直连）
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
                try? await credentials.saveCredential(password, sessionID: config.id)
            }
        } else {
            // 未勾选：不得擅自保留旧凭据（需求 3.2）——删除已存，下次连接重新询问
            credentials.deleteCredential(sessionID: config.id)
        }

        if RDPLauncher.isLegacyModeEnabled {
            // 回退开关：直连（P0/P1 行为）
            rdpLaunchRealSession(config, password: password, pinnedFingerprintSHA256: nil)
            return
        }
        rdpConnectInFlight.insert(config.id)
        Task { @MainActor in
            await self.rdpProbeAndConnect(config, password: password, hasAuthCard: true)
        }
    }

    /// 认证卡取消（按钮/Esc/红绿灯）：终止探针/真实会话进程（探针被杀 → 探针流程
    /// 静默终止不回弹；子进程被 SIGTERM，onOutcome 分类为 cancelled 不回弹）
    private func rdpHandleAuthenticationCancel(configID: UUID) {
        if let probe = rdpProbeLaunchers[configID], probe.isRunning {
            probe.terminate()
        }
        if let launcher = rdpLaunchers[configID], launcher.isRunning {
            launcher.terminate()
        }
    }

    /// 打开文件管理（SFTP）
    func openFileBrowser(_ config: SessionConfig) {
        Task { await connectFlow(config, intent: .files, overridePassword: nil) }
    }

    /// 恢复标签点击"连接"：占位标签原位替换为真实会话（凭据此时才解析，避免启动时触碰加密库）
    /// 分屏 pane 数随占位会话带入，重连时统一重建（凭据一次解析复用）
    func startRestoredTerminal(_ restored: TerminalSession) {
        Task { await connectFlow(restored.config, intent: .terminal, overridePassword: nil,
                                 replaceID: restored.id, paneCount: min(restored.panes.count, 3)) }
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
            jumpPlan: terminal.jumpPlan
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
            jumpPlan: jumpPlan
        )
        sidebarFileSessions[configID] = session
        session.connect()
        return session
    }

    /// 配置被删除时联动关闭侧栏文件会话
    func closeSidebarFiles(configID: UUID) {
        sidebarFileSessions[configID]?.disconnect()
        sidebarFileSessions[configID] = nil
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
                    NSLog("XTerm：密码写入加密库失败（账号 session:%@）：%@",
                          config.id.uuidString, String(describing: error))
                }
            }
            // 未保存（不勾选 / 写入失败）→ 本次用刚输入的密码直连，不依赖加密库
            let override = savedToVault ? nil : password
            await connectFlow(config, intent: intent, overridePassword: override)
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
                insertIndex = at
                openTabs.remove(at: at)
            }
        }
        if intent == .terminal, replaceID == nil, activateExistingTerminal(of: config) { return }

        if overridePassword == nil {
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
        if isEmptyRequiredCredential(config, credentials) {
            // 加密库读取失败 → 转手动输入而不是拿空密码硬连
            activeSheet = .credentials(CredentialPromptModel(config: config, intent: intent, kind: credentialKind(for: config)))
            return
        }
        let jumpPlan = await resolveJumpPlanAsync(for: config)

        switch intent {
        case .terminal:
            let session = installTerminal(config, credentials: credentials, restored: false, insertAt: insertIndex, jumpPlan: jumpPlan)
            attachPanes(to: session, count: paneCount, credentials: credentials, jumpPlan: jumpPlan)
            if showProgress { beginConnectFlow(for: session) }
            session.start()
        case .files:
            installFileBrowser(config, credentials: credentials, restored: false, insertAt: insertIndex, jumpPlan: jumpPlan).connect()
        }
    }

    /// 批量连接（v0.28.2：中央服务器表格多选后发起）——逐台连接不逐个弹过程窗，
    /// 凭据缺失/首连 TOFU 仍按各自 sheet 流程处理
    func connectBatch(_ configs: [SessionConfig]) {
        for config in configs {
            switch config.proto {
            case .ssh:
                Task { await connectFlow(config, intent: .terminal, overridePassword: nil, showProgress: false) }
            default:
                connect(config)
            }
        }
    }

    /// 主机规格回写（v0.28.2：MonitorSession 采集 → SessionStore，表格缓存展示；
    /// v0.28.5：osName 同步回写——表格名称列 OS 图标数据源）
    func updateSessionHostSpec(configID: UUID, cpuCores: Int, memTotalBytes: UInt64, osName: String?) {
        store.updateHostSpec(id: configID, cpuCores: cpuCores, memTotalBytes: memTotalBytes, osName: osName)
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
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    /// 给终端标签附加分屏 pane 并启动（重连/分屏共用；凭据与跳板计划复用主会话已解析的）
    private func attachPanes(to session: TerminalSession, count: Int,
                             credentials: TerminalSession.Credentials, jumpPlan: SSHJumpPlan) {
        guard count > 0 else { return }
        for _ in 0..<min(count, 3) {
            let pane = TerminalSession(
                config: session.config,
                credentials: credentials,
                hostKeyDecider: makeHostKeyDecider(config: session.config),
                jumpPlan: jumpPlan
            )
            forwardPhaseChanges(of: pane)
            session.panes.append(pane)
            pane.start()
        }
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
                                 jumpPlan: SSHJumpPlan = .direct) -> TerminalSession {
        let session = TerminalSession(config: config, credentials: credentials, hostKeyDecider: makeHostKeyDecider(config: config), jumpPlan: jumpPlan)
        session.isRestored = restored
        forwardPhaseChanges(of: session)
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
                                    jumpPlan: SSHJumpPlan = .direct) -> SFTPSession {
        let session = SFTPSession(config: config, credentials: credentials, hostKeyDecider: makeHostKeyDecider(config: config), jumpPlan: jumpPlan)
        session.isRestored = restored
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
                                       jumpPlan: resolveJumpPlanSync(for: config))
        if restored {
            // 恢复的分屏 pane：占位态不连接，点击"连接"时与主会话一起重建
            for _ in 0..<min(restoredPaneCount, 3) {
                let pane = TerminalSession(
                    config: config,
                    credentials: placeholderCredentials(for: config),
                    hostKeyDecider: makeHostKeyDecider(config: config)
                )
                pane.isRestored = true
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
                                          jumpPlan: resolveJumpPlanSync(for: config))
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
            s.disconnect()
            // 该配置已无其他终端标签 → 一并释放侧栏文件会话，避免连接泄漏
            let stillUsed = openTabs.contains { $0.id != tab.id && $0.configID == s.config.id }
            if !stillUsed { closeSidebarFiles(configID: s.config.id) }
        case .files(let s): s.disconnect()
        case .rdp(let s): s.close()   // 引擎优雅断开（RDP 线程收尾后自动销毁）
        }
        if activeTabID == tab.id {
            activeTabID = openTabs.last(where: { $0.id != tab.id })?.id
        }
        openTabs.removeAll { $0.id == tab.id }
    }

    func closeTab(id: UUID) {
        guard let tab = openTabs.first(where: { $0.id == id }) else { return }
        close(tab)
    }

    // MARK: - RDP 窗口宿主切换（Phase 4 移动语义；v0.28.39 双向）

    /// RDP Tab → 独立窗口：从 openTabs 移除但不断开引擎（视图层随后调
    /// openWindow(id: "rdp-window", value: session.id) 打开窗口）。
    /// 引擎与帧通道由独立窗口的 RDPWorkspaceView 接管——单渲染路径不变。
    func detachRDPSession(_ session: RDPNativeSession) {
        guard !session.isDetached else { return }
        session.isDetached = true  // RDPWorkspaceView.onDisappear 兑底不 close
        if let idx = openTabs.firstIndex(where: { $0.id == session.id }) {
            session.detachedTabIndex = idx
        }
        if activeTabID == session.id {
            activeTabID = openTabs.last(where: { $0.id != session.id })?.id
        }
        openTabs.removeAll { $0.id == session.id }
        rdpDetachedSessions[session.id] = session
    }

    /// 独立窗口 → 工作区：把同一会话按原标签位置插回 openTabs（不重连、
    /// 不重建引擎——画面/DPI/分辨率/剪贴板状态全部保留）。
    /// 若原位置越界（期间关闭过其他标签），插到末尾。
    func attachRDPSessionToWorkspace(_ session: RDPNativeSession) {
        guard session.isDetached else { return }
        session.isDetached = false
        rdpDetachedSessions.removeValue(forKey: session.id)
        // 同一会话只能有一个视图宿主：若独立窗口还在，先收起（否则双视图争帧通道）
        if let close = detachedWindowClosers.removeValue(forKey: session.id) {
            close()
        }
        if !openTabs.contains(where: { $0.id == session.id }) {
            let idx = min(max(0, session.detachedTabIndex ?? openTabs.count), openTabs.count)
            openTabs.insert(.rdp(session), at: idx)
        }
        session.detachedTabIndex = nil
        activeTabID = session.id
        // 回到前台让用户看到归还后的标签；测试进程可能没有 NSApplication（NSApp=nil）
        if let app = NSApp {
            app.activate(ignoringOtherApps: true)
        }
    }

    /// 独立窗口关闭句柄（v0.28.39）：会话返回工作区/终止时收起对应 SwiftUI 窗口。
    private var detachedWindowClosers: [UUID: () -> Void] = [:]

    func registerDetachedWindow(sessionID: UUID, close: @escaping () -> Void) {
        detachedWindowClosers[sessionID] = close
    }

    func unregisterDetachedWindow(sessionID: UUID) {
        detachedWindowClosers.removeValue(forKey: sessionID)
    }

    /// 独立窗口关闭（真正断开）：断开引擎 + 移除登记（RDPStandaloneWindow 调）。
    /// 同时清 isDetached——否则窗口 onDisappear 会把这个已断开会话「归还工作区」，
    /// 留下一个死标签（v0.28.39）。
    func closeDetachedRDPSession(_ session: RDPNativeSession) {
        session.close()
        session.isDetached = false
        rdpDetachedSessions.removeValue(forKey: session.id)
        session.detachedTabIndex = nil
        detachedWindowClosers.removeValue(forKey: session.id)
    }

    // MARK: - 退出收尾（v0.28.39）

    /// App 正在退出：独立窗口/工作区视图的 onDisappear 不得把会话「归还工作区」，
    /// 由 shutdownForTermination 统一断开（保证 RDP 线程 join、不留后台线程）。
    private(set) var isTerminating = false

    /// 退出收尾：断开全部 RDP 引擎（独立窗口 + 工作区标签），清空登记。
    /// 幂等；仅由 willTerminate 通知调用。
    func shutdownForTermination() {
        guard !isTerminating else { return }
        isTerminating = true
        for session in rdpDetachedSessions.values {
            session.close()
        }
        rdpDetachedSessions.removeAll()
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
                hostKeyDecider: makeHostKeyDecider(config: bastion)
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
                hostKeyDecider: makeHostKeyDecider(config: bastion)
            )
        }
        return .via(hops)
    }

    /// 编辑器过滤：candidate 能否作为 target 的跳板（排除自身 + 经 candidate 链路回到 target 的环）
    func canJump(via candidate: SessionConfig, to target: SessionConfig) -> Bool {
        SSHHopChain.canJump(via: candidate, to: target, allSessions: store.sessions)
    }

    /// 广播模式：开启后终端输入同步发送到所有已连接的终端标签
    @Published var broadcastEnabled = false

    /// 广播：把输入字节发送到除 source 外所有已连接的终端（含各标签的分屏 pane）
    func broadcast(_ data: [UInt8], excluding source: UUID?) {
        var targets: [TerminalSession] = []
        for tab in openTabs {
            guard case .terminal(let session) = tab else { continue }
            targets.append(session)
            targets.append(contentsOf: session.panes)
        }
        for session in targets
        where session.id != source && session.phase == .connected {
            session.send(data)
        }
    }

    /// 当前激活终端标签添加分屏（同一配置新开连接，最多 3 个附加格）
    /// 返回 false = 当前标签不是终端 / 已达上限
    @discardableResult
    func splitActiveTerminal() -> Bool {
        guard case .terminal(let session)? = activeTab,
              session.panes.count < 3,
              !session.isEnded else { return false }
        let pane = TerminalSession(
            config: session.config,
            credentials: session.credentials,
            hostKeyDecider: makeHostKeyDecider(config: session.config),
            jumpPlan: session.jumpPlan
        )
        session.panes.append(pane)
        pane.start()
        return true
    }

    /// 给指定终端会话添加分屏 pane（Phase 3 工作台二级标签"+"入口；作用于指定会话而非激活标签）
    /// 仅已连接会话可分屏（恢复占位/失败会话先重连）；凭据与跳板计划复用主会话已解析的
    @discardableResult
    func splitTerminal(_ session: TerminalSession) -> Bool {
        guard session.phase == .connected,
              session.panes.count < 3 else { return false }
        let pane = TerminalSession(
            config: session.config,
            credentials: session.credentials,
            hostKeyDecider: makeHostKeyDecider(config: session.config),
            jumpPlan: session.jumpPlan
        )
        session.panes.append(pane)
        pane.start()
        return true
    }

    /// 关闭指定分屏 pane（关闭整个标签走 close(tab:)）
    func closePane(of owner: TerminalSession, paneID: UUID) {
        if let idx = owner.panes.firstIndex(where: { $0.id == paneID }) {
            owner.panes[idx].disconnect()
            owner.panes.remove(at: idx)
        }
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
            jumpPlan: await resolveJumpPlanAsync(for: config)
        )
    }

    /// 构造端口转发会话（异步凭据解析，不阻塞 UI）
    func makeTunnelSession(_ config: SessionConfig) async -> TunnelSession {
        TunnelSession(
            config: config,
            credentials: await resolveCredentials(config, overridePassword: nil),
            hostKeyDecider: makeHostKeyDecider(config: config),
            jumpPlan: await resolveJumpPlanAsync(for: config)
        )
    }

    // MARK: - 调试：环境变量自动连接（XTERM_AUTOCONNECT="host|port|user|password"）

    private var didAutoConnect = false

    func autoConnectForDebugIfRequested() {
        guard !didAutoConnect else { return }
        didAutoConnect = true
        guard let spec = ProcessInfo.processInfo.environment["XTERM_AUTOCONNECT"] else { return }
        // 不打 spec 原文（含密码），只确认通道触发（真机排查观测点）
        NSLog("XTerm 调试：XTERM_AUTOCONNECT 已触发（段数=%d）", spec.split(separator: "|").count)
        let parts = spec.split(separator: "|").map(String.init)
        guard parts.count >= 4, let port = Int(parts[1]) else {
            NSLog("XTerm 调试：XTERM_AUTOCONNECT 格式应为 host|port|user|password[|proto]")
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
        // 注意：调试通道不落库（debug 裸二进制与打包版共享 ~/…/XTerm/xterm.sqlite，
        // upsert 会污染用户真实会话列表）——凭据写 SecretStore（debug 进程 UserDefaults
        // 域与打包版相互独立，不触用户域）
        try? secretVault.save(parts[3], account: sessionAccount(config.id))
        connect(config)
    }

    // MARK: - 会话库操作（侧栏调用）

    func createSession() {
        // v0.28.14：连接默认值——设置「连接」页（SSH 建连超时 / RDP 分辨率 / VNC 画质）
        // 预填新会话初始值；编辑器内仍可单独调整（applyProtocolChange 只换协议与端口，
        // 不重置 protoSettings，预置值可安全存活），已有会话不受影响
        var config = SessionConfig()
        let settings = TerminalSettings.shared
        config.connectTimeoutSeconds = settings.sshConnectTimeoutSeconds
        config.protoSettings.resolution = settings.rdpDefaultResolution
        config.protoSettings.quality = settings.vncDefaultQuality
        activeSheet = .editor(SessionEditorModel(config: config, isNew: true))
    }

    func editSession(_ config: SessionConfig) {
        activeSheet = .editor(SessionEditorModel(config: config, isNew: false))
    }

    /// 编辑器"保存并连接"
    func saveAndConnect(_ model: SessionEditorModel) {
        let saved = model.save(store: store, vault: secretVault)
        activeSheet = nil
        connect(saved)
    }

    /// 编辑器"保存"
    func saveEditor(_ model: SessionEditorModel) {
        model.save(store: store, vault: secretVault)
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
        }
    }

    /// 真实在线（connected 态）——恢复态标签（idle 未连接）不得显示为已连接
    @MainActor
    var isConnected: Bool {
        switch self {
        case .terminal(let s): return s.phase == .connected
        case .files(let s): return s.phase == .connected
        case .rdp(let s): return s.phase == .connected
        }
    }
}
