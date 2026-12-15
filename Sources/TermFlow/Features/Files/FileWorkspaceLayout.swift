import Foundation

// MARK: - 文件工作区布局模型（TF-FMTS Phase 8-A）
//
// 这里只放「可测的纯值类型」：栏位组合、单栏搜索/排序、传输区高度。
// 视图层（SFTPDualPaneWindow）与测试共用同一份定义，避免两处各写一套规则。

/// 单栏的端点类型（决定这一栏渲染本地浏览器还是远程会话）
enum WorkspacePaneKind: String, Hashable, Sendable {
    case local
    case remote
}

/// 单栏的具体来源：本机，或某一台已配置服务器。
///
/// 与 `WorkspacePaneLayout` 的区别：布局枚举描述「四种固定组合」，
/// 本类型描述「这一栏此刻指向谁」。两栏各持一份，组合由两者推导
/// （`WorkspacePaneLayout(leftKind:rightKind:)`），不再需要顶部整体切换器。
enum WorkspacePaneSource: Hashable, Sendable {
    case local
    case remote(UUID)

    var kind: WorkspacePaneKind {
        switch self {
        case .local: return .local
        case .remote: return .remote
        }
    }

    var remoteID: UUID? {
        if case .remote(let id) = self { return id }
        return nil
    }
}

/// 双栏组合（P8-A §4.3）
///
/// | 左侧 | 右侧 | 场景 |
/// | --- | --- | --- |
/// | 本地 | 远程 | 常规上传下载 |
/// | 远程 | 本地 | 下载与整理（远程在左） |
/// | 远程 A | 远程 B | 跨主机传输 |
/// | 本地 | 本地 | 本地文件管理（Finder 双栏习惯） |
enum WorkspacePaneLayout: String, CaseIterable, Hashable, Sendable {
    case localRemote
    case remoteLocal
    case remoteRemote
    case localLocal

    var left: WorkspacePaneKind {
        switch self {
        case .localRemote, .localLocal: return .local
        case .remoteLocal, .remoteRemote: return .remote
        }
    }

    var right: WorkspacePaneKind {
        switch self {
        case .localRemote, .remoteRemote: return .remote
        case .remoteLocal, .localLocal: return .local
        }
    }

    /// 冷启动时左栏是否为「另一台服务器」的选择位
    var needsSecondaryRemote: Bool { self == .remoteRemote }

    var title: String {
        switch self {
        case .localRemote: return "本地↔远程"
        case .remoteLocal: return "远程↔本地"
        case .remoteRemote: return "远程 A↔B"
        case .localLocal: return "本地↔本地"
        }
    }

    var icon: String {
        switch self {
        case .localRemote, .remoteLocal: return "laptopcomputer.and.arrow.down"
        case .remoteRemote: return "arrow.left.arrow.right"
        case .localLocal: return "folder"
        }
    }

    /// 由两栏各自的端点类型反推组合（每栏独立选源后的唯一映射入口）。
    init(leftKind: WorkspacePaneKind, rightKind: WorkspacePaneKind) {
        switch (leftKind, rightKind) {
        case (.local, .remote): self = .localRemote
        case (.remote, .local): self = .remoteLocal
        case (.remote, .remote): self = .remoteRemote
        case (.local, .local): self = .localLocal
        }
    }
}

/// 单栏文件视图模式（P8-B；Phase 2 增加树形）
enum PaneViewMode: String, CaseIterable, Codable, Hashable, Sendable {
    case list
    case icon
    case detail
    case tree

    var label: String {
        switch self {
        case .list: return "列表"
        case .icon: return "图标"
        case .detail: return "详细信息"
        case .tree: return "树形"
        }
    }

    var icon: String {
        switch self {
        case .list: return "list.bullet"
        case .icon: return "square.grid.2x2"
        case .detail: return "list.bullet.rectangle"
        case .tree: return "list.bullet.indent"
        }
    }
}

/// 单栏列表密度（TF-NETCATTY-01）：只影响呈现，不影响数据与排序。
enum FileListDensity: String, CaseIterable, Codable, Hashable, Sendable {
    case compact
    case standard

