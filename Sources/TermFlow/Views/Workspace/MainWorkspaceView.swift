import SwiftUI
import AppKit

// MARK: - TermFlow 主工作台（V2.0 §2 三栏布局）
// 结构：GlobalNavigationRail（左）+ 面板行 + RightSidebarRail（右）
// v0.28.93：顶部浮层工具条（面板折叠/搜索按钮）已移除，面板直接贴窗口上沿
// 布局状态：WorkspaceContextModel（宽度/可见性持久化）；红绿灯融合沿用 v0.7.1 titleBarReserve
// Phase 2：连接/片段面板接真实 SQLite 库
// Phase 3（v0.10.0）：真实终端会话接入中央区/监控/底栏/文件栏（OSC 7）；
//         appState（v0.7 会话编排层）经依赖注入进入工作台
// v0.28.9：底部全局状态条与快捷命令栏移除（用户反馈不需要）；传输入口改左
//         导航栏「传输」按钮 → 传输中心浮层；右栏拖拽方向修正（向右拖=缩小）

struct MainWorkspaceView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var sessionStore: SessionStore
    @ObservedObject var snippetStore: SnippetStore
    var onNewSession: () -> Void
    var onEditSession: (SessionConfig) -> Void

    @StateObject private var context = WorkspaceContextModel()
    @StateObject private var settings = TerminalSettings.shared
    /// Phase B（B1-B1）：快捷命令面板的统一查询数据通路。
    /// 由工作台持有（而非面板内部），面板反复打开 / 关闭时不重建索引。
    @StateObject private var quickCommandModel = QuickCommandPanelModel()
    // v0.28.0：概览已移除；会话成为主入口（左栏分组树 + 中央服务器列表）
    @State private var railSelection: RailItem = {
#if DEBUG
        // 调试：TERMFLOW_RAIL_SELECTION=logs|notes… 指定初始工作台（截图/崩溃复现用）
        if let raw = ProcessInfo.processInfo.environment["TERMFLOW_RAIL_SELECTION"],
           let item = RailItem(rawValue: raw) {
            return item
        }
#endif
        return .connections
    }()
    /// 完整命令面板（⌘⇧P）
    @State private var showCommandPalette = false
    /// ⌘K 全局快捷命令面板：所有工作区共用同一状态与语义
    @State private var showQuickCommandPanel = false
    /// 传输中心浮层（左导航栏「传输」按钮触发；直接展示完整任务列表）
    @State private var showTransferCenter = false
    /// v0.28.58：广播文件向导（左下角功能菜单触发）
    @State private var showFileBroadcast = false
    /// 文件页右键「广播此文件夹」：远程来源（sheet 展示广播向导）
    @State private var remoteBroadcastSource: RemoteBroadcastSource?
    /// 最近一次窗口内容宽度（空间保护重算用）
    @State private var lastWorkspaceWidth: CGFloat = 0
    /// 右侧面板因窗口过窄无法展开时的浮层提示
    @State private var sidebarBlockedHint: String?
    @State private var sidebarHintDismissTask: Task<Void, Never>?
    /// RDP 沉浸全屏：隐藏左右导航栏、左右侧栏与会话标签行，只留远端画面；退出后恢复。
    /// 只影响本次全屏，不改变用户持久化的面板可见性。
    @State private var rdpFullscreenActive = false
    @State private var rdpFullscreenRestore: (left: Bool, right: Bool,
                                              page: RightSidebarPage)?
    /// 本窗口的 Workspace 身份（TF-WORKSPACE-MULTISESSION Phase 1；窗口生命周期内稳定）
    @State private var workspaceID = UUID()
    /// 本窗口的广播状态机（TF-CODE-QUALITY Phase 1：广播按 Workspace 隔离——
    /// 每窗口一份实例，注册进 AppState 供输入路由；窗口关闭时注销）
    @StateObject private var broadcast = BroadcastManager()
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        // v0.28.93：撤掉顶部浮层工具条（面板折叠按钮 + 搜索按钮），面板直接顶到窗口上沿，
        // 不再让出 34pt 空白带——折叠改由导航栏点击切换，搜索移到右栏导航栏「监控」上方。
        HStack(spacing: 0) {
            if !rdpFullscreenActive {
                GlobalNavigationRail(selection: $railSelection, context: context,
                                 leftPanelVisible: context.layout.leftPanelVisible,
                                 onToggleLeftPanel: { context.toggleLeftPanel() },
                                 showsTransfers: $showTransferCenter,
                                 activeTransferCount: activeTransferCount,
                                 filesEnabled: !isRemoteDesktopActive,
                                 broadcastEnabled: broadcast.isEnabled,
                                 broadcastTargetCount: broadcast.targetCount,
                                 onToggleBroadcast: { broadcast.toggleBroadcastInput() },
                                 isDarkAppearance: isDarkAppearance,
                                 onToggleAppearance: {
                                     settings.appearance = isDarkAppearance ? "light" : "dark"
                                 },
                                 onOpenFileBroadcast: {
                                     // 等功能菜单 popover 收拢后再弹 sheet，避免同帧冲突
                                     DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                         showFileBroadcast = true
                                     }
                                 })
            }

            panesRow
        }
        .frame(maxHeight: .infinity)
        .background(
            GeometryReader { geo in
                Color.clear
                    .onAppear { updateSpaceProtection(windowWidth: geo.size.width) }
                    .onChange(of: geo.size.width) { _, width in
                        updateSpaceProtection(windowWidth: width)
                    }
            }
        )
        // v0.28.132：传输中心改由导航栏「传输」按钮上的系统 Popover 承载
        // （与功能菜单同一机制：向右弹出、带指向箭头与系统展开动画），此处不再自绘 overlay
        // 裸 ignoresSafeArea（v0.8.1 修正：带 .container 参数时布局不扩展进标题栏，
        // 顶部会留 28pt 系统底色带；裸调用 + 顺序前置让工具栏真正从 y=0 铺满）
        .ignoresSafeArea()
        // 传输中心与「新建会话」一致：居中 sheet，而非从导航按钮弹出
        .sheet(isPresented: $showTransferCenter) {
            TransferCenterView(appState: appState,
                               onClose: { showTransferCenter = false })
        }
        .background(TermFlowPalette.windowBackground)
        .preferredColorScheme(settings.colorScheme)
        // 右侧面板放不下时给出明确提示（此前是静默失败：点了没反应）
        .overlay(alignment: .bottom) {
            if let hint = sidebarBlockedHint {
                HStack(spacing: 7) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                    Text(hint)
                        .font(.system(size: 11))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.black.opacity(0.78)))
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .allowsHitTesting(false)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .termFlowRightSidebarBlocked)) { _ in
            presentSidebarBlockedHint()
        }
        .sheet(isPresented: $showFileBroadcast) {
            FileBroadcastView(appState: appState, store: sessionStore)
        }
        .sheet(item: $remoteBroadcastSource) { source in
            FileBroadcastView(appState: appState, store: sessionStore, remoteSource: source)
        }
        .alert("广播输入", isPresented: Binding(
            get: { broadcast.notice != nil },
            set: { if !$0 { broadcast.notice = nil } }
        )) {
            Button("好", role: .cancel) { broadcast.notice = nil }
        } message: {
            Text(broadcast.notice ?? "")
        }
        // 启动不恢复上次标签：直接进入服务器列表（连接页），避免带出未连接的旧会话
        .onAppear {
            // TF-CODE-QUALITY Phase 1：注册本窗口的广播状态机（Shell 枚举源限定为本 Workspace 占用）
            appState.registerWorkspaceBroadcast(broadcast, for: workspaceID)
#if DEBUG
            if ProcessInfo.processInfo.environment["TERMFLOW_OPEN_SETTINGS_AI"] == "1" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    openWindow(id: TermFlowAppDelegate.settingsWindowID)
                    // 截图核对：可把设置窗口拉高，便于完整截到目标分组（B4 设置迁移核对用）
                    if let raw = ProcessInfo.processInfo.environment["TERMFLOW_SETTINGS_HEIGHT"],
                       let height = Double(raw) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                            guard let window = NSApp.windows.first(where: {
                                TermFlowAppDelegate.isSettingsWindow($0)
                            }) else { return }
                            var frame = window.frame
                            frame.size.height = height
                            window.setFrame(frame, display: true)
                        }
                    }
                }
            }
