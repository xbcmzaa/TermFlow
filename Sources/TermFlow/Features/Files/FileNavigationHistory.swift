import Foundation

// MARK: - 单栏导航历史（TF-FMTS P8-C1）
//
// 纯值类型：每栏各持一份（放在 Pane 的 @State，而不是会话/浏览器上），
// 这样两栏选同一台服务器时历史仍然完全独立。
// 只记录「已经成功的路径」；导航失败由调用方不调用 visit 即可，历史不受污染。

struct FileNavigationHistory: Equatable, Sendable {
    static let capacity = 100

    /// 历史路径（含当前）；索引指向当前位置
    private(set) var entries: [String] = []
    private(set) var index: Int = -1

    /// 当前展示的路径（历史为空时为 nil）
    var current: String? {
        guard index >= 0, index < entries.count else { return nil }
        return entries[index]
    }

    var canGoBack: Bool { index > 0 }
    var canGoForward: Bool { index + 1 < entries.count }

    /// 后退/前进的目标路径；不可移动时返回 nil
    func backTarget() -> String? {
        guard canGoBack else { return nil }
        return entries[index - 1]
    }

    func forwardTarget() -> String? {
        guard canGoForward else { return nil }
        return entries[index + 1]
    }

    /// 记录一次成功导航。
    /// - 刷新（与当前相同）不入栈
    /// - 路径已在历史中：**回放**（移动索引，保留前进分支）——后退/前进/
    ///   面包屑跳回历史位置都走这条，不产生重复记录
    /// - 全新路径：清除前进分支后追加（标准导航语义）
    /// - 上限 `capacity`，超出时丢弃最旧记录
    mutating func visit(_ path: String) {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !path.isEmpty else { return }
        if current == path { return }

        if let existing = entries.firstIndex(of: path) {
            index = existing
            return
        }

        if index + 1 < entries.count {
            entries.removeSubrange((index + 1)...)
        }
        entries.append(path)
        index = entries.count - 1

        if entries.count > Self.capacity {
            let overflow = entries.count - Self.capacity
            entries.removeFirst(overflow)
            index -= overflow
        }
    }

    /// 清空（目录切换语义之外的场景，如会话关闭后重置）
    mutating func reset() {
        entries.removeAll()
        index = -1
    }
}

// MARK: - 面包屑路径分解（P8-C1 §3.3）

enum FileBreadcrumb {

    struct Component: Equatable, Sendable {
        /// 展示文字（根目录显示 "/"）
        let title: String
        /// 点击后应进入的完整路径
        let path: String
    }

    /// 按层级分解路径。本地与远程统一按 `/` 处理（远程即 POSIX 路径）。
    /// 空路径 / 仅空白 → 空（调用方回退到整段展示）。
    static func components(of path: String) -> [Component] {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/") else { return [] }
        var result: [Component] = [Component(title: "/", path: "/")]
        var prefix = ""
        let parts = trimmed.dropFirst().split(separator: "/", omittingEmptySubsequences: true)
        for part in parts {
            prefix += "/" + part
            result.append(Component(title: String(part), path: prefix))
        }
        return result
    }

    /// 折叠策略：层级过多时保留根 + 末尾 `tailCount` 层，中间折叠为一项。
    /// 返回值中 `collapsed` 项携带被折叠层级的完整列表（供下拉菜单展示）。
    enum Segment: Equatable, Sendable {
        case component(Component)
        /// 被折叠的中间层级（点击下拉里选择具体层）
        case collapsed([Component])
    }

    static func segments(of path: String, maxVisible: Int = 6) -> [Segment] {
        let components = components(of: path)
        guard components.count > maxVisible else {
            return components.map { .component($0) }
        }
        let head = [components[0]]
        let tail = Array(components.suffix(maxVisible - 1))
        let middle = Array(components[1..<(components.count - (maxVisible - 1))])
        var result: [Segment] = head.map { .component($0) }
        result.append(.collapsed(middle))
        result.append(contentsOf: tail.map { .component($0) })
        return result
    }
}