    var label: String {
        switch self {
        case .compact: return "紧凑"
        case .standard: return "标准"
        }
    }

    var opposite: FileListDensity {
        self == .compact ? .standard : .compact
    }

    var toggleHelp: String {
        "切换为\(opposite.label)列表"
    }

    var icon: String {
        switch self {
        case .compact: return "list.dash"
        case .standard: return "list.bullet"
        }
    }

    /// 行高（列表/详细模式共用）
    var rowHeight: CGFloat {
        switch self {
        case .compact: return 20
        case .standard: return 24
        }
    }

    var nameFontSize: CGFloat {
        switch self {
        case .compact: return 10.5
        case .standard: return 11
        }
    }

    var metaFontSize: CGFloat {
        switch self {
        case .compact: return 8.5
        case .standard: return 9
        }
    }

    /// 列表行图标容器宽度
    var iconWidth: CGFloat {
        switch self {
        case .compact: return 14
        case .standard: return 16
        }
    }

    var iconFontSize: CGFloat {
        switch self {
        case .compact: return 10
        case .standard: return 11
        }
    }

    /// 图标视图单元图标尺寸
    var gridIconSize: CGFloat {
        switch self {
        case .compact: return 22
        case .standard: return 26
        }
    }
}

/// 单栏列宽（TF-SFTP-REDESIGN-01 Phase 2）：可拖动调整，随栏位偏好一起持久化。
///
/// 名称列恒为「剩余宽度」，因此只保存右侧固定列宽；越界值在 `clamp()` 内收敛，
/// 避免历史记录里出现把名称列挤成 0 的宽度。
struct FilePaneColumnWidths: Codable, Equatable, Sendable {
    var kind: CGFloat = 72
    var modified: CGFloat = 96
    var size: CGFloat = 60
    var permissions: CGFloat = 68
    var owner: CGFloat = 92

    static let minWidth: CGFloat = 44
    static let maxWidth: CGFloat = 260

    init() {}

    static func clamp(_ value: CGFloat, min minimum: CGFloat = minWidth) -> CGFloat {
        Swift.min(Swift.max(value, minimum), maxWidth)
    }

    /// 把任意宽度限制在合法区间（持久化数据可能来自旧版本或被手工改动）
    func clamped() -> FilePaneColumnWidths {
        var copy = self
        copy.kind = Self.clamp(kind)
        copy.modified = Self.clamp(modified)
        copy.size = Self.clamp(size, min: 52)
        copy.permissions = Self.clamp(permissions, min: 60)
        copy.owner = Self.clamp(owner)
        return copy
    }

    private enum CodingKeys: String, CodingKey {
        case kind, modified, size, permissions, owner
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = Self.clamp(try container.decodeIfPresent(CGFloat.self, forKey: .kind) ?? 72)
        modified = Self.clamp(try container.decodeIfPresent(CGFloat.self, forKey: .modified) ?? 96)
        size = Self.clamp(try container.decodeIfPresent(CGFloat.self, forKey: .size) ?? 60, min: 52)
        permissions = Self.clamp(try container.decodeIfPresent(CGFloat.self, forKey: .permissions) ?? 68, min: 60)
        owner = Self.clamp(try container.decodeIfPresent(CGFloat.self, forKey: .owner) ?? 92)
    }
}

/// 单栏列可见性：名称常驻，其余列可关闭（详细模式生效）。
struct FilePaneColumns: Codable, Equatable, Sendable {
    var showsSize = true
    var showsModified = true
    var showsPermissions = true
    /// 类型列（Phase 2）：按扩展名/语言显示「种类」，与列表排序键一致。
    /// 表格化改造后默认展示（与截图一致：名称 | 修改日期 | 类型 | 大小）。
    var showsKind = true
    /// 所有者列（Phase 2）：远程 SFTP longname 不含结构化 owner 时不展示
    var showsOwner = false
    var widths = FilePaneColumnWidths()

