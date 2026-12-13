import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// 笔记工作台（TF-OPS-01 Phase 6）：Markdown 笔记库 + 分组树 + 主机关联。
///
/// 交互按 Netcatty 笔记模块对齐：
/// - 左栏：按 `group` 路径构建的分组树（新建/重命名/删除/拖拽移动/搜索）；
/// - 右侧：多标签编辑器，编辑（源码高亮）/ 分栏（源码 + 预览）/ 预览 三种模式；
/// - 编辑器顶部提供格式工具栏，支持图片与附件插入、自动保存与导出。
struct NotesWorkspaceView: View {

    @ObservedObject var store: NotesStore
    @ObservedObject var sessions: SessionStore

    @State private var search = ""
    @State private var selectedTags: Set<String> = []
    @State private var tagInput = ""
    @State private var tagError: String?
    @State private var openIDs: [UUID] = []
    @State private var activeID: UUID?
    @State private var drafts: [UUID: OpsNote] = [:]
    @State private var linkedHostsByID: [UUID: Set<UUID>] = [:]
    @State private var dirtyIDs: Set<UUID> = []
    @State private var pendingDeleteNote: OpsNote?
    @State private var pendingDeleteGroup: NoteGroupNode?
    @State private var mode: NoteMode = .live

    @State private var showOutline = false
    @State private var outlineJumpAnchor: String?
    @State private var outlineJumpToken = 0

    @State private var isBatchMode = false
    @State private var batchSelection: Set<UUID> = []
    @State private var selectionAnchor: UUID?
    @State private var pendingBatchDelete = false

    @State private var expandedGroups: Set<String> = ["__root__"]
    @State private var didInitialExpand = false
    @AppStorage("termflow.notes.emptyGroups") private var emptyGroupsRaw = ""

    @State private var groupPrompt: GroupPrompt?
    @State private var groupPromptText = ""

    @State private var saveTasks: [UUID: Task<Void, Never>] = [:]
    @State private var sourceController = NoteSourceController()

    // MARK: - 模式

