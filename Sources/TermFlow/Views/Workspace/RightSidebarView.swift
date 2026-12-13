import SwiftUI

// MARK: - 右侧固定功能导航 + 内容区（Phase 1）
// 结构：内容区（可收起到 0）+ 最右缘固定导航栏（50pt，恒显）
// 展开可见性由 RightSidebarState 三层状态机派生；
// 两个页面常驻视图树，只切换可见性与命中测试，避免销毁 @State（监控内部 Tab/滚动）。
// 监控页直接承载现有 MonitorWorkspaceView，不改其内部结构与业务逻辑。

struct RightSidebarView: View {
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var appState: AppState
    @ObservedObject var monitor: MonitorManager
    @ObservedObject var sidebar: RightSidebarState

    /// 内容区宽度（不含导航栏；由 MainWorkspaceView 的 rightPanelWidth 下发）
    var contentWidth: CGFloat
    /// v0.28.93：命令面板入口（放大镜按钮已从顶部工具条移到右栏导航栏「监控」上方）
    var onOpenPalette: () -> Void = {}

    @ObservedObject private var settings = TerminalSettings.shared
    /// 与 MonitorWorkspaceView 共享的监控表面（面板模式不依赖当前活动标签）
    @AppStorage("termflow.monitor.surface.v1") private var monitorSurface: MonitorPanelSurface = .live
    /// 不支持实时监控时的提示文案（点击监控入口直接说明，不打开空页面）
    @State private var monitorUnsupportedMessage: String?
    /// 右侧终端首次打开后保持挂载：切回 AI/监控再回来时不丢滚动历史。
    @State private var terminalPageOpened = false

    private var page: RightSidebarPage? {
        guard let rendered = sidebar.renderedPage else { return nil }
        // 设置中关闭 AI 助手后，右侧面板不再展示 AI 页面
        if rendered == .assistant, !settings.aiAssistantEnabled { return .monitor }
        return rendered
    }

    /// 与 MonitorWorkspaceView 相同的活动标签解析口径
    private var monitorMode: MonitorPanelMode {
        MonitorPanelMode.resolve(activeID: context.activeServerID ?? appState.activeTabID,
                                 tabs: appState.openTabs)
    }

    private var monitorSupported: Bool {
        if case .ssh = monitorMode { return true }
        return false
    }

    /// 监控页面是否可用：自定义面板与活动会话无关，任何标签下都可打开。
    private var monitorPageAvailable: Bool {
        monitorSurface == .panels || monitorSupported
    }

    private var monitorUnsupportedText: String {
        switch monitorMode {
        case .ssh:
            return ""
        case .files:
            return "当前是文件会话，不支持实时监控。请切换到 SSH 终端会话。"
        case .remoteDesktop:
            return "远程桌面会话不支持实时监控。请切换到 SSH 终端会话。"
        case .none:
            return "当前没有打开的会话。请先连接一台 SSH 服务器。"
        }
    }

    /// 切到不支持监控的会话时，自动收起已展开的监控面板
    private func collapseMonitorIfUnsupported() {
        guard !monitorPageAvailable, sidebar.renderedPage == .monitor else { return }
        sidebar.userCollapse()
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                // 监控页：现有视图原样复用，保持常驻以保留内部 Tab / 滚动状态
                MonitorWorkspaceView(context: context, appState: appState, monitor: monitor,
                                     isVisible: page == .monitor)
                    .opacity(page == .monitor ? 1 : 0)
                    .allowsHitTesting(page == .monitor)
                    .accessibilityHidden(page != .monitor)

                AIAssistantView(store: appState.aiAssistant,
                                providers: appState.aiProviders,
                                appState: appState,
                                context: appState.aiServerContext,
                                contextCoordinator: appState.aiContext,
                                ops: appState.aiOps,
                                workspace: context)
                    .opacity(page == .assistant ? 1 : 0)
                    .allowsHitTesting(page == .assistant)
                    .accessibilityHidden(page != .assistant)

                if terminalPageOpened || page == .terminal {
                    RightSidebarTerminalPanel()
                        .opacity(page == .terminal ? 1 : 0)
                        .allowsHitTesting(page == .terminal)
                        .accessibilityHidden(page != .terminal)
                }

                // TF-OPS-PARK：运维中心已从主产品撤下，不再构建其视图，
                // 也不再触发 AppState.ops 的惰性初始化。
            }
            .frame(width: page == nil ? 0 : contentWidth)
            .frame(maxHeight: .infinity)
            .background(TermFlowPalette.panelBackground)
            .termFlowPanelCard()
            // 项目内经验：@State 绑定在 withAnimation 闭包内赋值可能失效，
            // 因此用观察式动画而非 withAnimation
            .animation(.easeInOut(duration: 0.15), value: page == nil)