    init(showsSize: Bool = true,
         showsModified: Bool = true,
         showsPermissions: Bool = true,
         showsKind: Bool = true,
         showsOwner: Bool = false,
         widths: FilePaneColumnWidths = FilePaneColumnWidths()) {
        self.showsSize = showsSize
        self.showsModified = showsModified
        self.showsPermissions = showsPermissions
        self.showsKind = showsKind
        self.showsOwner = showsOwner
        self.widths = widths
    }

    private enum CodingKeys: String, CodingKey {
        case showsSize
        case showsModified
        case showsPermissions
        case showsKind
        case showsOwner
        case widths
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        showsSize = try container.decodeIfPresent(Bool.self, forKey: .showsSize) ?? true
        showsModified = try container.decodeIfPresent(Bool.self, forKey: .showsModified) ?? true
        showsPermissions = try container.decodeIfPresent(Bool.self, forKey: .showsPermissions) ?? true
        showsKind = try container.decodeIfPresent(Bool.self, forKey: .showsKind) ?? true
        showsOwner = try container.decodeIfPresent(Bool.self, forKey: .showsOwner) ?? false
        widths = (try container.decodeIfPresent(FilePaneColumnWidths.self, forKey: .widths))?.clamped()
            ?? FilePaneColumnWidths()
    }
}

/// 单栏排序键
enum FileSortKey: String, CaseIterable, Codable, Hashable, Sendable {
    case name
    case kind
    case size
    case modified

    var label: String {
        switch self {
        case .name: return "名称"
        case .kind: return "类型"
        case .size: return "大小"
        case .modified: return "修改时间"
        }
    }

    var icon: String {
        switch self {
        case .name: return "textformat"
        case .kind: return "doc.text.magnifyingglass"
        case .size: return "arrow.up.arrow.down"
        case .modified: return "clock"
        }
    }
}

/// 单栏的搜索 + 排序 + 过滤状态（左右两栏各自持有，互不影响）
struct FilePaneQuery: Codable, Equatable, Sendable {
    var searchText: String = ""
    var sortKey: FileSortKey = .name
    var ascending: Bool = true
    /// 显示隐藏文件（`.` 开头，本地与远程同规则）。默认关闭，符合 macOS 习惯。
    var showsHidden: Bool = false
    /// 按修改时间分组展示（今天 / 昨天 / 过去 7 天 / 本月 / 更早 / 未知时间）
    var groupByTime: Bool = false

    /// 过滤 + 排序。目录恒在前（与 Finder 一致），同一键内再按升降序。
    /// 不改变入参、不缓存，视图每次求值时重算；条目量级由目录本身决定。
    func apply<T>(to items: [T],
                  name: (T) -> String,
                  size: (T) -> UInt64?,
                  modified: (T) -> Date?,
                  isDirectory: (T) -> Bool) -> [T] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let showsHidden = showsHidden
        var filtered = items
        // 隐藏文件过滤在搜索之前：`.` 开头一律视为隐藏，本地与远程同规则
        if !showsHidden {
            filtered = filtered.filter { !name($0).hasPrefix(".") }
        }
        if !keyword.isEmpty {
            filtered = filtered.filter { name($0).lowercased().contains(keyword) }
        }

