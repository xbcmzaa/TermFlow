import SwiftUI

// MARK: - 中央 Terminal Workspace（V2.0 §4）
// 服务器连接标签（§4.2）→ 终端会话标签（§4.3）→ 分屏容器（§4.4）→ 快捷命令栏（§4.8）

struct TerminalWorkspaceView: View {
    @ObservedObject var engine: MockDataEngine
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var snippetStore: SnippetStore
    var onOpenSnippets: () -> Void
    @State private var splitEnabled = true
    /// 左格占比（0.2–0.8；本阶段不持久化，V2.0 §4.4）
    @State private var splitFraction: CGFloat = 0.5

    /// 活跃服务器（无显式选择时取第一台已连接的）
    private var activeServer: MockServer? {
        if let id = context.activeServerID, let s = engine.servers.first(where: { $0.id == id }) { return s }
        return engine.servers.first { $0.status == .connected } ?? engine.servers.first
    }

    private var activeTerminals: [MockTerminalSession] {
        guard let server = activeServer else { return [] }
        return engine.terminals.filter { $0.serverID == server.id }
    }

    private var activeTerminal: MockTerminalSession? {
        if let id = context.activeTerminalID, let t = engine.terminals.first(where: { $0.id == id }) { return t }
        return activeTerminals.first
    }

    /// 分屏第二格：跨服务器演示（数据库 ↔ Web 巡检同屏，§4.4 多服务器分屏）
    private var secondaryTerminal: MockTerminalSession? {
        guard let server = activeServer else { return nil }
        if let other = engine.terminals.first(where: { $0.serverID != server.id && $0.title != activeTerminal?.title }),
           let otherServer = engine.servers.first(where: { $0.id == other.serverID }), otherServer.status == .connected {
            return other
        }
        return activeTerminals.first { $0.id != activeTerminal?.id }
    }

    var body: some View {
        VStack(spacing: 0) {
            serverTabs
            if let server = activeServer {
                terminalTabs(for: server)
            }
            // 分屏容器（v0.8.2 修正：弃用 HSplitView——AppKit 后端在结构性切换时会残留
            // "幽灵视图"（屏幕与 SwiftUI 状态脱节、吞点击，用户表现为分屏开关失灵）；
            // 改纯 SwiftUI：HStack + 自研拖宽分隔条，宽度比例可控，Phase 2 可直接持久化）
            if splitEnabled, let primary = activeTerminal, let secondary = secondaryTerminal, primary.id != secondary.id {
                GeometryReader { geo in
                    HStack(spacing: 0) {
                        pane(primary)
                            .frame(width: max(240, geo.size.width * splitFraction))
                        TermFlowResizeDivider { delta in
                            let f = splitFraction + delta / max(geo.size.width, 1)
                            splitFraction = min(0.8, max(0.2, f))
                        }
                        pane(secondary)
                    }
                }
            } else if let primary = activeTerminal {
                pane(primary)
            } else {
                emptyPane
            }
            QuickCommandsBar(engine: engine, context: context, snippetStore: snippetStore, onOpenSnippets: onOpenSnippets)
        }
    }

    // MARK: 服务器连接标签（§4.2：状态 = 色点 + 文字，不只靠颜色）

    private var serverTabs: some View {
        HStack(spacing: 2) {
            ForEach(engine.servers.filter { $0.status != .idle }) { server in
                ServerTab(
                    server: server,
                    isActive: server.id == activeServer?.id,
                    onSelect: {
                        context.activeServerID = server.id
                        context.activeTerminalID = engine.terminals.first(where: { $0.serverID == server.id })?.id
                    },
                    onClose: nil   // Phase 1 Mock：断开动作在 Phase 3 接真实会话
                )
            }
            Spacer(minLength: 4)
            Button {
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                    Text("新建连接")
                        .font(.system(size: 11))
                }
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
            }
            .buttonStyle(.plain)
            .help("新建连接（Session 编辑器 · Phase 2）")
        }
        .padding(.horizontal, 8)
        .frame(height: 34)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 终端会话标签（§4.3）