    private enum NoteMode: String, CaseIterable, Identifiable {
        case live = "实时"
        case source = "源码"
        case reading = "阅读"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .live: return "pencil"
            case .source: return "chevron.left.forwardslash.chevron.right"
            case .reading: return "eye"
            }
        }
    }

    private enum GroupPrompt {
        case create(parent: String)
        case rename(path: String)
    }

    // MARK: - 数据派生

    private var tree: NoteGroupNode {
        NoteGroupNode.build(notes: store.notes, extraGroups: emptyGroups)
    }

    private var emptyGroups: Set<String> {
        Set(emptyGroupsRaw.split(separator: "\n").map(String.init).filter { !$0.isEmpty })
    }

    /// 搜索结果再与标签筛选取交集（搜索 AND 标签）。
    private var filteredNotes: [OpsNote] {
        let searched = store.search(search)
        let allowed = Set(store.notes(taggedAnyOf: Array(selectedTags)).map(\.id))
        return searched.filter { allowed.contains($0.id) }
    }

    private var isSearching: Bool {
        !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isTagFiltering: Bool {
        !selectedTags.isEmpty
    }

    /// 任一筛选生效时左栏改为扁平结果列表。
    private var isFiltering: Bool {
        isSearching || isTagFiltering
    }

    private var groupCount: Int {
        flattenGroupPaths(tree).count
    }

    private var groupTargets: [(path: String, label: String)] {
        var result: [(path: String, label: String)] = [("", "未分组")]
        for child in tree.children {
            appendTargets(child, into: &result)
        }
        return result
    }

    private func appendTargets(_ node: NoteGroupNode, into result: inout [(path: String, label: String)]) {
        result.append((node.path, node.path.replacingOccurrences(of: "/", with: " / ")))
        for child in node.children {
            appendTargets(child, into: &result)
        }
    }

    private func flattenGroupPaths(_ node: NoteGroupNode) -> [String] {
        var result: [String] = []
        for child in node.children {
            result.append(child.path)
            result.append(contentsOf: flattenGroupPaths(child))
        }
        return result
    }

    // MARK: - Body

    var body: some View {
        WorkbenchSplitLayout {
            sidebar
        } detail: {
            workspace
        }
        .confirmationDialog(noteDeleteTitle,
                            isPresented: Binding(get: { pendingDeleteNote != nil },
                                                 set: { if !$0 { pendingDeleteNote = nil } }),
                            presenting: pendingDeleteNote) { note in
            Button("删除", role: .destructive) {
                deleteNotes([note.id])
                pendingDeleteNote = nil
            }
            Button("取消", role: .cancel) { pendingDeleteNote = nil }
        } message: { note in
            Text("删除「\(note.derivedTitle)」后不可撤销。")
        }
        .confirmationDialog("删除 \(batchSelection.count) 条笔记？",
                            isPresented: $pendingBatchDelete,
                            titleVisibility: .visible) {
            Button("批量删除", role: .destructive) {
                deleteNotes(Array(batchSelection))
                batchSelection.removeAll()
                selectionAnchor = nil
                isBatchMode = false
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("选中的笔记将被永久删除，此操作不可撤销。")
        }
        .confirmationDialog(groupDeleteTitle,
                            isPresented: Binding(get: { pendingDeleteGroup != nil },
                                                 set: { if !$0 { pendingDeleteGroup = nil } }),
                            titleVisibility: .visible) {
            Button("删除分组", role: .destructive) {
                if let group = pendingDeleteGroup { deleteGroup(group) }
                pendingDeleteGroup = nil
            }
            Button("取消", role: .cancel) { pendingDeleteGroup = nil }
        } message: {
            Text(groupDeleteMessage)
        }
        .alert(groupPromptTitle,
               isPresented: Binding(get: { groupPrompt != nil },
                                    set: { if !$0 { groupPrompt = nil } })) {
            TextField("分组名称", text: $groupPromptText)
            Button("确定") { commitGroupPrompt() }
            Button("取消", role: .cancel) { groupPrompt = nil }
        }
        .onAppear(perform: expandAllOnFirstAppear)
        .onChange(of: activeID) { oldID, _ in
            if let oldID { commit(id: oldID) }
            tagInput = ""
            tagError = nil
        }
        .onDisappear(perform: commitAll)
    }

    // MARK: - 左栏

    private var sidebar: some View {
        VStack(spacing: 0) {
            sidebarHeader

            WorkbenchSearchField(text: $search, placeholder: "搜索标题 / 正文 / 分组")
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

            if let error = store.lastError {
                Text(error)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }

            tagFilterSection

            if isBatchMode {
                WorkbenchSelectionBar(
                    selectedCount: batchSelection.count,
                    allSelected: allVisibleNotesSelected,
                    actionTitle: "批量删除",
                    onToggleAll: toggleSelectAll,
                    onClear: {
                        batchSelection.removeAll()
                        selectionAnchor = nil
                    },
                    onAction: {
                        if !batchSelection.isEmpty { pendingBatchDelete = true }
                    }
                )
            }

            ScrollView {
                LazyVStack(spacing: 2) {
                    if isFiltering {
                        ForEach(filteredNotes) { note in
                            NoteTreeNoteRow(note: note,
                                            tags: store.tags(noteID: note.id),
                                            isActive: activeID == note.id,
                                            isOpen: openIDs.contains(note.id),
                                            isBatchMode: isBatchMode,
                                            isChecked: batchSelection.contains(note.id),
                                            indent: 2,
                                            moveTargets: groupTargets,
                                            onTap: { handleNoteTap(note) },
                                            onOpen: { openNote($0) },
                                            onDelete: { pendingDeleteNote = $0 },
                                            onMove: moveNote)
                        }
                    } else {
                        ungroupedSection
                        ForEach(tree.children) { child in
                            NoteTreeSection(node: child,
                                            activeID: activeID,
                                            openIDs: openIDs,
                                            expanded: $expandedGroups,
                                            isBatchMode: isBatchMode,
                                            batchSelection: batchSelection,
                                            moveTargets: groupTargets,
                                            tagsByNote: store.tagsByNote,
                                            onCreateNote: { createNote(group: $0) },
                                            onCreateSubgroup: beginCreateGroup,
                                            onRenameGroup: beginRenameGroup,
                                            onDeleteGroup: { pendingDeleteGroup = $0 },
                                            onTapNote: handleNoteTap,
                                            onOpenNote: { openNote($0) },
                                            onDeleteNote: { pendingDeleteNote = $0 },
                                            onMoveNote: moveNote)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 12)
                .padding(.top, 2)
            }

            if !isFiltering && tree.totalCount == 0 && flattenGroupPaths(tree).isEmpty {
                emptySidebarHint
            } else if isFiltering && filteredNotes.isEmpty {
                Text("没有匹配的笔记")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)
                Spacer()
            }
        }
    }

    // MARK: - 标签筛选

    @ViewBuilder
    private var tagFilterSection: some View {
        if !store.allTags.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Image(systemName: "tag")
                        .font(.system(size: 9))
                    Text("标签筛选")
                        .font(.system(size: 10, weight: .medium))
                    if isTagFiltering {
                        Text("\(selectedTags.count)")
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.accent)
                    }
                    Spacer(minLength: 4)
                    if isTagFiltering {
                        Button("清除") { selectedTags.removeAll() }
                            .font(.system(size: 9))
                            .buttonStyle(.plain)
                            .foregroundStyle(TermFlowPalette.accent)
                            .help("清除标签筛选")
                    }
                }
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 12)

                ScrollView {
                    VStack(spacing: 1) {
                        ForEach(store.allTags, id: \.self) { tag in
                            tagFilterRow(tag)
                        }
                    }
                    .padding(.horizontal, 8)
                }
                .frame(maxHeight: 128)

                Rectangle()
                    .fill(TermFlowPalette.divider)
                    .frame(height: 1)
                    .padding(.top, 4)
            }
            .padding(.bottom, 8)
        }
    }

    private func tagFilterRow(_ tag: String) -> some View {
        let isOn = selectedTags.contains(tag)
        let count = store.notes(taggedAnyOf: [tag]).count
        return Button {
            if isOn {
                selectedTags.remove(tag)
            } else {
                selectedTags.insert(tag)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: 9))
                    .foregroundStyle(isOn ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                Text(tag)
                    .font(.system(size: 10))
                    .foregroundStyle(isOn ? TermFlowPalette.accent : TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(count)")
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 6)
                .fill(isOn ? TermFlowPalette.rowSelected.opacity(0.5) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(isOn ? "取消标签筛选：\(tag)" : "按标签筛选：\(tag)")
    }

    private var sidebarHeader: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("笔记")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text("共 \(store.notes.count) 条 · \(groupCount) 个分组")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            TermFlowIconButton(systemImage: "square.stack.3d.up",
                               size: .toolbar,
                               isActive: isBatchMode,
                               help: isBatchMode ? "退出批量选择" : "批量选择笔记") {
                toggleBatchMode()
            }
            TermFlowIconButton(systemImage: "folder.badge.plus",
                               size: .toolbar,
                               help: "新建分组") {
                beginCreateGroup("")
            }
            TermFlowIconButton(systemImage: "square.and.pencil",
                               size: .toolbar,
                               help: "新建笔记") {
                createNote(group: "")
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 16)
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var ungroupedSection: some View {
        if !tree.notes.isEmpty || !tree.children.isEmpty {
            VStack(spacing: 1) {
                HStack(spacing: 6) {
                    Image(systemName: "tray")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text("未分组")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text("\(tree.notes.count)")
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .contentShape(Rectangle())
                .dropDestination(for: String.self) { items, _ in
                    var handled = false
                    for item in items {
                        guard item.hasPrefix("note:"),
                              let id = UUID(uuidString: String(item.dropFirst(5))) else { continue }
                        moveNote(id, to: "")
                        handled = true
                    }
                    return handled
                }

                ForEach(tree.notes) { note in
                    NoteTreeNoteRow(note: note,
                                    tags: store.tags(noteID: note.id),
                                    isActive: activeID == note.id,
                                    isOpen: openIDs.contains(note.id),
                                    isBatchMode: isBatchMode,
                                    isChecked: batchSelection.contains(note.id),
                                    indent: 2,
                                    moveTargets: groupTargets,
                                    onTap: { handleNoteTap(note) },
                                    onOpen: { openNote($0) },
                                    onDelete: { pendingDeleteNote = $0 },
                                    onMove: moveNote)
                }
            }
        }
    }

    @ViewBuilder
    private var emptySidebarHint: some View {
        VStack(spacing: 4) {
            Text("还没有笔记")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("点右上角新建笔记或分组")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary.opacity(0.8))
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 24)
        Spacer()
    }

    // MARK: - 右侧工作区

    private var workspace: some View {
        VStack(spacing: 0) {
            if !openIDs.isEmpty {
                WorkbenchTabBar(tabs: openIDs.map(tabItem),
                                active: $activeID,
                                onClose: closeTab)
            }
            if let id = activeID, let binding = draftBinding(for: id) {
                noteEditor(id: id, binding: binding)
            } else {
                WorkbenchDetailPlaceholder(icon: "note.text",
                                           title: "选择或新建一条笔记",
                                           message: "单击左侧笔记在此打开；可同时打开多条笔记，用顶部标签切换与关闭。")
            }
        }
    }

    private func tabItem(for id: UUID) -> WorkbenchTabItem<UUID> {
        let note = drafts[id] ?? store.notes.first { $0.id == id }
        return WorkbenchTabItem(id: id,
                                title: note?.derivedTitle ?? "未命名笔记",
                                icon: "note.text",
                                isDirty: dirtyIDs.contains(id))
    }

    private func noteEditor(id: UUID, binding: Binding<OpsNote>) -> some View {
        let note = binding.wrappedValue
        return VStack(spacing: 0) {
            editorHeader(id: id, note: note, binding: binding)

            tagBar(noteID: id)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            if mode != .reading {
                NoteFormatToolbar(controller: sourceController,
                                  onPickImage: chooseImages,
                                  onPickAttachment: chooseAttachment)
                Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            }

            HStack(spacing: 0) {
                editorContent(binding: binding)
                if showOutline {
                    Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
                    NoteOutlinePanel(items: outlineItems, onSelect: jumpToOutline)
                        .transition(.move(edge: .trailing))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            editorFooter(note: note)
        }
    }

    private func editorHeader(id: UUID, note: OpsNote, binding: Binding<OpsNote>) -> some View {
        let linked = linkedHostsByID[id] ?? []
        let sshSessions = sessions.sessions.filter { $0.proto == .ssh }
        return HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 7) {
                TextField("笔记标题", text: binding.title)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)

                HStack(spacing: 6) {
                    headerChip(icon: "folder",
                               text: note.group.isEmpty ? "未分组" : note.group)
                    hostsMenu(noteID: id, linked: linked, sshSessions: sshSessions)
                }
            }

            Spacer(minLength: 12)

            HStack(spacing: 8) {
                Text(dirtyIDs.contains(id) ? "未保存" : "已自动保存")
                    .font(.system(size: 9))
                    .foregroundStyle(dirtyIDs.contains(id)
                                     ? TermFlowPalette.statusWarn
                                     : TermFlowPalette.textTertiary)

                TermFlowStandardSegmentedPicker(
                    segments: NoteMode.allCases.map {
                        TermFlowSegment(item: $0, title: $0.rawValue, systemImage: $0.icon)
                    },
                    selection: $mode)
                .frame(width: 208, alignment: .leading)

                TermFlowIconButton(systemImage: "list.bullet.indent",
                                   size: .toolbar,
                                   isActive: showOutline,
                                   help: showOutline ? "收起大纲目录" : "大纲目录") {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        showOutline.toggle()
                    }
                }

                exportMenu(note: note)

                TermFlowIconButton(systemImage: "square.and.arrow.down",
                                   size: .toolbar,
                                   help: "立即保存 (⌘S)") {
                    commit(id: id, force: true)
                }
                .keyboardShortcut("s", modifiers: .command)

                TermFlowIconButton(systemImage: "trash",
                                   size: .toolbar,
                                   role: .destructive,
                                   help: "删除笔记") {
                    if let draft = drafts[id] { pendingDeleteNote = draft }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 18)
        .padding(.bottom, 10)
    }

    private func headerChip(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9))
            Text(text)
                .font(.system(size: 9))
                .lineLimit(1)
        }
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 7)
        .frame(height: 20)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(TermFlowPalette.panelSubBackground))
    }

    private func hostsMenu(noteID: UUID,
                           linked: Set<UUID>,
                           sshSessions: [SessionConfig]) -> some View {
        Menu {
            ForEach(sshSessions) { config in
                Button {
                    toggleLink(noteID: noteID, sessionID: config.id)
                } label: {
                    if linked.contains(config.id) {
                        Label(config.displayName, systemImage: "checkmark")
                    } else {
                        Text(config.displayName)
                    }
                }
            }
            if sshSessions.isEmpty {
                Text("暂无 SSH 会话")
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "link")
                    .font(.system(size: 9))
                Text(linked.isEmpty ? "关联主机" : "已关联 \(linked.count) 台主机")
                    .font(.system(size: 9))
                    .lineLimit(1)
            }
            .foregroundStyle(TermFlowPalette.textTertiary)
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(TermFlowPalette.panelSubBackground))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("关联主机")
    }

    // MARK: - 标签编辑

    private func tagBar(noteID: UUID) -> some View {
        let tags = store.tags(noteID: noteID)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "tag")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        if tags.isEmpty {
                            Text("暂无标签")
                                .font(.system(size: 9))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                        ForEach(tags, id: \.self) { tag in
                            NoteTagChip(text: tag,
                                        isSelected: true,
                                        isRemovable: true) {
                                removeTag(noteID: noteID, tag: tag)
                            }
                        }
                    }
                    .padding(.vertical, 1)
                }

                Spacer(minLength: 8)

                tagInputField(noteID: noteID)
            }

            if let tagError {
                Text(tagError)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 10)
    }

    private func tagInputField(noteID: UUID) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "plus")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
            TextField("添加标签", text: $tagInput)
                .textFieldStyle(.plain)
                .font(.system(size: 9))
                .frame(width: 108)
                .onSubmit { addTag(noteID: noteID) }
        }
        .padding(.horizontal, 7)
        .frame(height: 20)
        .background(RoundedRectangle(cornerRadius: 5, style: .continuous)
            .fill(TermFlowPalette.panelSubBackground))
        .help("输入标签后按回车添加")
    }

    private func addTag(noteID: UUID) {
        let trimmed = tagInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var tags = store.tags(noteID: noteID)
        guard !tags.contains(trimmed) else {
            tagInput = ""
            return
        }
        tags.append(trimmed)
        persistTags(noteID: noteID, tags: tags)
        tagInput = ""
    }

    private func removeTag(noteID: UUID, tag: String) {
        var tags = store.tags(noteID: noteID)
        tags.removeAll { $0 == tag }
        persistTags(noteID: noteID, tags: tags)
    }

    /// 标签与正文编辑互不影响：只写标签表，不触碰 drafts / 脏标记。
    private func persistTags(noteID: UUID, tags: [String]) {
        do {
            try store.setTags(noteID: noteID, tags: tags)
            tagError = nil
        } catch {
            tagError = "保存标签失败：\(error.localizedDescription)"
        }
    }

    private var outlineItems: [NoteMarkdownParser.OutlineItem] {
        guard let id = activeID, let note = drafts[id] else { return [] }
        return NoteMarkdownParser.parse(note.bodyMarkdown).outline
    }

    private func jumpToOutline(_ anchor: String) {
        outlineJumpAnchor = anchor
        outlineJumpToken += 1
        guard mode != .reading,
              let index = Int(anchor.replacingOccurrences(of: "md-heading-", with: "")) else { return }
        sourceController.jumpToHeading(index: index)
    }

    @ViewBuilder
    private func editorContent(binding: Binding<OpsNote>) -> some View {
        switch mode {
        case .live:
            HStack(spacing: 0) {
                NoteSourceEditor(text: binding.bodyMarkdown, controller: sourceController)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
                NoteMarkdownPane(markdown: binding.bodyMarkdown.wrappedValue,
                                 jumpAnchor: outlineJumpAnchor,
                                 jumpToken: outlineJumpToken)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .source:
            NoteSourceEditor(text: binding.bodyMarkdown, controller: sourceController)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .reading:
            NoteMarkdownPane(markdown: binding.bodyMarkdown.wrappedValue,
                             jumpAnchor: outlineJumpAnchor,
                             jumpToken: outlineJumpToken)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func editorFooter(note: OpsNote) -> some View {
        HStack {
            Text("Markdown · 自动保存 · 支持图片与附件")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer()
            Text("更新于 \(note.updatedAt.formatted(date: .numeric, time: .shortened))")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
        .background(TermFlowPalette.panelSubBackground.opacity(0.5))
    }

    private func exportMenu(note: OpsNote) -> some View {
        Menu {
            Button("导出 Markdown…") { exportMarkdown(note) }
            Button("复制 Markdown") { copyMarkdown(note) }
            Divider()
            Button("导出全部笔记（ZIP）…") { exportAllNotes() }
        } label: {
            Image(systemName: "square.and.arrow.up")
                .font(.system(size: 13, weight: .medium))
                .frame(width: 30, height: 30)
                .termFlowIconHover()
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("导出")
    }

    // MARK: - 打开与保存

    private func draftBinding(for id: UUID) -> Binding<OpsNote>? {
        guard drafts[id] != nil else { return nil }
        return Binding(
            get: { drafts[id] ?? OpsNote() },
            set: { newValue in
                drafts[id] = newValue
                dirtyIDs.insert(id)
                scheduleAutoSave(id: id)
            }
        )
    }

    private func openNote(_ note: OpsNote) {
        if drafts[note.id] == nil {
            drafts[note.id] = store.notes.first { $0.id == note.id } ?? note
            linkedHostsByID[note.id] = Set(store.linkedHosts(noteID: note.id))
        }
        var open = openIDs
        var active = activeID
        WorkbenchTabs.open(note.id, in: &open, active: &active)
        openIDs = open
        activeID = active
    }

    private func closeTab(_ id: UUID) {
        commit(id: id)
        var open = openIDs
        var active = activeID
        WorkbenchTabs.close(id, in: &open, active: &active)
        openIDs = open
        activeID = active
        drafts[id] = nil
        linkedHostsByID[id] = nil
        dirtyIDs.remove(id)
    }

    private func scheduleAutoSave(id: UUID) {
        saveTasks[id]?.cancel()
        saveTasks[id] = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            commit(id: id)
        }
    }

    private func commit(id: UUID, force: Bool = false) {
        saveTasks[id]?.cancel()
        saveTasks[id] = nil
        guard let draft = drafts[id], force || dirtyIDs.contains(id) else { return }
        do {
            try store.save(draft)
            try store.setLinkedHosts(noteID: id, sessionIDs: Array(linkedHostsByID[id] ?? []))
            dirtyIDs.remove(id)
            if let refreshed = store.notes.first(where: { $0.id == id }) {
                drafts[id] = refreshed
            }
        } catch {
            store.lastError = error.localizedDescription
        }
    }

    private func commitAll() {
        saveTasks.values.forEach { $0.cancel() }
        saveTasks.removeAll()
        for id in openIDs {
            commit(id: id)
        }
    }

    private func toggleLink(noteID: UUID, sessionID: UUID) {
        var linked = linkedHostsByID[noteID] ?? []
        if linked.contains(sessionID) {
            linked.remove(sessionID)
        } else {
            linked.insert(sessionID)
        }
        linkedHostsByID[noteID] = linked
        if linkedHostsByID[noteID] != nil {
            dirtyIDs.insert(noteID)
            scheduleAutoSave(id: noteID)
        }
    }

    // MARK: - 多选（与会话 / 日志列表同一套交互）

    /// 当前左栏真实可见的笔记顺序：筛选结果为扁平列表，否则按树展开顺序。
    private var visibleNoteIDs: [UUID] {
        if isFiltering { return filteredNotes.map(\.id) }
        var ids = tree.notes.map(\.id)
        func walk(_ node: NoteGroupNode) {
            guard expandedGroups.contains(node.id) else { return }
            ids.append(contentsOf: node.notes.map(\.id))
            for child in node.children { walk(child) }
        }
        for child in tree.children { walk(child) }
        return ids
    }

    private var allVisibleNotesSelected: Bool {
        let ids = visibleNoteIDs
        return !ids.isEmpty && batchSelection.isSuperset(of: ids)
    }

    private func toggleBatchMode() {
        isBatchMode.toggle()
        if !isBatchMode {
            batchSelection.removeAll()
            selectionAnchor = nil
        }
    }

    private func toggleSelection(_ id: UUID) {
        if batchSelection.contains(id) {
            batchSelection.remove(id)
        } else {
            batchSelection.insert(id)
        }
        selectionAnchor = id
    }

    private func toggleSelectAll() {
        let ids = visibleNoteIDs
        if !ids.isEmpty, batchSelection.isSuperset(of: ids) {
            batchSelection.subtract(ids)
        } else {
            batchSelection.formUnion(ids)
        }
        selectionAnchor = ids.last
    }

    /// 行点击：普通模式打开笔记；带 Shift/Cmd 或多选模式下进入选择逻辑。
    private func handleNoteTap(_ note: OpsNote) {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        let shift = flags.contains(.shift)
        let command = flags.contains(.command)
        if !isBatchMode, !shift, !command {
            openNote(note)
            return
        }
        if !isBatchMode { isBatchMode = true }
        if shift {
            extendSelection(to: note.id, additive: command)
        } else {
            toggleSelection(note.id)
        }
    }

    /// Shift 连选：从锚点到目标按当前可见顺序取连续区间；Cmd+Shift 为追加。
    private func extendSelection(to targetID: UUID, additive: Bool) {
        let ids = visibleNoteIDs
        let anchorID = selectionAnchor ?? activeID ?? targetID
        guard let a = ids.firstIndex(of: anchorID),
              let b = ids.firstIndex(of: targetID) else {
            toggleSelection(targetID)
            return
        }
        let range = Set(ids[min(a, b)...max(a, b)])
        batchSelection = additive ? batchSelection.union(range) : range
        if selectionAnchor == nil { selectionAnchor = anchorID }
    }

    // MARK: - 分组树操作

    private func expandAllOnFirstAppear() {
        guard !didInitialExpand else { return }
        didInitialExpand = true
        expandedGroups.insert("__root__")
        for path in flattenGroupPaths(tree) {
            expandedGroups.insert(path)
        }
    }

    private func expandPath(_ path: String) {
        expandedGroups.insert("__root__")
        var current = path
        while !current.isEmpty {
            expandedGroups.insert(current)
            current = NoteGroupNode.parentPath(current)
        }
    }

    private func beginCreateGroup(_ parent: String) {
        groupPromptText = ""
        groupPrompt = .create(parent: parent)
    }

    private func beginRenameGroup(_ node: NoteGroupNode) {
        groupPromptText = node.name
        groupPrompt = .rename(path: node.path)
    }

    private var groupPromptTitle: String {
        switch groupPrompt {
        case .create: return "新建分组"
        case .rename: return "重命名分组"
        case .none: return "分组"
        }
    }

    private func commitGroupPrompt() {
        let name = groupPromptText.trimmingCharacters(in: .whitespacesAndNewlines)
        let prompt = groupPrompt
        groupPrompt = nil
        guard !name.isEmpty, let prompt else { return }

        switch prompt {
        case .create(let parent):
            let normalized = NoteGroupNode.normalize(name)
            guard !normalized.isEmpty else { return }
            let path = parent.isEmpty ? normalized : parent + "/" + normalized
            persistEmptyGroups(emptyGroups.union([path]))
            expandPath(path)
        case .rename(let oldPath):
            let parent = NoteGroupNode.parentPath(oldPath)
            let normalized = NoteGroupNode.normalize(name)
            guard !normalized.isEmpty else { return }
            let newPath = parent.isEmpty ? normalized : parent + "/" + normalized
            guard newPath != oldPath else { return }
            renameGroup(from: oldPath, to: newPath)
        }
    }

    private func renameGroup(from oldPath: String, to newPath: String) {
        let oldPrefix = oldPath + "/"
        for note in store.notes {
            let group = NoteGroupNode.normalize(note.group)
            guard group == oldPath || group.hasPrefix(oldPrefix) else { continue }
            let suffix = String(group.dropFirst(oldPath.count))
            let moved = newPath + suffix
            if var draft = drafts[note.id] {
                draft.group = moved
                drafts[note.id] = draft
                dirtyIDs.insert(note.id)
                commit(id: note.id, force: true)
            } else {
                var updated = note
                updated.group = moved
                try? store.save(updated)
            }
        }

        var groups = emptyGroups
        groups = groups.filter { $0 != oldPath && !$0.hasPrefix(oldPrefix) }
        groups.insert(newPath)
        persistEmptyGroups(groups)

        expandedGroups = expandedGroups.filter { $0 != oldPath && !$0.hasPrefix(oldPrefix) }
        expandPath(newPath)
    }

    private func deleteGroup(_ node: NoteGroupNode) {
        let prefix = node.path + "/"
        let ids = store.notes
            .filter {
                let group = NoteGroupNode.normalize($0.group)
                return group == node.path || group.hasPrefix(prefix)
            }
            .map(\.id)
        deleteNotes(ids)
        var groups = emptyGroups
        groups = groups.filter { $0 != node.path && !$0.hasPrefix(prefix) }
        persistEmptyGroups(groups)
        expandedGroups = expandedGroups.filter { $0 != node.path && !$0.hasPrefix(prefix) }
    }

    private func moveNote(_ id: UUID, to path: String) {
        guard let note = store.notes.first(where: { $0.id == id }) else { return }
        guard NoteGroupNode.normalize(note.group) != path else { return }
        if var draft = drafts[id] {
            draft.group = path
            drafts[id] = draft
            dirtyIDs.insert(id)
            commit(id: id, force: true)
        } else {
            var updated = note
            updated.group = path
            do {
                try store.save(updated)
            } catch {
                store.lastError = error.localizedDescription
            }
        }
        if !path.isEmpty {
            persistEmptyGroups(emptyGroups.union([path]))
            expandPath(path)
        }
    }

    private func createNote(group: String) {
        do {
            let note = try store.create(group: group)
            if !group.isEmpty {
                persistEmptyGroups(emptyGroups.union([group]))
                expandPath(group)
            }
            openNote(note)
        } catch {
            store.lastError = error.localizedDescription
        }
    }

    private func persistEmptyGroups(_ groups: Set<String>) {
        emptyGroupsRaw = groups.sorted().joined(separator: "\n")
    }

    // MARK: - 删除

    private var noteDeleteTitle: String {
        guard let pendingDeleteNote else { return "删除笔记" }
        return "删除笔记「\(pendingDeleteNote.derivedTitle)」？"
    }

    private var groupDeleteTitle: String {
        guard let pendingDeleteGroup else { return "删除分组" }
        return "删除分组「\(pendingDeleteGroup.name)」？"
    }

    private var groupDeleteMessage: String {
        guard let pendingDeleteGroup else { return "" }
        let prefix = pendingDeleteGroup.path + "/"
        let count = store.notes.filter {
            let group = NoteGroupNode.normalize($0.group)
            return group == pendingDeleteGroup.path || group.hasPrefix(prefix)
        }.count
        return count == 0
            ? "该分组为空，删除后不可撤销。"
            : "分组内的 \(count) 条笔记将一并删除，此操作不可撤销。"
    }

    private func deleteNotes(_ ids: [UUID]) {
        guard !ids.isEmpty else { return }
        var failed = 0
        for id in ids {
            saveTasks[id]?.cancel()
            saveTasks[id] = nil
            do {
                try store.delete(id: id)
            } catch {
                failed += 1
            }
        }
        var open = openIDs
        var active = activeID
        for id in ids {
            drafts[id] = nil
            linkedHostsByID[id] = nil
            dirtyIDs.remove(id)
            batchSelection.remove(id)
            WorkbenchTabs.close(id, in: &open, active: &active)
        }
        openIDs = open
        activeID = active
        if let selectionAnchor, ids.contains(selectionAnchor) {
            self.selectionAnchor = nil
        }
        if failed > 0 {
            store.lastError = "\(failed) 条笔记删除失败"
        }
    }

    // MARK: - 资源插入

    private func chooseImages() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        insertImageFiles(panel.urls)
    }

    private func chooseAttachment() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        insertAttachmentFiles(panel.urls)
    }

    private func insertImageFiles(_ urls: [URL]) {
        for url in urls {
            do {
                let name = try NoteAssetStore.importFile(at: url)
                let alt = url.deletingPathExtension().lastPathComponent
                sourceController.insertBlockMarkdown("![\(alt)](\(NoteAssetStore.scheme)://\(name))")
            } catch {
                store.lastError = "插入图片失败：\(error.localizedDescription)"
            }
        }
    }

    private func insertAttachmentFiles(_ urls: [URL]) {
        for url in urls {
            do {
                let name = try NoteAssetStore.importFile(at: url)
                sourceController.insertBlockMarkdown("[\(url.lastPathComponent)](\(NoteAssetStore.scheme)://\(name))")
            } catch {
                store.lastError = "插入附件失败：\(error.localizedDescription)"
            }
        }
    }

    // MARK: - 导出

    private func exportMarkdown(_ note: OpsNote) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        panel.nameFieldStringValue = sanitizedFileName(note.derivedTitle) + ".md"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try note.bodyMarkdown.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            store.lastError = "导出失败：\(error.localizedDescription)"
        }
    }

    private func copyMarkdown(_ note: OpsNote) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(note.bodyMarkdown, forType: .string)
    }

    private func exportAllNotes() {
        commitAll()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "TermFlow Notes.zip"
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let fileManager = FileManager.default
        let temp = fileManager.temporaryDirectory
            .appendingPathComponent("TermFlowNotes-\(UUID().uuidString)", isDirectory: true)
        do {
            try fileManager.createDirectory(at: temp, withIntermediateDirectories: true)
            for note in store.notes {
                var directory = temp
                for part in NoteGroupNode.normalize(note.group).split(separator: "/") {
                    directory.appendPathComponent(sanitizedFileName(String(part)), isDirectory: true)
                }
                try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
                let filename = sanitizedFileName(note.derivedTitle)
                    + "-\(note.id.uuidString.prefix(6)).md"
                try note.bodyMarkdown.write(to: directory.appendingPathComponent(filename),
                                            atomically: true,
                                            encoding: .utf8)
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", temp.path, destination.path]
            try process.run()
            process.waitUntilExit()
            try? fileManager.removeItem(at: temp)
            if process.terminationStatus != 0 {
                store.lastError = "导出 ZIP 失败（ditto \(process.terminationStatus)）"
            }
        } catch {
            try? fileManager.removeItem(at: temp)
            store.lastError = "导出 ZIP 失败：\(error.localizedDescription)"
        }
    }

    private func sanitizedFileName(_ raw: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let cleaned = raw.components(separatedBy: invalid)
            .joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "未命名笔记" : String(cleaned.prefix(80))
    }
}

