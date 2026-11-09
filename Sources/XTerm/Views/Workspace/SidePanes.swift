import SwiftUI

// MARK: - 左栏备选内容（全局导航切换）：会话分组树 / 片段管理
// v0.28.0：概览移除（信息并入会话统计行）；会话面板改分组树（空分组归「未分组」殿后）
// Phase 2（v0.9.0）：连接与片段面板接真实 SQLite 库；Phase 3（v0.10.0）起连接为真实 SSH

// MARK: 连接面板（真实会话库 CRUD；v0.12.0 起无演示区）
// v0.28.0：按分组树展示——组头可折叠，组内服务器行点击连接；
// 无分组（group 为空）统一归「未分组」段且排在最后

struct ConnectionsPane: View {
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var sessionStore: SessionStore
    var onNewSession: () -> Void
    var onEditSession: (SessionConfig) -> Void
    /// Phase 3：发起真实 SSH 连接（凭据缺失会弹输入框，TOFU 首连弹确认）
    var onConnect: (SessionConfig) -> Void

    @State private var hint: String?
    @State private var searchText = ""
    /// 折叠的分组名（组头点击切换；不持久化，与 v0.7 布局口径一致）
    @State private var collapsedGroups: Set<String> = []
    /// v0.28.7：单击选中的会话（视觉高亮；连接改为双击触发）
    @State private var selectedConfigID: UUID?

    /// 分组展示键：空 group → 「未分组」
    static let ungroupedLabel = "未分组"

    private var filteredSessions: [SessionConfig] {
        let keyword = searchText.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return sessionStore.sessions }
        return sessionStore.sessions.filter {
            $0.name.localizedStandardContains(keyword)
                || $0.host.localizedStandardContains(keyword)
                || $0.username.localizedStandardContains(keyword)
                || $0.group.localizedStandardContains(keyword)
        }
    }

    /// 分组结构：普通组按名排序在前，「未分组」殿后；组内收藏置顶 → 名称排序
    private var groupedSessions: [(name: String, sessions: [SessionConfig])] {
        let byGroup = Dictionary(grouping: filteredSessions) {
            $0.group.trimmingCharacters(in: .whitespaces).isEmpty ? Self.ungroupedLabel : $0.group
        }
        return byGroup.keys.sorted { a, b in
            let aU = a == Self.ungroupedLabel, bU = b == Self.ungroupedLabel
            if aU != bU { return !aU }              // 「未分组」永远排最后
            return a.localizedStandardCompare(b) == .orderedAscending
        }
        .map { name in
            let items = (byGroup[name] ?? []).sorted {
                if $0.isFavorite != $1.isFavorite { return $0.isFavorite }
                return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
            }
            return (name, items)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            searchBar
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if groupedSessions.isEmpty {
                        emptyState
                    } else {
                        ForEach(groupedSessions, id: \.name) { group in
                            groupHeader(group.name, count: group.sessions.count)
                            if !collapsedGroups.contains(group.name) {
                                ForEach(group.sessions) { config in
                                    SessionConfigRow(config: config,
                                                     isSelected: selectedConfigID == config.id) {
                                        selectedConfigID = config.id
                                    } onConnect: {
                                        connectRow(config)
                                    } onEdit: {
                                        onEditSession(config)
                                    } onDuplicate: {
                                        if let copy = sessionStore.duplicate(config.id) {
                                            onEditSession(copy)
                                        }
                                    } onDelete: {
                                        sessionStore.delete(id: config.id)
                                    } onToggleFavorite: {
                                        sessionStore.toggleFavorite(config.id)
                                    }
                                }
                            }
                        }
                    }

                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            if let hint {
                HintBar(text: hint)
            }
        }
    }

    /// 组头：折叠箭头 + 组名 + 数量；点击整行切换折叠
    private func groupHeader(_ name: String, count: Int) -> some View {
        let collapsed = collapsedGroups.contains(name)
        return HStack(spacing: 5) {
            Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 10)
            Text(name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(name == Self.ungroupedLabel
                                 ? TermFlowPalette.textTertiary : TermFlowPalette.textPrimary)
                .lineLimit(1)
            Spacer()
            Text("\(count)")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(.horizontal, 6)
        .frame(height: 24)
        .contentShape(Rectangle())
        .onTapGesture {
            if collapsedGroups.contains(name) {
                collapsedGroups.remove(name)
            } else {
                collapsedGroups.insert(name)
            }
        }
        .help(name == Self.ungroupedLabel ? "未指定分组的会话（点击折叠/展开）" : "分组「\(name)」（点击折叠/展开）")
    }

    /// v0.28.7：双击发起连接（单击不再直连——先选中高亮，防误触）
    private func connectRow(_ config: SessionConfig) {
        onConnect(config)
        hint = "「\(config.displayName)」发起连接——凭据/主机密钥确认后自动建立终端标签"
        Task {
            try? await Task.sleep(for: .seconds(5))
            withAnimation { hint = nil }
        }
    }

    private var header: some View {
        VStack(spacing: 0) {
            HStack {
                Text("会话")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                Button(action: onNewSession) {
                    Image(systemName: "plus")
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(.plain)
                .help("新建会话")
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            Text("\(sessionStore.sessions.count) 个会话 · \(groupedSessions.count) 个分组 · \(sessionStore.sessions.filter(\.isFavorite).count) 个收藏")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
        }
        .background(TermFlowPalette.panelSubBackground)
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
            TextField("搜索会话", text: $searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 11))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(TermFlowPalette.divider))
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .padding(.bottom, 2)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "server.rack")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("还没有会话")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("点右上 + 新建（名称/主机/认证/跳板均可配置）")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
    }

}

