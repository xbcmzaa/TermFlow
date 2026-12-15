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

// MARK: - 剪贴板（名称 / 路径复制，两栏共用）

enum FilePanePasteboard {
    static func copy(_ text: String) {
        guard !text.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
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

    /// 表格列用的日期格式（截图版）：只到日，不占宽度
    static let modifiedDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日"
        return formatter
    }()

    static func modifiedDateLabel(_ date: Date?) -> String {
        guard let date else { return "--" }
        return modifiedDateFormatter.string(from: date)
    }

    /// 类型列文案：复用 Phase 1 的规格层（不在视图里重写扩展名识别）
    static func kindLabel(name: String, isDirectory: Bool, isSymlink: Bool = false) -> String {
        FileGlyphSpec.resolve(name: name,
                              isDirectory: isDirectory,
                              isSymlink: isSymlink).kindLabel
    }
}

// MARK: - 表头（截图版）
//
// 列序与文件行严格一致：选择框 | 名称 | 修改日期 | 类型 |（权限）|（所有者）| 大小。
// 名称列吃掉剩余宽度，右侧固定列宽可拖动（拖动把手落在两列之间），
// 列宽写入 `FilePaneColumns.widths` 随栏位偏好持久化。

/// 表头与行共用的列宽口径：只在这里读 `FilePaneColumns`，避免表头/行两处各算一遍
struct FilePaneColumnMetrics {
    let columns: FilePaneColumns
    let density: FileListDensity

    var kind: CGFloat { columns.widths.kind }
    var permissions: CGFloat { columns.widths.permissions }
    var owner: CGFloat { columns.widths.owner }
    var modified: CGFloat { columns.widths.modified }
    var size: CGFloat { columns.widths.size }

    /// 表头与行统一使用 6pt 间距与 10pt 水平内边距
    static let spacing: CGFloat = 6
    static let horizontalPadding: CGFloat = 10
    /// 选择框列宽（表头全选框与行内复选框共用）
    static let selectionWidth: CGFloat = 16
    /// 表格表头行高（截图：比行高略高，便于点排序）
    static let headerHeight: CGFloat = 26
}

struct FileColumnHeader: View {
    @Binding var query: FilePaneQuery
    @Binding var columns: FilePaneColumns
    let density: FileListDensity
    let showsPermissions: Bool
    /// 是否展示选择列（图标/树形视图没有这一列）
    var showsSelection: Bool = true
    /// 是否展示「详细信息」专属列（权限 / 所有者）：列表模式不展示，避免与行错位
    var showsDetailColumns: Bool = true
    /// 当前列表是否已全选（全选框状态）
    var allSelected: Bool = false
    var onToggleAll: (() -> Void)? = nil

    /// 正在拖动的列（避免一次拖动同时改多列）
    @State private var resizing: ResizeTarget?
    @State private var baseWidth: CGFloat?

    private enum ResizeTarget: String {
        case kind, permissions, owner, modified, size
    }

    private var metrics: FilePaneColumnMetrics {
        FilePaneColumnMetrics(columns: columns, density: density)
    }

    var body: some View {
        HStack(spacing: FilePaneColumnMetrics.spacing) {
            if showsSelection {
                Button {
                    onToggleAll?()
                } label: {
                    Image(systemName: allSelected ? "checkmark.square.fill" : "square")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(allSelected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                        .frame(width: FilePaneColumnMetrics.selectionWidth)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help(allSelected ? "取消全选" : "全选当前列表")
            }
            // 与文件行图标同宽的空位：保证表头与行的「名称」列起点一致
            Color.clear
                .frame(width: density.iconWidth, height: 1)
            sortButton(.name, title: "名称")
                .frame(maxWidth: .infinity, alignment: .leading)
            if columns.showsModified {
                sortButton(.modified, title: "修改日期")
                    .frame(width: metrics.modified, alignment: .leading)
                    .overlay(alignment: .leading) { handle(.modified, width: metrics.modified) }
            }
            if columns.showsKind {
                sortButton(.kind, title: "类型")
                    .frame(width: metrics.kind, alignment: .leading)
                    .overlay(alignment: .leading) { handle(.kind, width: metrics.kind) }
            }
            if showsDetailColumns, showsPermissions, columns.showsPermissions {
                columnTitle("权限")
                    .frame(width: metrics.permissions, alignment: .trailing)
                    .overlay(alignment: .leading) { handle(.permissions, width: metrics.permissions) }
            }
            if showsDetailColumns, columns.showsOwner {
                columnTitle("所有者")
                    .frame(width: metrics.owner, alignment: .trailing)
                    .overlay(alignment: .leading) { handle(.owner, width: metrics.owner) }
            }
            if columns.showsSize {
                sortButton(.size, title: "大小")
                    .frame(width: metrics.size, alignment: .trailing)
                    .overlay(alignment: .leading) { handle(.size, width: metrics.size) }
            }
        }
        .font(.system(size: 10.5))
        .foregroundStyle(TermFlowPalette.textSecondary)
        .padding(.horizontal, FilePaneColumnMetrics.horizontalPadding)
        .frame(height: FilePaneColumnMetrics.headerHeight)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 0.5)
        }
    }

