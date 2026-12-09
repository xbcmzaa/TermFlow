import AVFoundation
import SwiftUI

/// 日志工作台（左侧导航「日志」）：复用 ConnectionLogStore 的落盘目录，
/// 按 Netcatty 的信息结构组织——日期/本机用户/目标主机三列 + 收藏/删除，
/// 点击后在右侧只读回放终端日志或播放 RDP 录像。
struct LogsWorkspaceView: View {
    @StateObject private var library = ConnectionLogLibrary()
    @ObservedObject private var settings = TerminalSettings.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var search = ""
    @State private var filter: Filter = .all
    @State private var selectedID: String?
    @State private var deleteRequest: ConnectionLogEntry?
    @State private var showsClearUnsaved = false
    // 多选：批量子集、连选锚点与待确认的批量删除
    @State private var isBatchMode = false
    @State private var batchSelection: Set<String> = []
    @State private var selectionAnchor: String?
    @State private var batchDeleteEntries: [ConnectionLogEntry] = []

    private enum Filter: String, CaseIterable, Identifiable {
        case all = "全部"
        case terminal = "终端"
        case remoteDesktop = "远程桌面"

        var id: String { rawValue }
    }

    private var filtered: [ConnectionLogEntry] {
        library.entries.filter { entry in
            switch filter {
            case .all: break
            case .terminal: guard entry.kind == .terminal || entry.kind == .local else { return false }
            case .remoteDesktop: guard entry.kind == .remoteDesktop else { return false }
            }
            guard !search.trimmingCharacters(in: .whitespaces).isEmpty else { return true }
            let needle = search.lowercased()
            return entry.displayName.lowercased().contains(needle)
                || entry.host.lowercased().contains(needle)
                || entry.username.lowercased().contains(needle)
                || entry.localIdentity.lowercased().contains(needle)
        }
    }

    private var selectedEntry: ConnectionLogEntry? {
        guard let selectedID else { return nil }
        return library.entries.first(where: { $0.id == selectedID })
    }

    private var theme: TerminalTheme {
        _ = colorScheme
        return settings.effectiveTheme(serverThemeID: "", sessionOverrideID: nil)
    }