#endif
#if DEBUG
            applySidebarVerificationLaunchOverrides()
            startSidebarSequenceIfRequested()
#endif
        }
        // 文件页面向 SSH 设计：切到 RDP 时若正停留在文件页，自动回到连接列表
        .onChange(of: isRemoteDesktopActive) { _, active in
            if active, railSelection == .files { railSelection = .connections }
        }
        // 左栏宽度/显隐、右侧内容宽度变化时重算空间保护
        .onChange(of: context.layout.leftPanelVisible) { _, _ in
            updateSpaceProtection(windowWidth: lastWorkspaceWidth)
        }
        .onChange(of: context.layout.leftPanelWidth) { _, _ in
            updateSpaceProtection(windowWidth: lastWorkspaceWidth)
        }
        .onChange(of: context.layout.rightPanelWidth) { _, _ in
            updateSpaceProtection(windowWidth: lastWorkspaceWidth)
        }
        // 展开/收起内容区后重算一次，避免刚展开就被压在 520 以下
        .onChange(of: appState.rightSidebar.contentVisible) { _, _ in
            updateSpaceProtection(windowWidth: lastWorkspaceWidth)
        }
        .overlay {
            if showCommandPalette {
                TermFlowCommandPalette(
                    context: context,
                    sessionStore: sessionStore, snippetStore: snippetStore,
                    appState: appState,
                    onNewSession: onNewSession, onEditSession: onEditSession,
                    fillSnippet: fillActiveTerminal,
                    onOpenSFTP: openSFTPForActiveSession,
                    railSelection: $railSelection, isPresented: $showCommandPalette,
                    onOpenCommandCenter: { openCommandCenter() }
                )
            }
        }
        // v0.37.0：⌘K 全局唯一入口 — 所有工作区统一打开快捷命令面板
        .overlay {
            if showQuickCommandPanel {
                QuickCommandPanel(
                    store: snippetStore,
                    stateStore: .shared,
                    presetStateStore: .shared,
                    context: activeCommandContext,
                    appState: appState,
                    model: quickCommandModel,
                    fillCommand: fillQuickCommand,
                    canFill: quickCommandCanFill,
                    focusSessionID: quickCommandFocusID,
                    currentInputLine: quickCommandInputLine,
                    clearInputLine: clearQuickCommandInput,
                    onManage: {
                        showQuickCommandPanel = false
                        openCommandCenter()
                    },
                    isPresented: $showQuickCommandPanel
                )
            }
        }
        // v0.28.1：连接过程浮层（非 sheet，避免与凭据/TOFU 弹窗冲突）
        .overlay {
            if let flow = appState.activeConnect {
                ConnectProgressOverlay(
                    flow: flow,
                    onAbort: { appState.endConnectFlow(abort: true) },
                    onDismiss: { appState.endConnectFlow(abort: false) },
                    onRetry: { appState.retryConnectFlow() },
                    onReenterCredentials: { appState.reenterCredentialsForFailedConnect() }
                )
                .transition(.opacity)
            }
        }
        // v0.37.0：⌘K（注册的 quickCommandPanel）在所有工作区打开同一个快捷命令面板，
        // 不判断 activeTab、不做任何工作区分流；⌘⇧P 才打开原完整命令面板。
        .onReceive(NotificationCenter.default.publisher(for: .termFlowToggleQuickCommandPanel)) { _ in
            showQuickCommandPanel.toggle()
        }
        .onReceive(NotificationCenter.default.publisher(for: .termFlowToggleLegacyCommandPalette)) { _ in
            showQuickCommandPanel = false
            showCommandPalette.toggle()
        }
        // 菜单 ⌘, / 可录制快捷键：macOS 26 只能用 openWindow 打开设置窗口
        .onReceive(NotificationCenter.default.publisher(for: .termFlowOpenSettings)) { _ in
            openWindow(id: TermFlowAppDelegate.settingsWindowID)
        }
        // 命令管理入口单一归属（本视图）——SSH 底栏 / Telnet·串口底栏「管理」
        // 经通知上浮到「设置 › 终端与命令 › 快捷命令」，终端工作区不各自持有一份管理界面
        .onReceive(NotificationCenter.default.publisher(for: .termFlowOpenCommandManager)) { _ in
            showQuickCommandPanel = false
            openCommandCenter()
        }
        // 会话工具弹窗里的一级导航入口（监控 / 转发 / 代理 / 钥匙串 / 笔记）
        .onReceive(NotificationCenter.default.publisher(for: .termFlowOpenWorkspaceRail)) { note in
            guard let raw = note.object as? String, let item = RailItem(rawValue: raw) else { return }
            railSelection = item
        }
        // v0.11.2：面板控制桥接菜单栏「视图」菜单（工具栏已撤常驻折叠按钮）
        .focusedSceneValue(\.workspacePanels, WorkspacePanelController(
            leftVisible: context.layout.leftPanelVisible,
            rightVisible: appState.rightSidebar.contentVisible,
            rightExpandAllowed: true,
            toggleLeft: { context.toggleLeftPanel() },
            toggleRight: { appState.rightSidebar.toggleContent() },
            resetLayout: { context.resetLayout() }
        ))
    }

    // MARK: 浮层卡片行（会话 / 服务器 / 监控）

    /// v0.28.87：面板四周 10pt 留白；可拖拽分隔条自身就是面板间的间隙，
    /// 默认完全透明，悬停时才浮出强调色细线提示"这里可调整"。
    private var panesRow: some View {
        HStack(spacing: 0) {
            // 监控 / 钥匙串 / 代理 / 端口转发 / 笔记：整页在中央区以双栏版式呈现，
            // 因此不再占用左面板（否则会挤成「窄栏里塞列表 + 详情」的单栏布局）。
            if context.layout.leftPanelVisible && workbenchPage == nil {
                leftColumn
                TermFlowResizeDivider { delta in
                    context.setLeftPanelWidth(context.layout.leftPanelWidth + Double(delta))
                }
            }

            // 中央终端工作区：窗口宽度不足时优先保证此区域（V2.0 §2.2）
            ZStack {
                TerminalWorkspaceView(context: context, sessionStore: sessionStore,
                                      snippetStore: snippetStore,
                                      appState: appState,
                                      broadcast: broadcast,
                                      onEditSession: onEditSession,
                                      onConnect: { config in appState.connect(config) },
                                      fillActiveTerminal: fillActiveTerminal,
                                      workspaceID: workspaceID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // v0.39.1：中央面板底色与其他面板统一为纯白；终端区由 RealTerminalHostView 自绘
                    .background(TermFlowPalette.panelBackground)
                    // 沉浸全屏：去掉圆角裁切，画面铺满窗口
                    // VNC 桌面标签同理：裁切会给含 CAMetalLayer 的子树加离屏遮罩，
                    // 窗口最小化/启动动画会逐层刷新（TF-VNC-PERF-05）
                    .termFlowPanelCard(radius: (rdpFullscreenActive || isVNCTabActive) ? 0 : 14)
                    // 工作台页激活时保留终端视图实例（避免销毁分屏 / 终端状态），仅隐藏
                    .opacity(workbenchPage == nil ? 1 : 0)
                    .allowsHitTesting(workbenchPage == nil)
                    .accessibilityHidden(workbenchPage != nil)

                if let page = workbenchPage {
                    // 工作台自身提供「左列表卡片 + 右主工作区卡片」两块独立面板，
                    // 这里不再套一层整页卡片，避免区域边界被合并成一块背景。
                    workbenchPageView(page)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // 工作台页的左列表跟随宿主左栏可见性，导航栏/菜单的收起展开同一状态
                        .environment(\.workbenchSidebarVisible, context.layout.leftPanelVisible)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if !rdpFullscreenActive {
                if appState.rightSidebar.contentVisible {
                    TermFlowResizeDivider { delta in
                        context.setRightPanelWidth(context.layout.rightPanelWidth - Double(delta))
                    }
                }

                // 沉浸全屏：右侧监控/AI 导航与内容整体隐藏
                rightSidebarColumn
            }
        }
        // 上/下与窗口边缘同距（10pt），左右同理；RDP 全屏时去掉留白让画面铺满
        .padding(.vertical, rdpFullscreenActive ? 0 : 10)
        .padding(.horizontal, rdpFullscreenActive ? 0 : 10)
        .background(RDPFullscreenObserver(
            onEnter: { handleRDPFullscreenEntered() },
            onExit: { restoreRDPFullscreenSidebars() }
        ))
    }

    // MARK: 左栏（导航项决定内容：会话分组 / 文件 / 片段；v0.28.0 概览已移除）

    private var leftColumn: some View {
        Group {
            switch railSelection {
            case .connections:
                ConnectionsPane(context: context, sessionStore: sessionStore,
                                reachability: appState.reachability,
                                appState: appState,
                                onlineConfigIDs: onlineConfigIDs,
                                onNewSession: onNewSession, onEditSession: onEditSession,
                                onConnect: { config in
                                    // 「连接」：已有该配置的终端标签则直接切过去，避免重复标签
                                    if let existing = appState.openTabs.first(where: { tab in
                                        tab.configID == config.id && isTerminalTab(tab)
                                    }) {
                                        appState.activeTabID = existing.id
                                        railSelection = .connections
                                    } else {
                                        appState.connect(config)
                                    }
                                },
                                onOpenNewTerminal: { config in appState.connect(config) })
            case .files:
                FileWorkspaceView(context: context,
                                  appState: appState,
                                  onOpenSFTP: openSFTPForActiveSession,
                                  onRevealInTerminal: { cdInActiveTerminal($0) },
                                  onBroadcastFolder: { session, entry in
                                      remoteBroadcastSource = RemoteBroadcastSource(session: session,
                                                                                    entry: entry)
                                  })
            case .keychain, .proxy, .forward, .logs, .notes:
                // 这些工作台统一在中央区以「左列表 + 右多视图工作区」呈现（见 workbenchPageView），
                // 左栏不再承载整页，避免窄面板里把「列表 + 详情」挤成单栏卡片堆叠。
                EmptyView()
            }
        }
        .frame(width: CGFloat(context.layout.leftPanelWidth))
        .background(TermFlowPalette.panelBackground)
        .termFlowPanelCard()
    }

    /// 当前选中的运维工作台页：统一双栏版式，在中央区展示（左栏不再承载整页）。
    private var workbenchPage: RailItem? {
        switch railSelection {
        case .keychain, .proxy, .forward, .logs, .notes:
            return railSelection
        case .connections, .files:
            return nil
        }
    }

    @ViewBuilder
    private func workbenchPageView(_ page: RailItem) -> some View {
        switch page {
        case .keychain: KeychainWorkspaceView(store: appState.keychain)
        case .proxy: ProxyWorkspaceView(store: appState.keychain)
        case .forward: ForwardWorkspaceView(manager: appState.tunnels, store: appState.store,
                                           keyStore: appState.keychain)
        case .logs: LogsWorkspaceView()
        case .notes: NotesWorkspaceView(store: appState.notes, sessions: appState.store)
        case .connections, .files: EmptyView()
        }
    }

    /// 打开设置并定位到「终端与命令 → 快捷命令」——命令管理入口收敛到设置。
    /// 设置窗未开时由 pendingSection 在创建时定位；已开时由通知直接切页。
    private func openCommandCenter() {
        SettingsView.pendingSection = .quickCommands
        NotificationCenter.default.post(
            name: .termFlowNavigateSettings,
            object: SettingsView.SettingsSection.quickCommands.key)
        openWindow(id: TermFlowAppDelegate.settingsWindowID)
    }

    // MARK: 右侧固定功能导航 + 内容区

    private var rightSidebarColumn: some View {
        RightSidebarView(context: context, appState: appState, monitor: appState.monitor,
                         sidebar: appState.rightSidebar,
                         contentWidth: CGFloat(context.layout.rightPanelWidth),
                         onOpenPalette: { showCommandPalette = true })
    }

    /// 空间保护：内容区展开时中央可用宽度 = 窗口 − 左右导航 − 左面板 − 分隔条 − 内容宽度
    private func updateSpaceProtection(windowWidth: CGFloat) {
        guard windowWidth > 0 else { return }
        lastWorkspaceWidth = windowWidth
        let leftWidth = context.layout.leftPanelVisible ? context.layout.leftPanelWidth : 0
        let available = windowWidth
            - CGFloat(TermFlowPalette.railWidth)
            - CGFloat(TermFlowPalette.rightRailWidth)
            - CGFloat(leftWidth)
            - 6
            - CGFloat(context.layout.rightPanelWidth)
        // 左面板收起时的最大可达宽度：决定动态恢复阈值
        let maximum = windowWidth
            - CGFloat(TermFlowPalette.railWidth)
            - CGFloat(TermFlowPalette.rightRailWidth)
            - 6
            - CGFloat(context.layout.rightPanelWidth)
        appState.rightSidebar.updateAvailableCenter(available, maximum: maximum)
    }

    /// 当前激活标签是否为 VNC 桌面：这类标签不套圆角裁切，避免离屏遮罩
    /// 与 Metal 画面叠加后，窗口最小化/启动/退出动画逐层刷新。
    private var isVNCTabActive: Bool {
        guard let activeID = context.activeServerID else { return false }
        return appState.openTabs.contains { tab in
            if case .vnc(let model) = tab { return model.id == activeID }
            return false
        }
    }

    /// RDP 全屏进入：记录当前可见性后收起导航栏与左右侧栏。
    private func handleRDPFullscreenEntered() {
        guard !rdpFullscreenActive else { return }
        rdpFullscreenActive = true
        rdpFullscreenRestore = (left: context.layout.leftPanelVisible,
                                right: appState.rightSidebar.contentVisible,
                                page: appState.rightSidebar.activePage)
        if context.layout.leftPanelVisible { context.toggleLeftPanel() }
        if appState.rightSidebar.contentVisible { appState.rightSidebar.userCollapse() }
    }

    /// RDP 全屏退出：按进入前的快照恢复导航栏/左右侧栏（用户期间未手动改过，
    /// 全屏中这些入口不可见，因此恢复不会覆盖用户操作）。
    private func restoreRDPFullscreenSidebars() {
        guard rdpFullscreenActive else { return }
        rdpFullscreenActive = false
        guard let restore = rdpFullscreenRestore else { return }
        rdpFullscreenRestore = nil
        if restore.left, !context.layout.leftPanelVisible { context.toggleLeftPanel() }
        if restore.right, !appState.rightSidebar.contentVisible {
            appState.rightSidebar.userShow(restore.page)
        }
    }

    /// 右侧面板被空间保护拦下时的短暂提示（2.6s 后自动消失，重复点击会重置计时）
    private func presentSidebarBlockedHint() {
        let leftVisible = context.layout.leftPanelVisible
        let text = leftVisible
            ? "窗口太窄，右侧面板无法展开。请把窗口拉宽，或先收起左侧会话面板。"
            : "窗口太窄，右侧面板无法展开。请把窗口拉宽后重试。"
        withAnimation(.easeOut(duration: 0.18)) {
            sidebarBlockedHint = text
        }
        sidebarHintDismissTask?.cancel()
        sidebarHintDismissTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.6))
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) {
                sidebarBlockedHint = nil
            }
        }
    }

