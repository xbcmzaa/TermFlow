import SwiftUI

// MARK: - 单栏来源下拉（P8-A 修订）
//
// 每栏头部左侧一个下拉：这一栏展示「本机」还是某台服务器。
// 两栏各持一份来源，组合由两者推导（不再有顶部整体布局切换器）。
// 下拉里不带任何「上传/下载方向」或「几之几」标识——栏位是对等的两个浏览器。

struct PaneSourceMenu: View {
    let source: WorkspacePaneSource
    let candidates: [(source: WorkspacePaneSource, title: String)]
    let onPick: (WorkspacePaneSource) -> Void

    private var icon: String {
        source.kind == .local ? "laptopcomputer" : "server.rack"
    }

    private var title: String {
        candidates.first { $0.source == source }?.title ?? "选择服务器"
    }

    var body: some View {
        Menu {
            ForEach(Array(candidates.enumerated()), id: \.offset) { _, item in
                Button {
                    onPick(item.source)
                } label: {
                    if item.source == source {
                        Label(item.title, systemImage: "checkmark")
                    } else {
                        Label(item.title, systemImage: item.source.kind == .local ? "laptopcomputer" : "server.rack")
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .foregroundStyle(TermFlowPalette.textPrimary)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background(
                RoundedRectangle(cornerRadius: 6).fill(TermFlowPalette.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6).strokeBorder(TermFlowPalette.divider, lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .clickableCursor()
        .help("这一栏展示：\(title)")
    }
}

// MARK: - 单栏搜索 / 排序控件（P8-A）
//
// 左右两栏各持一份 `FilePaneQuery`，这里的控件只改自己那份状态，
// 不做任何跨栏同步——这正是「两栏状态独立」的实现位置。

struct FilePaneQueryControls: View {
    @Binding var query: FilePaneQuery
    /// 本栏视图模式（P8-B）：列表 / 图标 / 详细信息
    @Binding var viewMode: PaneViewMode
    /// 本栏列可见性 / 密度（TF-NETCATTY-01，按栏持久化）
    @Binding var columns: FilePaneColumns
    @Binding var density: FileListDensity
    /// 当前展示的匹配数与总数（仅有关键词时显示）
    var matchCount: Int = 0
    var totalCount: Int = 0
    /// 窄窗口下只保留搜索框，其余动作由栏位 ⋮ 菜单承担
    var compact: Bool = false
    /// ⌘F 聚焦请求（值变化即聚焦本栏搜索框）
    var focusRequest: Int = 0

    @FocusState private var searchFocused: Bool

    var body: some View {
        HStack(spacing: 3) {
            HStack(spacing: 3) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                TextField("筛选", text: $query.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 10))
                    .focused($searchFocused)
                    .frame(width: compact ? 64 : 72)
                    .onExitCommand { query.searchText = "" }
                if !query.searchText.isEmpty {
                    Text("\(matchCount)/\(totalCount)")
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .fixedSize()
                    Button {
                        query.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 9))
                            .termFlowIconHover(tint: TermFlowPalette.textTertiary, cornerRadius: 3)
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                    .help("清空筛选（Esc）")
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 20)
            .background(
                RoundedRectangle(cornerRadius: 5).fill(TermFlowPalette.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(searchFocused ? TermFlowPalette.accent.opacity(0.5) : TermFlowPalette.divider,
                                  lineWidth: 0.5)
            )

            if !compact {
            Menu {
                ForEach(FileSortKey.allCases, id: \.self) { key in
                    Button {
                        if query.sortKey == key {
                            query.ascending.toggle()
                        } else {
                            query.sortKey = key
                            query.ascending = true
                        }
                    } label: {
                        if query.sortKey == key {
                            Label("\(key.label)（\(query.ascending ? "升序" : "降序")）",
                                  systemImage: query.ascending ? "chevron.up" : "chevron.down")
                        } else {
                            Label(key.label, systemImage: key.icon)
                        }
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 10))
                    .frame(width: TermFlowControlTokens.hitCompact, height: TermFlowControlTokens.hitCompact)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .menuIndicator(.hidden)
            .clickableCursor()
            .help("排序：\(query.sortKey.label) · \(query.ascending ? "升序" : "降序")")

            // 显示菜单（P8-B）：视图模式 + 隐藏文件 + 时间分组，只改本栏
            Menu {
                Section("视图") {
                    ForEach(PaneViewMode.allCases, id: \.self) { mode in
                        Button {
                            viewMode = mode
                        } label: {
                            if viewMode == mode {
                                Label(mode.label, systemImage: "checkmark")
                            } else {
                                Label(mode.label, systemImage: mode.icon)
                            }
                        }
                    }
                }
                Section {
                    Button {
                        query.showsHidden.toggle()
                    } label: {
                        if query.showsHidden {
                            Label("显示隐藏文件", systemImage: "checkmark")
                        } else {
                            Text("显示隐藏文件")
                        }
                    }
                    Button {
                        query.groupByTime.toggle()
                    } label: {
                        if query.groupByTime {
                            Label("按修改时间分组", systemImage: "checkmark")
                        } else {
                            Text("按修改时间分组")
                        }
                    }
                }
                Section("列（详细模式）") {
                    columnToggle("大小", isOn: $columns.showsSize)
                    columnToggle("修改时间", isOn: $columns.showsModified)
                    columnToggle("权限", isOn: $columns.showsPermissions)
                }
            } label: {
                Image(systemName: "eye")
                    .font(.system(size: 10))
                    .frame(width: TermFlowControlTokens.hitCompact, height: TermFlowControlTokens.hitCompact)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .menuIndicator(.hidden)
            .clickableCursor()
            .help("显示：\(viewMode.label)\(query.showsHidden ? " · 含隐藏文件" : "")\(query.groupByTime ? " · 按时间分组" : "")")

            Button {
                density = density.opposite
            } label: {
                Image(systemName: density.icon)
                    .font(.system(size: 10))
                    .frame(width: TermFlowControlTokens.hitCompact, height: TermFlowControlTokens.hitCompact)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help("当前\(density.label)列表 · \(density.toggleHelp)")
            }
        }
        .onChange(of: focusRequest) { _, _ in
            searchFocused = true
        }
    }

    private func columnToggle(_ title: String, isOn: Binding<Bool>) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            if isOn.wrappedValue {
                Label(title, systemImage: "checkmark")
            } else {
                Text(title)
            }
        }
    }
}

// MARK: - 栏位共用格式化（P8-B 详细信息视图）

enum FilePaneFormatting {
    /// 修改时间列统一格式；线程安全起见只在主线程使用（视图渲染）
    static let modifiedFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    /// 无时间的条目明确显示「—」，不伪装
    static func modifiedLabel(_ date: Date?) -> String {
        guard let date else { return "—" }
        return modifiedFormatter.string(from: date)
    }
}

// MARK: - 详细模式表头（TF-NETCATTY-01）
//
// 名称/修改时间/大小可点击排序；权限列只显示。列顺序与文件行保持一致。

struct FileColumnHeader: View {
    @Binding var query: FilePaneQuery
    let columns: FilePaneColumns
    let density: FileListDensity
    let showsPermissions: Bool

    var body: some View {
        HStack(spacing: 6) {
            sortButton(.name, title: "名称")
                .frame(maxWidth: .infinity, alignment: .leading)
            if showsPermissions {
                Text("权限")
                    .frame(width: 64, alignment: .trailing)
            }
            if columns.showsModified {
                sortButton(.modified, title: "修改时间")
                    .frame(width: 108, alignment: .trailing)
            }
            if columns.showsSize {
                sortButton(.size, title: "大小")
                    .frame(width: 62, alignment: .trailing)
            }
        }
        .font(.system(size: density.metaFontSize, design: .monospaced))
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 10)
        .frame(height: density == .compact ? 18 : 20)
        .background(TermFlowPalette.panelSubBackground.opacity(0.6))
    }

    private func sortButton(_ key: FileSortKey, title: String) -> some View {
        Button {
            if query.sortKey == key {
                query.ascending.toggle()
            } else {
                query.sortKey = key
                query.ascending = true
            }
        } label: {
            HStack(spacing: 2) {
                Text(title)
                if query.sortKey == key {
                    Image(systemName: query.ascending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 7, weight: .semibold))
                }
            }
            .foregroundStyle(query.sortKey == key ? TermFlowPalette.textSecondary : TermFlowPalette.textTertiary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help("按\(title)排序：\(query.sortKey == key ? (query.ascending ? "升序" : "降序") : "点击升序")")
    }
}

// MARK: - 面包屑路径（P8-C1 §3.3）
//
// 按层级展示路径，点击任意层级直接进入；长路径折叠中间层级。
// 放弃原来的整段只读 Text——路径必须可操作。

struct FileBreadcrumbView: View {
    let path: String
    let onNavigate: (String) -> Void

    var body: some View {
        let segments = FileBreadcrumb.segments(of: path)
        HStack(spacing: 1) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                if index > 0 {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 7, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                switch segment {
                case .component(let component):
                    Button {
                        onNavigate(component.path)
                    } label: {
                        Text(component.title)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(index == segments.count - 1
                                             ? TermFlowPalette.textPrimary
                                             : TermFlowPalette.textSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, 3)
                            .padding(.vertical, 1)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                    .help("进入 \(component.path)")
                case .collapsed(let hidden):
                    Menu {
                        ForEach(Array(hidden.enumerated()), id: \.offset) { _, component in
                            Button(component.title) { onNavigate(component.path) }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 3)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .menuIndicator(.hidden)
                    .clickableCursor()
                    .help("折叠的中间层级")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .layoutPriority(1)
    }
}

// MARK: - 路径输入框（P8-C1 §3.4）
//
// 回车确认、Esc 取消；本地路径先同步验证（不存在/非目录不提交），
// 远程路径交由会话列举（失败只报错误、不污染导航历史）。

struct FilePathInputView: View {
    let initialPath: String
    /// 返回错误文案；nil 表示验证通过
    let validate: (String) -> String?
    let onSubmit: (String) -> Void
    let onCancel: () -> Void

    @State private var text = ""
    @State private var errorText: String?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "folder.badge.gearshape")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
            TextField("输入完整路径", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 10, design: .monospaced))
                .focused($focused)
                .onSubmit(submit)
                .onExitCommand(perform: onCancel)   // Esc 取消，不提交
            if let errorText {
                Text(errorText)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.statusError)
                    .lineLimit(1)
            }
            Button {
                submit()
            } label: {
                Image(systemName: "arrow.turn.down.left")
                    .font(.system(size: 9))
                    .frame(width: 16, height: 16)
                    .termFlowIconHover(cornerRadius: 3)
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help("确认（回车）")
            Button {
                onCancel()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9))
                    .frame(width: 16, height: 16)
                    .termFlowIconHover(cornerRadius: 3)
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help("取消（Esc）")
        }
        .padding(.horizontal, 6)
        .frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 5).fill(TermFlowPalette.panelBackground))
        .overlay(RoundedRectangle(cornerRadius: 5)
            .strokeBorder(TermFlowPalette.accent.opacity(0.5), lineWidth: 0.5))
        .onAppear { text = initialPath; focused = true }
    }

    private func submit() {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        if let error = validate(input) {
            errorText = error
            return
        }
        onSubmit(input)
    }
}

// MARK: - 文件属性检查器（P8-C3）
//
// 只读展示；本地/远程统一用 FileInspectorInfo，取不到的字段显示「不可用」。
// 权限修改仍走现有 Chmod 流程，这里不提供编辑入口。

struct FileInspectorView: View {
    /// 当前展示内容：单选为完整属性；多选为汇总
    let items: [FileInspectorInfo]
    /// 「快速查看」入口（P8-E）：单选文件时提供；nil = 不显示按钮
    var onPreview: (() -> Void)? = nil

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if items.isEmpty {
                    emptyState
                } else if items.count == 1, let item = items.first {
                    singleFile(item)
                } else {
                    multiSelection(items)
                }
            }
            .padding(12)
        }
        .background(TermFlowPalette.panelBackground)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "info.circle")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("选择文件查看属性")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        .padding(.top, 60)
    }

    private func singleFile(_ item: FileInspectorInfo) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                let icon = FileIconResolver.resolve(name: item.name, isDirectory: item.isDirectory)
                Image(systemName: icon.symbol)
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(icon.tint.color)
                Text(item.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(2)
            }
            if !item.isDirectory, let onPreview {
                Button {
                    onPreview()
                } label: {
                    Label("快速查看", systemImage: "eye")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("按 Space 或用系统 Quick Look 预览该文件")
            }
            Divider().overlay(TermFlowPalette.divider)
            VStack(alignment: .leading, spacing: 7) {
                row("类型", item.kindLabel)
                row("大小", item.sizeLabel ?? (item.isDirectory ? "—" : "不可用"))
                row("修改时间", formatted(item.modified))
                row("创建时间", formatted(item.created))
                row("权限", item.permissions ?? "不可用")
                row("所有者", item.owner ?? "不可用")
                row("用户组", item.group ?? "不可用")
                row("主机", item.host)
            }
            Divider().overlay(TermFlowPalette.divider)
            VStack(alignment: .leading, spacing: 3) {
                Text("完整路径")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(item.path)
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func multiSelection(_ items: [FileInspectorInfo]) -> some View {
        let summary = FileInspectorSummary.summarize(infos: items)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("已选 \(items.count) 项")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
            }
            Divider().overlay(TermFlowPalette.divider)
            VStack(alignment: .leading, spacing: 7) {
                row("文件夹", "\(summary?.directoryCount ?? 0) 个")
                row("文件", "\((summary?.count ?? 0) - (summary?.directoryCount ?? 0)) 个")
                if let total = summary?.totalBytes {
                    row("合计大小", FileSizeFormatter.string(UInt64(total)))
                    if summary?.hasUnknownSize == true {
                        row("大小未知项", "部分条目大小不可知，合计不含这些项")
                    }
                } else {
                    row("合计大小", "不可用")
                }
                let hosts = Set(items.map(\.host))
                if hosts.count > 1 {
                    row("主机", "\(hosts.count) 台（跨主机选择）")
                } else if let host = hosts.first {
                    row("主机", host)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 64, alignment: .leading)
            Text(value)
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func formatted(_ date: Date?) -> String {
        guard let date else { return "不可用" }
        return FilePaneFormatting.modifiedFormatter.string(from: date)
    }
}

// MARK: - 图标视图鼠标框选（P8-C2 §4.3）
//
// 单元上报自身 frame（全局坐标），手势层按矩形交集实时更新选择。
// 无修饰键 = 框内为新选择；Command = 并集。点击空白（位移 < 4pt）清空选择。
// 仅在图标视图启用；列表/详细信息视图行宽为整栏，Finder 同类视图默认不做框选。

/// 单元 frame 上报（entry id → 全局坐标矩形）
struct FileCellFrameKey: PreferenceKey {
    nonisolated(unsafe) static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

extension View {
    /// 图标单元调用：上报自己的全局 frame 供框选计算
    func fileCellFrame(id: String) -> some View {
        background(
            GeometryReader { proxy in
                Color.clear.preference(key: FileCellFrameKey.self,
                                       value: [id: proxy.frame(in: .global)])
            }
        )
    }
}

/// 挂在列表容器（viewport 级）上的框选手势
struct RubberBandSelection: ViewModifier {
    let isEnabled: Bool
    let orderedIDs: [String]
    @Binding var selection: FileListSelection<String>
    /// 起点落在单元格上时不起框选：那是「拖出到 Finder / 另一栏」的起点（P8-F），
    /// 否则一次拖出会同时拉出一个框选矩形并把选择改掉。
    var shouldStartOnBlank: (CGPoint) -> Bool = { _ in true }

    @State private var cellFrames: [String: CGRect] = [:]
    @State private var rubberStart: CGPoint?
    @State private var rubberCurrent: CGPoint?
    @State private var baseSelection: Set<String> = []
    @State private var unionWithBase: Bool = false

    /// 框选矩形（全局坐标）
    private var rubberRect: CGRect? {
        guard let start = rubberStart, let current = rubberCurrent else { return nil }
        return CGRect(x: min(start.x, current.x), y: min(start.y, current.y),
                      width: abs(current.x - start.x), height: abs(current.y - start.y))
    }

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(FileCellFrameKey.self) { frames in
                cellFrames = frames
                if rubberStart != nil { recalculate() }
            }
            .overlay {
                if let rect = rubberRect {
                    RoundedRectangle(cornerRadius: 2)
                        .strokeBorder(TermFlowPalette.accent.opacity(0.7), lineWidth: 1)
                        .background(RoundedRectangle(cornerRadius: 2)
                            .fill(TermFlowPalette.accent.opacity(0.12)))
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.midX, y: rect.midY)
                        // 只负责画，不能吃掉鼠标：否则拖动过程中框住谁全由这层挡住
                        .allowsHitTesting(false)
                }
            }
            // 框选用 simultaneousGesture 挂在容器上，绝不能再套一层可命中的透明 overlay。
            // 旧实现是 overlay { Color.clear.contentShape(Rectangle()).gesture(...) }，
            // 那一层盖在整个列表之上：单击被它吞掉（单元格收不到 tap，看起来「选不中」），
            // 滚轮也被它拦住（看起来「滑不动」）。simultaneousGesture 不参与命中测试，
            // 单元格点击、滚轮滚动、拖出到 Finder 都维持原样。
            .simultaneousGesture(dragGesture, isEnabled: isEnabled)
    }

    private var dragGesture: some Gesture {
        // minimumDistance 0：单击空白也要走到 onEnded 才能清空选择（Finder 语义）。
        // 起点落在单元格上时不建立框选（那是拖出到 Finder 的起点），单元格自己的 tap 照常生效。
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                if rubberStart == nil {
                    guard shouldStartOnBlank(value.startLocation) else { return }
                    rubberStart = value.startLocation
                    // Command 框选在既有选择上并集；普通框选替换为新选择（Finder 语义）
                    // DragGesture.Value 不带修饰键，与列表点击同源读当前事件
                    unionWithBase = NSApp.currentEvent?.modifierFlags.contains(.command) == true
                    baseSelection = Set(orderedIDs.filter { selection.contains($0) })
                }
                rubberCurrent = value.location
                recalculate()
            }
            .onEnded { value in
                // 起点在单元格上的手势从不进入框选，这里是唯一需要区分的分支
                let wasRubberBand = rubberStart != nil
                defer {
                    rubberStart = nil
                    rubberCurrent = nil
                }
                guard wasRubberBand else { return }
                if hypot(value.translation.width, value.translation.height) < 4 {
                    selection.clear()   // 点击空白：清空（Finder 语义）
                }
            }
    }

    private func recalculate() {
        guard let rect = rubberRect else { return }
        var hit: Set<String> = []
        for id in orderedIDs {
            if let frame = cellFrames[id], frame.intersects(rect) {
                hit.insert(id)
            }
        }
        let final = unionWithBase ? baseSelection.union(hit) : hit
        selection = FileListSelection<String>()
        selection.selectAll(orderedIDs.filter { final.contains($0) })
    }
}

