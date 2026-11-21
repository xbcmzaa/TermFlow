import Foundation

/// 文件列表多选模型（TF-FMTS Phase 6-B）
///
/// 纯值类型、不含 UI 依赖：Command 切换、Shift 区间、全选/清空、列表刷新后剪枝。
/// 把「选中语义」从 SwiftUI 视图里抽出来，才能在没有窗口的环境下验证行为
/// （尤其是 Shift 区间的锚点规则与列表刷新后的失效清理）。
/// 点击修饰键（OptionSet 不能放在泛型类型里：泛型类型不支持静态存储属性）
struct FileListClickModifiers: OptionSet, Hashable {
    let rawValue: Int
    static let command = FileListClickModifiers(rawValue: 1 << 0)
    static let shift = FileListClickModifiers(rawValue: 1 << 1)
}

struct FileListSelection<ID: Hashable>: Equatable {

    private(set) var selected: Set<ID> = []
    /// Shift 区间的锚点（最近一次「无 Shift」点击的条目）
    private(set) var anchor: ID?

    var isEmpty: Bool { selected.isEmpty }
    var count: Int { selected.count }

    func contains(_ id: ID) -> Bool { selected.contains(id) }

    /// 单条目点击。
    /// - 无修饰键：选中该条并重置锚点
    /// - Command：切换该条（保留其他），并把锚点移到该条
    /// - Shift：以锚点为起点按 `order` 做区间选择（锚点缺失时退化为单选）
    /// - Command+Shift：区间并入现有选择（Finder 行为）
    mutating func click(_ id: ID, in order: [ID], modifiers: FileListClickModifiers) {
        guard order.contains(id) else { return }

        if modifiers.contains(.shift) {
            let start = anchor.flatMap { order.firstIndex(of: $0) } ?? order.firstIndex(of: id)
            guard let start, let end = order.firstIndex(of: id) else { return }
            let range = start <= end ? start...end : end...start
            let slice = Set(order[range])
            if modifiers.contains(.command) {
                selected.formUnion(slice)
            } else {
                selected = slice
            }
            return
        }

        if modifiers.contains(.command) {
            if selected.contains(id) {
                selected.remove(id)
            } else {
                selected.insert(id)
            }
            anchor = id
            return
        }

        selected = [id]
        anchor = id
    }

    mutating func selectAll(_ order: [ID]) {
        selected = Set(order)
        if anchor == nil { anchor = order.first }
    }

    mutating func clear() {
        selected.removeAll()
        anchor = nil
    }

    /// 目录刷新后调用：移除已不存在的条目，避免对幽灵路径下发操作
    mutating func prune(to order: [ID]) {
        let alive = Set(order)
        selected.formIntersection(alive)
        if let anchor, !alive.contains(anchor) {
            self.anchor = nil
        }
    }

    /// 按列表顺序返回选中项（顺序稳定，便于批量入队与结果对照）
    func ordered(in order: [ID]) -> [ID] {
        order.filter { selected.contains($0) }
    }

    /// 键盘 ↑/↓ 移动选择（P8-C2）。
    /// - 普通移动：单选移动到相邻条目（越界停在首/尾）
    /// - Shift 扩展：从锚点到目标位置的区间并入选择（锚点不变）
    /// - 列表为空或目标不存在时不动，返回值表示是否发生移动
    @discardableResult
    mutating func keyboardMove(_ offset: Int, in order: [ID], extend: Bool) -> Bool {
        guard !order.isEmpty else { return false }

        if extend, let anchor, let anchorIndex = order.firstIndex(of: anchor) {
            // Shift 扩展：以当前可见的最后一个选中项为起点继续延伸
            let currentEnd = ordered(in: order).last.flatMap { order.firstIndex(of: $0) } ?? anchorIndex
            let next = max(0, min(order.count - 1, currentEnd + offset))
            let range = min(anchorIndex, next)...max(anchorIndex, next)
            selected = Set(order[range])
            return true
        }

        // 普通移动：起点为当前选中项位置，无选择时从列表端点开始
        let startIndex: Int
        if let last = ordered(in: order).last, let idx = order.firstIndex(of: last) {
            startIndex = idx
        } else if offset < 0 {
            startIndex = order.count   // ↑ 从末尾进入 → 选中最后一项
        } else {
            startIndex = -1            // ↓ 从顶部进入 → 选中第一项
        }
        let next = max(0, min(order.count - 1, startIndex + offset))
        let target = order[next]
        selected = [target]
        anchor = target
        return true
    }
}