    private func terminalTabs(for server: MockServer) -> some View {
        HStack(spacing: 2) {
            ForEach(activeTerminals) { terminal in
                TerminalTab(
                    title: terminal.title,
                    isActive: terminal.id == activeTerminal?.id,
                    onSelect: { context.activeTerminalID = terminal.id },
                    onClose: nil,       // 关闭会话 Phase 3 接真实生命周期
                    menu: {
                        Button("重命名…") {}
                        Button("复制会话") {}
                        Divider()
                        Button("关闭", role: .destructive) {}
                    }
                )
            }
            Button {
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("新建终端会话（Phase 3）")

            Spacer(minLength: 4)

            // 分屏开关（§4.4：水平分屏演示；多层分屏 Phase 2+）
            // v0.8.2：不再包 withAnimation——结构性切换即时完成，避免任何过渡残影
            Button {
                splitEnabled.toggle()
            } label: {
                Image(systemName: splitEnabled ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
                    .font(.system(size: 11))
                    .foregroundStyle(splitEnabled ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                    .frame(width: 26, height: 24)
            }
            .buttonStyle(.plain)
            .help(splitEnabled ? "关闭分屏" : "水平分屏")
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 终端格（分屏单元；独立终端会话，互不干扰）

    private func pane(_ terminal: MockTerminalSession) -> some View {
        VStack(spacing: 0) {
            // 格头：会话标识 + 状态（分屏中可区分不同服务器）
            HStack(spacing: 6) {
                Circle().fill(serverDot(terminal.serverID)).frame(width: 5, height: 5)
                Text(paneTitle(terminal))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Spacer()
                Text(terminal.cwd)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(height: 22)
            .background(TermFlowPalette.panelSubBackground)

            MockTerminalView(terminal: terminal, engine: engine)
        }
        .frame(minWidth: 240, minHeight: 120)
        .background(TermFlowPalette.terminalBackground)
    }

    private func paneTitle(_ terminal: MockTerminalSession) -> String {
        guard let server = engine.servers.first(where: { $0.id == terminal.serverID }) else { return terminal.title }
        return "\(server.name) · \(terminal.title)"
    }

    private func serverDot(_ id: UUID) -> Color {
        switch engine.servers.first(where: { $0.id == id })?.status {
        case .connected: return TermFlowPalette.statusOK
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        default: return TermFlowPalette.textTertiary
        }
    }

    private var emptyPane: some View {
        VStack(spacing: 10) {
            Image(systemName: "terminal")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("选择左侧服务器建立连接")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TermFlowPalette.terminalBackground)
    }
}

// MARK: - 服务器标签（连接上下文标签）

private struct ServerTab: View {
    let server: MockServer
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: (() -> Void)?
    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 6) {
                Circle().fill(dotColor).frame(width: 6, height: 6)
                Text(server.name)
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)
                Text(server.host)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            .foregroundStyle(TermFlowPalette.textPrimary)
            .padding(.horizontal, 10)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isActive ? TermFlowPalette.panelBackground : (hovering ? TermFlowPalette.rowHover : Color.clear))
            )
            .overlay(alignment: .top) {
                if isActive {
                    RoundedRectangle(cornerRadius: 1).fill(TermFlowPalette.accent).frame(height: 2)
                        .padding(.horizontal, 6)
                }
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("\(server.status.label) · \(server.displayTitle)")
    }

    private var dotColor: Color {
        switch server.status {
        case .connected: return TermFlowPalette.statusOK
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle: return TermFlowPalette.textTertiary
        }
    }
}

// MARK: - 终端会话标签（点击切换会话；右键菜单：重命名/复制/关闭）
// v0.8.1 修正：原实现用 Menu+onTapGesture——点击标签会弹出菜单并进入菜单跟踪态，
// 跟踪态会吞掉后续点击（极端时卡死=整窗点不动）。改为 Button 切换 + contextMenu 右键操作。

private struct TerminalTab<MenuContent: View>: View {
    let title: String
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: (() -> Void)?
    @ViewBuilder let menu: () -> MenuContent
    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)
                if onClose != nil {
                    Image(systemName: "xmark")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .opacity(hovering ? 1 : 0)
                }
            }
            .foregroundStyle(isActive ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isActive ? TermFlowPalette.rowSelected : (hovering ? TermFlowPalette.rowHover : Color.clear))
            )
        }
        .buttonStyle(.plain)
        .contextMenu { menu() }
        .onHover { hovering = $0 }
        .help(title)
    }
}