// MARK: - 分组树模型

private struct NoteGroupNode: Identifiable {
    let path: String
    let name: String
    let depth: Int
    var children: [NoteGroupNode]
    var notes: [OpsNote]

    var id: String { path.isEmpty ? "__root__" : path }
    var isRoot: Bool { path.isEmpty }
    var totalCount: Int {
        notes.count + children.reduce(0) { $0 + $1.totalCount }
    }

    static func normalize(_ raw: String) -> String {
        raw.split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "/")
    }

    static func parentPath(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    static func build(notes: [OpsNote], extraGroups: Set<String>) -> NoteGroupNode {
        var allPaths = Set<String>()

        func collect(_ raw: String) {
            var current = normalize(raw)
            while !current.isEmpty {
                allPaths.insert(current)
                current = parentPath(current)
            }
        }

        for note in notes { collect(note.group) }
        for group in extraGroups { collect(group) }

        var grouped: [String: [OpsNote]] = [:]
        for note in notes {
            grouped[normalize(note.group), default: []].append(note)
        }
        for key in grouped.keys {
            grouped[key]?.sort { $0.updatedAt > $1.updatedAt }
        }

        var childrenPaths: [String: [String]] = [:]
        for path in allPaths {
            childrenPaths[parentPath(path), default: []].append(path)
        }
        for key in childrenPaths.keys {
            childrenPaths[key]?.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        }

        func make(_ path: String, depth: Int) -> NoteGroupNode {
            let children = (childrenPaths[path] ?? []).map { make($0, depth: depth + 1) }
            return NoteGroupNode(path: path,
                                 name: path.split(separator: "/").last.map(String.init) ?? "未分组",
                                 depth: depth,
                                 children: children,
                                 notes: grouped[path] ?? [])
        }

        let rootChildren = (childrenPaths[""] ?? []).map { make($0, depth: 0) }
        return NoteGroupNode(path: "",
                             name: "未分组",
                             depth: 0,
                             children: rootChildren,
                             notes: grouped[""] ?? [])
    }
}