    /// 非排序列的表头文字（不做成按钮，避免看起来能排序）
    private func columnTitle(_ title: String) -> some View {
        Text(title)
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

    // MARK: 列宽拖动

    /// 列左边界上的拖动把手：向右拖 = 该列变窄（相邻的名称列变宽）
    private func handle(_ target: ResizeTarget, width: CGFloat) -> some View {
        Rectangle()
            .fill(resizing == target ? TermFlowPalette.accent.opacity(0.5) : Color.clear)
            .frame(width: 5)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside {
                    NSCursor.resizeLeftRight.push()
                } else {
                    NSCursor.pop()
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        resizing = target
                        let base = baseWidth ?? width
                        if baseWidth == nil { baseWidth = width }
                        let next = FilePaneColumnWidths.clamp(base - value.translation.width)
                        switch target {
                        case .kind: columns.widths.kind = next
                        case .permissions: columns.widths.permissions = FilePaneColumnWidths.clamp(next, min: 60)
                        case .owner: columns.widths.owner = next
                        case .modified: columns.widths.modified = next
                        case .size: columns.widths.size = FilePaneColumnWidths.clamp(next, min: 52)
                        }
                    }
                    .onEnded { _ in
                        resizing = nil
                        baseWidth = nil
                    }
            )
            .help("拖动调整列宽")
    }
}

// MARK: - 面板标题标签（截图版）
//
// 「主机名 + 本机/远端徽标」。纯展示，不做下拉——
// 换来源收进栏位「⋯」菜单，标题行保持截图那样的一行静态文字。

struct FilePaneTitleLabel: View {
    let title: String
    let badge: String
    var badgeTint: Color = TermFlowPalette.statusOK
    /// 徽标在标题左侧（右栏镜像截图）
    var badgeLeading: Bool = false

    var body: some View {
        HStack(spacing: 6) {
            if badgeLeading { badgeView }
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            if !badgeLeading { badgeView }
        }
    }

    private var badgeView: some View {
        Text(badge)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.white)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous).fill(badgeTint)
            )
            .fixedSize()
    }
}

// MARK: - 栏位发送按钮（截图版）
//
// 语义：把本栏选中的条目送到对侧栏（上传/下载/跨主机/本机复制由上层决定）。
// 箭头方向即传输方向，文案固定「发送」，不随方向改写。

struct FilePaneSendButton: View {
    enum Direction {
        case toRight
        case toLeft
    }

    let direction: Direction
    var isEnabled: Bool = true
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if direction == .toLeft {
                    arrow("arrow.left")
                }
                Text("发送")
                    .font(.system(size: 11.5, weight: .medium))
                if direction == .toRight {
                    arrow("arrow.right")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    // 可发送时用品牌蓝实心，选中态一眼可见；不可发送保持中性灰
                    .fill(isEnabled ? TermFlowPalette.accent : TermFlowPalette.panelSubBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isEnabled ? TermFlowPalette.accent.opacity(0.9) : TermFlowPalette.divider,
                                  lineWidth: 0.5)
            )
            .foregroundStyle(isEnabled ? Color.white : TermFlowPalette.textTertiary.opacity(0.6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .clickableCursor()
        .help(help)
    }

    private func arrow(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 9, weight: .semibold))
    }
}