// MARK: 真实会话行（SQLite 持久化；点击选中，右键/菜单操作库）

struct SessionConfigRow: View {
    let config: SessionConfig
    /// v0.28.7：单击选中高亮态
    var isSelected: Bool
    var onSelect: () -> Void
    var onConnect: () -> Void
    var onEdit: () -> Void
    var onDuplicate: () -> Void
    var onDelete: () -> Void
    var onToggleFavorite: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    if config.isFavorite {
                        Image(systemName: "star.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    }
                    Text(config.displayName)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                    if config.proto != .ssh {
                        Text(config.proto.label)
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(TermFlowPalette.accent)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(TermFlowPalette.accent.opacity(0.12))
                            .clipShape(Capsule())
                    }
                    // v0.28.0：组徽标移除（左栏分组头已表达归属，行内重复）
                }
                Text(config.authSummary)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let lastUsed = config.lastUsed {
                Text(lastUsed.formatted(.relative(presentation: .named)))
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 6).fill(
            isSelected ? TermFlowPalette.rowSelected
            : (hovering ? TermFlowPalette.rowHover : Color.clear)
        ))
        .contentShape(Rectangle())
        // v0.28.7：双击手势在前、单击在后（SwiftUI 官方模式：双击不误触单击）——
        // 单击 = 选中高亮；双击 = 连接
        .onTapGesture(count: 2) { onConnect() }
        .onTapGesture { onSelect() }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("编辑…") { onEdit() }
            Button(config.isFavorite ? "取消收藏" : "收藏") { onToggleFavorite() }
            Button("复制会话") { onDuplicate() }
            Divider()
            Button("删除", role: .destructive) { onDelete() }
        }
        .help("""
        \(config.displayName) · \(config.authSummary)
        \(config.note.isEmpty ? "" : "备注：\(config.note)\n")单击选中，双击连接；右键编辑/收藏/复制/删除
        """)
    }
}

// MARK: 片段面板（Phase 2：真实片段库 CRUD；点击填入当前终端不执行）

struct SnippetsPane: View {
    @ObservedObject var snippetStore: SnippetStore
    /// 填入当前激活终端（真实优先，不带换行 §7.5）；返回 false = 无可用终端
    var fillSnippet: (_ name: String, _ command: String) -> Bool