// MARK: - 分组树视图

private struct NoteTreeSection: View {
    let node: NoteGroupNode
    let activeID: UUID?
    let openIDs: [UUID]
    @Binding var expanded: Set<String>
    let isBatchMode: Bool
    let batchSelection: Set<UUID>
    let moveTargets: [(path: String, label: String)]
    let tagsByNote: [UUID: [String]]
    let onCreateNote: (String) -> Void
    let onCreateSubgroup: (String) -> Void
    let onRenameGroup: (NoteGroupNode) -> Void
    let onDeleteGroup: (NoteGroupNode) -> Void
    let onTapNote: (OpsNote) -> Void
    let onOpenNote: (OpsNote) -> Void
    let onDeleteNote: (OpsNote) -> Void
    let onMoveNote: (UUID, String) -> Void

    @State private var hovering = false

    private var isExpanded: Bool { expanded.contains(node.id) }

    var body: some View {
        VStack(spacing: 1) {
            groupHeader

            if isExpanded {
                ForEach(node.notes) { note in
                    NoteTreeNoteRow(note: note,
                                    tags: tagsByNote[note.id] ?? [],
                                    isActive: activeID == note.id,
                                    isOpen: openIDs.contains(note.id),
                                    isBatchMode: isBatchMode,
                                    isChecked: batchSelection.contains(note.id),
                                    indent: CGFloat(node.depth + 1) * 12 + 2,
                                    moveTargets: moveTargets,
                                    onTap: { onTapNote(note) },
                                    onOpen: onOpenNote,
                                    onDelete: onDeleteNote,
                                    onMove: onMoveNote)
                }
                ForEach(node.children) { child in
                    NoteTreeSection(node: child,
                                    activeID: activeID,
                                    openIDs: openIDs,
                                    expanded: $expanded,
                                    isBatchMode: isBatchMode,
                                    batchSelection: batchSelection,
                                    moveTargets: moveTargets,
                                    tagsByNote: tagsByNote,
                                    onCreateNote: onCreateNote,
                                    onCreateSubgroup: onCreateSubgroup,
                                    onRenameGroup: onRenameGroup,
                                    onDeleteGroup: onDeleteGroup,
                                    onTapNote: onTapNote,
                                    onOpenNote: onOpenNote,
                                    onDeleteNote: onDeleteNote,
                                    onMoveNote: onMoveNote)
                }
            }
        }
        .dropDestination(for: String.self) { items, _ in
            var handled = false
            for item in items {
                guard item.hasPrefix("note:"),
                      let id = UUID(uuidString: String(item.dropFirst(5))) else { continue }
                onMoveNote(id, node.path)
                handled = true
            }
            return handled
        }
    }

    private var groupHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 10)
            Image(systemName: node.isRoot ? "tray" : (isExpanded ? "folder.fill" : "folder"))
                .font(.system(size: 10))
                .foregroundStyle(node.isRoot ? TermFlowPalette.textSecondary : TermFlowPalette.accent)
            Text(node.name)
                .font(.system(size: node.isRoot ? 10.5 : 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
            Text("\(node.totalCount)")
                .font(.system(size: 8))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 4)

            if hovering {
                groupMenu
            }
        }
        .padding(.leading, CGFloat(node.depth) * 12 + 5)
        .padding(.trailing, 6)
        .frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 7)
            .fill(hovering ? TermFlowPalette.rowHover : Color.clear))
        .contentShape(Rectangle())
        .onTapGesture {
            if isExpanded {
                expanded.remove(node.id)
            } else {
                expanded.insert(node.id)
            }
        }
        .onHover { hovering = $0 }
        .clickableCursor()
        .contextMenu { groupMenuContent }
    }

    private var groupMenu: some View {
        Menu {
            groupMenuContent
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 18, height: 18)
                .termFlowIconHover(cornerRadius: 4)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("分组操作")
    }

    @ViewBuilder
    private var groupMenuContent: some View {
        Button("新建笔记") { onCreateNote(node.path) }
        Button("新建子分组") { onCreateSubgroup(node.path) }
        if !node.isRoot {
            Divider()
            Button("重命名分组") { onRenameGroup(node) }
            Button("删除分组", role: .destructive) { onDeleteGroup(node) }
        }
    }
}

