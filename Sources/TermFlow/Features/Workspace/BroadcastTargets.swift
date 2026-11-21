import Foundation

// MARK: - 广播目标模型（TF-BROADCAST-MULTISHELL）
//
// 设计边界（任务书 §4）：
// - 广播的接收单位是 **Shell**，身份 = `TerminalSession.id`（稳定、唯一、跨布局不变）。
// - `sessionID` 只用于**归属与展示**：同一 SSH 会话下的多个 Shell 可以被分别选中，
//   不同 SSH 会话下的 Shell 也可以混在同一个集合里。
// - 布局槽位（slot）/ 分屏序号只作用于当前展示，**不进模型**——重排、切模式、
//   拖分割线都不会改变目标身份。
// - 集合只保存 UUID，不持有 TerminalSession / PTY / NSView：不会延长 Shell 生命周期，
//   也不会因为「目标还在集合里」而阻止连接释放。
//
// 与既有实现的关系：这是对 v0.11.0 广播能力的**收敛**（把「所有已连接终端」换成
// 「明确选中的 Shell」），不是第二套广播系统——开关仍是 `AppState.broadcastEnabled`，
// 输入入口仍是 SwiftTerm 委托 `send(source:data:)`。

/// 广播目标集合：只存 Shell 身份（`TerminalSession.id`）。
///
/// 刻意做成值类型：AppState 持有一份，测试/多实例天然隔离；
/// 集合本身不排序（`orderedIDs` 只用于稳定遍历，避免字典序抖动导致的分发顺序变化）。
struct BroadcastTargetSet: Equatable, Sendable {

    private(set) var shellIDs: Set<UUID>

    init() { shellIDs = [] }

    init<S: Sequence>(_ ids: S) where S.Element == UUID {
        shellIDs = Set(ids)
    }

    var isEmpty: Bool { shellIDs.isEmpty }
    var count: Int { shellIDs.count }

    func contains(_ shellID: UUID) -> Bool { shellIDs.contains(shellID) }

    mutating func insert(_ shellID: UUID) { shellIDs.insert(shellID) }

    mutating func remove(_ shellID: UUID) { shellIDs.remove(shellID) }

    mutating func toggle(_ shellID: UUID) {
        if shellIDs.contains(shellID) { shellIDs.remove(shellID) } else { shellIDs.insert(shellID) }
    }

    mutating func formUnion<S: Sequence>(_ ids: S) where S.Element == UUID {
        shellIDs.formUnion(ids)
    }

    mutating func removeAll() { shellIDs.removeAll() }

    /// 只保留仍然有效的 Shell（关闭 / 移出工作区后必须清理）。
    /// - Returns: 是否发生了裁剪
    @discardableResult
    mutating func retain(_ valid: Set<UUID>) -> Bool {
        let before = shellIDs.count
        shellIDs.formIntersection(valid)
        return shellIDs.count != before
    }

    /// 稳定遍历顺序（UUID 字典序）：让分发日志与测试断言可复现。
    var orderedIDs: [UUID] {
        shellIDs.sorted { $0.uuidString < $1.uuidString }
    }
}

/// 一个可参与广播的 Shell 的只读快照（UI 与分发决策共用，不持有会话对象）。
struct BroadcastShell: Identifiable, Equatable, Sendable {
    /// Shell 稳定身份（= `TerminalSession.id`）
    let id: UUID
    /// 归属 SSH 会话（= 主会话 `TerminalSession.id`），只用于分组展示
    let sessionID: UUID
    /// 服务器显示名（分组标题）
    let sessionName: String
    /// 会话内序号（1 基）：**仅展示**，不参与身份判断
    let shellIndex: Int
    /// 远端 OSC 标题（可为空）
    let oscTitle: String?
    let isConnected: Bool
    /// 终态失效（失败 / 已关闭）：只有这类才触发「目标全失效 → 自动退出广播」
    let isTerminallyDead: Bool

    /// 展示名：`shell2` / `shell2 · vim foo.txt`
    ///
    /// 与所在分组标题（服务器名）相同的 OSC 标题不再重复展示——面板里每行都在
    /// 会话分组标题之下，重复一次只会让名字变长被截断。
    var displayName: String {
        let base = "shell\(shellIndex)"
        guard let title = oscTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty,
              title != sessionName else { return base }
        return "\(base) · \(title)"
    }
}

/// 一次输入事件的投递计划（纯函数，可单测，不做任何 IO）。
///
/// 三条硬约束（任务书 §6）：
/// 1. 同一 Shell 在一次事件里最多收到一次（集合去重 + 源 Shell 排除）；
/// 2. 某个目标失效不影响其他目标（逐个判定，不整体放弃）；
/// 3. 每个目标的字节完全相同（同一份 `[UInt8]`，不拆分、不截断）。
enum BroadcastDispatch {

    enum SkipReason: String, Sendable {
        /// 目标就是本次输入来源（键盘所在 Shell），已由正常通道写入，避免重复
        case inputSource = "input-source"
        /// Shell 已不存在（关闭 / 标签移除后残留）
        case missing
        /// Shell 存在但当前不是 connected（重连中 / 未连接）
        case disconnected
    }

    struct Plan: Equatable, Sendable {
        var delivered: [UUID] = []
        var skipped: [UUID: SkipReason] = [:]

        var isEmpty: Bool { delivered.isEmpty }
    }

    static func plan(selected: Set<UUID>,
                     source: UUID?,
                     shells: [BroadcastShell]) -> Plan {
        var index: [UUID: BroadcastShell] = [:]
        index.reserveCapacity(shells.count)
        for shell in shells { index[shell.id] = shell }

        var plan = Plan()
        // 稳定顺序：UUID 字典序（集合本身无序，避免分发顺序随机）
        for id in selected.sorted(by: { $0.uuidString < $1.uuidString }) {
            if id == source {
                plan.skipped[id] = .inputSource
                continue
            }
            guard let shell = index[id] else {
                plan.skipped[id] = .missing
                continue
            }
            guard shell.isConnected else {
                plan.skipped[id] = .disconnected
                continue
            }
            plan.delivered.append(id)
        }
        return plan
    }
}