// MARK: - 药丸形路径框（截图版）
//
// 左侧文件夹图标 + 完整路径（中间截断）+ 右侧蓝色圆形跳转按钮。
// 点击路径进入输入态（回车提交、Esc 取消）；右键保留逐级跳转（原面包屑能力）。

struct FilePathPill: View {
    let path: String
    @Binding var isEditing: Bool
    /// 返回错误文案；nil 表示验证通过
    let validate: (String) -> String?
    let onSubmit: (String) -> Void
    /// 右键可直达的上级路径（由浅到深）
    var ancestors: [String] = []
    /// 常用位置下拉（磁盘 / 用户目录 / 远端常见目录）；空 = 不显示下拉
    var quickLocations: [(title: String, path: String)] = []

    @State private var text = ""
    @State private var errorText: String?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "folder.fill")
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.accent)

            if isEditing {
                TextField("输入完整路径", text: $text)
                    .textFieldStyle(.plain)
                    .font(.system(size: 11, design: .monospaced))
                    .focused($focused)
                    .layoutPriority(1)
                    .onSubmit { submit() }
                    .onExitCommand { cancelEditing() }
                // 校验失败只显示小图标 + 悬浮提示，避免错误文案把路径栏撑出宽度
                if let errorText {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.statusError)
                        .help(errorText)
                        .fixedSize()
                }
            } else {
                Text(path.isEmpty ? "—" : path)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .layoutPriority(1)
                    .contentShape(Rectangle())
                    .onTapGesture { beginEditing() }
                    .help(path)
            }

            if !quickLocations.isEmpty {
                locationMenu
            }
            jumpButton
        }        .padding(.leading, 8)
        .padding(.trailing, 3)
        .frame(minWidth: 80, minHeight: FilePaneMetrics.pillHeight)
        .frame(height: FilePaneMetrics.pillHeight)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(TermFlowPalette.panelBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isEditing ? TermFlowPalette.accent.opacity(0.55) : TermFlowPalette.divider,
                              lineWidth: 0.5)
        )
        // 右键直达上级目录：保留原面包屑的逐级跳转能力
        .contextMenu {
            ForEach(Array(ancestors.enumerated()), id: \.offset) { _, target in
                Button(target) { onSubmit(target) }
            }
            if ancestors.isEmpty {
                Text("没有上级目录")
            }
        }
        .onChange(of: isEditing) { _, editing in
            guard editing else { return }
            text = path
            errorText = nil
            DispatchQueue.main.async { focused = true }
        }
    }

    /// 常用位置下拉：磁盘 / 用户目录 / 远端常见目录，选择后直接切换路径
    private var locationMenu: some View {
        Menu {
            ForEach(Array(quickLocations.enumerated()), id: \.offset) { _, item in
                Button {
                    errorText = nil
                    isEditing = false
                    onSubmit(item.path)
                } label: {
                    Text(item.title)
                }
            }
            Divider()
            Button("输入路径…") { beginEditing() }
        } label: {
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("切换路径：常用位置 / 磁盘，或手动输入")
    }

    private var jumpButton: some View {
        Button {
            if isEditing { submit() } else { beginEditing() }
        } label: {
            Image(systemName: "arrow.right")
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Circle().fill(TermFlowPalette.accent))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(isEditing ? "跳转到输入路径" : "输入路径并跳转")
    }

    private func beginEditing() {
        text = path
        errorText = nil
        isEditing = true
    }

    private func cancelEditing() {
        errorText = nil
        isEditing = false
    }

    private func submit() {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty else { return }
        if let error = validate(input) {
            errorText = error
            return
        }
        errorText = nil
        isEditing = false
        onSubmit(input)
    }
}

