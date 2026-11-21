import Foundation
import Combine

// MARK: - 文件工作区注册表（P8-G）
//
// 为什么需要它：传输中心是全局 Popover（从左栏导航打开），而"当前工作区"是某个
// 双栏窗口实例。窗口必须主动登记自己，传输中心才知道"当前"指的是哪一个。
//
// 约束：
//  1. 只保存**当前活跃窗口**的身份，不存任务、不存历史；
//  2. 标识是窗口实例 UUID，跨启动不复用——重启后的旧任务因此自然落入"未分类"，
//     不会因为路径相同被错误归入某个新窗口；
//  3. 窗口关闭即注销，不留悬空身份。

@MainActor
final class TransferWorkspaceRegistry: ObservableObject {

    static let shared = TransferWorkspaceRegistry()

    struct Entry: Identifiable, Equatable {
        let id: String
        var label: String
        /// 两栏当前指向的连接（本机侧为 nil）
        var leftConnectionID: UUID?
        var rightConnectionID: UUID?
        var updatedAt: Date

        var connectionIDs: [UUID] {
            [leftConnectionID, rightConnectionID].compactMap { $0 }
        }
    }

    /// 打开中的文件工作区，按「最近活跃」排序（第一个即 current）。
    ///
    /// 为什么不是单个 current：用户同时开两个双栏窗口时，关掉其中一个后
    /// 传输中心不能突然说「没有打开的工作区」——另一个还开着。
    @Published private(set) var open: [Entry]

    /// 最近活跃的文件工作区（nil = 当前没有打开双栏窗口）
    var current: Entry? { open.first }

    init(current: Entry? = nil) {
        self.open = current.map { [$0] } ?? []
    }

    /// 窗口出现 / 切换关注时登记（同 id 重复登记只前移，不重复插入）
    func activate(_ entry: Entry) {
        open.removeAll { $0.id == entry.id }
        open.insert(entry, at: 0)
    }

    /// 便捷形式
    func activate(workspaceID: String, label: String) {
        activate(Entry(id: workspaceID, label: label,
                       leftConnectionID: nil, rightConnectionID: nil,
                       updatedAt: Date()))
    }

    /// 同一窗口在两栏切换服务器后刷新连接身份（不改变工作区标识）
    func updateConnections(workspaceID: String, label: String,
                           left: UUID?, right: UUID?) {
        if let index = open.firstIndex(where: { $0.id == workspaceID }) {
            open[index].label = label
            open[index].leftConnectionID = left
            open[index].rightConnectionID = right
            open[index].updatedAt = Date()
            return
        }
        open.insert(Entry(id: workspaceID, label: label,
                          leftConnectionID: left, rightConnectionID: right,
                          updatedAt: Date()), at: 0)
    }

    /// 窗口关闭：只移除自己；current 自动落到下一个仍打开的窗口
    func deactivate(workspaceID: String) {
        open.removeAll { $0.id == workspaceID }
    }
}
