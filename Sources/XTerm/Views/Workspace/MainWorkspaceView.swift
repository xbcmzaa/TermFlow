import SwiftUI

// MARK: - TermFlow 主工作台（V2.0 §2 三栏布局）
// 结构：GlobalToolbar + (GlobalNavigationRail | FileWorkspace | TerminalWorkspace | MonitorWorkspace)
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
    // v0.28.0：概览已移除；会话成为主入口（左栏分组树 + 中央服务器列表）
    @State private var railSelection: RailItem = .connections
    @State private var showCommandPalette = false
    /// v0.28.9：传输中心浮层（左导航栏「传输」按钮触发）
    @State private var showTransferCenter = false
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            // 图层冲突专项诊断（TERMFLOW_RDP_HIDEGLASS=1）：隐藏 GlobalToolbar 整行
            //（三个 .glass 按钮 + 容器 HStack + 不透明 toolbarBackground 全部移除）——
            // 隔离实验用（不碰 RDPMetalView/FreeRDP/GDI/纹理）
            if RDPViewHierarchyDiagnostics.hideGlassMode != 1 {
                GlobalToolbar(
                    onOpenPalette: { showCommandPalette = true },
                    leftPanelVisible: context.layout.leftPanelVisible,
                    rightPanelVisible: context.layout.rightPanelVisible,
                    // v0.28.4：无连接时禁止展开右栏监控（收起仍可用）；连接后启用
                    rightPanelEnabled: hasConnectedTerminal || context.layout.rightPanelVisible,
                    onToggleLeft: { context.toggleLeftPanel() },
                    onToggleRight: { context.toggleRightPanel() }
                )
            }

            HStack(spacing: 0) {
                GlobalNavigationRail(selection: $railSelection, context: context,
                                     onOpenTransfers: { showTransferCenter.toggle() },
                                     activeTransferCount: activeTransferCount)

                if context.layout.leftPanelVisible {
                    leftColumn
                }

                // 中央终端工作区：窗口宽度不足时优先保证此区域（V2.0 §2.2）
                TerminalWorkspaceView(context: context, sessionStore: sessionStore,
                                      appState: appState,
                                      onNewSession: onNewSession,
                                      onEditSession: onEditSession,
                                      onConnect: { config in appState.connect(config) },
                                      fillActiveTerminal: fillActiveTerminal)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(TermFlowPalette.panelBackground)

                if context.layout.rightPanelVisible {
                    TermFlowResizeDivider { delta in
                        // v0.28.9：方向修正——分隔条在监控栏左侧、监控栏贴窗口右缘，
                        // 向右拖（delta>0）应缩小右栏；原实现 +delta 导致「向右缩小实际向左放大」
                        context.setRightPanelWidth(context.layout.rightPanelWidth - Double(delta))
                    }
                    monitorColumn
                }
            }
            .frame(maxHeight: .infinity)
        }
        // v0.28.9：传输中心浮层（左下角锚定导航栏「传输」按钮向上展开；
        // 点击浮层外关闭——背景按钮捕获点击）
        .overlay {
            if showTransferCenter {
                ZStack(alignment: .bottomLeading) {
                    // 透明的点击关闭层（不拦截键盘——Esc 由浮层内隐藏按钮处理）
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { showTransferCenter = false }
                    TransferCenterView(appState: appState,
                                       onClose: { showTransferCenter = false })
                        .padding(.leading, TermFlowPalette.railWidth + 12)
                        .padding(.bottom, 12)
                }
                .transition(.opacity)
            }
        }
        // 裸 ignoresSafeArea（v0.8.1 修正：带 .container 参数时布局不扩展进标题栏，
        // 顶部会留 28pt 系统底色带；裸调用 + 顺序前置让工具栏真正从 y=0 铺满）
        .ignoresSafeArea()
        .background(TermFlowPalette.windowBackground)
        .preferredColorScheme(settings.colorScheme)
        // 启动恢复上次工作区（仅恢复标签结构，不自动重连——用户逐个点击连接）
        .onAppear {
            appState.restoreWorkspaceIfAvailable()
            // v0.28.4：右栏监控限制——无已连接会话时默认不展示（收起持久化，与展开按钮状态一致）
            context.rightPanelExpandAllowed = hasConnectedTerminal
            if !hasConnectedTerminal { context.setRightPanel(visible: false) }
        }
        // v0.28.4：连接建立/断开同步权限；从无到有连接建立时自动展开监控（此后用户
        // 手动收起则尊重；断开不自动收——面板保留显示未连接态等待重连）
        .onChange(of: hasConnectedTerminal) { wasConnected, nowConnected in
            context.rightPanelExpandAllowed = nowConnected
            if !wasConnected, nowConnected, !context.layout.rightPanelVisible {
                context.setRightPanel(visible: true)
            }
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
                    railSelection: $railSelection, isPresented: $showCommandPalette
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
                    onRetry: { appState.retryConnectFlow() }
                )
                .transition(.opacity)
            }
        }
        // ⌘K 命令面板（隐藏按钮承载快捷键）
        .background(
            Button("") { showCommandPalette.toggle() }
                .keyboardShortcut("k", modifiers: .command)
                .opacity(0)
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        )
        // v0.11.2：面板控制桥接菜单栏「视图」菜单（工具栏已撤常驻折叠按钮）
        .focusedSceneValue(\.workspacePanels, WorkspacePanelController(
            leftVisible: context.layout.leftPanelVisible,
            rightVisible: context.layout.rightPanelVisible,
            rightExpandAllowed: context.rightPanelExpandAllowed,
            toggleLeft: { context.toggleLeftPanel() },
            toggleRight: { context.toggleRightPanel() },
            resetLayout: { context.resetLayout() }
        ))
    }

    // MARK: 左栏（导航项决定内容：会话分组 / 文件 / 片段；v0.28.0 概览已移除）

    private var leftColumn: some View {
        Group {
            switch railSelection {
            case .connections:
                ConnectionsPane(context: context, sessionStore: sessionStore,
                                onNewSession: onNewSession, onEditSession: onEditSession,
                                onConnect: { config in appState.connect(config) })
                case .files:
                    FileWorkspaceView(context: context, appState: appState, onOpenSFTP: openSFTPForActiveSession)
            case .snippets:
                SnippetsPane(snippetStore: snippetStore, fillSnippet: fillActiveTerminal)
            }
        }
        .frame(width: CGFloat(context.layout.leftPanelWidth))
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .trailing) {
            TermFlowResizeDivider { delta in
                context.setLeftPanelWidth(context.layout.leftPanelWidth + Double(delta))
            }
        }
    }

    // MARK: 右栏监控

    private var monitorColumn: some View {
        MonitorWorkspaceView(context: context, appState: appState)
            .frame(width: CGFloat(context.layout.rightPanelWidth))
            .background(TermFlowPalette.panelBackground)
    }

    /// v0.28.9：进行中的传输任务数（主窗口 tabs + SFTP 独立窗口会话去重聚合；
    /// 导航栏「传输」按钮角标）
    private var activeTransferCount: Int {
        let fromTabs = appState.openTabs.compactMap {
            if case .files(let s) = $0 { return s } else { return nil }
        }
        let fromWindows = Array(appState.sidebarFileSessions.values)
        var seen = Set<UUID>()
        var sessions: [SFTPSession] = []
        for session in fromTabs + fromWindows where !seen.contains(session.id) {
            seen.insert(session.id)
            sessions.append(session)
        }
        return sessions.flatMap(\.transfers).filter { $0.state == .running }.count
    }

    /// v0.28.4：是否存在已连接的终端会话（主格或分屏格；决定右栏监控展开权限）
    /// 依赖 AppState 转发的会话相位变化（forwardPhaseChanges）——连接建立/断开
    /// 时 body 重新求值，本计算值变化驱动 onChange
    private var hasConnectedTerminal: Bool {
        appState.openTabs.contains { tab in
            if case .terminal(let s) = tab {
                return s.phase == .connected || s.panes.contains { $0.phase == .connected }
            }
            return false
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
    case snippets
    // v0.28.0：overview 移除（会话成为主入口：左栏分组树 + 中央服务器列表）；
    // v0.11.2：settings 不再是导航项（改独立设置窗口）

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .connections: return "network"
         case .files: return "folder"
         case .snippets: return "text.badge.star"
          }
    }

    var label: String {
        switch self {
        case .connections: return "会话"
        case .files: return "文件"
        case .snippets: return "片段"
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

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: vertical ? nil : 6, height: vertical ? 6 : nil)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        let t = vertical ? value.translation.height : value.translation.width
                        if let last = lastTranslation {
                            onDelta(t - last)
                        }
                        lastTranslation = t
                    }
                    .onEnded { _ in lastTranslation = nil }
            )
            .onHover { hovering in
                if hovering {
                    (vertical ? NSCursor.resizeUpDown : NSCursor.resizeLeftRight).push()
                } else {
                    NSCursor.pop()
                }
            }
            .background(
                vertical
                    ? TermFlowPalette.divider.frame(width: nil, height: 1)
                    : TermFlowPalette.divider.frame(width: 1)
            )
    }
}