            // 导航高亮必须跟随「当前实际渲染的页面」，而不是用户页面记忆 activePage：
            // 连接后自动展开监控时 renderedPage == .monitor、activePage 仍是上次页面（如 assistant），
            // 若用 activePage 高亮会出现「内容显示监控、右侧高亮 AI」的错位。
            RightSidebarRail(selection: page ?? sidebar.activePage,
                             contentVisible: sidebar.contentVisible,
                             onSelect: { target in
                                 // 不支持实时监控的会话：直接提示，不打开无意义的空页面
                                 if target == .monitor, !monitorPageAvailable {
                                     monitorUnsupportedMessage = monitorUnsupportedText
                                     return
                                 }
                                 // v0.28.93：点已展开的页面 = 收起；点其他页面 = 切换/展开
                                 if sidebar.contentVisible, page == target {
                                     sidebar.userCollapse()
                                 } else {
                                     sidebar.userShow(target)
                                 }
                             },
                             onOpenPalette: onOpenPalette,
                             aiOps: appState.aiOps)
        }
        .frame(width: (page == nil ? 0 : contentWidth) + 10 + TermFlowPalette.rightRailWidth)
        .frame(maxHeight: .infinity)
        .onAppear {
            collapseMonitorIfUnsupported()
            if page == .terminal { terminalPageOpened = true }
        }
        .onChange(of: page) { _, newPage in
            if newPage == .terminal { terminalPageOpened = true }
        }
        .onChange(of: monitorMode) { _, _ in
            collapseMonitorIfUnsupported()
        }
        .onChange(of: monitorSurface) { _, _ in
            collapseMonitorIfUnsupported()
        }
        .alert("无法打开实时监控", isPresented: Binding(
            get: { monitorUnsupportedMessage != nil },
            set: { if !$0 { monitorUnsupportedMessage = nil } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(monitorUnsupportedMessage ?? "")
        }
    }
}

// MARK: - 最右缘固定导航栏（与 GlobalNavigationRail 同构）

private struct RightSidebarRail: View {
    let selection: RightSidebarPage
    /// v0.28.99：面板收起时导航项不再显示选中态（与左侧导航栏行为一致）
    var contentVisible: Bool = true
    let onSelect: (RightSidebarPage) -> Void
    /// v0.28.93：命令面板（搜索）入口，位于「监控」上方
    var onOpenPalette: () -> Void = {}
    /// AI 后台任务关注标记的数据源（只读观察，不触发执行）
    @ObservedObject var aiOps: AIOpsCoordinator
    @ObservedObject private var settings = TerminalSettings.shared
    /// v0.37.0：订阅快捷键注册表，改绑后命令面板提示即时同步
    @ObservedObject private var shortcuts = ShortcutStore.shared

    var body: some View {
        VStack(spacing: 4) {
            searchButton
            ForEach(RightSidebarPage.allCases) { item in
                if item != .assistant || settings.aiAssistantEnabled {
                    railButton(item)
                }
            }
            Spacer()
        }
        // 面板已贴窗口上沿：右栏图标与卡片同高起步（10pt 与面板四周留白一致）
        .padding(.top, 10)
        .frame(width: TermFlowPalette.rightRailWidth)
        .frame(maxHeight: .infinity)
        // 最右侧导航栏不加底板：图标直接浮在窗口底色上
    }

    /// 搜索 / 命令面板入口（与导航图标同尺寸、同配色，不带文字标签）
    private var searchButton: some View {
        Button(action: onOpenPalette) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 16, weight: .regular))
                .frame(width: TermFlowPalette.rightRailSelectionSize,
                       height: TermFlowPalette.rightRailSelectionSize)
                .termFlowIconHover(cornerRadius: 9)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain).clickableCursor()
        .help(ShortcutRegistry.help(.legacyCommandPalette))
    }

    private func railButton(_ item: RightSidebarPage) -> some View {
        let isActive = contentVisible && selection == item
        return Button {
            onSelect(item)
        } label: {
            VStack(spacing: 3) {
                Image(systemName: item.railIcon)
                    .font(.system(size: 16, weight: .regular))
                Text(item.railLabel)
                    .font(.system(size: 9))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(width: TermFlowPalette.rightRailSelectionSize,
                   height: TermFlowPalette.rightRailSelectionSize)
            .termFlowIconHover(isActive: isActive, cornerRadius: 9)
            .overlay(alignment: .topTrailing) {
                if item == .assistant && settings.aiAssistantEnabled {
                    RailAttentionBadge(aiOps: aiOps)
                }
            }
        }
        .buttonStyle(.plain).clickableCursor()
        .help(item.helpText)
    }
}

/// 右栏 AI 入口的关注标记：面板收起后仍能发现运行中 / 等待审批的 AI 任务。
/// 数据只读自现有协调器，不新增轮询、不触发任何执行。
/// TF-OPS-PARK：运维任务的待审批数不再计入（模块已撤下，不启动其运行时）。
private struct RailAttentionBadge: View {
    @ObservedObject var aiOps: AIOpsCoordinator

    private var awaitingApproval: Int {
        aiOps.approvals.pendingRequests.count
    }

    private var running: Int {
        aiOps.runningConversationIDs.count
    }

    var body: some View {
        let count = awaitingApproval + running
        if count > 0 {
            Text(count > 9 ? "9+" : "\(count)")
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 3.5)
                .frame(minWidth: 14, minHeight: 14)
                .background(
                    Capsule().fill(awaitingApproval > 0
                                   ? TermFlowPalette.statusWarn
                                   : TermFlowPalette.accent)
                )
                .offset(x: 3, y: -3)
                .help(awaitingApproval > 0
                      ? "有 \(awaitingApproval) 项 AI 操作等待审批，\(running) 个任务运行中"
                      : "\(running) 个 AI 后台任务运行中（关闭面板不会取消）")
        }
    }
}
