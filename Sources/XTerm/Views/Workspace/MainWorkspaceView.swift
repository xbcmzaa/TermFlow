import SwiftUI

// MARK: - TermFlow 主工作台（V2.0 §2 三栏布局）
// 结构：GlobalToolbar + (GlobalNavigationRail | FileWorkspace | TerminalWorkspace | MonitorWorkspace) + GlobalBottomBar
// 布局状态：WorkspaceContextModel（宽度/可见性持久化）；红绿灯融合沿用 v0.7.1 titleBarReserve
// Phase 2：连接/片段面板接真实 SQLite 库
// Phase 3（v0.10.0）：真实终端会话接入中央区/监控/底栏/文件栏（OSC 7）；
//         appState（v0.7 会话编排层）经依赖注入进入工作台

struct MainWorkspaceView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var sessionStore: SessionStore
    @ObservedObject var snippetStore: SnippetStore
    var onNewSession: () -> Void
    var onEditSession: (SessionConfig) -> Void

    @StateObject private var context = WorkspaceContextModel()
    @StateObject private var engine = MockDataEngine()
    @StateObject private var settings = TerminalSettings.shared
    @State private var railSelection: RailItem = .files
    @State private var showCommandPalette = false

    var body: some View {
        VStack(spacing: 0) {
            GlobalToolbar(
                context: context,
                railSelection: $railSelection,
                onOpenPalette: { showCommandPalette = true }
            )

            HStack(spacing: 0) {
                GlobalNavigationRail(selection: $railSelection, context: context)
                    .padding(.top, TermFlowPalette.titleBarReserve)

                if context.layout.leftPanelVisible {
                    leftColumn
                }

                // 中央终端工作区：窗口宽度不足时优先保证此区域（V2.0 §2.2）
                TerminalWorkspaceView(engine: engine, context: context, snippetStore: snippetStore,
                                      appState: appState,
                                      onOpenSnippets: { railSelection = .snippets },
                                      onNewSession: onNewSession,
                                      fillActiveTerminal: fillActiveTerminal)
                    .padding(.top, TermFlowPalette.titleBarReserve)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(TermFlowPalette.panelBackground)

                if context.layout.rightPanelVisible {
                    TermFlowResizeDivider { delta in
                        context.setRightPanelWidth(context.layout.rightPanelWidth + Double(delta))
                    }
                    monitorColumn
                }
            }
            .frame(maxHeight: .infinity)

            GlobalBottomBar(context: context, engine: engine, appState: appState)
        }
        // 裸 ignoresSafeArea（v0.8.1 修正：带 .container 参数时布局不扩展进标题栏，
        // 顶部会留 28pt 系统底色带；裸调用 + 顺序前置让工具栏真正从 y=0 铺满）
        .ignoresSafeArea()
        .background(TermFlowPalette.windowBackground)
        .preferredColorScheme(settings.colorScheme)
        // 启动恢复上次工作区（仅恢复标签结构，不自动重连——用户逐个点击连接）
        .onAppear {
            appState.restoreWorkspaceIfAvailable()
        }
        .overlay {
            if showCommandPalette {
                TermFlowCommandPalette(
                    context: context, engine: engine,
                    sessionStore: sessionStore, snippetStore: snippetStore,
                    appState: appState,
                    onNewSession: onNewSession, onEditSession: onEditSession,
                    fillSnippet: fillActiveTerminal,
                    railSelection: $railSelection, isPresented: $showCommandPalette
                )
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
    }

    // MARK: 左栏（导航项决定内容：文件 / 连接 / 片段 / Workspace 概览）

    private var leftColumn: some View {
        Group {
            switch railSelection {
            case .workspace:
                WorkspaceOverviewPane(engine: engine, sessionStore: sessionStore, snippetStore: snippetStore)
            case .connections:
                ConnectionsPane(engine: engine, context: context, sessionStore: sessionStore,
                                onNewSession: onNewSession, onEditSession: onEditSession,
                                onConnect: { config in appState.connect(config) })
            case .files:
                FileWorkspaceView(engine: engine, context: context, appState: appState)
            case .snippets:
                SnippetsPane(snippetStore: snippetStore, fillSnippet: fillActiveTerminal)
            case .settings:
                WorkspaceSettingsPane()
            }
        }
        .padding(.top, TermFlowPalette.titleBarReserve)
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
        MonitorWorkspaceView(engine: engine, context: context, appState: appState)
            .padding(.top, TermFlowPalette.titleBarReserve)
            .frame(width: CGFloat(context.layout.rightPanelWidth))
            .background(TermFlowPalette.panelBackground)
    }

    // MARK: 统一填入调度（§7.5：真实终端优先且不带换行；无真实会话回退 Mock 演示）

    private func fillActiveTerminal(_ name: String, _ command: String) -> Bool {
        // 1) 真实终端：当前激活 pane → 活跃会话主 pane
        if let session = activeRealSessionForFill, session.phase == .connected {
            let target = activeRealPane(in: session) ?? session
            target.send(Array(command.utf8))   // 不带换行：填入不执行
            return true
        }
        // 2) Mock 演示终端回退
        if let id = mockFillTargetID {
            engine.typeRaw(into: id, name: name, command: command)
            return true
        }
        return false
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

    /// Mock 回退目标：演示终端
    private var mockFillTargetID: UUID? {
        if let id = context.activeTerminalID, engine.terminals.contains(where: { $0.id == id }) {
            return id
        }
        let serverID = context.activeServerID ?? engine.servers.first?.id
        return engine.terminals.first(where: { $0.serverID == serverID })?.id ?? engine.terminals.first?.id
    }
}

// MARK: - 全局导航栏项

enum RailItem: String, CaseIterable, Identifiable {
    case workspace
    case connections
    case files
    case snippets
    case settings

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .workspace: return "square.grid.2x2"
        case .connections: return "network"
        case .files: return "folder"
        case .snippets: return "text.badge.star"
        case .settings: return "gearshape"
        }
    }

    var label: String {
        switch self {
        case .workspace: return "Workspace"
        case .connections: return "连接"
        case .files: return "文件"
        case .snippets: return "片段"
        case .settings: return "设置"
        }
    }
}

// MARK: - 可拖宽分隔条（与旧 UI ResizeDivider 同交互模式；三栏布局共用）

struct TermFlowResizeDivider: View {
    let onDelta: (CGFloat) -> Void
    @State private var lastTranslation: CGFloat? = nil

    var body: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 4)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        let t = value.translation.width
                        if let last = lastTranslation {
                            onDelta(t - last)
                        }
                        lastTranslation = t
                    }
                    .onEnded { _ in lastTranslation = nil }
            )
            .onHover { hovering in
                if hovering {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .background(TermFlowPalette.divider.frame(width: 1))
    }
}