/// 路径栏的「常用位置」（对齐 Netcatty 的文件窗口：点路径栏可直接跳到磁盘 / 常用目录）。
///
/// 本机可枚举挂载卷与用户目录；远端（SFTP）无法枚举，只给常见系统目录，
/// 手动输入仍由路径栏的编辑态承担。
@MainActor
enum FileQuickLocations {
    /// 本机：根目录 + 挂载卷 + 用户常用目录
    static func local() -> [(title: String, path: String)] {
        var items: [(title: String, path: String)] = [("根目录", "/")]

        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsBrowsableKey]
        let volumes = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) ?? []

        for url in volumes where url.path != "/" {
            let values = try? url.resourceValues(forKeys: Set(keys))
            // 不可浏览的卷（如系统快照/只读镜像的内部挂载点）不列，避免选了也列不出目录
            if values?.volumeIsBrowsable == false { continue }
            let name = values?.volumeName ?? url.lastPathComponent
            items.append((name, url.path))
        }

        for (name, url) in LocalBrowser.quickLocations {
            if items.contains(where: { $0.path == url.path }) { continue }
            items.append((name, url.path))
        }

        // 图片 / 音乐 / 影片：与系统「我的文档」同级，截图里也常用
        let media: [(String, FileManager.SearchPathDirectory)] = [
            ("图片", .picturesDirectory),
            ("音乐", .musicDirectory),
            ("影片", .moviesDirectory),
        ]
        for (name, directory) in media {
            guard let url = FileManager.default.urls(for: directory, in: .userDomainMask).first,
                  !items.contains(where: { $0.path == url.path }) else { continue }
            items.append((name, url.path))
        }

        // 去重（同一路径只保留第一次出现的名字）
        var seen = Set<String>()
        return items.filter { seen.insert($0.path).inserted }
    }

    /// 远端：无法枚举目录，只给常见系统目录，菜单直接显示路径本身（避免"家目录"这类需要解释的名字）
    static func remote() -> [(title: String, path: String)] {
        ["/", "/tmp", "/var/log", "/etc", "/opt", "/home", "/Users", "/usr/local"]
            .map { ($0, $0) }
    }
}

// MARK: - 文件面板尺寸规范（统一设计参数）
//
// 单栏 / 双栏 / 工作区文件面板共用同一套尺寸与断点，避免各处散落魔法数字。
// 断点含义：面板越窄，先收起状态文字、再收起导航圆钮、最后收起次要列。

enum FilePaneMetrics {
    /// 工具栏固定高度（路径栏所在行）
    static let toolbarHeight: CGFloat = 40
    /// 药丸路径框高度
    static let pillHeight: CGFloat = 26
    /// 圆形图标按钮尺寸
    static let iconButton: CGFloat = 24

    /// 小于该宽度：隐藏「修改日期」列
    static let dateColumnMinWidth: CGFloat = 480
    /// 小于该宽度：隐藏「类型」列
    static let kindColumnMinWidth: CGFloat = 560
    /// 小于该宽度：隐藏「大小」列
    static let sizeColumnMinWidth: CGFloat = 380

    /// 小于该宽度：工具栏隐藏「缓存刷新」等状态文字
    static let toolbarStatusMinWidth: CGFloat = 620
    /// 小于该宽度：导航圆钮收进溢出菜单（仍可右键路径逐级跳转 / 用溢出菜单导航）
    static let toolbarNavMinWidth: CGFloat = 340
}

// MARK: - 单栏工具栏（截图版）
//
// 圆形导航按钮（后退 / 前进 / 刷新 / 新建文件夹）+ 药丸路径框 + 调用方补充的尾部动作。
// 搜索、排序、视图模式、列开关、属性等入口由尾部菜单承载，工具栏本身保持一行一屏。

struct FilePaneToolbar<Trailing: View>: View {
    let path: String
    @Binding var pathEditing: Bool
    let validate: (String) -> String?
    let onSubmit: (String) -> Void
    var ancestors: [String] = []
    var quickLocations: [(title: String, path: String)] = []
    var canGoBack: Bool = false
    var canGoForward: Bool = false
    var isBusy: Bool = false
    var statusText: String? = nil
    var onBack: () -> Void = {}
    var onForward: () -> Void = {}
    var onRefresh: () -> Void = {}
    var onNewFolder: (() -> Void)? = nil
    @ViewBuilder var trailing: () -> Trailing

    var body: some View {
        GeometryReader { proxy in
            content(width: proxy.size.width)
        }
        .frame(height: FilePaneMetrics.toolbarHeight)
    }

