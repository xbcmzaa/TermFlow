import SwiftUI

// MARK: - 中央 Terminal Workspace（V2.0 §4）
// 服务器连接标签（§4.2）→ 终端会话标签（§4.3）→ 分屏容器（§4.4）→ 快捷命令栏（§4.8）
// Phase 3（v0.10.0）：真实终端会话（AppState.openTabs + SwiftTerm）；
//   真实会话 = 一级"服务器"标签，其分屏 pane 映射为二级终端标签。
// v0.10.1：关闭按钮独立成真按钮；中央区 Mock 演示移除（空态引导）。
// v0.11.0（Phase 4 / 收尾轮）：
//   1) 文件标签（OpenTab.files）入一级标签行，中央区切换为 SFTP 浏览器（SFTPBrowserView）；
//   2) 多层分屏：pane≥3 起自动网格布局（3 格=主格+右列上下分；4 格=2×2），分隔条可拖拽；
//   3) 广播输入：二级标签栏开关（appState.broadcastEnabled），输入经 SwiftTerm 委托同步到
//      所有已连接终端（RealTerminalHostView.send 桥）；
//   4) 激活标签常显关闭钮（inactive 悬停显隐）——Safari/VSCode 惯例，也便于键盘外操作。

struct TerminalWorkspaceView: View {
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var snippetStore: SnippetStore
    @ObservedObject var appState: AppState
    var onOpenSnippets: () -> Void
    var onNewSession: () -> Void
    /// 填入当前激活终端（真实优先；不带换行，回车才执行 §7.5）。返回 false = 无可用终端
    var fillActiveTerminal: (_ name: String, _ command: String) -> Bool

    // MARK: 分屏布局状态（工作区级；不持久化——跨启动恢复为等分，与 v0.7 口径一致）

    /// 2 格：左右占比
    @State private var hFraction: CGFloat = 0.5
    /// 3/4 格：左列（上半行）占比
    @State private var mainFraction: CGFloat = 0.55
    /// 3 格：右列上下占比
    @State private var vFraction: CGFloat = 0.5
    /// 4 格：行占比
    @State private var rowFraction: CGFloat = 0.5

    // MARK: 选择模型（context.activeServerID 统一承载终端/文件会话 UUID）

    /// 真实终端会话（一级标签）
    private var realSessions: [TerminalSession] {
        appState.openTabs.compactMap {
            if case .terminal(let s) = $0 { return s }
            return nil
        }
    }

    /// 真实文件会话（一级标签，Phase 4）
    private var fileSessions: [SFTPSession] {
        appState.openTabs.compactMap {
            if case .files(let s) = $0 { return s }
            return nil
        }
    }

    private var activeRealSession: TerminalSession? {
        realSessions.first { $0.id == context.activeServerID }
    }

    private var activeFileSession: SFTPSession? {
        fileSessions.first { $0.id == context.activeServerID }
    }

    var body: some View {
        VStack(spacing: 0) {
            serverTabs
            if let real = activeRealSession {
                realPaneTabs(for: real)
                realPaneArea(for: real)
            } else if let files = activeFileSession {
                SFTPBrowserView(
                    session: files,
                    onConnectRestored: { appState.startRestoredFileBrowser(files) },
                    onFollowTerminalCWD: { terminalCWD(for: files.config.id) }
                )
            } else {
                emptyPane
            }
            QuickCommandsBar(snippetStore: snippetStore,
                             onOpenSnippets: onOpenSnippets,
                             fill: fillActiveTerminal)
        }
        // 连接/恢复/关闭引起 appState.activeTabID 变化 → 一级标签跟随（新连接自动聚焦）
        .onChange(of: appState.activeTabID) { _, newID in
            guard let id = newID else { return }
            if realSessions.contains(where: { $0.id == id }) || fileSessions.contains(where: { $0.id == id }) {
                context.activeServerID = id
                context.activeTerminalID = id
            }
        }
        .onAppear {
            // 启动恢复的工作区：已恢复的真实标签优先展示
            if context.activeServerID == nil, let id = appState.activeTabID,
               realSessions.contains(where: { $0.id == id }) || fileSessions.contains(where: { $0.id == id }) {
                context.activeServerID = id
                context.activeTerminalID = id
            }
        }
    }

    /// 同配置活跃终端的 OSC 7 目录（SFTP「跟随终端」用；跨面板联动）
    private func terminalCWD(for configID: UUID?) -> String? {
        appState.openTabs.compactMap { if case .terminal(let t) = $0 { return t } else { return nil } }
            .first { $0.config.id == configID && $0.currentDirectory != nil }?
            .currentDirectory
    }

