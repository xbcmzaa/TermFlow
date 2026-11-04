import SwiftUI

// MARK: - TermFlow 主工作台（V2.0 §2 三栏布局，UI Phase 1 / Mock 数据）
// 结构：GlobalToolbar + (GlobalNavigationRail | FileWorkspace | TerminalWorkspace | MonitorWorkspace) + GlobalBottomBar
// 布局状态：WorkspaceContextModel（宽度/可见性持久化）；红绿灯融合沿用 v0.7.1 titleBarReserve

struct MainWorkspaceView: View {
    // Phase 2：真实库注入（会话/片段）；服务层 Phase 3 接终端/监控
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
                TerminalWorkspaceView(engine: engine, context: context, snippetStore: snippetStore, onOpenSnippets: { railSelection = .snippets })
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

            GlobalBottomBar(context: context, engine: engine)
        }
        // 裸 ignoresSafeArea（v0.8.1 修正：带 .container 参数时布局不扩展进标题栏，
        // 顶部会留 28pt 系统底色带；裸调用 + 顺序前置让工具栏真正从 y=0 铺满）
        .ignoresSafeArea()
        .background(TermFlowPalette.windowBackground)
        .preferredColorScheme(settings.colorScheme)
        .overlay {
            if showCommandPalette {
                TermFlowCommandPalette(
                    context: context, engine: engine,
                    sessionStore: sessionStore, snippetStore: snippetStore,
                    onNewSession: onNewSession, onEditSession: onEditSession,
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
                                onNewSession: onNewSession, onEditSession: onEditSession)
            case .files:
                FileWorkspaceView(engine: engine, context: context)
            case .snippets:
                SnippetsPane(engine: engine, context: context, snippetStore: snippetStore)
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
        MonitorWorkspaceView(engine: engine, context: context)
            .padding(.top, TermFlowPalette.titleBarReserve)
            .frame(width: CGFloat(context.layout.rightPanelWidth))
            .background(TermFlowPalette.panelBackground)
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