        return filtered.sorted { lhs, rhs in
            let lDir = isDirectory(lhs)
            let rDir = isDirectory(rhs)
            if lDir != rDir { return lDir }

            switch sortKey {
            case .name:
                let ordered = name(lhs).localizedStandardCompare(name(rhs))
                if ordered == .orderedSame { return false }
                return ascending ? ordered == .orderedAscending : ordered == .orderedDescending
            case .kind:
                // 类型：按扩展名分组（无扩展名排最前），同类型再按名称
                let lKind = Self.kindKey(of: name(lhs))
                let rKind = Self.kindKey(of: name(rhs))
                if lKind != rKind { return ascending ? lKind < rKind : lKind > rKind }
                return name(lhs).localizedStandardCompare(name(rhs)) == .orderedAscending
            case .size:
                // 目录没有大小语义，按名称兜底
                let lSize = size(lhs) ?? 0
                let rSize = size(rhs) ?? 0
                if lSize == rSize { return name(lhs).localizedStandardCompare(name(rhs)) == .orderedAscending }
                return ascending ? lSize < rSize : lSize > rSize
            case .modified:
                let lDate = modified(lhs)
                let rDate = modified(rhs)
                switch (lDate, rDate) {
                case let (l?, r?):
                    if l == r { return name(lhs).localizedStandardCompare(name(rhs)) == .orderedAscending }
                    return ascending ? l < r : l > r
                case (nil, _?):
                    // 没有时间的条目排在后面（无论升降序，避免"未知时间"抢占顶部）
                    return false
                case (_?, nil):
                    return true
                default:
                    return name(lhs).localizedStandardCompare(name(rhs)) == .orderedAscending
                }
            }
        }
    }

    /// 类型排序键：扩展名小写；无扩展名为空串（升序时排最前）
    static func kindKey(of name: String) -> String {
        guard let dot = name.lastIndex(of: "."), name.index(after: dot) < name.endIndex else { return "" }
        return String(name[name.index(after: dot)...]).lowercased()
    }
}

/// 底部传输区的高度与收起状态（P8-A §4.2）
struct TransferPanelLayout: Equatable, Sendable {
    static let minHeight: CGFloat = 120
    static let maxHeight: CGFloat = 420
    static let defaultHeight: CGFloat = 190

    var height: CGFloat = TransferPanelLayout.defaultHeight
    var collapsed: Bool = false

    static func clamp(_ value: CGFloat) -> CGFloat {
        min(max(value, minHeight), maxHeight)
    }

    /// 拖动分隔线（向上拖动 = 变高，故传入的是负的 translation.height）
    mutating func resize(by delta: CGFloat) {
        height = TransferPanelLayout.clamp(height + delta)
    }

    mutating func toggleCollapsed() {
        collapsed.toggle()
    }

    /// 收起后只保留标题条高度；展开恢复上次高度
    var resolvedHeight: CGFloat {
        collapsed ? 0 : TransferPanelLayout.clamp(height)
    }
}

// MARK: - 时间分组（P8-B §B4）
//
// 分组只改变展示顺序的组织方式，不改变目录内容；
// 文件夹始终优先（目录单独成段、置于所有时间组之前）。

/// 修改时间的时间桶
enum TimeGroupBucket: String, CaseIterable, Codable, Hashable, Sendable {
    case today
    case yesterday
    case last7Days
    case thisMonth
    case older
    case unknown

    var label: String {
        switch self {
        case .today: return "今天"
        case .yesterday: return "昨天"
        case .last7Days: return "过去 7 天"
        case .thisMonth: return "本月"
        case .older: return "更早"
        case .unknown: return "未知时间"
        }
    }

    /// 纯函数判定：便于测试固定 now 与日历。
    /// 顺序：今天 → 昨天 → 过去 7 天 → 本月（同年同月）→ 更早；无时间归 unknown。
    /// 未来时间（时钟偏差等）归入「今天」，避免凭空多出一段。
    static func bucket(for date: Date?, now: Date, calendar: Calendar = .current) -> TimeGroupBucket {
        guard let date else { return .unknown }
        let startOfToday = calendar.startOfDay(for: now)
        if date >= startOfToday { return .today }
        if let day1 = calendar.date(byAdding: .day, value: -1, to: startOfToday), date >= day1 {
            return .yesterday
        }
        if let day7 = calendar.date(byAdding: .day, value: -7, to: startOfToday), date >= day7 {
            return .last7Days
        }
        let current = calendar.dateComponents([.year, .month], from: now)
        let target = calendar.dateComponents([.year, .month], from: date)
        if current.year == target.year, current.month == target.month, target.month != nil {
            return .thisMonth
        }
        return .older
    }

