import SwiftUI

// MARK: - 左栏备选内容（全局导航切换）：连接列表 / 片段管理 / Workspace 概览 / 设置
// Phase 2（v0.9.0）：连接与片段面板接真实 SQLite 库；终端/监控仍为 Mock（Phase 3 接真实会话）

// MARK: 连接面板（Phase 2：真实会话库 CRUD + 演示服务器区）

struct ConnectionsPane: View {
    @ObservedObject var engine: MockDataEngine
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var sessionStore: SessionStore
    var onNewSession: () -> Void
    var onEditSession: (SessionConfig) -> Void

    @State private var hint: String?
    @State private var searchText = ""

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

    /// 收藏置顶 → 其余按分组稳定排序
    private var orderedSessions: [SessionConfig] {
        let favorites = filteredSessions.filter(\.isFavorite)
        let rest = filteredSessions.filter { !$0.isFavorite }
            .sorted { ($0.group, $0.name) < ($1.group, $1.name) }
        return favorites + rest
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            searchBar
            ScrollView {
                VStack(spacing: 2) {
                    if orderedSessions.isEmpty {
                        emptyState
                    } else {
                        ForEach(orderedSessions) { config in
                            SessionConfigRow(config: config) {
                                select(config)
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

                    demoSection
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            if let hint {
                HintBar(text: hint)
            }
        }
    }

    private func select(_ config: SessionConfig) {
        hint = "「\(config.displayName)」已选中——真实连接在 Phase 3 接入；当前中央区为演示数据"
        Task {
            try? await Task.sleep(for: .seconds(5))
            withAnimation { hint = nil }
        }
    }

    private var header: some View {
        VStack(spacing: 0) {
            HStack {
                Text("连接")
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
                .help("新建连接（会话编辑器）")
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            Text("\(sessionStore.sessions.count) 个会话 · \(sessionStore.sessions.filter(\.isFavorite).count) 个收藏")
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

    /// 演示服务器区（Mock 三栏联动的驱动源；Phase 3 由真实终端会话替代）
    private var demoSection: some View {
        VStack(spacing: 2) {
            Text("演示数据 · Phase 3 接真实连接")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 2)
                .padding(.top, 10)
                .padding(.bottom, 4)
            ForEach(engine.servers) { server in
                ServerRow(
                    server: server,
                    isActive: (context.activeServerID ?? engine.servers.first?.id) == server.id,
                    onSelect: {
                        context.activeServerID = server.id
                        context.activeTerminalID = engine.terminals.first(where: { $0.serverID == server.id })?.id
                    }
                )
            }
        }
    }
}

// MARK: 真实会话行（SQLite 持久化；点击选中，右键/菜单操作库）

struct SessionConfigRow: View {
    let config: SessionConfig
    let onSelect: () -> Void
    let onEdit: () -> Void
    let onDuplicate: () -> Void
    let onDelete: () -> Void
    let onToggleFavorite: () -> Void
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
                    if !config.group.isEmpty {
                        Text(config.group)
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(TermFlowPalette.panelSubBackground)
                            .clipShape(Capsule())
                    }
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
        .background(RoundedRectangle(cornerRadius: 6).fill(hovering ? TermFlowPalette.rowHover : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
        .onHover { hovering = $0 }
        .contextMenu {
            Button("编辑…") { onEdit() }
            Button(config.isFavorite ? "取消收藏" : "收藏") { onToggleFavorite() }
            Button("复制会话") { onDuplicate() }
            Divider()
            Button("删除", role: .destructive) { onDelete() }
        }
        .help("\(config.displayName) · \(config.authSummary)\n点击选中；右键编辑/收藏/复制/删除")
    }
}

// MARK: 演示服务器行（Mock；Phase 3 由真实会话行替代）

struct ServerRow: View {
    let server: MockServer
    let isActive: Bool
    let onSelect: () -> Void
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 8) {
            statusIcon
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 4) {
                    Text(server.name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                }
                Text("\(server.username)@\(server.host)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if isActive {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusOK)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        .background(RoundedRectangle(cornerRadius: 6).fill(isActive ? TermFlowPalette.rowSelected : (hovering ? TermFlowPalette.rowHover : Color.clear)))
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
        .onHover { hovering = $0 }
        .help("\(server.status.label) · \(server.displayTitle)")
    }

    /// 状态不只靠颜色（V2.0 §11.3）：色点 + 文字
    private var statusIcon: some View {
        HStack(spacing: 4) {
            Circle().fill(dotColor).frame(width: 6, height: 6)
            Text(statusText)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 32, alignment: .leading)
        }
    }

    private var dotColor: Color {
        switch server.status {
        case .connected: return TermFlowPalette.statusOK
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle: return TermFlowPalette.textTertiary
        }
    }

    private var statusText: String {
        switch server.status {
        case .connected: return "在线"
        case .connecting: return "连接"
        case .failed: return "失败"
        case .idle: return "离线"
        }
    }
}

// MARK: 片段面板（Phase 2：真实片段库 CRUD；点击填入当前终端不执行）

struct SnippetsPane: View {
    @ObservedObject var engine: MockDataEngine
    @ObservedObject var context: WorkspaceContextModel
    @ObservedObject var snippetStore: SnippetStore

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

    /// 填入当前激活的 Mock 终端（§7.5 默认不自动执行）
    private func fill(_ snippet: Snippet) {
        let target: UUID?
        if let id = context.activeTerminalID, engine.terminals.contains(where: { $0.id == id }) {
            target = id
        } else if let serverID = context.activeServerID {
            target = engine.terminals.first(where: { $0.serverID == serverID })?.id
                ?? engine.terminals.first?.id
        } else {
            target = engine.terminals.first?.id
        }
        guard let id = target else { return }
        engine.typeRaw(into: id, name: snippet.name, command: snippet.content)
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

// MARK: Workspace 概览（Phase 2：汇总真实库与演示数据）

struct WorkspaceOverviewPane: View {
    @ObservedObject var engine: MockDataEngine
    @ObservedObject var sessionStore: SessionStore
    @ObservedObject var snippetStore: SnippetStore

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Workspace")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                Text("默认工作台")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .background(TermFlowPalette.panelSubBackground)

            VStack(alignment: .leading, spacing: 10) {
                overviewCard
                Spacer()
                Text("多 Workspace 切换与快照恢复按 V2.0 计划在后续阶段提供。")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(10)
            }
            .padding(10)
        }
    }

    private var overviewCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            statLine(icon: "person.crop.circle.badge.checkmark", label: "真实会话", value: "\(sessionStore.sessions.count) 个已保存")
            statLine(icon: "text.badge.star", label: "片段库", value: "\(snippetStore.snippets.count) 条")
            Divider()
            statLine(icon: "server.rack", label: "演示服务器", value: "\(engine.servers.count) 台 · \(engine.servers.filter { $0.status == .connected }.count) 台在线")
            statLine(icon: "terminal", label: "演示终端", value: "\(engine.terminals.count) 个")
            statLine(icon: "bolt.horizontal", label: "演示传输", value: "\(engine.transfers.filter { $0.state != .done }.count) 项进行中")
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(TermFlowPalette.cardBackground)
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider))
    }

    private func statLine(icon: String, label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.accent)
                .frame(width: 16)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer()
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
        }
    }
}

// MARK: 设置面板（Phase 2：接真实设置页；外观/终端/安全均持久化）

struct WorkspaceSettingsPane: View {
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("设置")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: 44)
            .background(TermFlowPalette.panelSubBackground)

            ScrollView {
                SettingsView()
                    .frame(maxWidth: .infinity)
            }
        }
        .background(TermFlowPalette.panelBackground)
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