    @State private var searchText = ""
    @State private var editing: Snippet?

    private var filtered: [Snippet] {
        let keyword = searchText.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return snippetStore.snippets }
        return snippetStore.snippets.filter {
            $0.name.localizedStandardContains(keyword)
                || $0.content.localizedStandardContains(keyword)
                || $0.note.localizedStandardContains(keyword)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("片段")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                Button {
                    editing = Snippet()
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .frame(width: 26, height: 24)
                }
                .buttonStyle(.plain)
                .help("新建片段")
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .background(TermFlowPalette.panelSubBackground)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                TextField("搜索片段", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11))
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(TermFlowPalette.divider))
            .padding(.horizontal, 10)
            .padding(.top, 6)

            ScrollView {
                if filtered.isEmpty {
                    VStack(spacing: 8) {
                        Spacer()
                        Image(systemName: "text.badge.star")
                            .font(.system(size: 22, weight: .light))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                        Text("还没有片段")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        Text("点右上 + 新建；点击片段填入当前终端（回车才执行）")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(filtered) { snippet in
                            RealSnippetRow(snippet: snippet) {
                                fill(snippet)
                            } onEdit: {
                                editing = snippet
                            } onDelete: {
                                snippetStore.delete(id: snippet.id)
                            }
                        }
                    }
                    .padding(10)
                }
            }
        }
        .sheet(item: $editing) { snippet in
            TermFlowSnippetEditor(store: snippetStore, snippet: snippet)
                .frame(minWidth: 360, minHeight: 280)
        }
    }

    /// 填入当前激活终端（§7.5 默认不自动执行；真实会话优先，无真实会话时上层回退 Mock）
    private func fill(_ snippet: Snippet) {
        _ = fillSnippet(snippet.name, snippet.content)
    }
}

struct RealSnippetRow: View {
    let snippet: Snippet
    let onFill: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(snippet.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Spacer()
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 8))
                    .foregroundStyle(hovering ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
            }
            Text(snippet.content)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? TermFlowPalette.rowHover : TermFlowPalette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(TermFlowPalette.divider, lineWidth: 0.5))
        .contentShape(Rectangle())
        .onTapGesture { onFill() }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("填入当前终端（回车执行）") { onFill() }
            Button("编辑…") { onEdit() }
            Divider()
            Button("删除", role: .destructive) { onDelete() }
        }
        .help(snippet.note.isEmpty
              ? "「\(snippet.content)」\n点击填入当前终端，回车后才执行"
              : "\(snippet.note)\n点击填入当前终端，回车后才执行")
    }
}

// MARK: 片段编辑器（TermFlow 风格；名称/命令/备注）

struct TermFlowSnippetEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: SnippetStore
    @State var snippet: Snippet
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(snippet.name.isEmpty ? "新建片段" : "编辑片段")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .padding(.top, 8)

            labeledField("名称", placeholder: "如：查看磁盘占用") {
                TextField("如：查看磁盘占用", text: $snippet.name)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
            }
            labeledField("命令", placeholder: "df -h /") {
                TextField("df -h /", text: $snippet.content, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(2...6)
            }
            labeledField("备注（可选）", placeholder: "何时用这条命令") {
                TextField("何时用这条命令", text: $snippet.note, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...3)
            }

            HStack {
                Text("点击片段默认只填入终端，回车后才执行（V2.0 §7.5）")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                Button("取消") { dismiss() }
                Button("保存") {
                    _ = store.upsert(snippet)
                    dismiss()
                }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!snippet.isValid)
            }
            .padding(.bottom, 8)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { nameFocused = true }
    }

    @ViewBuilder
    private func labeledField(_ label: String, placeholder: String, @ViewBuilder field: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            field()
        }
    }
}

// MARK: 共用提示条

struct HintBar: View {
    let text: String
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 10))
            Text(text)
                .font(.system(size: 10))
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(TermFlowPalette.rowHover)
    }
}
