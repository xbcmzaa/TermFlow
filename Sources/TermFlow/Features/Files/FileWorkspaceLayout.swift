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

/// 单栏排序键
enum FileSortKey: String, CaseIterable, Hashable, Sendable {
    case name
    case size
    case modified

    var label: String {
        switch self {
        case .name: return "名称"
        case .size: return "大小"
        case .modified: return "修改时间"
        }
    }

    var icon: String {
        switch self {
        case .name: return "textformat"
        case .size: return "arrow.up.arrow.down"
        case .modified: return "clock"
        }
    }
}

/// 单栏的搜索 + 排序状态（左右两栏各自持有，互不影响）
struct FilePaneQuery: Equatable, Sendable {
    var searchText: String = ""
    var sortKey: FileSortKey = .name
    var ascending: Bool = true

    /// 过滤 + 排序。目录恒在前（与 Finder 一致），同一键内再按升降序。
    /// 不改变入参、不缓存，视图每次求值时重算；条目量级由目录本身决定。
    func apply<T>(to items: [T],
                  name: (T) -> String,
                  size: (T) -> UInt64?,
                  modified: (T) -> Date?,
                  isDirectory: (T) -> Bool) -> [T] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = keyword.isEmpty
            ? items
            : items.filter { name($0).lowercased().contains(keyword) }

        return filtered.sorted { lhs, rhs in
            let lDir = isDirectory(lhs)
            let rDir = isDirectory(rhs)
            if lDir != rDir { return lDir }

            switch sortKey {
            case .name:
                let ordered = name(lhs).localizedStandardCompare(name(rhs))
                if ordered == .orderedSame { return false }
                return ascending ? ordered == .orderedAscending : ordered == .orderedDescending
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