#if DEBUG
    // MARK: - 补测脚本（仅 DEBUG；正常配置，不关闭空间保护）

    /// 启动即执行的场景前置：收起左面板 / 打开 AI / 用户收起
    private func applySidebarVerificationLaunchOverrides() {
        let env = ProcessInfo.processInfo.environment
        if env["TERMFLOW_VERIFY_COLLAPSE_LEFT"] == "1", context.layout.leftPanelVisible {
            context.toggleLeftPanel()
        }
        // 截图核对通道：强制展开左侧会话面板（对比左右标题行对齐）
        if env["TERMFLOW_VERIFY_EXPAND_LEFT"] == "1", !context.layout.leftPanelVisible {
            context.toggleLeftPanel()
        }
        if env["TERMFLOW_VERIFY_OPEN_AI"] == "1" {
            appState.rightSidebar.userShow(.assistant)
        }
        if env["TERMFLOW_VERIFY_USER_COLLAPSE"] == "1" {
            appState.rightSidebar.userCollapse()
        }
        // TF-OPS-PARK：TERMFLOW_VERIFY_OPEN_OPS 已随运维模块撤下（旧入口不再响应）
        // 命令面板外观核对（无遮罩后背景应保持原亮度）
        if env["TERMFLOW_VERIFY_OPEN_PALETTE"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { showCommandPalette = true }
        }
    }

    /// TERMFLOW_SIDEBAR_SEQUENCE=<prefix>：1024pt 连续操作截图（步骤 1–4）
    private func startSidebarSequenceIfRequested() {
        guard let prefix = ProcessInfo.processInfo.environment["TERMFLOW_SIDEBAR_SEQUENCE"] else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            // 补测要求：固定 1024pt 窗口（正常空间保护，不关闭开关）
            if let width = ProcessInfo.processInfo.environment["TERMFLOW_VERIFY_WINDOW_WIDTH"]
                .flatMap(Double.init),
               let window = NSApp.windows
                .filter({ $0.isVisible && $0.frame.width > 600 })
                .max(by: { $0.frame.width < $1.frame.width }) {
                let height = window.contentView?.bounds.height ?? 800
                // 产品最小宽度为 1080；补测需要 1024 时仅在 DEBUG 进程内临时放宽
                window.contentMinSize = NSSize(width: 800, height: 600)
                window.minSize = NSSize(width: 800, height: 600)
                window.setFrame(NSRect(x: window.frame.minX, y: window.frame.minY,
                                       width: width, height: height), display: true)
                try? await Task.sleep(for: .seconds(0.8))
                NSLog("SIDEBAR_SEQ window width=%.1f content=%.1f",
                      window.frame.width, window.contentView?.bounds.width ?? 0)
            }
            let originalLeftVisible = context.layout.leftPanelVisible
            let originalWidth = context.layout.rightPanelWidth

            if !context.layout.leftPanelVisible { context.toggleLeftPanel() }
            try? await Task.sleep(for: .seconds(0.5))
            appState.rightSidebar.userShow(.monitor)
            try? await Task.sleep(for: .seconds(0.6))
            logSidebarSequence("step1 left-open", prefix: prefix)
            TermFlowAppDelegate.captureMainWindow(toPath: "\(prefix)-1-left-open-blocked.png")

            if context.layout.leftPanelVisible { context.toggleLeftPanel() }
            try? await Task.sleep(for: .seconds(0.6))
            appState.rightSidebar.userShow(.monitor)
            try? await Task.sleep(for: .seconds(0.6))
            logSidebarSequence("step2 left-collapsed", prefix: prefix)
            TermFlowAppDelegate.captureMainWindow(toPath: "\(prefix)-2-left-collapsed-expanded.png")

            context.toggleLeftPanel()
            try? await Task.sleep(for: .seconds(0.8))
            logSidebarSequence("step3 left-open-again", prefix: prefix)
            TermFlowAppDelegate.captureMainWindow(toPath: "\(prefix)-3-left-open-hidden.png")

            context.toggleLeftPanel()
            try? await Task.sleep(for: .seconds(0.9))
            logSidebarSequence("step4 left-collapsed-restored", prefix: prefix)
            TermFlowAppDelegate.captureMainWindow(toPath: "\(prefix)-4-left-restored.png")

            // 连续拖动窗口宽度：验证不闪烁、不丢状态
            if ProcessInfo.processInfo.environment["TERMFLOW_VERIFY_DRAG"] == "1",
               let window = NSApp.windows
                .filter({ $0.isVisible && $0.frame.width > 600 })
                .max(by: { $0.frame.width < $1.frame.width }) {
                let height = window.contentView?.bounds.height ?? 800
                var widths = Array(stride(from: 1024.0, through: 1120.0, by: 8.0))
                widths += widths.reversed()
                for width in widths {
                    window.setContentSize(NSSize(width: width, height: height))
                    try? await Task.sleep(for: .seconds(0.25))
                    let state = appState.rightSidebar
                    NSLog("SIDEBAR_DRAG width=%.0f available=%.1f collapsed=%@ rendered=%@ intent=%@ activePage=%@",
                          width, state.debugAvailableCenter,
                          state.debugSpaceCollapsed ? "yes" : "no",
                          state.renderedPage?.rawValue ?? "hidden",
                          state.debugIntent, state.activePage.rawValue)
                }
            }

            NSLog("SIDEBAR_SEQ CHECK widthBefore=%.1f widthAfter=%.1f leftBefore=%@ leftAfter=%@ activePage=%@",
                  originalWidth, context.layout.rightPanelWidth,
                  originalLeftVisible ? "visible" : "hidden",
                  context.layout.leftPanelVisible ? "visible" : "hidden",
                  appState.rightSidebar.activePage.rawValue)

            // 恢复用户原始左栏状态
            if context.layout.leftPanelVisible != originalLeftVisible {
                context.toggleLeftPanel()
                try? await Task.sleep(for: .seconds(0.4))
            }
            NSApp.terminate(nil)
        }
    }

    private func logSidebarSequence(_ step: String, prefix: String) {
        let state = appState.rightSidebar
        NSLog("SIDEBAR_SEQ %@ intent=%@ available=%.1f rendered=%@ activePage=%@ width=%.1f leftVisible=%@",
              step, state.debugIntent, state.debugAvailableCenter,
              state.renderedPage?.rawValue ?? "hidden",
              state.activePage.rawValue,
              context.layout.rightPanelWidth,
              context.layout.leftPanelVisible ? "yes" : "no")
    }