private struct NoteTreeNoteRow: View {
    let note: OpsNote
    let tags: [String]
    let isActive: Bool
    let isOpen: Bool
    let isBatchMode: Bool
    let isChecked: Bool
    let indent: CGFloat
    let moveTargets: [(path: String, label: String)]
    let onTap: () -> Void
    let onOpen: (OpsNote) -> Void
    let onDelete: (OpsNote) -> Void
    let onMove: (UUID, String) -> Void

    @State private var hovering = false

    private var highlighted: Bool { isBatchMode ? isChecked : isActive }

    var body: some View {
        HStack(spacing: 6) {
            if isBatchMode {
                WorkbenchRowCheckbox(isChecked: isChecked)
            }
            Image(systemName: "doc.text")
                .font(.system(size: 10))
                .foregroundStyle(highlighted ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(note.derivedTitle)
                    .font(.system(size: 11, weight: highlighted ? .medium : .regular))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Text(note.updatedAt.formatted(date: .numeric, time: .shortened))
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                if !tags.isEmpty {
                    HStack(spacing: 3) {
                        ForEach(tags.prefix(2), id: \.self) { tag in
                            NoteTagChip(text: tag)
                        }
                        if tags.count > 2 {
                            Text("+\(tags.count - 2)")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                    }
                }
            }
            Spacer(minLength: 4)
            if isOpen && !isBatchMode {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.accent)
                    .help("已在右侧打开")
            }
            if hovering && !isBatchMode {
                Menu {
                    Button("打开") { onOpen(note) }
                    Button("删除", role: .destructive) { onDelete(note) }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 18, height: 18)
                        .termFlowIconHover(cornerRadius: 4)
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help("笔记操作")
            }
        }
        .padding(.leading, indent)
        .padding(.trailing, 6)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 7)
            .fill(highlighted ? TermFlowPalette.accent.opacity(0.12)
                  : (hovering ? TermFlowPalette.rowHover : Color.clear)))
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
        .onHover { hovering = $0 }
        .clickableCursor()
        .draggable("note:" + note.id.uuidString)
        .contextMenu {
            if isBatchMode {
                Button(isChecked ? "取消选择" : "选择", action: onTap)
            } else {
                Button("打开") { onOpen(note) }
                Menu("移动到分组") {
                    ForEach(moveTargets, id: \.path) { target in
                        Button(target.label) { onMove(note.id, target.path) }
                    }
                }
                Divider()
                Button("删除", role: .destructive) { onDelete(note) }
            }
        }
    }
}

// MARK: - 标签胶囊

private struct NoteTagChip: View {
    let text: String
    var isSelected: Bool = false
    var isRemovable: Bool = false
    var onRemove: (() -> Void)?

    var body: some View {
        HStack(spacing: 3) {
            Text(text)
                .font(.system(size: 8.5))
                .lineLimit(1)
            if isRemovable, let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 7, weight: .semibold))
                        .frame(width: 10, height: 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("移除标签")
            }
        }
        .foregroundStyle(isSelected ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
        .padding(.horizontal, 6)
        .frame(height: 16)
        .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(isSelected ? TermFlowPalette.accent.opacity(0.12)
                  : TermFlowPalette.panelSubBackground))
        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
            .strokeBorder(TermFlowPalette.textTertiary.opacity(0.14)))
    }
}

// MARK: - Markdown 源码编辑器

@MainActor
private final class NoteSourceController {
    weak var textView: NSTextView?

    func apply(_ command: NoteFormatCommand) {
        guard let textView else { return }
        switch command {
        case .undo:
            textView.undoManager?.undo()
            focus(textView)
        case .redo:
            textView.undoManager?.redo()
            focus(textView)
        case .bold:
            wrap("**", closing: "**", in: textView)
        case .italic:
            wrap("*", closing: "*", in: textView)
        case .strike:
            wrap("~~", closing: "~~", in: textView)
        case .underline:
            wrap("<u>", closing: "</u>", in: textView)
        case .inlineCode:
            wrap("`", closing: "`", in: textView)
        case .heading(let level):
            heading(level, in: textView)
        case .bulletList:
            prefixLines("- ", in: textView)
        case .orderedList:
            orderedList(in: textView)
        case .taskList:
            prefixLines("- [ ] ", in: textView)
        case .quote:
            prefixLines("> ", in: textView)
        case .codeBlock:
            codeBlock(in: textView)
        case .divider:
            insertMarkdown("\n\n---\n\n")
        case .table:
            insertMarkdown("\n| 列 1 | 列 2 |\n| --- | --- |\n| 内容 | 内容 |\n")
        case .link:
            insertLink(in: textView)
        }
    }

    func insertMarkdown(_ markdown: String) {
        guard let textView else { return }
        let range = textView.selectedRange()
        textView.insertText(markdown, replacementRange: range)
        let length = (textView.string as NSString).length
        let location = min(range.location + (markdown as NSString).length, length)
        textView.setSelectedRange(NSRange(location: location, length: 0))
        focus(textView)
    }

    /// 图片/附件等块级内容：必要时补前后换行，避免和正文粘在同一行。
    func insertBlockMarkdown(_ markdown: String) {
        guard let textView else { return }
        let range = textView.selectedRange()
        let nsText = textView.string as NSString
        let needsLeading = range.location > 0
            && nsText.substring(with: NSRange(location: range.location - 1, length: 1)) != "\n"
        let trailingLocation = range.location + range.length
        let needsTrailing = trailingLocation < nsText.length
            && nsText.substring(with: NSRange(location: trailingLocation, length: 1)) != "\n"
        let block = (needsLeading ? "\n" : "") + markdown + (needsTrailing ? "\n" : "")
        textView.insertText(block, replacementRange: range)
        let length = (textView.string as NSString).length
        let location = min(range.location + (block as NSString).length, length)
        textView.setSelectedRange(NSRange(location: location, length: 0))
        focus(textView)
    }

    /// 大纲跳转：滚动到第 index 个标题（与预览大纲使用同一编号）。
    func jumpToHeading(index: Int) {
        guard let textView else { return }
        let text = textView.string
        var offset = 0
        var headingIndex = 0
        var inFence = false
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            let lineLength = (line as NSString).length
            if trimmed.hasPrefix("```") {
                inFence.toggle()
            } else if !inFence, isHeadingLine(trimmed) {
                if headingIndex == index {
                    let range = NSRange(location: offset, length: lineLength)
                    textView.setSelectedRange(NSRange(location: offset, length: 0))
                    textView.scrollRangeToVisible(range)
                    focus(textView)
                    return
                }
                headingIndex += 1
            }
            offset += lineLength + 1
        }
    }

    private func isHeadingLine(_ line: String) -> Bool {
        var level = 0
        var index = line.startIndex
        while index < line.endIndex, line[index] == "#", level < 7 {
            level += 1
            index = line.index(after: index)
        }
        return level >= 1 && level <= 6 && index < line.endIndex && line[index] == " "
    }

    // MARK: 基础操作

    private func focus(_ textView: NSTextView) {
        textView.window?.makeFirstResponder(textView)
    }

    private func wrap(_ opening: String, closing: String, in textView: NSTextView) {
        let range = textView.selectedRange()
        let nsText = textView.string as NSString
        let selected = nsText.substring(with: range)
        let replacement = opening + selected + closing
        textView.insertText(replacement, replacementRange: range)
        let location: Int
        if range.length == 0 {
            location = range.location + (opening as NSString).length
        } else {
            location = range.location + (replacement as NSString).length
        }
        textView.setSelectedRange(NSRange(location: location, length: 0))
        focus(textView)
    }

    private func prefixLines(_ prefix: String, in textView: NSTextView) {
        let nsText = textView.string as NSString
        let range = textView.selectedRange()
        let lineRange = nsText.lineRange(for: range)
        let block = nsText.substring(with: lineRange)
        let lines = block.components(separatedBy: "\n")
        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let allPrefixed = !nonEmpty.isEmpty && nonEmpty.allSatisfy { $0.hasPrefix(prefix) }

        let newLines = lines.map { line -> String in
            guard !line.isEmpty else { return line }
            if allPrefixed {
                return String(line.dropFirst(prefix.count))
            }
            return prefix + line
        }
        let newBlock = newLines.joined(separator: "\n")
        textView.insertText(newBlock, replacementRange: lineRange)
        textView.setSelectedRange(NSRange(location: lineRange.location,
                                          length: (newBlock as NSString).length))
        focus(textView)
    }

    private func orderedList(in textView: NSTextView) {
        let nsText = textView.string as NSString
        let range = textView.selectedRange()
        let lineRange = nsText.lineRange(for: range)
        let lines = nsText.substring(with: lineRange).components(separatedBy: "\n")
        let nonEmpty = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let allOrdered = !nonEmpty.isEmpty && nonEmpty.allSatisfy {
            $0.range(of: #"^\s*\d+\.\s"#, options: .regularExpression) != nil
        }
        var index = 1
        let newLines = lines.map { line -> String in
            guard !line.isEmpty else { return line }
            let stripped = line.replacingOccurrences(of: #"^\s*\d+\.\s+"#,
                                                     with: "",
                                                     options: .regularExpression)
            if allOrdered { return stripped }
            defer { index += 1 }
            return "\(index). " + stripped
        }
        let newBlock = newLines.joined(separator: "\n")
        textView.insertText(newBlock, replacementRange: lineRange)
        textView.setSelectedRange(NSRange(location: lineRange.location,
                                          length: (newBlock as NSString).length))
        focus(textView)
    }

    private func heading(_ level: Int, in textView: NSTextView) {
        let nsText = textView.string as NSString
        let range = textView.selectedRange()
        let lineRange = nsText.lineRange(for: range)
        let lines = nsText.substring(with: lineRange).components(separatedBy: "\n")
        let marker = String(repeating: "#", count: level) + " "
        let newLines = lines.map { line -> String in
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
            let stripped = line.replacingOccurrences(of: #"^\s*#{1,6}\s+"#,
                                                     with: "",
                                                     options: .regularExpression)
            return marker + stripped
        }
        let newBlock = newLines.joined(separator: "\n")
        textView.insertText(newBlock, replacementRange: lineRange)
        textView.setSelectedRange(NSRange(location: lineRange.location,
                                          length: (newBlock as NSString).length))
        focus(textView)
    }

    private func codeBlock(in textView: NSTextView) {
        let range = textView.selectedRange()
        let nsText = textView.string as NSString
        if range.length == 0 {
            let snippet = "```\n\n```"
            textView.insertText(snippet, replacementRange: range)
            textView.setSelectedRange(NSRange(location: range.location + 4, length: 0))
        } else {
            let selected = nsText.substring(with: range)
            let replacement = "```\n" + selected + "\n```"
            textView.insertText(replacement, replacementRange: range)
            textView.setSelectedRange(NSRange(location: range.location + (replacement as NSString).length,
                                              length: 0))
        }
        focus(textView)
    }

    private func insertLink(in textView: NSTextView) {
        let range = textView.selectedRange()
        let nsText = textView.string as NSString
        let selected = nsText.substring(with: range)
        let label = selected.isEmpty ? "链接文字" : selected
        let replacement = "[\(label)](https://)"
        textView.insertText(replacement, replacementRange: range)
        let urlLocation = range.location + 1 + (label as NSString).length + 2
        textView.setSelectedRange(NSRange(location: urlLocation, length: 8))
        focus(textView)
    }
}