// MARK: - 伪终端（Mock 输出渲染 + 待确认命令 + 光标闪烁）
// Phase 3 替换为 SwiftTerm 真实终端宿主，行渲染结构对齐真实 OSC 解析
// （旧 TerminalHostView/TerminalPageView 已于 v0.9.1 随旧 UI 清理移除）

struct MockTerminalView: View {
    let terminal: MockTerminalSession
    @ObservedObject var engine: MockDataEngine
    @State private var cursorVisible = true

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(terminal.lines) { line in
                        lineView(line)
                            .id(line.id)
                    }
                    // 待确认命令（§4.8/§7.5：默认填入不执行，用户检查后回车）
                    if let pending = terminal.pendingCommand {
                        HStack(spacing: 0) {
                            Text("$ ")
                                .foregroundStyle(TermFlowPalette.statusOK)
                            Text(pending)
                                .foregroundStyle(TermFlowPalette.textPrimary)
                            cursor
                        }
                        .font(.system(size: 12, design: .monospaced))
                        .id("pending")
                    }
                    Color.clear.frame(height: 8).id("tail")
                }
                .padding(10)
            }
            .onChange(of: terminal.lines.count) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("tail", anchor: .bottom) }
            }
            .onAppear {
                proxy.scrollTo("tail", anchor: .bottom)
            }
        }
        .background(TermFlowPalette.terminalBackground)
        .overlay(alignment: .bottom) {
            if terminal.pendingCommand != nil {
                pendingBar
            }
        }
        .onReceive(Timer.publish(every: 0.6, on: .main, in: .common).autoconnect()) { _ in
            cursorVisible.toggle()
        }
    }

    private var cursor: some View {
        RoundedRectangle(cornerRadius: 1)
            .fill(TermFlowPalette.textPrimary)
            .frame(width: 7, height: 14)
            .opacity(cursorVisible ? 1 : 0)
            .padding(.leading, 1)
    }

    /// 待确认提示条：说明行为 + 执行按钮（§4.8：默认不自动回车）
    private var pendingBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.cursor.insertion")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.accent)
            Text("已填入命令（未执行）— 检查参数后按 ⏎ 或点“执行”")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer()
            Button {
                engine.confirmPendingCommand(into: terminal.id)
            } label: {
                Text("执行 ⏎")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(TermFlowPalette.accent.clipShape(Capsule()))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: [])
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(TermFlowPalette.panelSubBackground.opacity(0.95))
        .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    @ViewBuilder
    private func lineView(_ line: MockLine) -> some View {
        switch line.kind {
        case .url:
            // §4.7：URL 染色可点（系统浏览器打开）
            HStack(spacing: 0) {
                Text(line.text.components(separatedBy: "https://").first ?? "")
                if let url = URL(string: line.text.components(separatedBy: " ").last ?? ""),
                   line.text.contains("https://") {
                    Button {
                        NSWorkspace.shared.open(url)
                    } label: {
                        Text("https://" + (url.host ?? "") + (url.path == "/" ? "" : url.path))
                            .underline()
                            .foregroundStyle(TermFlowPalette.accent)
                    }
                    .buttonStyle(.plain)
                    .help("在浏览器打开")
                }
            }
            .font(.system(size: 12, design: .monospaced))
        default:
            Text(line.text)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(lineColor(line.kind))
        }
    }

    private func lineColor(_ kind: MockLineKind) -> Color {
        switch kind {
        case .plain: return TermFlowPalette.textPrimary.opacity(0.88)
        case .prompt: return TermFlowPalette.statusOK
        case .command: return TermFlowPalette.accent
        case .error: return TermFlowPalette.statusError
        case .url: return TermFlowPalette.accent
        case .path: return TermFlowPalette.statusInfo
        case .comment: return TermFlowPalette.textTertiary
        case .success: return TermFlowPalette.statusOK
        }
    }
}