    /// 按可用宽度自适应：窄面板优先保证路径栏与尾部入口，不产生横向溢出。
    private func content(width: CGFloat) -> some View {
        HStack(spacing: 8) {
            if width >= FilePaneMetrics.toolbarNavMinWidth {
                HStack(spacing: 1) {
                    circleButton("chevron.left", help: "后退", enabled: canGoBack, action: onBack)
                    circleButton("chevron.right", help: "前进", enabled: canGoForward, action: onForward)
                    circleButton("arrow.clockwise", help: "刷新", enabled: true, action: onRefresh)
                    if let onNewFolder {
                        circleButton("folder.badge.plus", help: "新建文件夹", enabled: true, action: onNewFolder)
                    }
                }
                .fixedSize()
            }

            FilePathPill(path: path,
                         isEditing: $pathEditing,
                         validate: validate,
                         onSubmit: onSubmit,
                         ancestors: ancestors,
                         quickLocations: quickLocations)
                .layoutPriority(1)

            if isBusy {
                ProgressView().controlSize(.mini)
            }

            // 状态文字只在不挤压路径栏时出现；完整文案仍可通过尾部菜单帮助查看
            if let statusText, width >= FilePaneMetrics.toolbarStatusMinWidth {
                Text(statusText)
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help("当前先显示缓存内容，正在后台刷新远端目录")
            }

            trailing()
        }
        .padding(.horizontal, 12)
        .frame(height: FilePaneMetrics.toolbarHeight)
    }

    private func circleButton(_ icon: String,
                              help: String,
                              enabled: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: FilePaneMetrics.iconButton, height: FilePaneMetrics.iconButton)
                .contentShape(Rectangle())
                .termFlowIconHover(cornerRadius: 6)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .clickableCursor()
        .help(help)
    }
}

// MARK: - 单栏溢出菜单（截图外的入口都收在这里）
//
// 排序 / 视图模式 / 列开关 / 密度 / 新建 / 上传 / 属性 / 复制路径 等能力一个不少，
// 只是不再平铺在工具栏上。

struct FilePaneOverflowMenu: View {
    @Binding var display: FilePaneSettings
    /// 本栏来源候选（>1 时才出现「来源」分区）
    var sources: [(source: WorkspacePaneSource, title: String)] = []
    var currentSource: WorkspacePaneSource?
    var onPickSource: ((WorkspacePaneSource) -> Void)? = nil
    var onUp: (() -> Void)? = nil
    var onHome: (() -> Void)? = nil
    var onForward: (() -> Void)? = nil
    var canGoForward: Bool = false
    var onRefresh: () -> Void = {}
    var onCopyPath: () -> Void = {}
    var onUpload: (() -> Void)? = nil
    var onNewFolder: (() -> Void)? = nil
    var onNewFile: (() -> Void)? = nil
    var onRevealInFinder: (() -> Void)? = nil
    var onRemoteSearch: (() -> Void)? = nil
    var onInspect: (() -> Void)? = nil
    var writesDisabled: Bool = false