    // MARK: 一级标签：真实终端 + 文件会话（§4.2：状态 = 色点 + 文字 + 关闭）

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
                    },
                    onNewSameLevel: { appState.connect(session.config) }
                )
            }
            ForEach(fileSessions) { session in
                FileSessionTab(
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
            Spacer(minLength: 4)
            Button(action: onNewSession) {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 10, weight: .semibold))
                    Text("新建会话")
                        .font(.system(size: 11))
                }
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
            }
            .buttonStyle(.plain)
            .help("新建会话")
        }
        .padding(.horizontal, 8)
        .frame(height: 32)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: 真实会话二级标签：主会话 + 分屏 pane（§4.3/§4.4）+ 广播开关

    /// 一个真实会话的所有 pane（主会话在前）
    private func allPanes(of session: TerminalSession) -> [TerminalSession] {
        [session] + session.panes
    }

    private func realPaneTabs(for session: TerminalSession) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(allPanes(of: session).enumerated()), id: \.element.id) { index, pane in
                TerminalTab(
                    // v0.27.2：主格显示会话名/远端标题（OSC 0/2 上报后自动更新，如 root@host:~），
                    // 不再硬编码 "shell"；分屏格保留 shell 序号（同配置多格需可区分）
                    title: index == 0 ? pane.title : "shell \(index + 1)",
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
                        // v0.27.2：本会话临时主题（原终端格状态栏入口，随状态栏移除迁来）
                        Menu("本会话主题") {
                            Button("跟随服务器 / 全局") { pane.themeOverrideID = nil }
                            ForEach(TerminalTheme.builtins) { theme in
                                Button {
                                    pane.themeOverrideID = theme.id
                                } label: {
                                    if pane.themeOverrideID == theme.id {
                                        Label(theme.name, systemImage: "checkmark")
                                    } else {
                                        Text(theme.name)
                                    }
                                }
                            }
                        }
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
            .help(session.panes.count >= 3 ? "分屏已达上限（主会话 + 3 格）" : "新增分屏（同一服务器新开连接；≥3 格自动网格布局）")

            Spacer(minLength: 4)

            // 广播开关（§7.4：开启后本格输入同步发送到所有已连接终端，含各标签分屏 pane）
            Button {
                appState.broadcastEnabled.toggle()
            } label: {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 10))
                    .foregroundStyle(appState.broadcastEnabled ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(appState.broadcastEnabled
                  ? "广播已开启：输入同步到所有已连接终端（再点关闭）"
                  : "开启广播：输入同步发送到所有已连接终端")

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

    // MARK: 多层分屏容器（v0.11.0：1 格直铺 / 2 格左右 / 3 格主+右列 / 4 格 2×2；分隔条可拖拽）

    @ViewBuilder
    private func realPaneArea(for session: TerminalSession) -> some View {
        let panes = allPanes(of: session)
        switch panes.count {
        case ...1:
            RealTerminalPane(session: session, appState: appState, onConnectRestored: {
                appState.startRestoredTerminal(session)
            })
        case 2:
            GeometryReader { geo in
                HStack(spacing: 0) {
                    paneView(panes[0], mainSession: session)
                        .frame(width: max(220, geo.size.width * hFraction))
                    TermFlowResizeDivider { delta in
                        hFraction = Self.clamp(hFraction + delta / max(geo.size.width, 1))
                    }
                    paneView(panes[1], mainSession: session)
                }
            }
        case 3:
            GeometryReader { geo in
                HStack(spacing: 0) {
                    paneView(panes[0], mainSession: session)
                        .frame(width: max(220, geo.size.width * mainFraction))
                    TermFlowResizeDivider { delta in
                        mainFraction = Self.clamp(mainFraction + delta / max(geo.size.width, 1))
                    }
                    VStack(spacing: 0) {
                        paneView(panes[1], mainSession: session)
                            .frame(height: max(90, geo.size.height * vFraction))
                        TermFlowResizeDivider(vertical: true) { delta in
                            vFraction = Self.clamp(vFraction + delta / max(geo.size.height, 1))
                        }
                        paneView(panes[2], mainSession: session)
                    }
                }
            }
        default:   // 4 格 = 2×2
            GeometryReader { geo in
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        paneView(panes[0], mainSession: session)
                            .frame(width: geo.size.width * hFraction)
                        TermFlowResizeDivider { delta in
                            hFraction = Self.clamp(hFraction + delta / max(geo.size.width, 1))
                        }
                        paneView(panes[1], mainSession: session)
                    }
                    .frame(height: max(90, geo.size.height * rowFraction))
                    TermFlowResizeDivider(vertical: true) { delta in
                        rowFraction = Self.clamp(rowFraction + delta / max(geo.size.height, 1))
                    }
                    HStack(spacing: 0) {
                        paneView(panes[2], mainSession: session)
                            .frame(width: geo.size.width * hFraction)
                        TermFlowResizeDivider { delta in
                            hFraction = Self.clamp(hFraction + delta / max(geo.size.width, 1))
                        }
                        paneView(panes[3], mainSession: session)
                    }
                }
            }
        }
    }

    /// pane 内容：主会话带恢复连接按钮；分屏 pane 独立会话
    private func paneView(_ pane: TerminalSession, mainSession: TerminalSession) -> some View {
        RealTerminalPane(session: pane, appState: appState, onConnectRestored: pane.id == mainSession.id ? {
            appState.startRestoredTerminal(mainSession)
        } : nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private static func clamp(_ f: CGFloat) -> CGFloat { min(0.8, max(0.2, f)) }

    // MARK: 空态（无任何真实会话）

    private var emptyPane: some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("暂无终端会话")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("从左侧「会话」选择已保存会话，或新建一个 SSH 会话")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Button("新建会话", action: onNewSession)
                .buttonStyle(TermFlowPrimaryButtonStyle())
                .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TermFlowPalette.terminalBackground)
    }
}