#endif

    /// v0.28.9：进行中的传输任务数（导航栏「传输」按钮角标）。
    /// P8-D7：数据源收敛为 `TransferManager.jobs`（统一权威），不再从会话镜像聚合。
    private var activeTransferCount: Int {
        TransferManager.shared.jobs.filter { $0.state == .running }.count
    }

    /// V2.0 阶段 3：右栏展开权限——有任意标签（SSH / RDP / 文件）即可展开。
    /// 非 SSH 标签展示协议能力说明，因此不再要求「必须有已连接终端」。

    /// 右栏监控模式（与 MonitorWorkspaceView 使用完全相同的活动标签解析顺序）
    private var monitorPanelMode: MonitorPanelMode {
        MonitorPanelMode.resolve(activeID: context.activeServerID ?? appState.activeTabID,
                                 tabs: appState.openTabs)
    }

    /// RDP/VNC 远程桌面标签：仅用于左侧文件页入口判断；右侧功能导航始终保留
    private var isRemoteDesktopActive: Bool { monitorPanelMode.hidesMonitorPanel }

    /// 当前已连通的会话配置（会话列表在线状态点数据源）
    /// v0.28.61：与中央表格同口径——已连接（终端/SFTP/RDP）或 TCP 端口可达。
    /// 探活结果经 AppState 转发刷新（reachabilityCancellable），两侧状态保持一致
    private var onlineConfigIDs: Set<UUID> {
        Set(sessionStore.sessions.compactMap { config in
            appState.isConfigOnline(config.id) || appState.reachability.results[config.id] == true
                ? config.id : nil
        })
    }

    private func isTerminalTab(_ tab: OpenTab) -> Bool {
        if case .terminal = tab { return true }
        return false
    }

    /// 当前生效的外观是否为深色（跟随系统时取系统实际外观）
    private var isDarkAppearance: Bool {
        switch settings.appearance {
        case "dark": return true
        case "light": return false
        default:
            return NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }
    }

    // MARK: 顶部上下文（当前活动会话）

    // MARK: 统一填入调度（§7.5：真实终端且不带换行，回车才执行）
    // v0.10.1：中央区已移除 Mock 演示终端，无真实会话时如实返回 false（快捷命令/片段静默不动作）

    private func fillActiveTerminal(_ name: String, _ command: String) -> Bool {
        guard let session = activeRealSessionForFill, session.phase == .connected else { return false }
        let target = activeRealPane(in: session) ?? session
        target.send(Array(command.utf8))   // 不带换行：填入不执行
        return true
    }

    /// 文件页右键「在终端中打开（cd）」：向当前 SSH 终端发送 cd 命令并回车
    private func cdInActiveTerminal(_ path: String) -> Bool {
        guard let session = activeRealSessionForFill, session.phase == .connected else { return false }
        let target = activeRealPane(in: session) ?? session
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        target.send(Array("cd \(quoted)\n".utf8))
        return true
    }

    // MARK: - v0.37.0 全局快捷命令填入调度（SSH / Telnet / 串口）
    // 只有终端型工作区具备填入能力；VNC / RDP / 运维中心 / 连接页返回 nil，
    // 由面板给出明确提示，绝不静默无动作。
    //
    // v0.37.0 验收修复：目标会话必须与中央区**实际渲染**的会话一致。
    // 一级标签单击（onSelect）只更新 context.activeServerID，不更新
    // appState.activeTabID——若以 activeTab 为准，多会话时会把命令填进
    // 未显示的另一个会话。因此以 activeServerID 为第一优先来源，
    // 仅在尚未选中任何会话时才回退到 App 激活标签。

    /// 快捷命令填入目标：SSH（含分屏 pane）或 Telnet / 串口
    private enum QuickCommandTarget {
        case ssh(session: TerminalSession, pane: TerminalSession?)
        case raw(id: UUID, session: any RawTerminalSession)

        /// 关闭面板后回焦的会话 / pane 标识
        var focusID: UUID {
            switch self {
            case .ssh(let session, let pane): return pane?.id ?? session.id
            case .raw(let id, _): return id
            }
        }
    }

    /// Telnet / 串口标签（与 TerminalWorkspaceView.rawTabs 同一口径）
    private var quickRawTabs: [OpenTab] {
        appState.openTabs.filter {
            if case .telnet = $0 { return true }
            if case .serial = $0 { return true }
            return false
        }
    }

    /// 目标会话选择（纯判定，见 QuickCommandTargetPicker）
    private var quickCommandTargetSelection: QuickCommandTargetSelection? {
        // ① 工作区当前显示的会话（与中央区渲染完全一致）
        var displayedID: UUID?
        var displayedKind: QuickCommandTargetPicker.SessionKind?
        var displayedConnected = false
        if let sid = context.activeServerID {
            displayedID = sid
            if let real = realSessions.first(where: { $0.id == sid }) {
                displayedKind = .ssh
                displayedConnected = real.phase == .connected
            } else if let raw = quickRawTabs.first(where: { $0.id == sid }) {
                displayedKind = .raw
                switch raw {
                case .telnet(let s): displayedConnected = s.connectionPhase == .connected
                case .serial(let s): displayedConnected = s.connectionPhase == .connected
                default: displayedConnected = false
                }
            } else {
                // 文件 / RDP / VNC：没有终端目标
                displayedKind = .other
            }
        }
        // ② 兜底：App 激活标签（仅在工作区尚未选中任何会话时使用）
        var fallbackID: UUID?
        var fallbackKind: QuickCommandTargetPicker.SessionKind?
        var fallbackConnected = false
        switch appState.activeTab {
        case .terminal(let s):
            fallbackID = s.id
            fallbackKind = .ssh
            fallbackConnected = s.phase == .connected
        case .telnet(let s):
            fallbackID = s.id
            fallbackKind = .raw
            fallbackConnected = s.connectionPhase == .connected
        case .serial(let s):
            fallbackID = s.id
            fallbackKind = .raw
            fallbackConnected = s.connectionPhase == .connected
        case .rdp, .vnc, .files:
            break
        case .none:
            break
        }
        return QuickCommandTargetPicker.select(
            displayedSessionID: displayedID,
            displayedKind: displayedKind,
            displayedConnected: displayedConnected,
            fallbackSessionID: fallbackID,
            fallbackKind: fallbackKind,
            fallbackConnected: fallbackConnected)
    }

    private var quickCommandTarget: QuickCommandTarget? {
        guard let selection = quickCommandTargetSelection else { return nil }
        if selection.isSSH {
            guard let real = realSessions.first(where: { $0.id == selection.sessionID }) else { return nil }
            return .ssh(session: real, pane: activeRealPane(in: real))
        }
        guard let raw = quickRawTabs.first(where: { $0.id == selection.sessionID }) else { return nil }
        switch raw {
        case .telnet(let s): return .raw(id: s.id, session: s)
        case .serial(let s): return .raw(id: s.id, session: s)
        default: return nil
        }
    }

    private var quickCommandCanFill: Bool { quickCommandTarget != nil }

    /// SSH 当前 pane 优先（分屏隔离），Telnet/Serial 用会话本身
    private var quickCommandFocusID: UUID? { quickCommandTarget?.focusID }

    private func fillQuickCommand(_ name: String, _ command: String) -> Bool {
        guard !command.isEmpty, let target = quickCommandTarget else { return false }
        switch target {
        case .ssh(let session, let pane):
            let targetSession = pane ?? session
            // 多行编辑器可见时插入编辑器（不绕过本地编辑直接写远端）
            if targetSession.insertIntoCommandEditor(command) { return true }
            targetSession.send(Array(command.utf8))   // 只填入，不追加换行
        case .raw(_, let session):
            session.send(Array(command.utf8))
        }
        return true
    }

    private func quickCommandInputLine() -> String {
        guard let target = quickCommandTarget else { return "" }
        switch target {
        case .ssh(let session, let pane):
            // 不依赖远端 Shell Integration：光标行 + 提示符启发式；无法可靠切分时返回空，
            // 宁可让快捷命令走「追加」分支，也不猜测并覆盖用户输入。
            let id = pane?.id ?? session.id
            guard let view = TerminalSurfaceRegistry.shared.surfaceViews(for: id).first,
                  let snapshot = view.termFlowCursorLineSnapshot(),
                  let promptEnd = SuggestionController.promptEndColumn(in: snapshot.lineText),
                  snapshot.cursorColumn > promptEnd else { return "" }
            let line = snapshot.lineText
            let start = line.utf16.index(line.startIndex, offsetBy: promptEnd)
            return String(line[start...])
        case .raw(let id, _):
            return Self.rawInputLine(id: id)
        }
    }

    private func clearQuickCommandInput() {
        guard let target = quickCommandTarget else { return }
        switch target {
        case .ssh(let session, let pane):
            (pane ?? session).send([0x15])   // Ctrl+U
        case .raw(_, let session):
            session.send([0x15])
        }
    }


    private static func rawInputLine(id: UUID) -> String {
        guard let view = RawSurfaceRegistry.shared.surfaceViews(for: id).first,
              let snapshot = view.termFlowCursorLineSnapshot(),
              let context = PromptModeDetector.networkInputContext(
                  lineText: snapshot.lineText, cursorColumn: snapshot.cursorColumn) else { return "" }
        return context.fullLine
    }

    // MARK: SFTP 入口（Phase 4：文件栏按钮/命令面板共用；活跃终端配置 → SFTP 标签）

    /// 返回 false = 无可打开的会话（调用方提示）
    /// v0.13.0：改为打开独立 SFTP 双栏窗口（每服务器一窗）
    private func openSFTPForActiveSession() -> Bool {
        guard let real = activeRealSessionForFill ?? realSessions.first(where: { $0.phase == .connected }) else {
            return false
        }
        openWindow(id: "sftp-dual", value: real.config.id)
        return true
    }

    /// 当前激活标签的命令上下文
    ///
    /// B4：判定逻辑已抽到 `AppState.activeCommandContext`（`AppState+CommandContext.swift`），
    /// 主工作台与命令中心窗口共用同一份 —— 不会出现「两边看到的会话上下文不一样」。
    private var activeCommandContext: CommandCenterContext? {
        appState.activeCommandContext
    }

    private var realSessions: [TerminalSession] {
        appState.openTabs.compactMap {
            if case .terminal(let s) = $0 { return s }
            return nil
        }
    }

    /// 填入目标会话：面包屑选中者 → appState 激活标签
    private var activeRealSessionForFill: TerminalSession? {
        realSessions.first { $0.id == context.activeServerID }
            ?? realSessions.first { $0.id == appState.activeTabID }
    }

    private func activeRealPane(in session: TerminalSession) -> TerminalSession? {
        if let id = context.activeTerminalID,
           let pane = ([session] + session.panes).first(where: { $0.id == id }) {
            return pane
        }
        return nil
    }
}

