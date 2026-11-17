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
    /// 共享 TCP 探活结果（与中央服务器表格同源；在线 = 已连接 或 端口可达）
    @ObservedObject var reachability: ServerReachability
    /// 批量操作：连接、删除标签/独立窗口、写入凭据
    @ObservedObject var appState: AppState
    /// 已连通会话（配置 id）：行首在线状态点 / 组头在线计数
    var onlineConfigIDs: Set<UUID> = []
    /// 出现时是否自动 TCP 探活（产品 true；离屏渲染测试可传 false）
    var probeOnAppear: Bool = true
    var onNewSession: () -> Void
    var onEditSession: (SessionConfig) -> Void
    /// Phase 3：发起真实 SSH 连接（凭据缺失会弹输入框，TOFU 首连弹确认）
    var onConnect: (SessionConfig) -> Void
    /// 「在新终端打开」：无视既有标签，再建一个终端标签
    var onOpenNewTerminal: (SessionConfig) -> Void = { _ in }

    @State private var hint: String?
    /// 折叠的分组名（组头点击切换；不持久化，与 v0.7 布局口径一致）
    @State private var collapsedGroups: Set<String> = []
    /// v0.28.59：展开详情卡的会话（同一时间只展开一行）
    @State private var expandedConfigID: UUID?
    /// 删除二次确认（行尾 × 与右键菜单共用）
    @State private var pendingDelete: SessionConfig?
    /// 批量选择模式与勾选集合（v0.28.63）
    @State private var isBatchMode = false
    @State private var batchSelection: Set<UUID> = []
    @State private var showBatchSheet = false
    /// 拖动会话时高亮的目标分组
    @State private var dropTargetGroup: String?

    /// 分组展示键：空 group → 「未分组」
    static let ungroupedLabel = "未分组"

    private var filteredSessions: [SessionConfig] {
        let keyword = context.sessionSearchText.trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return sessionStore.sessions }
        return sessionStore.sessions.filter {
            $0.name.localizedStandardContains(keyword)
                || $0.host.localizedStandardContains(keyword)
                || $0.username.localizedStandardContains(keyword)
                || $0.group.localizedStandardContains(keyword)
                || $0.note.localizedStandardContains(keyword)
        }
    }

    /// 分组结构：普通组按名排序在前，「未分组」殿后；组内收藏置顶 → 名称排序
    private var groupedSessions: [(name: String, sessions: [SessionConfig])] {
        let byGroup = Dictionary(grouping: filteredSessions) {
            $0.group.trimmingCharacters(in: .whitespaces).isEmpty ? Self.ungroupedLabel : $0.group
        }
        var groups = byGroup.keys.sorted { a, b in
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
        // 拖动会话移出分组时需要一个放置目标：无「未分组」项时补一个空组头
        if context.sessionSearchText.trimmingCharacters(in: .whitespaces).isEmpty,
           !sessionStore.sessions.isEmpty,
           !groups.contains(where: { $0.0 == Self.ungroupedLabel }) {
            groups.append((Self.ungroupedLabel, []))
        }
        return groups
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            searchBar
            if isBatchMode { selectionBar }
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    if groupedSessions.isEmpty {
                        emptyState
                    } else {
                        ForEach(groupedSessions, id: \.name) { group in
                            groupHeader(group.name, sessions: group.sessions)
                            if !collapsedGroups.contains(group.name) {
                                ForEach(group.sessions) { config in
                                    SessionConfigRow(config: config,
                                                     isOnline: isOnline(config),
                                                     isExpanded: expandedConfigID == config.id,
                                                     onSelect: {
                                        expandedConfigID = expandedConfigID == config.id ? nil : config.id
                                    }, onToggleDetails: {
                                        expandedConfigID = expandedConfigID == config.id ? nil : config.id
                                    }, onConnect: {
                                        connectRow(config)
                                    }, onOpenNewTerminal: {
                                        onOpenNewTerminal(config)
                                        hint = "「\(config.displayName)」已在新终端打开"
                                    }, onNewSession: {
                                        onNewSession()
                                    }, onEdit: {
                                        onEditSession(config)
                                    }, onDuplicate: {
                                        if let copy = sessionStore.duplicate(config.id) {
                                            onEditSession(copy)
                                        }
                                    }, onDelete: {
                                        pendingDelete = config
                                    }, onToggleFavorite: {
                                        sessionStore.toggleFavorite(config.id)
                                    },
                                                     isBatchMode: isBatchMode,
                                                     isChecked: batchSelection.contains(config.id),
                                                     onToggleCheck: { toggleSelection(config.id) })
                                    .draggable(config.id.uuidString) {
                                        HStack(spacing: 5) {
                                            Image(systemName: "server.rack")
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(TermFlowPalette.accent)
                                            Text(config.displayName)
                                                .font(.system(size: 11, weight: .medium))
                                                .foregroundStyle(TermFlowPalette.textPrimary)
                                        }
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 6)
                                        .background(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .fill(TermFlowPalette.cardBackground)
                                        )
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(TermFlowPalette.accent.opacity(0.45))
                                        )
                                    }
                                    .dropDestination(for: String.self) { items, _ in
                                        // 拖到组内任意会话上 = 加入该会话所在分组
                                        moveSessions(items, toGroup: groupKey(for: config))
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
        .alert("删除会话？", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        )) {
            Button("删除", role: .destructive) {
                if let config = pendingDelete {
                    sessionStore.delete(id: config.id)
                    if expandedConfigID == config.id { expandedConfigID = nil }
                }
                pendingDelete = nil
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        } message: {
            Text("「\(pendingDelete?.displayName ?? "")」将从会话库移除，此操作不可撤销。")
        }
        .task(id: sessionStore.sessions.map(\.id)) {
            guard probeOnAppear else { return }
            // 与中央表格共用探活实例：同一批结果驱动两侧状态，30s 缓存去重
            reachability.probeAll(sessionStore.sessions)
        }
        .sheet(isPresented: $showBatchSheet) {
            SessionBatchSheet(configs: batchSelectedConfigs,
                              appState: appState,
                              onClose: { showBatchSheet = false },
                              onFinish: {
                                  showBatchSheet = false
                                  batchSelection.removeAll()
                                  isBatchMode = false
                              })
        }
    }

    // MARK: - 批量选择

    /// 当前列表内全选判定（基于过滤后的可见会话）
    private var allVisibleSelected: Bool {
        let ids = filteredSessions.map(\.id)
        return !ids.isEmpty && ids.allSatisfy { batchSelection.contains($0) }
    }

    private var batchSelectedConfigs: [SessionConfig] {
        sessionStore.sessions.filter { batchSelection.contains($0.id) }
    }

    private var selectionBar: some View {
        HStack(spacing: 7) {
            Button {
                toggleSelectAll()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: allVisibleSelected
                          ? "checkmark.square.fill"
                          : (batchSelection.isEmpty ? "square" : "minus.square.fill"))
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(batchSelection.isEmpty
                                         ? TermFlowPalette.textTertiary : TermFlowPalette.accent)
                    Text(batchSelection.isEmpty ? "全选" : "已选 \(batchSelection.count)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                }
            }
            .buttonStyle(.plain)
            .clickableCursor()

            if !batchSelection.isEmpty {
                Button("清空") {
                    batchSelection.removeAll()
                }
                .font(.system(size: 10))
                .buttonStyle(.plain)
                .foregroundStyle(TermFlowPalette.textTertiary)
                .clickableCursor()
            }

            Spacer()

            Button {
                showBatchSheet = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 11, weight: .medium))
                    Text(batchSelection.isEmpty ? "批量操作" : "批量操作 \(batchSelection.count)")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(batchSelection.isEmpty
                                 ? TermFlowPalette.textTertiary : TermFlowPalette.accent)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(batchSelection.isEmpty
                              ? Color.clear : TermFlowPalette.accent.opacity(0.10))
                )
            }
            .buttonStyle(.plain)
            .disabled(batchSelection.isEmpty)
            .clickableCursor()
            .help(batchSelection.isEmpty ? "先勾选会话" : "打开批量操作")
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 6)
    }

    private func toggleSelectAll() {
        let ids = filteredSessions.map(\.id)
        if ids.allSatisfy({ batchSelection.contains($0) }) {
            batchSelection.subtract(ids)
        } else {
            batchSelection.formUnion(ids)
        }
    }

    private func toggleSelection(_ id: UUID) {
        if batchSelection.contains(id) {
            batchSelection.remove(id)
        } else {
            batchSelection.insert(id)
        }
    }

    private func toggleGroupSelection(_ ids: [UUID]) {
        if ids.allSatisfy({ batchSelection.contains($0) }) {
            batchSelection.subtract(ids)
        } else {
            batchSelection.formUnion(ids)
        }
    }

    /// 在线口径（与中央表格状态列一致）：已建立的会话，或 TCP 端口可达。
    /// 探活未出结果（nil）按离线处理，避免出现「探测中」第三态
    private func isOnline(_ config: SessionConfig) -> Bool {
        onlineConfigIDs.contains(config.id) || reachability.results[config.id] == true
    }

    /// 组头：批量模式下带分组复选框 + 折叠箭头 + 组名 + 在线/总数
    private func groupHeader(_ name: String, sessions: [SessionConfig]) -> some View {
        let collapsed = collapsedGroups.contains(name)
        let count = sessions.count
        let online = sessions.filter { isOnline($0) }.count
        let ids = sessions.map(\.id)
        let groupChecked = !ids.isEmpty && ids.allSatisfy { batchSelection.contains($0) }
        let partiallyChecked = !groupChecked && ids.contains { batchSelection.contains($0) }
        return HStack(spacing: 5) {
            if isBatchMode {
                Image(systemName: groupChecked
                      ? "checkmark.square.fill"
                      : (partiallyChecked ? "minus.square.fill" : "square"))
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(groupChecked || partiallyChecked
                                     ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                    .onTapGesture { toggleGroupSelection(ids) }
                    .clickableCursor()
                    .help(groupChecked ? "取消选择该分组" : "选择该分组")
            }
            HStack(spacing: 5) {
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
                if dropTargetGroup == name {
                    Label("移入", systemImage: "arrow.down.to.line")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.accent)
                } else {
                    Text("\(online)/\(count)")
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(online > 0 ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if collapsedGroups.contains(name) {
                    collapsedGroups.remove(name)
                } else {
                    collapsedGroups.insert(name)
                }
            }
        }
        .padding(.horizontal, 6)
        .frame(height: 26)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(dropTargetGroup == name ? TermFlowPalette.accent.opacity(0.14) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(dropTargetGroup == name
                              ? TermFlowPalette.accent.opacity(0.55) : Color.clear,
                              lineWidth: 1)
        )
        .animation(.easeOut(duration: 0.12), value: dropTargetGroup)
        .dropDestination(for: String.self) { items, _ in
            moveSessions(items, toGroup: name)
        } isTargeted: { targeted in
            if targeted {
                dropTargetGroup = name
            } else if dropTargetGroup == name {
                dropTargetGroup = nil
            }
        }
        .help(name == Self.ungroupedLabel
              ? "未指定分组的会话（点击折叠/展开；可把会话拖到这里移出分组）"
              : "分组「\(name)」（点击折叠/展开；可把会话拖到这里移入）")
    }

    /// 会话实际分组键（空分组 → 「未分组」）
    private func groupKey(for config: SessionConfig) -> String {
        let group = config.group.trimmingCharacters(in: .whitespaces)
        return group.isEmpty ? Self.ungroupedLabel : group
    }

    /// 把拖入的会话移动到目标分组（持久化 group 字段）
    private func moveSessions(_ items: [String], toGroup target: String) -> Bool {
        guard !isBatchMode else { return false }
        let newGroup = target == Self.ungroupedLabel ? "" : target
        var moved = 0
        for raw in items {
            guard let id = UUID(uuidString: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
                  let config = sessionStore.sessions.first(where: { $0.id == id }) else { continue }
            guard config.group.trimmingCharacters(in: .whitespaces) != newGroup else { continue }
            var updated = config
            updated.group = newGroup
            sessionStore.upsert(updated)
            moved += 1
        }
        dropTargetGroup = nil
        collapsedGroups.remove(target)   // 展开目标组，便于确认落点
        if moved > 0 {
            hint = moved == 1
                ? "已移动到「\(target)」"
                : "已将 \(moved) 个会话移动到「\(target)」"
            Task {
                try? await Task.sleep(for: .seconds(2))
                withAnimation { hint = nil }
            }
        }
        return true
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
        HStack(spacing: 6) {
            Text("会话")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text("\(sessionStore.sessions.count)")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(minWidth: 18, minHeight: 16)
                .padding(.horizontal, 4)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(TermFlowPalette.segmentTrack)
                )
            Spacer()
            TermFlowIconButton(systemImage: "square.stack.3d.up", size: .toolbar,
                               isActive: isBatchMode,
                               help: isBatchMode ? "退出批量选择" : "批量选择会话") {
                isBatchMode.toggle()
                if !isBatchMode { batchSelection.removeAll() }
            }
            TermFlowIconButton(systemImage: "plus", size: .toolbar,
                               help: "新建会话", action: onNewSession)
        }
        .padding(.horizontal, 10)
        .padding(.top, 6)
        .frame(height: 50)
        .background(TermFlowPalette.panelBackground)
    }

    private var searchBar: some View {
        TermFlowSearchField("搜索主机、用户或分组…", text: $context.sessionSearchText)
            .padding(.horizontal, 10)
            .padding(.top, 2)
            .padding(.bottom, 8)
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
    /// 该配置当前是否有已连通的终端标签
    var isOnline: Bool
    /// v0.28.59：展开详情卡（同一组只展开一行）
    var isExpanded: Bool
    var onSelect: () -> Void
    var onToggleDetails: () -> Void
    var onConnect: () -> Void
    var onOpenNewTerminal: () -> Void
    var onNewSession: () -> Void
    var onEdit: () -> Void
    var onDuplicate: () -> Void
    var onDelete: () -> Void
    var onToggleFavorite: () -> Void
    /// 批量模式：行首复选框 + 整行切换勾选（v0.28.63）
    var isBatchMode: Bool = false
    var isChecked: Bool = false
    var onToggleCheck: () -> Void = {}
    @State private var hovering = false

    var body: some View {
        VStack(spacing: 4) {
            header
            if isExpanded {
                detailCard
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
    }

    /// 行头：在线点 + 协议图标块 + 名称/协议徽标 + 悬停操作
    private var header: some View {
        HStack(spacing: 7) {
            if isBatchMode {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(isChecked ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
            }

            Circle()
                .fill(isOnline ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary.opacity(0.35))
                .frame(width: 6, height: 6)

            protocolTile(size: 22)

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
                Text(config.proto.label)
                    .font(.system(size: 8, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(TermFlowPalette.accent.opacity(0.12))
                    .clipShape(Capsule())
            }

            Spacer(minLength: 4)

            if !isBatchMode {
                if hovering || isExpanded {
                    TermFlowIconButton(
                        systemImage: "info.circle",
                        size: .compact,
                        isActive: isExpanded,
                        help: isExpanded ? "收起详情" : "查看详情",
                        action: onToggleDetails
                    )

                    TermFlowIconButton(
                        systemImage: "trash",
                        size: .compact,
                        role: .destructive,
                        help: "删除会话",
                        action: onDelete
                    )
                } else if let lastUsed = config.lastUsed {
                    Text(lastUsed.formatted(.relative(presentation: .named)))
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        // 行不做「选中态」持久高亮：展开时由下方详情卡与激活的详情按钮表达状态，
        // 鼠标移开、收起后立即恢复透明背景。
        .background(RoundedRectangle(cornerRadius: 7).fill(
            isBatchMode && isChecked ? TermFlowPalette.accent.opacity(0.10)
            : (hovering ? TermFlowPalette.rowHover : Color.clear)
        ))
        .contentShape(Rectangle())
        // v0.28.7：双击手势在前、单击在后（SwiftUI 官方模式：双击不误触单击）
        .onTapGesture(count: 2) { if !isBatchMode { onConnect() } }
        .onTapGesture { isBatchMode ? onToggleCheck() : onSelect() }
        .clickableCursor()
        .onHover { hovering = $0 }
        .contextMenu {
            Button { onConnect() } label: {
                Label("连接", systemImage: "powerplug")
            }
            Button { onOpenNewTerminal() } label: {
                Label("在新终端打开", systemImage: "terminal")
            }
            Divider()
            Button { onEdit() } label: {
                Label("编辑", systemImage: "pencil")
            }
            Button { onDuplicate() } label: {
                Label("复制", systemImage: "doc.on.doc")
            }
            Button { onToggleFavorite() } label: {
                Label(config.isFavorite ? "取消收藏" : "收藏",
                      systemImage: config.isFavorite ? "star.slash" : "star")
            }
            Divider()
            Button { onNewSession() } label: {
                Label("新建连接", systemImage: "plus")
            }
            Divider()
            Button(role: .destructive) { onDelete() } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .help("""
        \(config.displayName) · \(config.authSummary)
        \(config.note.isEmpty ? "" : "备注：\(config.note)\n")单击展开详情，双击连接；拖动可换分组；右键更多操作
        """)
    }

    /// 展开态详情卡：协议 / 主机 / 用户名 / 最近使用
    private var detailCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                protocolTile(size: 20)
                Text(config.displayName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Circle()
                    .fill(isOnline ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary.opacity(0.35))
                    .frame(width: 6, height: 6)
                Text(isOnline ? "在线" : "离线")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(isOnline ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary)
            }

            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(height: 0.5)

            detailRow("terminal", "协议", config.proto.label)
            detailRow("globe", "主机", "\(config.host):\(String(config.port))")
            detailRow("person", "用户名", config.username.isEmpty ? "—" : config.username)
            detailRow("clock", "最近使用", lastUsedText)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(TermFlowPalette.panelSubBackground))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(TermFlowPalette.divider, lineWidth: 0.5))
        .padding(.horizontal, 2)
    }

    private func detailRow(_ icon: String, _ title: String, _ value: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.accent.opacity(0.75))
                .frame(width: 14)
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 52, alignment: .leading)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private func protocolTile(size: CGFloat) -> some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(TermFlowPalette.accent.opacity(0.12))
            .frame(width: size, height: size)
            .overlay(
                Image(systemName: protocolIcon)
                    .font(.system(size: size * 0.46, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
            )
    }

    private var protocolIcon: String {
        switch config.proto {
        case .ssh: return "terminal"
        case .rdp: return "display"
        case .vnc: return "rectangle.on.rectangle"
        case .telnet: return "network"
        case .serial: return "cable.connector"
        }
    }

    private var lastUsedText: String {
        guard let date = config.lastUsed else { return "从未使用" }
        return Self.dateFormatter.string(from: date)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy/MM/dd HH:mm"
        return formatter
    }()
}

// MARK: 片段面板（Phase 2：真实片段库 CRUD；点击填入当前终端不执行）

struct SnippetsPane: View {
    @ObservedObject var snippetStore: SnippetStore
    /// 当前激活会话的命令上下文（nil = 无活动会话，展示全部预置供浏览）
    var context: CommandCenterContext? = nil
    /// 填入当前激活终端（真实优先，不带换行 §7.5）；返回 false = 无可用终端
    var fillSnippet: (_ name: String, _ command: String) -> Bool

    @State private var searchText = ""
    @State private var editing: Snippet?
    @State private var showManager = false
    @State private var parameterPreset: PresetCommand?
    @ObservedObject private var presetStates = CommandPresetStateStore.shared

    private var keyword: String {
        searchText.trimmingCharacters(in: .whitespaces)
    }

    private var filtered: [Snippet] {
        guard !keyword.isEmpty else { return snippetStore.snippets }
        return snippetStore.snippets.filter {
            $0.name.localizedStandardContains(keyword)
                || $0.content.localizedStandardContains(keyword)
                || $0.note.localizedStandardContains(keyword)
        }
    }

    /// 系统预置：有上下文时优先当前会话适用项；搜索时检索全部已启用预置
    private var presets: [PresetCommand] {
        let enabled = PresetCommandLibrary.all.filter { presetStates.isEnabled($0.id) }
        if !keyword.isEmpty {
            return PresetCommandLibrary.search(keyword, in: enabled)
        }
        if let context {
            let matched = enabled.filter { $0.matches(context) }
            if !matched.isEmpty { return matched }
        }
        return enabled
    }

    /// 当前展示的是「当前会话适用」还是「全部」
    private var presetsAreContextMatched: Bool {
        guard keyword.isEmpty, let context else { return false }
        return enabledPresets.contains { $0.matches(context) }
    }

    private var enabledPresets: [PresetCommand] {
        PresetCommandLibrary.all.filter { presetStates.isEnabled($0.id) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("命令")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer()
                TermFlowIconButton(systemImage: "slider.horizontal.3", help: "管理命令") {
                    showManager = true
                }
                TermFlowIconButton(systemImage: "plus", help: "新建命令") {
                    editing = Snippet()
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .frame(height: 50)
            .background(TermFlowPalette.panelBackground)

            TermFlowSearchField("搜索命令", text: $searchText)
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 2)

            ScrollView {
                if presets.isEmpty && filtered.isEmpty {
                    VStack(spacing: 8) {
                        Spacer()
                        Image(systemName: "terminal")
                            .font(.system(size: 22, weight: .light))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                        Text(keyword.isEmpty ? "还没有命令" : "没有匹配的命令")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        Text("点右上 + 新建；点击命令填入当前终端（回车才执行）")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if !presets.isEmpty {
                            sectionHeader(
                                title: presetsAreContextMatched ? "系统预置 · 适用于当前会话" : "系统预置",
                                count: presets.count,
                                icon: "shippingbox"
                            )
                            ForEach(presets) { preset in
                                RealPresetRow(preset: preset) {
                                    insert(preset)
                                }
                            }
                        }
                        if !filtered.isEmpty {
                            sectionHeader(title: "我的命令", count: filtered.count, icon: "person")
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
                    }
                    .padding(10)
                }
            }
        }
        .sheet(item: $editing) { snippet in
            CommandEditorView(store: snippetStore, snippet: snippet)
        }
        .sheet(item: $parameterPreset) { preset in
            CommandParameterSheet(preset: preset) { command in
                _ = fillSnippet(preset.name, command)
            }
        }
        .sheet(isPresented: $showManager) {
            CommandManagerView(store: snippetStore)
        }
    }

    private func sectionHeader(title: String, count: Int, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.accent.opacity(0.8))
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text("\(count)")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer()
        }
        .padding(.top, 2)
        .padding(.bottom, 1)
    }

    /// 预置命令默认插入终端（不带换行）；带参数先弹校验面板
    private func insert(_ preset: PresetCommand) {
        if preset.requiresParameters {
            parameterPreset = preset
            return
        }
        guard let command = preset.render(arguments: [:]) else { return }
        _ = fillSnippet(preset.name, command)
    }

    /// 填入当前激活终端（§7.5 默认不自动执行；真实会话优先，无真实会话时上层回退 Mock）
    private func fill(_ snippet: Snippet) {
        _ = fillSnippet(snippet.name, snippet.content)
    }
}

/// 左栏系统预置行（点击插入终端；不直接执行）
struct RealPresetRow: View {
    let preset: PresetCommand
    let onInsert: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: "shippingbox")
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.accent.opacity(0.75))
                Text(preset.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                if let vendor = preset.vendors.first {
                    Text(vendor.label)
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(TermFlowPalette.panelBackground))
                        .lineLimit(1)
                }
                if preset.risk != .readOnly {
                    Circle()
                        .fill(riskColor)
                        .frame(width: 5, height: 5)
                }
                if preset.outputSensitivity == .sensitive {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                }
                Spacer()
                Text(preset.category)
                    .font(.system(size: 8))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 8))
                    .foregroundStyle(hovering ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
            }
            Text(preset.commandTemplate)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(hovering ? TermFlowPalette.accent.opacity(0.08) : TermFlowPalette.panelSubBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(hovering ? TermFlowPalette.accent.opacity(0.25) : TermFlowPalette.divider,
                              lineWidth: 0.5)
        )
        .contentShape(Rectangle())
        .onTapGesture(perform: onInsert)
        .onHover { hovering = $0 }
        .help(tooltip)
        .clickableCursor()
    }

    private var riskColor: Color {
        switch preset.risk {
        case .readOnly: return TermFlowPalette.statusOK
        case .low: return TermFlowPalette.accent
        case .medium: return TermFlowPalette.statusWarn
        case .high: return TermFlowPalette.statusError
        }
    }

    private var tooltip: String {
        var text = preset.commandTemplate + "\n点击插入当前终端（回车后执行）"
        let vendor = preset.vendors.map(\.label).sorted().joined(separator: "/")
        if !vendor.isEmpty { text += "\n适用：\(vendor)" }
        text += "\n风险：\(preset.risk.label) · \(preset.category)"
        if preset.outputSensitivity == .sensitive {
            text += "\n输出可能含敏感信息"
        }
        if !preset.verified {
            text += "\n待验证"
        }
        return text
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
        .clickableCursor()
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
