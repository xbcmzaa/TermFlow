import SwiftUI

// MARK: - 中央 Terminal Workspace（V2.0 §4）
// 服务器连接标签（§4.2）→ 终端会话标签（§4.3）→ 分屏容器（§4.4）→ 快捷命令栏（§4.8）
// Phase 3（v0.10.0）：真实终端会话（AppState.openTabs + SwiftTerm）；
//   真实会话 = 一级"服务器"标签，其分屏 pane 映射为二级终端标签。
// v0.10.1：
//   1) 移除中央区 Mock 演示服务器标签与演示终端——用户实测反馈"伪造连接实例无法关闭、
//      与真实会话混淆"；无真实会话时只显示空态引导（监控/文件栏演示数据不受影响）；
//   2) 修复标签关闭按钮：原 xmark 放在选择按钮 label 内部（点击只会切换标签，永远关不掉），
//      且挂过空操作手势占位；现关闭按钮独立于切换按钮，右键"新开同级会话"也已接真实动作。

struct TerminalWorkspaceView: View {
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var snippetStore: SnippetStore
    @ObservedObject var appState: AppState
    var onOpenSnippets: () -> Void
    var onNewSession: () -> Void
    /// 填入当前激活终端（真实优先；不带换行，回车才执行 §7.5）。返回 false = 无可用终端
    var fillActiveTerminal: (_ name: String, _ command: String) -> Bool

    // MARK: 选择模型（context.activeServerID 承载真实会话的 UUID）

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

    var body: some View {
        VStack(spacing: 0) {
            serverTabs
            if let real = activeRealSession {
                realPaneTabs(for: real)
                realPaneArea(for: real)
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

    // MARK: 一级标签：真实会话（§4.2：状态 = 色点 + 文字 + 关闭）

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

    // MARK: 空态（无任何真实会话）

    private var emptyPane: some View {
        VStack(spacing: 10) {
            Image(systemName: "terminal")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("暂无终端会话")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("在左侧「连接」面板点击会话建立 SSH 连接，或点上方「新建连接」")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TermFlowPalette.terminalBackground)
    }
}

// MARK: - 真实会话一级标签（状态色点 + 标题 + 独立关闭按钮）
// v0.10.1 修正：xmark 关闭按钮必须独立于切换按钮。原实现把 xmark 画在选择按钮 label 内，
// 点击永远命中"切换标签"；曾以 simultaneousGesture 空操作占位假装支持，实为死代码。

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

            // 独立关闭按钮：悬停显示，点击即关（与切换互不吞事件）
            Button(action: onClose) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .buttonStyle(.plain)
            .opacity(hovering ? 1 : 0)
            .disabled(!hovering)
            .padding(.trailing, 8)
            .help("关闭连接")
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
            Button("关闭连接", role: .destructive, action: onClose)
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
                .opacity(hovering ? 1 : 0)
                .disabled(!hovering)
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