private enum NoteFormatCommand {
    case undo, redo
    case bold, italic, strike, underline, inlineCode
    case heading(Int)
    case bulletList, orderedList, taskList, quote, codeBlock, divider, table, link
}

private struct NoteFormatToolbar: View {
    let controller: NoteSourceController
    let onPickImage: () -> Void
    let onPickAttachment: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 1) {
                icon("arrow.uturn.backward", "撤销 (⌘Z)") { controller.apply(.undo) }
                icon("arrow.uturn.forward", "重做 (⇧⌘Z)") { controller.apply(.redo) }

                divider

                headingMenu
                icon("bold", "粗体") { controller.apply(.bold) }
                icon("italic", "斜体") { controller.apply(.italic) }
                icon("strikethrough", "删除线") { controller.apply(.strike) }
                icon("underline", "下划线") { controller.apply(.underline) }
                icon("chevron.left.forwardslash.chevron.right", "行内代码") { controller.apply(.inlineCode) }

                divider

                icon("list.bullet", "无序列表") { controller.apply(.bulletList) }
                icon("list.number", "有序列表") { controller.apply(.orderedList) }
                icon("checklist", "任务列表") { controller.apply(.taskList) }
                icon("text.quote", "引用") { controller.apply(.quote) }
                icon("curlybraces.square", "代码块") { controller.apply(.codeBlock) }
                icon("tablecells", "表格") { controller.apply(.table) }
                icon("minus", "分隔线") { controller.apply(.divider) }

                divider

                icon("link", "链接") { controller.apply(.link) }
                icon("photo", "插入图片") { onPickImage() }
                icon("paperclip", "插入附件") { onPickAttachment() }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
        }
        .background(TermFlowPalette.panelSubBackground.opacity(0.5))
    }

    private var divider: some View {
        Rectangle()
            .fill(TermFlowPalette.divider)
            .frame(width: 1, height: 14)
            .padding(.horizontal, 4)
    }

    private func icon(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        TermFlowIconButton(systemImage: symbol,
                           size: .regular,
                           help: help,
                           action: action)
    }

    private var headingMenu: some View {
        Menu {
            ForEach(1...4, id: \.self) { level in
                Button("标题 \(level)") { controller.apply(.heading(level)) }
            }
        } label: {
            Image(systemName: "textformat.size")
                .font(.system(size: 11, weight: .medium))
                .frame(width: 22, height: 22)
                .termFlowIconHover()
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .help("标题层级")
    }
}

private struct NoteSourceEditor: NSViewRepresentable {
    @Binding var text: String
    let controller: NoteSourceController

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.contentView.drawsBackground = false

        let textView = NoteEditorTextView()
        textView.isRichText = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 14, height: 12)
        textView.textContainer?.lineFragmentPadding = 0
        textView.font = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        textView.textColor = .labelColor
        textView.insertionPointColor = .controlAccentColor
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.containerSize = NSSize(width: scrollView.contentSize.width,
                                                       height: CGFloat.greatestFiniteMagnitude)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.frame = NSRect(x: 0, y: 0, width: max(scrollView.contentSize.width, 640), height: 640)
        textView.delegate = context.coordinator
        textView.string = text
        textView.pasteMarkdownProvider = { pasteboard in
            NotePasteSupport.markdown(from: pasteboard)
        }
        scrollView.documentView = textView
        context.coordinator.textView = textView
        controller.textView = textView
        NoteSyntaxHighlighter.apply(to: textView)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = scrollView.documentView as? NoteEditorTextView else { return }
        let contentSize = scrollView.contentSize
        if contentSize.height > 0, textView.frame.height < contentSize.height {
            textView.frame.size.height = contentSize.height
        }
        if textView.string != text {
            let selection = textView.selectedRange()
            textView.string = text
            let length = (text as NSString).length
            let location = min(selection.location, length)
            let trailing = min(selection.length, max(0, length - location))
            textView.setSelectedRange(NSRange(location: location, length: trailing))
            NoteSyntaxHighlighter.apply(to: textView)
        }
        controller.textView = textView
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NoteSourceEditor
        weak var textView: NoteEditorTextView?

        init(_ parent: NoteSourceEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            parent.text = textView.string
            // 输入法组字期间不要重设属性，否则会打断候选/组合状态
            guard !textView.hasMarkedText() else { return }
            NoteSyntaxHighlighter.apply(to: textView)
        }
    }
}

private final class NoteEditorTextView: NSTextView {
    var pasteMarkdownProvider: ((NSPasteboard) -> String?)?

    override func paste(_ sender: Any?) {
        if let markdown = pasteMarkdownProvider?(NSPasteboard.general) {
            let range = selectedRange()
            let nsText = string as NSString
            let needsLeading = range.location > 0
                && nsText.substring(with: NSRange(location: range.location - 1, length: 1)) != "\n"
            let trailingLocation = range.location + range.length
            let needsTrailing = trailingLocation < nsText.length
                && nsText.substring(with: NSRange(location: trailingLocation, length: 1)) != "\n"
            let block = (needsLeading ? "\n" : "") + markdown + (needsTrailing ? "\n" : "")
            insertText(block, replacementRange: range)
            return
        }
        super.paste(sender)
    }
}

// MARK: - 语法高亮