// MARK: - Quick Look 预览状态条（P8-E）

/// 预览下载/失败状态：数字全部来自真实下载进度；总量未知时显示「计算中」而非伪造百分比
struct QuickLookStatusView: View {
    let phase: QuickLookController.Phase

    var body: some View {
        switch phase {
        case .idle:
            EmptyView()
        case .downloading(let name, let downloaded, let total):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                VStack(alignment: .leading, spacing: 2) {
                    Text("正在下载预览：\(name)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Text(sizeLine(downloaded: downloaded, total: total))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(.regularMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(TermFlowPalette.divider, lineWidth: 0.5))
            )
            .frame(maxWidth: 380)
        case .failed(let message):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(3)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(.regularMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 8)
                        .strokeBorder(TermFlowPalette.statusWarn.opacity(0.5), lineWidth: 0.5))
            )
            .frame(maxWidth: 420)
        case .ready:
            EmptyView()
        }
    }

    /// 已下载 / 总量：总量未知 → 「计算中」，绝不外推
    private func sizeLine(downloaded: UInt64, total: UInt64?) -> String {
        let got = FileSizeFormatter.string(downloaded)
        if let total {
            return "\(got) / \(FileSizeFormatter.string(total))"
        }
        return "\(got) / 计算中"
    }
}
