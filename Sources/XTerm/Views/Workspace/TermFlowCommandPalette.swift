import SwiftUI

// MARK: - TermFlow 命令面板（V2.0 §8）
// Phase 2（v0.9.0）：↑↓ 完整键盘导航、真实会话（编辑/新建）与片段（填入终端）命令组、
// 分组索引全局化（修复 Phase 1 组内局部索引与全局选中错位）
// Phase 3（v0.10.0）：会话「连接」直连 SSH；片段填入真实终端优先；新建终端=活跃会话分屏
// v0.11.0：打开即自动聚焦搜索框（@FocusState）；SFTP 浏览器/多层分屏接真实动作（Phase 4）

struct TermFlowCommandPalette: View {
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var sessionStore: SessionStore
    @ObservedObject var snippetStore: SnippetStore
    @ObservedObject var appState: AppState
    var onNewSession: () -> Void
    var onEditSession: (SessionConfig) -> Void
    /// 填入当前激活终端（真实优先，回车才执行 §7.5）
    var fillSnippet: (_ name: String, _ command: String) -> Bool
    /// 打开 SFTP 浏览器（活跃终端配置）；返回 false = 无可用会话
    var onOpenSFTP: () -> Bool
    @Binding var railSelection: RailItem
    @Binding var isPresented: Bool

    @State private var searchText = ""
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool
    @StateObject private var settings = TerminalSettings.shared

    private struct PaletteEntry: Identifiable {
        let id = UUID()
        let group: String
        let icon: String
        let title: String
        let subtitle: String?
        let shortcut: String?
        let disabledNote: String?
        let action: (() -> Void)?
    }

    /// 分组后的条目（携带全局索引——修复 Phase 1 组内局部索引与全局选中错位）
    private var groupedEntries: [(group: String, items: [(globalIndex: Int, entry: PaletteEntry)])] {
        let grouped = Dictionary(grouping: entries, by: \.group)
        let order = ["会话", "片段", "服务器", "视图", "外观", "工作区"]
        return order.compactMap { group in
            guard let items = grouped[group], !items.isEmpty else { return nil }
            let global = items.enumerated().map { (globalIndex: $0.offset, entry: $0.element) }
            return (group, global)
        }
    }

