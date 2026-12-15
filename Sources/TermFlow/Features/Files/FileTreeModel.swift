import Foundation

// MARK: - 树形目录视图模型（TF-SFTP-REDESIGN-01 Phase 2）
//
// 只做「树的状态与扁平化」，不含 SwiftUI、不发网络请求：
//  - 每个目录的子项独立加载（懒加载），展开才请求；
//  - 展开状态按绝对路径保存，切目录回来仍保持（同一会话内）；
//  - 不递归预取整棵树，单目录子项数与总节点数都有硬上限；
//  - 状态由调用方（每栏各持一份）持有，会话切换时 `reset` 清空，
//    避免 A 主机的目录内容被 B 主机复用。
//
// 目录内容的真实读取在视图层：本地走 FileManager（主线程外），
// 远程走 `SFTPSession.directoryListing(path:)`（独立于当前页面的只读列举）。

/// 树里的一个节点（目录或文件）
struct FileTreeNode: Identifiable, Hashable, Sendable {
    /// 绝对路径（本地为文件系统路径，远程为远端绝对路径）——同时是节点身份
    let id: String
    let name: String
    let isDirectory: Bool
    let isSymlink: Bool
    let size: UInt64?
    let modified: Date?
    let permissions: UInt32?

    init(id: String,
         name: String,
         isDirectory: Bool,
         isSymlink: Bool = false,
         size: UInt64? = nil,
         modified: Date? = nil,
         permissions: UInt32? = nil) {
        self.id = id
        self.name = name
        self.isDirectory = isDirectory
        self.isSymlink = isSymlink
        self.size = size
        self.modified = modified
        self.permissions = permissions
    }
}

/// 单个目录的加载状态（UI 据此显示占位 / 错误 / 子项）
enum FileTreeLoadState: Equatable, Sendable {
    case idle
    case loading
    case loaded
    case failed(String)
}

/// 扁平化后的一行（供 LazyVStack 做虚拟化渲染）
struct FileTreeRow: Identifiable, Equatable, Sendable {
    let node: FileTreeNode
    let depth: Int
    let isExpanded: Bool
    let loadState: FileTreeLoadState

    var id: String { node.id }
}

/// 树形视图状态。全部为值语义，便于在测试中直接断言展开/折叠/去重逻辑。
struct FileTreeModel: Equatable, Sendable {

    /// 单目录最多折叠展示的子项条数（超过则截断并如实标注，不同于列表视图的全量）
    static let maxChildrenPerDirectory = 1500
    /// 整棵树缓存的节点总上限，超过后丢弃最深路径的子项缓存（防无限增长）
    static let maxCachedNodes = 12000

    private(set) var rootPath: String = ""
    private(set) var roots: [FileTreeNode] = []
    private(set) var children: [String: [FileTreeNode]] = [:]
    private(set) var states: [String: FileTreeLoadState] = [:]
    private(set) var expanded: Set<String> = []
    /// 被截断的目录（真实子项超过上限）
    private(set) var truncated: Set<String> = []

    init() {}

    // MARK: 查询

    func loadState(of path: String) -> FileTreeLoadState {
        states[path] ?? .idle
    }

    func isExpanded(_ path: String) -> Bool {
        expanded.contains(path)
    }

    func isTruncated(_ path: String) -> Bool {
        truncated.contains(path)
    }

    /// 已缓存的节点总数（含根层）
    var cachedNodeCount: Int {
        roots.count + children.values.reduce(0) { $0 + $1.count }
    }

    // MARK: 变更

    /// 切换根目录：清空全部子项与展开状态（不同目录之间不能串内容）
    mutating func reset(rootPath: String) {
        self.rootPath = rootPath
        roots = []
        children.removeAll()
        states.removeAll()
        expanded.removeAll()
        truncated.removeAll()
        states[rootPath] = .idle
    }

    /// 根层加载完成
    mutating func applyRoot(_ nodes: [FileTreeNode], limit: Int = FileTreeModel.maxChildrenPerDirectory) {
        let sorted = Self.sorted(nodes)
        roots = Array(sorted.prefix(limit))
        if nodes.count > limit { truncated.insert(rootPath) } else { truncated.remove(rootPath) }
        states[rootPath] = .loaded
    }

    /// 某目录子项加载完成
    mutating func applyChildren(_ nodes: [FileTreeNode],
                                for path: String,
                                limit: Int = FileTreeModel.maxChildrenPerDirectory) {
        let sorted = Self.sorted(nodes)
        children[path] = Array(sorted.prefix(limit))
        if nodes.count > limit { truncated.insert(path) } else { truncated.remove(path) }
        states[path] = .loaded
        trimIfNeeded()
    }

    mutating func beginLoading(_ path: String) {
        states[path] = .loading
    }

    mutating func fail(_ path: String, message: String) {
        states[path] = .failed(message)
        children[path] = nil
    }

    /// 展开/收起。返回 true 表示需要调用方去加载子项（首次展开且尚未加载）。
    mutating func toggle(_ path: String) -> Bool {
        if expanded.contains(path) {
            expanded.remove(path)
            return false
        }
        expanded.insert(path)
        switch loadState(of: path) {
        case .idle, .failed:
            return true
        case .loading, .loaded:
            return false
        }
    }

    mutating func collapse(_ path: String) {
        expanded.remove(path)
    }

    /// 目录内容变化后丢弃其子项缓存，下一次展开重新读取
    mutating func invalidate(_ path: String) {
        children[path] = nil
        if states[path] == .loaded { states[path] = .idle }
    }

    /// 折叠掉所有不在 ancestors 里的展开项（切根目录时保留祖先链）
    mutating func pruneExpansion(keeping ancestors: Set<String>) {
        expanded.formIntersection(ancestors)
    }

    // MARK: 扁平化

    /// 生成可见行：根层 + 每个已展开目录的子项（深度优先，保持排序）
    func visibleRows() -> [FileTreeRow] {
        var rows: [FileTreeRow] = []
        rows.reserveCapacity(min(cachedNodeCount, 2000))
        appendRows(nodes: roots, depth: 0, into: &rows)
        return rows
    }

    private func appendRows(nodes: [FileTreeNode], depth: Int, into rows: inout [FileTreeRow]) {
        for node in nodes {
            let open = node.isDirectory && expanded.contains(node.id)
            rows.append(FileTreeRow(node: node,
                                    depth: depth,
                                    isExpanded: open,
                                    loadState: node.isDirectory ? loadState(of: node.id) : .idle))
            guard open, let children = children[node.id], !children.isEmpty else { continue }
            appendRows(nodes: children, depth: depth + 1, into: &rows)
        }
    }

    // MARK: 内部

    /// 目录优先，其次按名称（与列表视图同一套 Finder 习惯）
    static func sorted(_ nodes: [FileTreeNode]) -> [FileTreeNode] {
        nodes.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// 节点总数超上限时，丢弃最深路径目录的子项缓存并收起它们（不丢展开标记的祖先）
    private mutating func trimIfNeeded() {
        guard cachedNodeCount > Self.maxCachedNodes else { return }
        let candidates = children.keys.sorted { $0.count > $1.count }
        for path in candidates {
            guard cachedNodeCount > Self.maxCachedNodes else { break }
            guard expanded.contains(path) == false else { continue }
            children[path] = nil
            states[path] = .idle
        }
    }
}