// MARK: - 全局导航栏项

enum RailItem: String, CaseIterable, Identifiable {
    case connections
    case files
    // TF-OPS-01 Phase 7：固定顺序 会话 → 文件 → 钥匙串 → 代理 → 端口转发 → 笔记
    // 监控已回归右侧边栏（Rail 不再保留独立监控入口）
    case keychain
    case proxy
    case forward
    case notes
    case logs
    // v0.28.0：overview 移除（会话成为主入口：左栏分组树 + 中央服务器列表）；
    // v0.11.2：settings 不再是导航项（改独立设置窗口）
    // B4：snippets 移除 —— 命令相关内容统一到「命令中心」窗口（Rail 里的「命令」按钮）

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .connections: return "network"
        case .files: return "folder"
        case .keychain: return "key.fill"
        case .proxy: return "network.badge.shield.half.filled"
        case .forward: return "arrow.left.and.right.circle"
        case .logs: return "doc.text.magnifyingglass"
        case .notes: return "note.text"
        }
    }

    var label: String {
        switch self {
        case .connections: return "会话"
        case .files: return "文件"
        case .keychain: return "钥匙串"
        case .proxy: return "代理"
        case .forward: return "端口转发"
        case .logs: return "日志"
        case .notes: return "笔记"
        }
    }
}

