import SwiftUI

// MARK: - 中央 Terminal Workspace（V2.0 §4）
// 服务器连接标签（§4.2）→ 终端会话标签（§4.3）→ 分屏容器（§4.4）→ 快捷命令栏（§4.8）
// Phase 3（v0.10.0）：真实终端会话（AppState.openTabs + SwiftTerm）与演示服务器并列；
// 真实会话 = 一级"服务器"标签，其分屏 pane 映射为二级终端标签；Mock 演示区保持不变。

struct TerminalWorkspaceView: View {
    @ObservedObject var engine: MockDataEngine
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var snippetStore: SnippetStore
    @ObservedObject var appState: AppState
    var onOpenSnippets: () -> Void
    var onNewSession: () -> Void
    /// 填入当前激活终端（真实优先；不带换行，回车才执行 §7.5）。返回 false = 无可用终端
    var fillActiveTerminal: (_ name: String, _ command: String) -> Bool

    @State private var splitEnabled = true
    /// Mock 分屏左格占比（0.2–0.8；本阶段不持久化，V2.0 §4.4）
    @State private var splitFraction: CGFloat = 0.5

    // MARK: 选择模型（context.activeServerID 统一承载 Mock 服务器与真实会话的 UUID）

    /// 真实终端会话（一级标签）
    private var realSessions: [TerminalSession] {
        appState.openTabs.compactMap {
            if case .terminal(let s) = $0 { return s }
            return nil
        }
    }

    private var activeRealSession: TerminalSession? {
        realSessions.first { $0.id == context.activeServerID }
    }

    private var activeMockServer: MockServer? {
        if let id = context.activeServerID, let s = engine.servers.first(where: { $0.id == id }) { return s }
        return engine.servers.first { $0.status == .connected } ?? engine.servers.first
    }

    private var activeTerminals: [MockTerminalSession] {
        guard let server = activeMockServer else { return [] }
        return engine.terminals.filter { $0.serverID == server.id }
    }

    private var activeMockTerminal: MockTerminalSession? {
        if let id = context.activeTerminalID, let t = engine.terminals.first(where: { $0.id == id }) { return t }
        return activeTerminals.first
    }

    /// Mock 分屏第二格：跨服务器演示（数据库 ↔ Web 巡检同屏，§4.4 多服务器分屏）
    private var secondaryMockTerminal: MockTerminalSession? {
        guard let server = activeMockServer else { return nil }
        if let other = engine.terminals.first(where: { $0.serverID != server.id && $0.title != activeMockTerminal?.title }),
           let otherServer = engine.servers.first(where: { $0.id == other.serverID }), otherServer.status == .connected {
            return other
        }
        return activeTerminals.first { $0.id != activeMockTerminal?.id }
    }

    var body: some View {
        VStack(spacing: 0) {
            serverTabs
            if let real = activeRealSession {
                realPaneTabs(for: real)
                realPaneArea(for: real)
            } else {
                if let server = activeMockServer {
                    terminalTabs(for: server)
                }
                mockPaneArea
            }
            QuickCommandsBar(snippetStore: snippetStore,
                             onOpenSnippets: onOpenSnippets,
                             fill: fillActiveTerminal)
        }
        // 连接/恢复/关闭引起 appState.activeTabID 变化 → 一级标签跟随（新连接自动聚焦）
        .onChange(of: appState.activeTabID) { _, newID in
            guard let id = newID else { return }
            if realSessions.contains(where: { $0.id == id }) {
                context.activeServerID = id
                context.activeTerminalID = id
            }
        }
        .onAppear {
            // 启动恢复的工作区：已恢复的真实标签优先展示
            if context.activeServerID == nil, let id = appState.activeTabID,
               realSessions.contains(where: { $0.id == id }) {
                context.activeServerID = id
                context.activeTerminalID = id
            }
        }
    }

    // MARK: 一级标签：真实会话 + 演示服务器（§4.2：状态 = 色点 + 文字）