    var body: some View {
        Menu {
            if sources.count > 1, let onPickSource {
                Section("来源") {
                    ForEach(Array(sources.enumerated()), id: \.offset) { _, item in
                        Button {
                            onPickSource(item.source)
                        } label: {
                            if item.source == currentSource {
                                Label(item.title, systemImage: "checkmark")
                            } else {
                                Label(item.title,
                                      systemImage: item.source.kind == .local ? "laptopcomputer" : "server.rack")
                            }
                        }
                    }
                }
            }

            Section("导航") {
                if let onUp {
                    Button("上一级") { onUp() }
                }
                if let onHome {
                    Button("主目录") { onHome() }
                }
                if let onForward {
                    Button("前进") { onForward() }
                        .disabled(!canGoForward)
                }
                Button("刷新") { onRefresh() }
            }

            Section("排序") {
                ForEach(FileSortKey.allCases, id: \.self) { key in
                    Button {
                        if display.query.sortKey == key {
                            display.query.ascending.toggle()
                        } else {
                            display.query.sortKey = key
                            display.query.ascending = true
                        }
                    } label: {
                        if display.query.sortKey == key {
                            Label("\(key.label)（\(display.query.ascending ? "升序" : "降序")）",
                                  systemImage: display.query.ascending ? "chevron.up" : "chevron.down")
                        } else {
                            Label(key.label, systemImage: key.icon)
                        }
                    }
                }
            }

            Section("显示") {
                ForEach(PaneViewMode.allCases, id: \.self) { mode in
                    Button {
                        display.viewMode = mode
                    } label: {
                        if display.viewMode == mode {
                            Label(mode.label, systemImage: "checkmark")
                        } else {
                            Text(mode.label)
                        }
                    }
                }
                Divider()
                Button(display.query.showsHidden ? "隐藏隐藏文件" : "显示隐藏文件") {
                    display.query.showsHidden.toggle()
                }
                Button(display.query.groupByTime ? "取消按时间分组" : "按修改时间分组") {
                    display.query.groupByTime.toggle()
                }
                Button("切换为\(display.density.opposite.label)列表") {
                    display.density = display.density.opposite
                }
            }

            Section("列") {
                columnToggle("修改日期", isOn: $display.columns.showsModified)
                columnToggle("类型", isOn: $display.columns.showsKind)
                columnToggle("大小", isOn: $display.columns.showsSize)
                columnToggle("权限", isOn: $display.columns.showsPermissions)
                columnToggle("所有者", isOn: $display.columns.showsOwner)
            }

            Section("操作") {
                if let onUpload {
                    Button("上传文件/目录…") { onUpload() }
                        .disabled(writesDisabled)
                }
                if let onNewFolder {
                    Button("新建文件夹…") { onNewFolder() }
                        .disabled(writesDisabled)
                }
                if let onNewFile {
                    Button("新建文件…") { onNewFile() }
                        .disabled(writesDisabled)
                }
                Button("复制当前路径") { onCopyPath() }
                if let onRevealInFinder {
                    Button("在 Finder 中打开") { onRevealInFinder() }
                }
                if let onInspect {
                    Button("属性") { onInspect() }
                }
                if let onRemoteSearch {
                    Button("在远端递归搜索…") { onRemoteSearch() }
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: TermFlowControlTokens.iconInline))
                .frame(width: TermFlowControlTokens.hitCompact, height: TermFlowControlTokens.hitCompact)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .menuIndicator(.hidden)
        .clickableCursor()
        .help("更多操作")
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

// MARK: - 单栏筛选行（按需展开，⌘F 聚焦）
//
// 工具栏只留导航与路径，筛选框在点击放大镜后才出现，不常驻挤占列表宽度。

struct FilePaneSearchRow: View {
    @Binding var query: FilePaneQuery
    var matchCount: Int = 0
    var totalCount: Int = 0
    /// ⌘F 聚焦请求（值变化即聚焦搜索框）
    var focusRequest: Int = 0

    @FocusState private var searchFocused: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
            TextField("在当前目录中筛选", text: $query.searchText)
                .textFieldStyle(.plain)
                .font(.system(size: 10.5))
                .focused($searchFocused)
                .onExitCommand { query.searchText = "" }
            if !query.searchText.isEmpty {
                Text("\(matchCount)/\(totalCount)")
                    .font(.system(size: 9, design: .monospaced))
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
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 0.5)
        }
        .onChange(of: focusRequest) { _, _ in
            searchFocused = true
        }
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
                FileGlyph(name: item.name, isDirectory: item.isDirectory, isSymlink: item.isSymlink, size: 20)
                Text(item.name)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(2)
            }
            if !item.isDirectory, let onPreview {
                TermFlowSecondaryButton("快速查看", systemImage: "eye") {
                    onPreview()
                }
                .help("按 Space 或用系统 Quick Look 预览该文件")
            }
            Divider().overlay(TermFlowPalette.divider)
            VStack(alignment: .leading, spacing: 7) {
                row("类型", item.kindLabel)
                row("大小", item.sizeLabel ?? (item.isDirectory ? "—" : "不可用"))
                row("修改时间", formatted(item.modified))
                row("创建时间", formatted(item.created))
                row("访问时间", formatted(item.accessed))
                row("权限", item.permissions ?? "不可用")
                row("所有者", item.owner ?? "不可用")
                row("用户组", item.group ?? "不可用")
                row("隐藏", item.isHidden ? "是" : "否")
                row("符号链接", item.isSymlink ? "是" : "否")
                if item.isSymlink {
                    row("链接目标", item.linkTarget ?? "不可用（服务端未返回）")
                }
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