private enum NoteSyntaxHighlighter {
    nonisolated(unsafe) private static let heading = try! NSRegularExpression(pattern: #"(?m)^(#{1,6})[ \t]+.*$"#)
    nonisolated(unsafe) private static let bold = try! NSRegularExpression(pattern: #"\*\*[^*\n]+\*\*"#)
    nonisolated(unsafe) private static let italic = try! NSRegularExpression(pattern: #"(?<!\*)\*[^*\n]+\*(?!\*)"#)
    nonisolated(unsafe) private static let strike = try! NSRegularExpression(pattern: #"~~[^~\n]+~~"#)
    nonisolated(unsafe) private static let inlineCode = try! NSRegularExpression(pattern: #"`[^`\n]+`"#)
    nonisolated(unsafe) private static let image = try! NSRegularExpression(pattern: #"!\[[^\]\n]*\]\([^)\n]+\)"#)
    nonisolated(unsafe) private static let link = try! NSRegularExpression(pattern: #"\[[^\]\n]*\]\([^)\n]+\)"#)
    nonisolated(unsafe) private static let quote = try! NSRegularExpression(pattern: #"(?m)^[ \t]*>[^\n]*$"#)
    nonisolated(unsafe) private static let listMarker = try! NSRegularExpression(pattern: #"(?m)^[ \t]*(?:[-*+]|\d+\.)[ \t]"#)
    nonisolated(unsafe) private static let taskMarker = try! NSRegularExpression(pattern: #"\[[ xX]\]"#)
    nonisolated(unsafe) private static let rule = try! NSRegularExpression(pattern: #"(?m)^[ \t]*(?:-{3,}|\*{3,}|_{3,})[ \t]*$"#)
    nonisolated(unsafe) private static let fence = try! NSRegularExpression(pattern: #"```[^\n]*\n[\s\S]*?(?:\n```|$)"#)

    static func apply(to textView: NSTextView) {
        guard !textView.hasMarkedText() else { return }
        guard let storage = textView.textStorage else { return }
        let text = storage.string
        let nsText = text as NSString
        guard nsText.length > 0 else { return }

        let fullRange = NSRange(location: 0, length: nsText.length)
        let bodyFont = NSFont.monospacedSystemFont(ofSize: 12.5, weight: .regular)
        let secondary = NSColor.secondaryLabelColor
        let accent = NSColor.controlAccentColor
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 2

        storage.beginEditing()
        storage.setAttributes([
            .font: bodyFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: paragraph,
        ], range: fullRange)

        // 引用
        for match in matches(quote, in: nsText) {
            storage.addAttributes([.foregroundColor: secondary], range: match.range)
        }

        // 代码围栏
        for match in matches(fence, in: nsText) {
            storage.addAttributes([
                .foregroundColor: secondary,
                .backgroundColor: NSColor.quaternaryLabelColor.withAlphaComponent(0.12),
            ], range: match.range)
            let opening = nsText.range(of: "```", range: match.range)
            if opening.location != NSNotFound {
                storage.addAttributes([.foregroundColor: accent], range: opening)
            }
        }

        // 列表与任务标记
        for match in matches(listMarker, in: nsText) {
            storage.addAttributes([
                .foregroundColor: accent,
                .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold),
            ], range: match.range)
        }
        for match in matches(taskMarker, in: nsText) {
            storage.addAttributes([.foregroundColor: accent], range: match.range)
        }

        // 行内代码
        for match in matches(inlineCode, in: nsText) {
            storage.addAttributes([
                .font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: NSColor.systemOrange,
                .backgroundColor: NSColor.quaternaryLabelColor.withAlphaComponent(0.14),
            ], range: match.range)
        }

        // 粗体 / 斜体 / 删除线
        for match in matches(bold, in: nsText) {
            storage.addAttributes([
                .font: NSFont.monospacedSystemFont(ofSize: 12.5, weight: .semibold),
            ], range: match.range)
        }
        for match in matches(italic, in: nsText) {
            let italicFont = NSFontManager.shared.convert(bodyFont, toHaveTrait: .italicFontMask)
            storage.addAttributes([.font: italicFont], range: match.range)
        }
        for match in matches(strike, in: nsText) {
            storage.addAttributes([
                .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                .strikethroughColor: secondary,
            ], range: match.range)
        }

        // 图片与链接
        for match in matches(image, in: nsText) {
            storage.addAttributes([
                .foregroundColor: accent,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ], range: match.range)
        }
        for match in matches(link, in: nsText) {
            storage.addAttributes([
                .foregroundColor: accent,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ], range: match.range)
        }

        // 分隔线
        for match in matches(rule, in: nsText) {
            storage.addAttributes([.foregroundColor: NSColor.tertiaryLabelColor], range: match.range)
        }

        // 标题（最后应用，覆盖行内强调的字体）
        for match in matches(heading, in: nsText) {
            let marks = nsText.substring(with: match.range(at: 1)).count
            let size = 12.5 + CGFloat(max(0, 5 - marks)) * 1.4
            let font = NSFont.monospacedSystemFont(ofSize: size, weight: .bold)
            storage.addAttributes([.font: font, .foregroundColor: accent], range: match.range)
        }

        storage.endEditing()
    }

    private static func matches(_ regex: NSRegularExpression, in text: NSString) -> [NSTextCheckingResult] {
        regex.matches(in: text as String, range: NSRange(location: 0, length: text.length))
    }
}

// MARK: - 附件资源

private enum NoteAssetStore {
    static let scheme = "termflow-note-asset"

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask)[0]
        let directory = base.appendingPathComponent("TermFlow/NoteAssets", isDirectory: true)
        if !FileManager.default.fileExists(atPath: directory.path) {
            try? FileManager.default.createDirectory(at: directory,
                                                     withIntermediateDirectories: true)
        }
        return directory
    }

    static func importFile(at url: URL) throws -> String {
        let ext = url.pathExtension.isEmpty ? "dat" : url.pathExtension.lowercased()
        let name = UUID().uuidString.lowercased() + "." + ext
        let destination = directory.appendingPathComponent(name)
        try FileManager.default.copyItem(at: url, to: destination)
        return name
    }

    static func importImage(_ image: NSImage) throws -> String {
        guard let tiff = image.tiffRepresentation,
              let representation = NSBitmapImageRep(data: tiff),
              let data = representation.representation(using: .png, properties: [:]) else {
            throw NoteAssetError.encodingFailed
        }
        let name = UUID().uuidString.lowercased() + ".png"
        try data.write(to: directory.appendingPathComponent(name))
        return name
    }

    static func url(from source: String) -> URL? {
        let prefix = scheme + "://"
        guard source.hasPrefix(prefix) else { return nil }
        let raw = String(source.dropFirst(prefix.count))
        let token = raw.removingPercentEncoding ?? raw
        guard !token.isEmpty else { return nil }
        return directory.appendingPathComponent(token)
    }
}

private enum NoteAssetError: LocalizedError {
    case encodingFailed

    var errorDescription: String? {
        switch self {
        case .encodingFailed: return "图片编码失败"
        }
    }
}

private enum NotePasteSupport {
    /// 把剪贴板里的图片/文件转成 Markdown；纯文本仍交给 NSTextView 原生粘贴。
    static func markdown(from pasteboard: NSPasteboard) -> String? {
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                             options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            var parts: [String] = []
            for url in urls {
                guard let name = try? NoteAssetStore.importFile(at: url) else { continue }
                let isImage = UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) ?? false
                if isImage {
                    let alt = url.deletingPathExtension().lastPathComponent
                    parts.append("![\(alt)](\(NoteAssetStore.scheme)://\(name))")
                } else {
                    parts.append("[\(url.lastPathComponent)](\(NoteAssetStore.scheme)://\(name))")
                }
            }
            if !parts.isEmpty { return parts.joined(separator: "\n") }
        }

        if pasteboard.string(forType: .string) == nil,
           let image = NSImage(pasteboard: pasteboard),
           let name = try? NoteAssetStore.importImage(image) {
            return "![图片](\(NoteAssetStore.scheme)://\(name))"
        }
        return nil
    }
}

// MARK: - Markdown 渲染

private enum NoteMarkdownParser {
    struct Block: Identifiable {
        enum Kind {
            case heading(level: Int, text: String)
            case paragraph(String)
            case bullets([String])
            case ordered([String])
            case quote(String)
            case code(language: String, content: String)
            case rule
            case table(headers: [String], rows: [[String]])
            case image(alt: String, source: String)
            case attachment(name: String, source: String)
        }
        let id: Int
        let kind: Kind
        let anchor: String?
    }

    struct OutlineItem: Identifiable {
        let id: String
        let level: Int
        let title: String
    }

    struct Result {
        let blocks: [Block]
        let outline: [OutlineItem]
    }

    nonisolated(unsafe) private static let standaloneImage = try! NSRegularExpression(pattern: #"^!\[([^\]]*)\]\(([^)]+)\)$"#)
    nonisolated(unsafe) private static let standaloneAttachment = try! NSRegularExpression(pattern: #"^\[([^\]]+)\]\((termflow-note-asset://[^)]+)\)$"#)

    static func parse(_ source: String) -> Result {
        let lines = source.components(separatedBy: .newlines)
        var blocks: [Block] = []
        var outline: [OutlineItem] = []
        var i = 0
        var headingIndex = 0

        func append(_ kind: Block.Kind, anchor: String? = nil) {
            blocks.append(Block(id: blocks.count, kind: kind, anchor: anchor))
        }

        while i < lines.count {
            let raw = lines[i]
            let trimmed = raw.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // 独立图片
            if let match = standaloneImage.firstMatch(in: trimmed,
                                                      range: NSRange(trimmed.startIndex..., in: trimmed)) {
                let alt = capture(match, 1, in: trimmed)
                let source = capture(match, 2, in: trimmed)
                append(.image(alt: alt, source: source))
                i += 1
                continue
            }

            // 独立附件链接
            if let match = standaloneAttachment.firstMatch(in: trimmed,
                                                           range: NSRange(trimmed.startIndex..., in: trimmed)) {
                let name = capture(match, 1, in: trimmed)
                let source = capture(match, 2, in: trimmed)
                append(.attachment(name: name, source: source))
                i += 1
                continue
            }

            // 围栏代码块
            if trimmed.hasPrefix("```") {
                let language = String(trimmed.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                var codeLines: [String] = []
                i += 1
                while i < lines.count,
                      !lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                    codeLines.append(lines[i])
                    i += 1
                }
                if i < lines.count { i += 1 }
                append(.code(language: language, content: codeLines.joined(separator: "\n")))
                continue
            }

            // 标题
            if let heading = parseHeading(trimmed) {
                let anchor = "md-heading-\(headingIndex)"
                headingIndex += 1
                append(.heading(level: heading.level, text: heading.text), anchor: anchor)
                outline.append(OutlineItem(id: anchor,
                                           level: heading.level,
                                           title: heading.text))
                i += 1
                continue
            }

            // 分隔线
            if trimmed == "---" || trimmed == "***" || trimmed == "___" {
                append(.rule)
                i += 1
                continue
            }

            // 表格
            if trimmed.hasPrefix("|"),
               i + 1 < lines.count,
               isTableSeparator(lines[i + 1].trimmingCharacters(in: .whitespaces)) {
                let headers = parseRow(trimmed)
                var rows: [[String]] = []
                i += 2
                while i < lines.count {
                    let row = lines[i].trimmingCharacters(in: .whitespaces)
                    guard row.hasPrefix("|") else { break }
                    rows.append(parseRow(row))
                    i += 1
                }
                append(.table(headers: headers, rows: rows))
                continue
            }

            // 引用
            if trimmed.hasPrefix(">") {
                var parts: [String] = []
                while i < lines.count {
                    let current = lines[i].trimmingCharacters(in: .whitespaces)
                    guard current.hasPrefix(">") else { break }
                    parts.append(String(current.dropFirst()).trimmingCharacters(in: .whitespaces))
                    i += 1
                }
                append(.quote(parts.joined(separator: "\n")))
                continue
            }

            // 无序列表
            if isBullet(trimmed) {
                var items: [String] = []
                while i < lines.count {
                    let current = lines[i].trimmingCharacters(in: .whitespaces)
                    guard isBullet(current) else { break }
                    items.append(String(current.dropFirst(2)))
                    i += 1
                }
                append(.bullets(items))
                continue
            }

            // 有序列表
            if let markerLength = orderedMarkerLength(trimmed) {
                var items: [String] = []
                while i < lines.count {
                    let current = lines[i].trimmingCharacters(in: .whitespaces)
                    guard let length = orderedMarkerLength(current) else { break }
                    items.append(String(current.dropFirst(length)))
                    i += 1
                }
                append(.ordered(items))
                continue
            }

            // 段落
            var parts: [String] = []
            while i < lines.count {
                let current = lines[i].trimmingCharacters(in: .whitespaces)
                if current.isEmpty || startsBlock(current, lines: lines, at: i) { break }
                parts.append(current)
                i += 1
            }
            append(.paragraph(parts.joined(separator: " ")))
        }

        return Result(blocks: blocks, outline: outline)
    }

    // MARK: 解析辅助

    private static func capture(_ match: NSTextCheckingResult, _ index: Int, in text: String) -> String {
        let range = match.range(at: index)
        guard range.location != NSNotFound,
              let swiftRange = Range(range, in: text) else { return "" }
        return String(text[swiftRange])
    }

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        var level = 0
        var idx = line.startIndex
        while idx < line.endIndex, line[idx] == "#", level < 6 {
            level += 1
            idx = line.index(after: idx)
        }
        guard level > 0, idx < line.endIndex, line[idx] == " " else { return nil }
        return (level, String(line[idx...]).trimmingCharacters(in: .whitespaces))
    }

    private static func isBullet(_ line: String) -> Bool {
        line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("+ ")
    }

    private static func orderedMarkerLength(_ line: String) -> Int? {
        var digits = 0
        var idx = line.startIndex
        while idx < line.endIndex, line[idx].isNumber {
            digits += 1
            idx = line.index(after: idx)
        }
        guard digits > 0, idx < line.endIndex, line[idx] == "." else { return nil }
        let afterDot = line.index(after: idx)
        guard afterDot < line.endIndex, line[afterDot] == " " else { return nil }
        return line.distance(from: line.startIndex, to: line.index(after: afterDot))
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        guard line.hasPrefix("|"), line.hasSuffix("|") else { return false }
        let cells = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !cells.isEmpty else { return false }
        return cells.allSatisfy { cell in
            let pattern = try! NSRegularExpression(pattern: #"^:?-{3,}:?$"#)
            return pattern.numberOfMatches(in: cell, range: NSRange(cell.startIndex..., in: cell)) > 0
        }
    }

    private static func parseRow(_ line: String) -> [String] {
        var parts = line.split(separator: "|", omittingEmptySubsequences: false)
        if parts.first?.isEmpty == true { parts.removeFirst() }
        if parts.last?.isEmpty == true { parts.removeLast() }
        return parts.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func startsBlock(_ line: String, lines: [String], at index: Int) -> Bool {
        if parseHeading(line) != nil { return true }
        if line.hasPrefix("```") { return true }
        if line == "---" || line == "***" || line == "___" { return true }
        if line.hasPrefix(">") { return true }
        if isBullet(line) { return true }
        if orderedMarkerLength(line) != nil { return true }
        if line.hasPrefix("!["), line.contains("](") { return true }
        if line.hasPrefix("["), line.contains("](termflow-note-asset://") { return true }
        if line.hasPrefix("|"),
           index + 1 < lines.count,
           isTableSeparator(lines[index + 1].trimmingCharacters(in: .whitespaces)) {
            return true
        }
        return false
    }
}

private struct NoteMarkdownPane: View {
    let markdown: String
    var fontSize: CGFloat = 12
    var maxContentWidth: CGFloat? = nil
    var jumpAnchor: String? = nil
    var jumpToken: Int = 0

    var body: some View {
        let parsed = NoteMarkdownParser.parse(markdown)
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if parsed.blocks.isEmpty {
                        Text("空白笔记 · 在上方编辑器开始书写 Markdown")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(parsed.blocks) { block in
                        blockView(block, fontSize: fontSize)
                            .id(block.anchor ?? "md-block-\(block.id)")
                    }
                }
                .frame(maxWidth: maxContentWidth ?? .infinity, alignment: .leading)
                .frame(maxWidth: .infinity,
                       alignment: maxContentWidth == nil ? .leading : .center)
                .padding(20)
            }
            .onChange(of: jumpToken) { _, _ in
                guard let jumpAnchor else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    proxy.scrollTo(jumpAnchor, anchor: .top)
                }
            }
        }
    }

    @ViewBuilder
    private func blockView(_ block: NoteMarkdownParser.Block, fontSize: CGFloat) -> some View {
        switch block.kind {
        case .heading(let level, let text):
            headingView(level: level, text: text)
        case .paragraph(let text):
            NoteInlineText(text, size: fontSize)
        case .bullets(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .top, spacing: 6) {
                        taskMarker(for: item)
                        NoteInlineText(taskStripped(item), size: fontSize)
                        Spacer(minLength: 0)
                    }
                }
            }
        case .ordered(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .top, spacing: 6) {
                        Text("\(index + 1).")
                            .font(.system(size: fontSize, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .frame(minWidth: 14, alignment: .leading)
                        NoteInlineText(item, size: fontSize)
                        Spacer(minLength: 0)
                    }
                }
            }
        case .quote(let text):
            HStack(alignment: .top, spacing: 8) {
                Rectangle()
                    .fill(TermFlowPalette.accent)
                    .frame(width: 3)
                NoteInlineText(text, size: fontSize, color: TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .code(let language, let content):
            NoteCodeBlockView(language: language, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .rule:
            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(height: 1)
                .padding(.vertical, 4)
        case .table(let headers, let rows):
            NoteTableView(headers: headers, rows: rows, fontSize: fontSize)
        case .image(let alt, let source):
            NoteImageView(alt: alt, source: source)
        case .attachment(let name, let source):
            NoteAttachmentView(name: name, source: source)
        }
    }

    private func headingView(level: Int, text: String) -> some View {
        let sizes: [Int: (CGFloat, Font.Weight)] = [
            1: (22, .bold), 2: (17, .semibold), 3: (14, .semibold),
            4: (12.5, .semibold), 5: (11.5, .semibold), 6: (11, .semibold)
        ]
        let size = sizes[level] ?? (12, .semibold)
        return VStack(alignment: .leading, spacing: 4) {
            NoteInlineText(text, size: size.0, weight: size.1)
            if level <= 2 {
                Rectangle()
                    .fill(TermFlowPalette.divider)
                    .frame(height: 1)
            }
        }
        .padding(.top, level <= 2 ? 8 : 4)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func taskMarker(for item: String) -> AnyView {
        if item.hasPrefix("[ ] ") {
            return AnyView(Image(systemName: "square")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(.top, 1))
        }
        if item.hasPrefix("[x] ") || item.hasPrefix("[X] ") {
            return AnyView(Image(systemName: "checkmark.square.fill")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.accent)
                .padding(.top, 1))
        }
        return AnyView(Text("•")
            .font(.system(size: fontSize))
            .foregroundStyle(TermFlowPalette.textSecondary)
            .frame(width: 10, alignment: .center))
    }

    private func taskStripped(_ item: String) -> String {
        if item.hasPrefix("[ ] ") { return String(item.dropFirst(4)) }
        if item.hasPrefix("[x] ") || item.hasPrefix("[X] ") { return String(item.dropFirst(4)) }
        return item
    }
}

private struct NoteInlineText: View {
    let text: String
    var size: CGFloat
    var weight: Font.Weight = .regular
    var color: Color = TermFlowPalette.textPrimary

    init(_ text: String, size: CGFloat, weight: Font.Weight = .regular, color: Color = TermFlowPalette.textPrimary) {
        self.text = text
        self.size = size
        self.weight = weight
        self.color = color
    }

    private var attributed: AttributedString {
        var options = AttributedString.MarkdownParsingOptions()
        options.interpretedSyntax = .inlineOnlyPreservingWhitespace
        options.failurePolicy = .returnPartiallyParsedIfPossible
        if let parsed = try? AttributedString(markdown: text, options: options) {
            return parsed
        }
        return AttributedString(text)
    }

    var body: some View {
        Text(attributed)
            .font(.system(size: size, weight: weight))
            .foregroundStyle(color)
            .textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct NoteImageView: View {
    let alt: String
    let source: String
    @State private var image: NSImage?
    @State private var missing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 480, alignment: .leading)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "photo")
                        .font(.system(size: 10))
                    Text(missing ? "图片缺失" : "加载中…")
                        .font(.system(size: 10))
                }
                .foregroundStyle(TermFlowPalette.textTertiary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8)
                    .fill(TermFlowPalette.panelSubBackground))
            }
            if !alt.isEmpty {
                Text(alt)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .task(id: source) {
            guard let url = NoteAssetStore.url(from: source) else {
                missing = true
                image = nil
                return
            }
            image = NSImage(contentsOf: url)
            missing = image == nil
        }
    }
}

private struct NoteAttachmentView: View {
    let name: String
    let source: String

    private var url: URL? { NoteAssetStore.url(from: source) }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: url == nil ? "doc.badge.exclamationmark" : "paperclip")
                .font(.system(size: 11))
                .foregroundStyle(url == nil ? TermFlowPalette.statusWarn : TermFlowPalette.accent)
            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                if let url {
                    Text(url.lastPathComponent)
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if let url {
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .frame(width: 22, height: 22)
                        .termFlowIconHover()
                }
                .buttonStyle(.plain)
                .help("在访达中显示")
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(TermFlowPalette.panelSubBackground))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(TermFlowPalette.textTertiary.opacity(0.12)))
    }
}

private struct NoteCodeBlockView: View {
    let language: String
    let content: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Text(language.isEmpty ? "CODE" : language.uppercased())
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer()
                TermFlowIconButton(systemImage: copied ? "checkmark" : "doc.on.doc",
                                   size: .compact,
                                   help: copied ? "已复制" : "复制代码",
                                   action: copy)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(content)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
        }
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(TermFlowPalette.panelSubBackground))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(TermFlowPalette.textTertiary.opacity(0.12)))
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(content, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.2))
            copied = false
        }
    }
}