    var body: some View {
        WorkbenchSplitLayout {
            sidebar
        } detail: {
            if let entry = selectedEntry {
                ConnectionLogDetailView(entry: entry,
                                        theme: theme,
                                        settings: settings,
                                        onToggleSaved: {
                                            library.setSaved(!entry.saved, entry: entry)
                                        })
                    .id(entry.id)
            } else {
                WorkbenchDetailPlaceholder(icon: "doc.text.magnifyingglass",
                                           title: "选择一条日志",
                                           message: "左侧按时间列出终端日志与远程桌面录像；点击后在右侧只读回放。")
            }
        }
        .onAppear { library.reload() }
        .onChange(of: library.entries) { _, entries in
            if let selectedID, !entries.contains(where: { $0.id == selectedID }) {
                self.selectedID = nil
            }
            // 条目被外部清理后，多选集合不能残留已不存在的 id
            let existing = Set(entries.map(\.id))
            if !batchSelection.isSubset(of: existing) {
                batchSelection.formIntersection(existing)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .connectionLogArchiveDidChange)
            .receive(on: RunLoop.main)) { _ in
            library.reload(debounced: true)
        }
        .confirmationDialog("删除日志？", isPresented: Binding(
            get: { deleteRequest != nil },
            set: { if !$0 { deleteRequest = nil } }
        ), presenting: deleteRequest) { entry in
            Button("删除", role: .destructive) {
                library.delete(entry)
                deleteRequest = nil
            }
            Button("取消", role: .cancel) { deleteRequest = nil }
        } message: { entry in
            Text("将删除「\(entry.displayName)」的日志文件与元数据，不可撤销。")
        }
        .confirmationDialog("删除 \(batchDeleteEntries.count) 条日志？",
                            isPresented: Binding(
                                get: { !batchDeleteEntries.isEmpty },
                                set: { if !$0 { batchDeleteEntries = [] } }
                            )) {
            Button("删除", role: .destructive) { performBatchDelete() }
            Button("取消", role: .cancel) { batchDeleteEntries = [] }
        } message: {
            Text("将删除选中日志的文件与元数据，不可撤销。正在写入的日志会被跳过。")
        }
        .confirmationDialog("清理未收藏日志？", isPresented: $showsClearUnsaved) {
            Button("清理", role: .destructive) {
                library.deleteUnsaved(library.entries)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会删除所有未收藏的日志，收藏的条目会保留。")
        }
        .alert("日志操作失败", isPresented: Binding(
            get: { library.lastError != nil },
            set: { if !$0 { library.lastError = nil } }
        )) {
            Button("知道了", role: .cancel) { library.lastError = nil }
        } message: {
            Text(library.lastError ?? "")
        }
    }

    // MARK: - Sidebar

    private var sidebar: some View {
        VStack(spacing: 0) {
            WorkbenchSidebarHeader(
                title: "日志",
                subtitle: isBatchMode
                    ? "已选 \(batchSelection.count) / \(library.entries.count)"
                    : "\(library.entries.count) 条 · \(totalSizeText)",
                addHelp: "刷新日志",
                onAdd: { library.reload() },
                batchMode: isBatchMode,
                batchHelp: isBatchMode ? "退出多选" : "多选",
                onToggleBatch: toggleBatchMode
            )

            WorkbenchSearchField(text: $search, placeholder: "搜索主机 / 用户 / 会话")
                .padding(.horizontal, 12)
                .padding(.bottom, 8)

            filterRow
                .padding(.horizontal, 10)
                .padding(.bottom, 6)

            if isBatchMode {
                WorkbenchSelectionBar(
                    selectedCount: batchSelection.count,
                    allSelected: !filtered.isEmpty && batchSelection.isSuperset(of: filtered.map(\.id)),
                    actionTitle: "批量删除",
                    secondaryActionTitle: allSelectedSaved ? "取消收藏" : "批量收藏",
                    secondaryActionSystemImage: allSelectedSaved ? "bookmark.slash" : "bookmark",
                    onSecondaryAction: toggleSavedForSelection,
                    onToggleAll: toggleSelectAll,
                    onClear: { batchSelection.removeAll(); selectionAnchor = nil },
                    onAction: requestBatchDelete
                )
            }

            tableHeader
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            if library.isLoading, library.entries.isEmpty {
                Spacer()
                ProgressView().controlSize(.small)
                Text("正在读取日志…")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .padding(.top, 6)
                Spacer()
            } else if filtered.isEmpty {
                Spacer()
                VStack(spacing: 6) {
                    Image(systemName: "doc.text.magnifyingglass")
                        .font(.system(size: 22, weight: .light))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text(search.isEmpty ? "还没有日志" : "没有匹配的日志")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text("SSH、本机终端和 RDP 录像会自动记录；可在设置中调整日志保留策略。")
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(filtered) { entry in
                            logRow(entry)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
            }

            Divider().overlay(TermFlowPalette.divider)
            footer
        }
    }

    private var filterRow: some View {
        TermFlowStandardSegmentedPicker(
            segments: Filter.allCases.map { item in
                TermFlowSegment(item: item,
                                title: item.rawValue,
                                badge: "\(count(for: item))")
            },
            selection: $filter)
    }

    private var tableHeader: some View {
        HStack(spacing: 8) {
            if isBatchMode {
                Color.clear.frame(width: 14, height: 1)
            }
            Text("日期")
                .frame(width: 90, alignment: .leading)
            Text("主机")
                .frame(maxWidth: .infinity, alignment: .leading)
            if !isBatchMode {
                // 与行内悬停操作区等宽，保证表头与行内容对齐且悬停时不跳动
                Color.clear.frame(width: LogRow.actionAreaWidth, height: 1)
            }
        }
        .font(.system(size: 9, weight: .medium))
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 12)
        .frame(height: 24)
        .background(TermFlowPalette.panelSubBackground.opacity(0.5))
    }

    private func logRow(_ entry: ConnectionLogEntry) -> some View {
        let checked = batchSelection.contains(entry.id)
        let highlighted = isBatchMode ? checked : (selectedEntry?.id == entry.id)
        let active = ConnectionLogStore.shared.isActive(entry.fileURL)
        return LogRow(
            icon: entry.kind.icon,
            tint: entry.kind == .remoteDesktop ? Color.blue.opacity(0.85) : TermFlowPalette.accent,
            dayText: dayText(entry.startedAt),
            timeText: timeRange(entry),
            isActive: active,
            isSaved: entry.saved,
            title: entry.displayName,
            subtitle: hostSubtitle(entry),
            isBatchMode: isBatchMode,
            isChecked: checked,
            highlighted: highlighted,
            canDelete: !active,
            onTap: { handleRowClick(entry) },
            onToggleSaved: { library.setSaved(!entry.saved, entry: entry) },
            onDelete: { deleteRequest = entry }
        )
        .contextMenu {
            if isBatchMode {
                Button(checked ? "取消选择" : "选择") { toggleSelection(entry.id) }
            } else {
                Button("收藏 / 取消收藏") { library.setSaved(!entry.saved, entry: entry) }
                Button("在访达中显示") { ConnectionLogStore.shared.reveal(entry.fileURL) }
                Button("用默认应用打开") { NSWorkspace.shared.open(entry.fileURL) }
                if !active {
                    Divider()
                    Button("删除", role: .destructive) { deleteRequest = entry }
                }
            }
        }
    }

    // MARK: - 多选

    /// 当前真正存在的选中条目（批量收藏/删除都以此为准）。
    private var selectedEntries: [ConnectionLogEntry] {
        library.entries.filter { batchSelection.contains($0.id) }
    }

    /// 选中项是否已全部收藏：用于把次要动作切换为「取消收藏」。
    private var allSelectedSaved: Bool {
        !selectedEntries.isEmpty && selectedEntries.allSatisfy(\.saved)
    }

    private func toggleBatchMode() {
        isBatchMode.toggle()
        if !isBatchMode {
            batchSelection.removeAll()
            selectionAnchor = nil
        }
    }

    private func toggleSelection(_ id: String) {
        if batchSelection.contains(id) { batchSelection.remove(id) } else { batchSelection.insert(id) }
        selectionAnchor = id
    }

    private func toggleSelectAll() {
        let ids = filtered.map(\.id)
        if !ids.isEmpty, batchSelection.isSuperset(of: ids) {
            batchSelection.subtract(ids)
        } else {
            batchSelection.formUnion(ids)
        }
        selectionAnchor = ids.last
    }

    /// 行点击：普通模式打开详情；带 Shift/Cmd 或多选模式下进入选择逻辑。
    private func handleRowClick(_ entry: ConnectionLogEntry) {
        let flags = NSApp.currentEvent?.modifierFlags ?? NSEvent.modifierFlags
        let shift = flags.contains(.shift)
        let command = flags.contains(.command)
        if !isBatchMode, !shift, !command {
            selectedID = entry.id
            return
        }
        if !isBatchMode { isBatchMode = true }
        if shift {
            extendSelection(to: entry.id, additive: command)
        } else {
            toggleSelection(entry.id)
        }
    }

    /// Shift 连选：从锚点到目标按当前筛选顺序取连续区间；Cmd+Shift 为追加。
    private func extendSelection(to targetID: String, additive: Bool) {
        let ids = filtered.map(\.id)
        let anchorID = selectionAnchor ?? selectedID ?? targetID
        guard let a = ids.firstIndex(of: anchorID),
              let b = ids.firstIndex(of: targetID) else {
            toggleSelection(targetID)
            return
        }
        let range = Set(ids[min(a, b)...max(a, b)])
        batchSelection = additive ? batchSelection.union(range) : range
        if selectionAnchor == nil { selectionAnchor = anchorID }
    }

    private func requestBatchDelete() {
        let deletable = selectedEntries.filter { !ConnectionLogStore.shared.isActive($0.fileURL) }
        guard !deletable.isEmpty else {
            library.lastError = "选中的日志正在写入，暂不能删除"
            return
        }
        batchDeleteEntries = deletable
    }

    private func performBatchDelete() {
        let entries = batchDeleteEntries
        batchDeleteEntries = []
        guard !entries.isEmpty else { return }
        library.delete(entries)
        let ids = Set(entries.map(\.id))
        batchSelection.subtract(ids)
        if let selectedID, ids.contains(selectedID) { self.selectedID = nil }
    }

    private func toggleSavedForSelection() {
        let entries = selectedEntries
        guard !entries.isEmpty else { return }
        library.setSaved(!allSelectedSaved, for: entries)
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Button {
                ConnectionLogStore.shared.openBaseDirectory()
            } label: {
                Label("日志目录", systemImage: "folder")
                    .font(.system(size: 9.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle(TermFlowPalette.textSecondary)
            .clickableCursor()

            Spacer()

            Button {
                showsClearUnsaved = true
            } label: {
                Label("清理未收藏", systemImage: "trash")
                    .font(.system(size: 9.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle(TermFlowPalette.textSecondary)
            .clickableCursor()
            .disabled(library.entries.allSatisfy(\.saved))
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .background(TermFlowPalette.panelSubBackground.opacity(0.35))
    }

    // MARK: - 文案

    private var totalSizeText: String {
        let total = library.entries.reduce(Int64(0)) { $0 + $1.byteSize }
        return byteText(total)
    }

    private func count(for filter: Filter) -> Int {
        switch filter {
        case .all: return library.entries.count
        case .terminal: return library.entries.filter { $0.kind == .terminal || $0.kind == .local }.count
        case .remoteDesktop: return library.entries.filter { $0.kind == .remoteDesktop }.count
        }
    }

    private func dayText(_ date: Date) -> String {
        date.formatted(.dateTime.month(.abbreviated).day())
    }

    private func timeRange(_ entry: ConnectionLogEntry) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale.current
        formatter.dateFormat = "HH:mm"
        let start = formatter.string(from: entry.startedAt)
        guard let endedAt = entry.endedAt else { return "\(start) - 进行中" }
        return "\(start) - \(formatter.string(from: endedAt))"
    }

    private func hostSubtitle(_ entry: ConnectionLogEntry) -> String {
        var parts = [entry.kind.protocolLabel]
        if !entry.username.isEmpty { parts.append(entry.username) }
        if let resolution = entry.resolution { parts.append(resolution) }
        parts.append(byteText(entry.byteSize))
        return parts.joined(separator: " · ")
    }
}

/// 日志行：日期 + 主机两列（去掉用户列），收藏/删除按钮悬停时才显示。
/// 操作区宽度恒定预留，悬停只切换透明度，不引起列宽跳动或闪烁。
private struct LogRow: View {
    /// 两个紧凑图标按钮 + 右侧内边距的固定宽度（表头据此对齐）。
    static let actionAreaWidth: CGFloat = 64

    let icon: String
    let tint: Color
    let dayText: String
    let timeText: String
    let isActive: Bool
    let isSaved: Bool
    let title: String
    let subtitle: String
    let isBatchMode: Bool
    let isChecked: Bool
    let highlighted: Bool
    let canDelete: Bool
    let onTap: () -> Void
    let onToggleSaved: () -> Void
    let onDelete: () -> Void

    @State private var hovering = false

    var body: some View {
        ZStack(alignment: .trailing) {
            HStack(spacing: 8) {
                if isBatchMode { WorkbenchRowCheckbox(isChecked: isChecked) }

                VStack(alignment: .leading, spacing: 2) {
                    Text(dayText)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                    Text(timeText)
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(isActive ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary)
                        .lineLimit(1)
                }
                .frame(width: 90, alignment: .leading)

                HStack(spacing: 6) {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous).fill(tint)
                        )
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 4) {
                            Text(title)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                                .lineLimit(1)
                            if isSaved {
                                // 常驻的小标记：不依赖悬停也能识别已收藏
                                Image(systemName: "bookmark.fill")
                                    .font(.system(size: 8))
                                    .foregroundStyle(TermFlowPalette.statusWarn)
                            }
                        }
                        Text(subtitle)
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.leading, 9)
            .padding(.trailing, isBatchMode ? 9 : Self.actionAreaWidth)
            .padding(.vertical, 7)

            if !isBatchMode {
                HStack(spacing: 0) {
                    TermFlowIconButton(
                        systemImage: isSaved ? "bookmark.slash" : "bookmark",
                        size: .compact,
                        isActive: isSaved,
                        help: isSaved ? "取消收藏" : "收藏",
                        action: onToggleSaved
                    )
                    TermFlowIconButton(
                        systemImage: "trash",
                        size: .compact,
                        role: .destructive,
                        help: "删除",
                        action: onDelete
                    )
                    .disabled(!canDelete)
                }
                .padding(.trailing, 8)
                .opacity(hovering ? 1 : 0)
                .allowsHitTesting(hovering)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8).fill(
                highlighted
                    ? TermFlowPalette.accent.opacity(0.12)
                    : (hovering ? TermFlowPalette.rowHover
                                : TermFlowPalette.cardBackground.opacity(0.6))
            )
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: onTap)
        .clickableCursor()
    }
}

// MARK: - 详情

private struct ConnectionLogDetailView: View {
    let entry: ConnectionLogEntry
    let theme: TerminalTheme
    @ObservedObject var settings: TerminalSettings
    let onToggleSaved: () -> Void

    @State private var replayData: Data?
    @State private var isLoading = false
    @State private var loadError: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            infoBar
            Divider().overlay(TermFlowPalette.divider)
            content
        }
        .task(id: entry.id) {
            await load()
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: entry.kind.icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 9)
                    .fill(entry.kind == .remoteDesktop ? Color.blue : TermFlowPalette.accent))
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.displayName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                Text("\(entry.kind.protocolLabel) · \(entry.host)")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            Text("只读")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Capsule().fill(TermFlowPalette.panelSubBackground))
            Button(action: onToggleSaved) {
                Image(systemName: entry.saved ? "bookmark.fill" : "bookmark")
                    .font(.system(size: 12))
                    .frame(width: 26, height: 26)
                    .termFlowIconHover(isActive: entry.saved)
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help(entry.saved ? "取消收藏" : "收藏")
            Button {
                ConnectionLogStore.shared.reveal(entry.fileURL)
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 12))
                    .frame(width: 26, height: 26)
                    .termFlowIconHover()
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help("在访达中显示")
            Button {
                NSWorkspace.shared.open(entry.fileURL)
            } label: {
                Image(systemName: "arrow.up.forward.app")
                    .font(.system(size: 12))
                    .frame(width: 26, height: 26)
            }
            .buttonStyle(.plain)
            .foregroundStyle(TermFlowPalette.textSecondary)
            .clickableCursor()
            .help("用默认应用打开")
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var infoBar: some View {
        HStack(spacing: 16) {
            infoItem("时间", "\(entry.startedAt.formatted(date: .numeric, time: .shortened))")
            infoItem("时长", durationText)
            infoItem("用户", entry.localIdentity)
            infoItem("大小", byteText(entry.byteSize))
            if let resolution = entry.resolution {
                infoItem("分辨率", resolution)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private func infoItem(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 8.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(value)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private var content: some View {
        if entry.kind == .remoteDesktop {
            LogVideoPlayer(url: entry.fileURL)
        } else if isLoading {
            VStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在加载日志…")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError {
            WorkbenchDetailPlaceholder(icon: "exclamationmark.triangle",
                                       title: "无法打开日志",
                                       message: loadError)
        } else if let replayData {
            TerminalLogReplayView(data: replayData, settings: settings, theme: theme)
                .padding(.horizontal, 8)
                .padding(.bottom, 6)
                .background(Color(nsColor: theme.nsBackgroundColor))
        } else {
            WorkbenchDetailPlaceholder(icon: "doc.text",
                                       title: "日志为空",
                                       message: "该文件没有可回放的终端输出。")
        }
    }

    private var durationText: String {
        guard let duration = entry.duration else { return "进行中" }
        let seconds = max(0, Int(duration.rounded()))
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        return h > 0 ? "\(h)h \(m)m \(s)s" : (m > 0 ? "\(m)m \(s)s" : "\(s)s")
    }

    private func load() async {
        isLoading = true
        loadError = nil
        replayData = nil
        let url = entry.fileURL
        do {
            let data = try await Task.detached(priority: .userInitiated) {
                try Self.loadSanitized(url: url)
            }.value
            replayData = data
        } catch {
            loadError = error.localizedDescription
        }
        isLoading = false
    }

    /// 大日志只回放最近 8MB；读取、截断与 ANSI 清洗都在 ConnectionLogReplayLoader 内限界。
    nonisolated private static func loadSanitized(url: URL) throws -> Data {
        try ConnectionLogReplayLoader.load(url: url)
    }
}

// MARK: - RDP 录像播放
//
// 不用 SwiftUI VideoPlayer：它依赖 AVKit 的 AVPlayerView，在当前系统/SDK 组合下
// 首次实例化会因 Swift 运行时无法 demangle `So12AVPlayerViewC` 直接 abort。
// 这里用 AVFoundation 的 AVPlayerLayer 自绘，并补齐日志页需要的播放控制。

@MainActor
struct LogVideoPlayer: View {
    let url: URL
    @StateObject private var model: LogVideoPlaybackModel
    @State private var isScrubbing = false
    @State private var scrubTime: Double = 0

    init(url: URL) {
        self.url = url
        _model = StateObject(wrappedValue: LogVideoPlaybackModel(url: url))
    }

    var body: some View {
        VStack(spacing: 0) {
            LogVideoLayerView(player: model.player)
                .background(Color.black)
                .overlay {
                    if !model.isReady {
                        ProgressView().controlSize(.small).tint(.white)
                    }
                }

            controls
        }
        .background(Color.black)
        .onAppear { model.prepareFirstFrame() }
        .onDisappear { model.pause() }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            HStack(spacing: 10) {
                TermFlowIconButton(systemImage: model.isPlaying ? "pause.fill" : "play.fill",
                                   size: .compact,
                                   help: model.isPlaying ? "暂停" : "播放") {
                    model.togglePlayback()
                }
                .disabled(!model.isReady)

                Text(timeText(isScrubbing ? scrubTime : model.currentTime))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 42, alignment: .trailing)

                Slider(value: scrubBinding, in: 0...max(model.duration, 0.001),
                       onEditingChanged: { editing in
                           if editing {
                               scrubTime = model.currentTime
                               isScrubbing = true
                           } else {
                               model.seek(to: scrubTime)
                               isScrubbing = false
                           }
                       })
                    .controlSize(.small)
                    .tint(TermFlowPalette.accent)
                    .disabled(!model.isReady || model.duration <= 0)

                Text(timeText(model.duration))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .frame(width: 42, alignment: .leading)

                TermFlowIconButton(systemImage: model.isMuted || model.volume <= 0
                                   ? "speaker.slash.fill" : "speaker.wave.2.fill",
                                   size: .compact,
                                   isActive: model.isMuted || model.volume <= 0,
                                   help: model.isMuted ? "取消静音" : "静音") {
                    model.toggleMute()
                }

                Slider(value: $model.volume, in: 0...1)
                    .controlSize(.mini)
                    .tint(TermFlowPalette.textSecondary)
                    .frame(width: 74)
                    .help("音量")
            }
            .padding(.horizontal, 12)
            .frame(height: 42)
            .background(TermFlowPalette.bottomBarBackground)
        }
    }

    private var scrubBinding: Binding<Double> {
        Binding(get: { isScrubbing ? scrubTime : model.currentTime },
                set: { scrubTime = $0 })
    }

    private func timeText(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0
            ? String(format: "%d:%02d:%02d", h, m, s)
            : String(format: "%02d:%02d", m, s)
    }
}

@MainActor
final class LogVideoPlaybackModel: ObservableObject {
    let player: AVPlayer
    @Published private(set) var isPlaying = false
    @Published private(set) var isReady = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var isMuted = false
    @Published var volume: Double = 1 {
        didSet {
            player.volume = Float(volume)
            if volume > 0, player.isMuted {
                player.isMuted = false
                isMuted = false
            }
        }
    }

    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    /// 显示刷新计时器：按屏幕刷新率插值推进进度条，避免 0.25s 采样造成跳格
    private var displayTimer: Timer?
    /// 插值锚点：播放器实际媒体时间 + 对应的墙钟时刻
    private var anchorMediaTime: Double = 0
    private var anchorDate: Date?

    init(url: URL) {
        let item = AVPlayerItem(url: url)
        player = AVPlayer(playerItem: item)
        player.volume = 1
        player.actionAtItemEnd = .pause

        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            // 观察者队列固定为主队列：直接用 assumeIsolated 避免跨 actor 警告。
            MainActor.assumeIsolated {
                guard let self else { return }
                let seconds = time.seconds
                if seconds.isFinite {
                    let actual = max(0, seconds)
                    if self.isPlaying {
                        // 只校准锚点，不用采样值回拨已经插值前进的 UI 时间
                        self.anchorMediaTime = actual
                        self.anchorDate = Date()
                        self.currentTime = max(self.currentTime, actual)
                    } else {
                        self.currentTime = actual
                        self.anchorMediaTime = actual
                    }
                }
                if let itemDuration = self.player.currentItem?.duration.seconds,
                   itemDuration.isFinite, itemDuration > 0 {
                    self.duration = itemDuration
                    self.isReady = true
                }
                if self.player.rate == 0, self.player.currentItem?.status == .readyToPlay,
                   self.currentTime >= self.duration - 0.05, self.duration > 0 {
                    self.isPlaying = false
                    self.stopDisplayTimer()
                }
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isPlaying = false
                self.stopDisplayTimer()
                self.currentTime = self.duration
            }
        }

        Task { [weak self, item] in
            guard let duration = try? await item.asset.load(.duration),
                  duration.isNumeric else { return }
            self?.duration = max(0, duration.seconds)
            self?.isReady = true
        }
    }

    /// 进入详情只定位首帧，等待用户点击播放（不自动开始）。
    func prepareFirstFrame() {
        player.pause()
        isPlaying = false
        stopDisplayTimer()
        currentTime = 0
        anchorMediaTime = 0
        anchorDate = nil
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func play() {
        guard player.currentItem != nil else { return }
        if duration > 0, currentTime >= duration - 0.05 {
            player.seek(to: .zero)
            currentTime = 0
        }
        player.play()
        isPlaying = true
        let actual = player.currentTime().seconds
        anchorMediaTime = actual.isFinite ? max(0, actual) : currentTime
        anchorDate = Date()
        startDisplayTimer()
    }

    func pause() {
        player.pause()
        isPlaying = false
        stopDisplayTimer()
        // 暂停后以播放器真实时间为准：进度条不继续漂移
        let actual = player.currentTime().seconds
        if actual.isFinite {
            currentTime = max(0, actual)
            anchorMediaTime = currentTime
        }
        anchorDate = nil
    }

    func togglePlayback() {
        isPlaying ? pause() : play()
    }

    func seek(to seconds: Double) {
        let clamped = min(max(0, seconds), max(0, duration))
        currentTime = clamped
        anchorMediaTime = clamped
        anchorDate = isPlaying ? Date() : nil
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func toggleMute() {
        player.isMuted.toggle()
        isMuted = player.isMuted
    }

    // MARK: - 平滑进度（跟随屏幕刷新率插值）

    private func startDisplayTimer() {
        guard displayTimer == nil else { return }
        let fps = max(60, NSScreen.main?.maximumFramesPerSecond ?? 60)
        let timer = Timer(timeInterval: 1.0 / Double(fps), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickDisplayTime() }
        }
        // .common：拖动滑杆/菜单跟踪期间也持续刷新，进度条不会卡住
        RunLoop.main.add(timer, forMode: .common)
        displayTimer = timer
    }

    private func stopDisplayTimer() {
        displayTimer?.invalidate()
        displayTimer = nil
    }

    private func tickDisplayTime() {
        guard isPlaying else { return }
        guard let anchorDate else { return }
        // 缓冲/暂停瞬间 rate 为 0：不累积时间，避免恢复播放时向前跳
        guard player.rate > 0.01 else {
            self.anchorDate = Date()
            anchorMediaTime = currentTime
            return
        }
        let projected = anchorMediaTime + Date().timeIntervalSince(anchorDate)
        let clamped = duration > 0 ? min(projected, duration) : max(0, projected)
        currentTime = max(0, clamped)
    }

    isolated deinit {
        displayTimer?.invalidate()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
    }
}

struct LogVideoLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> PlayerLayerHostView {
        let view = PlayerLayerHostView()
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: PlayerLayerHostView, context: Context) {
        if view.playerLayer.player !== player {
            view.playerLayer.player = player
        }
    }

    static func dismantleNSView(_ view: PlayerLayerHostView, coordinator: ()) {
        view.playerLayer.player?.pause()
        view.playerLayer.player = nil
    }
}

final class PlayerLayerHostView: NSView {
    let playerLayer = AVPlayerLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = playerLayer
        playerLayer.videoGravity = .resizeAspect
        playerLayer.backgroundColor = NSColor.black.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        playerLayer.frame = bounds
    }
}

// MARK: - 格式化

private func byteText(_ bytes: Int64) -> String {
    guard bytes > 0 else { return "0 B" }
    let units = ["B", "KB", "MB", "GB"]
    var value = Double(bytes)
    var index = 0
    while value >= 1024, index < units.count - 1 {
        value /= 1024
        index += 1
    }
    return index == 0
        ? "\(Int(value)) B"
        : String(format: index == 1 ? "%.1f %@" : "%.2f %@", value, units[index])
}