// MARK: - 真实会话一级标签（状态色点 + 标题 + 独立关闭按钮）
// v0.10.1 修正：xmark 关闭按钮独立于切换按钮（原嵌套实现点击只会切换标签）。
// v0.11.0：激活标签常显关闭钮；非激活标签悬停显隐。

private struct RealSessionTab: View {
    @ObservedObject var session: TerminalSession
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    let onNewSameLevel: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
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
                }
                .foregroundStyle(TermFlowPalette.textPrimary)
                .padding(.leading, 10)
                .frame(height: 26)
            }
            .buttonStyle(.plain)

            // 独立关闭按钮：激活常显、非激活悬停显（点击即关，与切换互不吞事件）
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isActive || hovering ? 1 : 0)
            .disabled(!(isActive || hovering))
            .padding(.trailing, 6)
            .help("关闭会话")
        }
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
        .onHover { hovering = $0 }
        .help("\(statusText) · \(session.config.displayName)")
        .contextMenu {
            Button("新开同级会话", action: onNewSameLevel)
            Divider()
            Button("关闭会话", role: .destructive, action: onClose)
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

// MARK: - 文件会话一级标签（Phase 4：SFTP 浏览器入口）

private struct FileSessionTab: View {
    @ObservedObject var session: SFTPSession
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onSelect) {
                HStack(spacing: 6) {
                    Image(systemName: "externaldrive.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(iconTint)
                    Text(session.config.name.isEmpty ? "文件" : "文件 · \(session.config.name)")
                        .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                        .lineLimit(1)
                    Text(session.config.host)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                .foregroundStyle(TermFlowPalette.textPrimary)
                .padding(.leading, 10)
                .frame(height: 26)
            }
            .buttonStyle(.plain)

            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(isActive || hovering ? 1 : 0)
            .disabled(!(isActive || hovering))
            .padding(.trailing, 6)
            .help("关闭文件会话")
        }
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
        .onHover { hovering = $0 }
        .help("SFTP 文件管理 · \(session.config.displayName) · \(statusText)")
        .contextMenu {
            Button("关闭会话", role: .destructive, action: onClose)
        }
    }

    private var iconTint: Color {
        switch session.phase {
        case .connected: return TermFlowPalette.accent
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle, .closed: return TermFlowPalette.textTertiary
        }
    }

    private var statusText: String {
        switch session.phase {
        case .connected: return "在线"
        case .connecting: return "连接中"
        case .failed: return "失败"
        case .idle, .closed: return "离线"
        }
    }
}

// MARK: - 终端会话标签（点击切换会话；右键菜单：新开/关闭）
// v0.8.1 修正沿用：Menu+onTapGesture 会进入菜单跟踪态吞点击，故 Button 切换 + contextMenu 右键。
// v0.10.1 修正：关闭按钮从选择按钮 label 内部移出（嵌套 Button 命中不可靠），独立成按钮。

private struct TerminalTab<MenuContent: View>: View {
    let title: String
    let isActive: Bool
    let onSelect: () -> Void
    let onClose: (() -> Void)?
    @ViewBuilder let menu: () -> MenuContent
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 2) {
            Button(action: onSelect) {
                Text(title)
                    .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                    .lineLimit(1)
                    .foregroundStyle(isActive ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                    .padding(.leading, 10)
                    .frame(height: 24)
            }
            .buttonStyle(.plain)

            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 7, weight: .bold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .buttonStyle(.plain)
                .opacity(isActive || hovering ? 1 : 0)
                .disabled(!(isActive || hovering))
                .padding(.trailing, 6)
                .help("关闭")
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isActive ? TermFlowPalette.rowSelected : (hovering ? TermFlowPalette.rowHover : Color.clear))
        )
        .contextMenu { menu() }
        .onHover { hovering = $0 }
        .help(title)
    }
}