    /// 把已排序条目切成「文件夹 + 各时间组」段落。文件夹段落 title 固定，
    /// 文件按桶归组；每段内部保持传入顺序（排序已在 apply 完成）。
    static func sections<T>(from items: [T],
                            now: Date,
                            calendar: Calendar = .current,
                            modified: (T) -> Date?,
                            isDirectory: (T) -> Bool) -> [(bucket: TimeGroupBucket?, title: String, items: [T])] {
        let directories = items.filter(isDirectory)
        var byBucket: [TimeGroupBucket: [T]] = [:]
        var orderedBuckets: [TimeGroupBucket] = []
        for item in items where !isDirectory(item) {
            let bucket = bucket(for: modified(item), now: now, calendar: calendar)
            if byBucket[bucket] == nil { orderedBuckets.append(bucket) }
            byBucket[bucket, default: []].append(item)
        }

        var result: [(bucket: TimeGroupBucket?, title: String, items: [T])] = []
        if !directories.isEmpty {
            result.append((bucket: nil, title: "文件夹", items: directories))
        }
        for bucket in TimeGroupBucket.allCases {
            if let items = byBucket[bucket], !items.isEmpty {
                result.append((bucket: bucket, title: bucket.label, items: items))
            }
        }
        return result
    }
}

// MARK: - 单栏显示偏好持久化（P8-B §B2）
//
// 视图模式 + 搜索/排序/隐藏文件/时间分组。按「左/右」两个键持久化到
// UserDefaults，应用重启后恢复；两栏互不影响。

struct FilePaneSettings: Codable, Equatable, Sendable {
    var query = FilePaneQuery()
    var viewMode: PaneViewMode = .list
    var density: FileListDensity = .standard
    var columns = FilePaneColumns()

    init() {}

    private enum CodingKeys: String, CodingKey {
        case query
        case viewMode
        case density
        case columns
    }

    /// 旧记录没有 density/columns 时必须保留 query，不能整体回退默认值。
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        query = try container.decodeIfPresent(FilePaneQuery.self, forKey: .query) ?? FilePaneQuery()
        viewMode = try container.decodeIfPresent(PaneViewMode.self, forKey: .viewMode) ?? .list
        density = try container.decodeIfPresent(FileListDensity.self, forKey: .density) ?? .standard
        columns = try container.decodeIfPresent(FilePaneColumns.self, forKey: .columns) ?? FilePaneColumns()
    }

    private static func storageKey(_ side: String) -> String { "tf.workspace.\(side).display" }

    /// 读取失败（无记录/损坏数据）一律回退默认值，不抛错阻断窗口打开
    static func load(side: String, defaults: UserDefaults = .standard) -> FilePaneSettings {
        guard let data = defaults.data(forKey: storageKey(side)) else { return FilePaneSettings() }
        return (try? JSONDecoder().decode(FilePaneSettings.self, from: data)) ?? FilePaneSettings()
    }

    func save(side: String, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: FilePaneSettings.storageKey(side))
        }
    }
}

// MARK: - 窄窗口工具栏收纳（TF-NETCATTY-01）
//
// 只决定「哪些动作留在行内、哪些进 ⋮」，不改变动作语义。
// 阈值 420pt：双栏最小宽度 300/340，低于阈值时导航/搜索之外的动作容易截断。

enum FileToolbarItem: String, CaseIterable, Sendable {
    case source
    case back
    case forward
    case up
    case home
    case refresh
    case search
    case sort
    case display
    case newFolder
    case upload
}

struct FileToolbarLayout: Equatable, Sendable {
    let inline: [FileToolbarItem]
    let overflow: [FileToolbarItem]

    static let compactThreshold: CGFloat = 420

    static func isCompact(width: CGFloat) -> Bool {
        width < compactThreshold
    }

    static func resolve(compact: Bool) -> FileToolbarLayout {
        if compact {
            return FileToolbarLayout(
                inline: [.source, .back, .up, .search],
                overflow: [.forward, .home, .refresh, .sort, .display, .newFolder, .upload]
            )
        }
        return FileToolbarLayout(
            inline: [.source, .back, .forward, .up, .home, .refresh, .search, .sort, .display],
            overflow: [.newFolder, .upload]
        )
    }
}