    private var serverTabs: some View {
        HStack(spacing: 2) {
            ForEach(realSessions) { session in
                RealSessionTab(
                    session: session,
                    isActive: session.id == context.activeServerID,
                    onSelect: {
                        context.activeServerID = session.id
                        context.activeTerminalID = session.id
                    },
                    onClose: {
                        appState.closeTab(id: session.id)
                        if context.activeServerID == session.id { context.activeServerID = nil }
                    }
                )
            }
            ForEach(engine.servers.filter { $0.status != .idle }) { server in
                ServerTab(
                    server: server,
                    isActive: server.id == activeMockServer?.id && activeRealSession == nil,
                    onSelect: {
                        context.activeServerID = server.id
                        context.activeTerminalID = engine.terminals.first(where: { $0.serverID == server.id })?.id
                    },
                    onClose: nil
                )
            }
            Spacer(minLength: 4)
            Button(action: onNewSession) {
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
            .help("新建连接（会话编辑器）")
        }
        .padding(.horizontal, 8)
        .frame(height: 34)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 真实会话二级标签：主会话 + 分屏 pane（§4.3/§4.4）

    /// 一个真实会话的所有 pane（主会话在前）
    private func allPanes(of session: TerminalSession) -> [TerminalSession] {
        [session] + session.panes
    }

    private func realPaneTabs(for session: TerminalSession) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(allPanes(of: session).enumerated()), id: \.element.id) { index, pane in
                TerminalTab(
                    title: index == 0 ? "shell" : "shell \(index + 1)",
                    isActive: activePaneID(of: session) == pane.id,
                    onSelect: { context.activeTerminalID = pane.id },
                    onClose: {
                        if index == 0 {
                            appState.closeTab(id: session.id)
                            context.activeServerID = nil
                        } else {
                            appState.closePane(of: session, paneID: pane.id)
                            if context.activeTerminalID == pane.id { context.activeTerminalID = session.id }
                        }
                    },
                    menu: {
                        Button("新开同级会话") { appState.connect(session.config) }
                        Divider()
                        Button("关闭", role: .destructive) {
                            if index == 0 {
                                appState.closeTab(id: session.id)
                                context.activeServerID = nil
                            } else {
                                appState.closePane(of: session, paneID: pane.id)
                                if context.activeTerminalID == pane.id { context.activeTerminalID = session.id }
                            }
                        }
                    }
                )
            }
            // 新增分屏 pane（同一配置新开连接；最多 3 个附加格）
            Button {
                _ = appState.splitTerminal(session)
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(session.panes.count >= 3 || session.isEnded)
            .help(session.panes.count >= 3 ? "分屏已达上限（主会话 + 3 格）" : "新增分屏（同一服务器新开连接）")

            Spacer(minLength: 4)

            // 已打开的 pane 总数徽标
            Text("\(allPanes(of: session).count) 格")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.trailing, 4)
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private func activePaneID(of session: TerminalSession) -> UUID {
        if let id = context.activeTerminalID, allPanes(of: session).contains(where: { $0.id == id }) {
            return id
        }
        return session.id
    }

    /// 真实终端格容器：单格直铺；多格等宽横排 + 分隔条
    @ViewBuilder
    private func realPaneArea(for session: TerminalSession) -> some View {
        let panes = allPanes(of: session)
        if panes.count <= 1 {
            RealTerminalPane(session: session, onConnectRestored: {
                appState.startRestoredTerminal(session)
            })
        } else {
            HStack(spacing: 0) {
                ForEach(Array(panes.enumerated()), id: \.element.id) { index, pane in
                    if index > 0 {
                        TermFlowResizeDivider { _ in }
                    }
                    RealTerminalPane(session: pane, onConnectRestored: index == 0 ? {
                        appState.startRestoredTerminal(session)
                    } : nil)
                        .frame(maxWidth: .infinity)
                }
            }
        }
    }

    // MARK: Mock 分屏容器（v0.8.2 修正沿用：弃用 HSplitView——AppKit 后端在结构性切换时
    // 会残留"幽灵视图"（屏幕与 SwiftUI 状态脱节、吞点击）；纯 SwiftUI 分隔条）

    @ViewBuilder
    private var mockPaneArea: some View {
        if splitEnabled, let primary = activeMockTerminal, let secondary = secondaryMockTerminal, primary.id != secondary.id {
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
        } else if let primary = activeMockTerminal {
            pane(primary)
        } else {
            emptyPane
        }
    }

    // MARK: 终端会话标签（§4.3；Mock 模式）

    private func terminalTabs(for server: MockServer) -> some View {
        HStack(spacing: 2) {
            ForEach(activeTerminals) { terminal in
                TerminalTab(
                    title: terminal.title,
                    isActive: terminal.id == activeMockTerminal?.id,
                    onSelect: { context.activeTerminalID = terminal.id },
                    onClose: nil,       // Mock 演示会话无生命周期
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
            .help("演示终端固定四条；新建真实终端请用左侧连接面板（Phase 3 已接通）")

            Spacer(minLength: 4)

            // Mock 分屏开关（§4.4：水平分屏演示）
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

    // MARK: Mock 终端格

    private func pane(_ terminal: MockTerminalSession) -> some View {
        VStack(spacing: 0) {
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
            Text("点击左侧「连接」面板中的会话建立 SSH 连接")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("下方演示服务器为 UI 演示数据")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TermFlowPalette.terminalBackground)
    }
}

// MARK: - 真实会话一级标签（状态色点 + 标题 + 关闭）

private struct RealSessionTab: View {
    @ObservedObject var session: TerminalSession
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 6) {
                Circle().fill(dotColor).frame(width: 6, height: 6)
                Text(session.title)
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)
                Text(session.config.host)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                if hovering {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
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
        .simultaneousGesture(
            // 悬停出现的 xmark 关闭（避免与切换点击冲突，仅命中图标区域）
            TapGesture().onEnded { _ in }
        )
        .help("\(statusText) · \(session.config.displayName)")
        .contextMenu {
            Button("新开同级会话") { session.config /* 由外层处理 */ }
                .disabled(true)
            Divider()
            Button("关闭连接", role: .destructive) { onClose() }
        }
    }

    private var dotColor: Color {
        switch session.phase {
        case .connected: return TermFlowPalette.statusOK
        case .connecting, .reconnecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle, .closed: return TermFlowPalette.textTertiary
        }
    }

    private var statusText: String {
        switch session.phase {
        case .connected: return "在线"
        case .connecting: return "连接中"
        case .reconnecting: return "重连中"
        case .failed: return "失败"
        case .idle, .closed: return "离线"
        }
    }
}

// MARK: - 服务器标签（Mock 演示；连接上下文标签）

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
        .help("\(server.status.label) · \(server.displayTitle)（演示数据）")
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
                    Button(action: onClose!) {
                        Image(systemName: "xmark")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .opacity(hovering ? 1 : 0)
                    .help("关闭")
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
// 真实会话使用 RealTerminalPane（SwiftTerm）；本视图仅服务演示数据区。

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