private struct NoteTableView: View {
    let headers: [String]
    let rows: [[String]]
    let fontSize: CGFloat

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    ForEach(headers.indices, id: \.self) { column in
                        NoteInlineText(headers[column], size: fontSize, weight: .semibold)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
                    .gridCellUnsizedAxes(.horizontal)
                ForEach(rows.indices, id: \.self) { rowIndex in
                    GridRow {
                        ForEach(headers.indices, id: \.self) { column in
                            let value = column < rows[rowIndex].count ? rows[rowIndex][column] : ""
                            NoteInlineText(value, size: fontSize)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if rowIndex < rows.count - 1 {
                        Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 1)
                            .gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
            .padding(10)
        }
        .background(RoundedRectangle(cornerRadius: 8)
            .fill(TermFlowPalette.cardBackground))
        .overlay(RoundedRectangle(cornerRadius: 8)
            .strokeBorder(TermFlowPalette.textTertiary.opacity(0.12)))
    }
}

private struct NoteOutlinePanel: View {
    let items: [NoteMarkdownParser.OutlineItem]
    let onSelect: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "list.bullet.indent")
                    .font(.system(size: 10))
                Text("标题大纲")
                    .font(.system(size: 10, weight: .semibold))
                Spacer()
                Text("\(items.count)")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            if items.isEmpty {
                Text("当前笔记没有标题")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 1) {
                        ForEach(items) { item in
                            Button {
                                onSelect(item.id)
                            } label: {
                                HStack(spacing: 0) {
                                    Text(item.title)
                                        .font(.system(size: item.level <= 2 ? 10.5 : 9.5,
                                                   weight: item.level <= 2 ? .medium : .regular))
                                        .foregroundStyle(item.level <= 2
                                                         ? TermFlowPalette.textPrimary
                                                         : TermFlowPalette.textSecondary)
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.leading, CGFloat(item.level - 1) * 9 + 10)
                                .padding(.trailing, 10)
                                .frame(height: 22)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .clickableCursor()
                            .help(item.title)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(width: 190)
        .frame(maxHeight: .infinity)
        .background(TermFlowPalette.panelSubBackground.opacity(0.45))
        .overlay(alignment: .leading) {
            Rectangle().fill(TermFlowPalette.divider).frame(width: 1)
        }
    }
}