    private var entries: [PaletteEntry] {
        var list: [PaletteEntry] = []

        // 会话（真实库；Phase 3：点击连接/编辑均可直接操作）
        list.append(PaletteEntry(
            group: "会话", icon: "plus.circle",
            title: "新建会话", subtitle: "名称/主机/认证/跳板机",
            shortcut: nil, disabledNote: nil, action: onNewSession
        ))
        for config in sessionStore.sessions {
            list.append(PaletteEntry(
                group: "会话", icon: "terminal",
                title: "连接「\(config.displayName)」",
                subtitle: config.authSummary,
                shortcut: nil, disabledNote: nil,
                action: { appState.connect(config) }
            ))
        }
        for config in sessionStore.sessions {
            list.append(PaletteEntry(
                group: "会话", icon: "pencil.circle",
                title: "编辑「\(config.displayName)」",
                subtitle: config.authSummary,
                shortcut: nil,
                disabledNote: nil,
                action: { onEditSession(config) }
            ))
        }

        // 片段（真实库；填入当前终端——真实会话优先，回车执行 §7.5）
        for snippet in snippetStore.snippets.prefix(10) {
            list.append(PaletteEntry(
                group: "片段", icon: "text.badge.star",
                title: "填入「\(snippet.name)」",
                subtitle: snippet.content,
                shortcut: nil, disabledNote: nil,
                action: { _ = fillSnippet(snippet.name, snippet.content) }
            ))
        }

        // 视图操作（hasActiveTerminal 提前声明：视图/工作区两组共用）
        var hasActiveTerminal = false
        if case .terminal(let s)? = appState.activeTab, s.phase == .connected {
            hasActiveTerminal = true
        }
        // v0.28.4：右栏监控展开权限（与主窗口同口径：任意终端主格/分屏格已连接）
        let hasConnectedTerminal = appState.openTabs.contains { tab in
            if case .terminal(let s) = tab {
                return s.phase == .connected || s.panes.contains { $0.phase == .connected }
            }
            return false
        }
        let rightMonitorAllowed = hasConnectedTerminal || context.layout.rightPanelVisible
        list.append(contentsOf: [
            PaletteEntry(group: "视图", icon: "sidebar.leading",
                         title: context.layout.leftPanelVisible ? "折叠左侧文件面板" : "展开左侧文件面板",
                         subtitle: nil, shortcut: nil, disabledNote: nil,
                         action: { context.toggleLeftPanel() }),
            PaletteEntry(group: "视图", icon: "sidebar.trailing",
                         title: context.layout.rightPanelVisible ? "折叠右侧监控面板" : "展开右侧监控面板",
                         subtitle: nil, shortcut: nil,
                         disabledNote: rightMonitorAllowed ? nil : "连接服务器后可查看实时监控",
                         action: rightMonitorAllowed ? { context.toggleRightPanel() } : nil),
            PaletteEntry(group: "视图", icon: "arrow.uturn.backward",
                         title: "重置布局", subtitle: "恢复默认面板宽度与可见性",
                         shortcut: nil, disabledNote: nil, action: { context.resetLayout() }),
            PaletteEntry(group: "视图", icon: "rectangle.split.2x1",
                         title: "新增分屏格", subtitle: "≥3 格自动切换多层网格布局",
                         shortcut: nil,
                         disabledNote: hasActiveTerminal ? nil : "连接一个真实会话后可用",
                         action: hasActiveTerminal ? { _ = appState.splitActiveTerminal() } : nil),
        ])

        // 外观（写入 TerminalSettings.appearance，与设置页同源持久化）
        for (title, value) in [("外观：跟随系统", "system"), ("外观：浅色", "light"), ("外观：深色", "dark")] {
            list.append(PaletteEntry(
                group: "外观", icon: "circle.lefthalf.filled",
                title: title, subtitle: nil, shortcut: nil, disabledNote: nil,
                action: { settings.appearance = value }
            ))
        }

        // 工作区（Phase 3：新建终端=活跃会话分屏；Phase 4：SFTP 中央区浏览器）
        list.append(PaletteEntry(
            group: "工作区", icon: "terminal",
            title: "新建终端会话（分屏）", subtitle: "当前会话新开一格",
            shortcut: "⌘T",
            disabledNote: hasActiveTerminal ? nil : "连接一个真实会话后可用（分屏）",
            action: hasActiveTerminal ? { _ = appState.splitActiveTerminal() } : nil
        ))
        list.append(PaletteEntry(
            group: "工作区", icon: "externaldrive",
            title: "打开 SFTP 浏览器", subtitle: "活跃服务器文件管理（中央区，可上传/下载）",
            shortcut: nil,
            disabledNote: hasActiveTerminal ? nil : "先连接一个会话（或从文件栏入口打开）",
            action: hasActiveTerminal ? { _ = onOpenSFTP() } : nil
        ))
        list.append(PaletteEntry(
            group: "工作区", icon: "chart.line.uptrend.xyaxis",
            title: "打开监控面板", subtitle: "右侧常驻；未展开时自动展开",
            shortcut: nil,
            disabledNote: rightMonitorAllowed ? nil : "连接服务器后可查看实时监控",
            action: rightMonitorAllowed ? {
                if !context.layout.rightPanelVisible { context.toggleRightPanel() }
            } : nil
        ))
        list.append(PaletteEntry(
            group: "工作区", icon: "text.badge.star",
            title: "管理片段", subtitle: "左栏片段面板（未展开时自动展开）",
            shortcut: nil, disabledNote: nil,
            action: {
                railSelection = .snippets
                if !context.layout.leftPanelVisible { context.toggleLeftPanel() }
            }
        ))

        // 搜索过滤
        let keyword = searchText.trimmingCharacters(in: .whitespaces)
        if keyword.isEmpty { return list }
        return list.filter {
            $0.title.localizedStandardContains(keyword)
                || ($0.subtitle?.localizedStandardContains(keyword) ?? false)
                || $0.group.localizedStandardContains(keyword)
        }
    }