// MARK: - 可拖宽分隔条（与旧 UI ResizeDivider 同交互模式；三栏布局/分屏网格共用）
// vertical = true 时为行分隔条（上下拖拽），否则为列分隔条（左右拖拽）
struct TermFlowResizeDivider: View {
    /// 纵向（上下拖）还是横向（左右拖）；声明在前以支持尾随闭包初始化
    var vertical = false
    let onDelta: (CGFloat) -> Void
    @State private var lastTranslation: CGFloat? = nil
    @State private var hovering = false
    @State private var isDragging = false

    /// 默认不画线：只在悬停或拖拽时浮出提示（v0.28.87）
    private var showsIndicator: Bool { hovering || isDragging }

    var body: some View {
        Color.clear
            // 分隔条宽度即面板间隙宽度，自身透明，不占视觉重量
            .frame(width: vertical ? nil : 10, height: vertical ? 10 : nil)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        isDragging = true
                        let t = vertical ? value.translation.height : value.translation.width
                        if let last = lastTranslation {
                            onDelta(t - last)
                        }
                        lastTranslation = t
                    }
                    .onEnded { _ in
                        lastTranslation = nil
                        isDragging = false
                    }
            )
            .onHover { inside in
                hovering = inside
            }
            // macOS 15+：悬停即出现系统调整光标（比手动 push NSCursor 可靠）
            .pointerStyle(vertical ? .rowResize : .columnResize)
            .overlay {
                if showsIndicator {
                    // 悬停指示：强调色细线，两端渐隐，与面板高度齐平
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: TermFlowPalette.accent.opacity(0.9), location: 0.08),
                            .init(color: TermFlowPalette.accent.opacity(0.9), location: 0.92),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: vertical ? .leading : .top,
                        endPoint: vertical ? .trailing : .bottom
                    )
                    .frame(width: vertical ? nil : 2, height: vertical ? 2 : nil)
                    .allowsHitTesting(false)
                }
            }
            .animation(.easeOut(duration: 0.12), value: showsIndicator)
    }
}

/// 订阅 RDP 全屏进出通知的零尺寸视图（挂在主工作台背景上）。
private struct RDPFullscreenObserver: View {
    let onEnter: () -> Void
    let onExit: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onReceive(NotificationCenter.default.publisher(
                for: .termFlowRDPFullscreenEntered)) { _ in onEnter() }
            .onReceive(NotificationCenter.default.publisher(
                for: .termFlowRDPFullscreenExited)) { _ in onExit() }
    }
}