    var body: some View {
        ZStack {
            Rectangle().fill(Color.black.opacity(0.25))
                .ignoresSafeArea()
                .onTapGesture { isPresented = false }

            VStack(alignment: .leading, spacing: 0) {
                // 搜索框
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 13))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    TextField("搜索：会话、片段、操作、外观…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13))
                        .focused($searchFocused)
                }
                .padding(.horizontal, 14)
                .frame(height: 44)
                .background(TermFlowPalette.panelSubBackground)
                .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(groupedEntries.enumerated()), id: \.offset) { _, section in
                                Text(section.group)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                                    .padding(.horizontal, 14)
                                    .padding(.top, 10)
                                    .padding(.bottom, 3)
                                ForEach(section.items, id: \.entry.id) { pair in
                                    row(pair.entry, globalIndex: pair.globalIndex)
                                        .id(pair.entry.id)
                                }
                            }
                        }
                        .padding(.bottom, 10)
                    }
                    .frame(maxHeight: 320)
                    .onChange(of: selectedIndex) { _, newValue in
                        if entries.indices.contains(newValue), let id = entries[safe: newValue]?.id {
                            proxy.scrollTo(id, anchor: .center)
                        }
                    }
                }

                // 键位提示行
                HStack(spacing: 10) {
                    Text("↑↓ 选择")
                    Text("⏎ 执行")
                    Text("Esc 关闭")
                    Spacer()
                    Text("\(entries.count) 项")
                }
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.horizontal, 14)
                .frame(height: 24)
                .background(TermFlowPalette.panelSubBackground)
                .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
            }
            .frame(width: 460)
            .background(TermFlowPalette.panelBackground)
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(TermFlowPalette.divider))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .shadow(color: .black.opacity(0.3), radius: 24, y: 8)
        }
        .padding(.top, TermFlowPalette.toolbarHeight + 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // 键盘：↑↓ 导航 / Enter 执行 / Esc 关闭（隐藏按钮承载快捷键）
        .background(
            Group {
                Button("") { move(1) }
                    .keyboardShortcut(.downArrow, modifiers: [])
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                Button("") { move(-1) }
                    .keyboardShortcut(.upArrow, modifiers: [])
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                Button("") { executeSelected() }
                    .keyboardShortcut(.return, modifiers: [])
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
                Button("") { isPresented = false }
                    .keyboardShortcut(.escape, modifiers: [])
                    .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
            }
        )
        .onAppear {
            selectedIndex = 0
            searchFocused = true   // v0.11.0：打开即聚焦，直接打字即可搜索
        }
        .onChange(of: searchText) { _, _ in selectedIndex = 0 }
    }

    private func row(_ entry: PaletteEntry, globalIndex: Int) -> some View {
        let isSelected = globalIndex == selectedIndex
        let isDisabled = entry.action == nil
        return HStack(spacing: 10) {
            Image(systemName: entry.icon)
                .font(.system(size: 13))
                .foregroundStyle(isDisabled ? TermFlowPalette.textTertiary : TermFlowPalette.accent)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isDisabled ? TermFlowPalette.textTertiary : TermFlowPalette.textPrimary)
                    .lineLimit(1)
                if let subtitle = entry.subtitle {
                    Text(subtitle)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(1)
                }
                if let note = entry.disabledNote {
                    Text(note)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            Spacer(minLength: 0)
            if let shortcut = entry.shortcut {
                Text(shortcut)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(TermFlowPalette.panelSubBackground)
                    .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(TermFlowPalette.divider))
            }
        }
        .padding(.horizontal, 14)
        .frame(height: entry.subtitle == nil && entry.disabledNote == nil ? 34 : 48)
        .background(isSelected ? TermFlowPalette.rowSelected : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture {
            execute(entry)
        }
        .onHover { hovering in
            if hovering { selectedIndex = globalIndex }
        }
    }

    private func execute(_ entry: PaletteEntry) {
        if let action = entry.action {
            action()
            isPresented = false
        }
    }

    private func move(_ delta: Int) {
        let count = entries.count
        guard count > 0 else { return }
        selectedIndex = min(max(selectedIndex + delta, 0), count - 1)
    }

    private func executeSelected() {
        guard let entry = entries[safe: selectedIndex] else { return }
        execute(entry)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
