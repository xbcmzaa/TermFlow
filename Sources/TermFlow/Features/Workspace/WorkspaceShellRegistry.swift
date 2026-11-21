import Foundation
import os

// MARK: - Workspace Shell Registry（TF-WORKSPACE-MULTISESSION Phase 2）
//
// 职责边界（任务书 §2.3）：
// - 负责：ShellID 身份索引、SessionID 归属、Workspace 占用关系、展示顺序、可用性查询。
// - 不负责：创建 SSH 连接 / PTY、持有 Shell 唯一强引用、管理 Shell 生命周期、断开 Shell。
//   Shell 的真实所有权继续沿用 AppState.openTabs / TerminalSession.panes 体系；
//   Registry 只做**弱引用索引**（`weak var shell`），Registry 消失不影响 Shell 存活。
//
// 独占原则（任务书 §2.4）：
// - 同一 Shell 同一时间最多被一个 Workspace 占用（`acquire` 幂等：同 Workspace 重复
//   acquire 返回 true；跨 Workspace 冲突返回 false）。
// - Shell 关闭 / Session 关闭 / Workspace 关闭 → 占用关系由 sync / release 清理。
//
// 与 View 的关系：
// - 「View 绑定 Shell」由 SSHWorkspaceLayout（B 层）表达；Registry 的占用是
//   Workspace 级的粗粒度约束（同一 Shell 不能同时出现在两个 Workspace 的画布上），
//   同一 Workspace 内「一个 Shell 最多一个 View」由布局去重保证。

@MainActor
final class WorkspaceShellRegistry: ObservableObject {

    static let log = Logger(subsystem: "com.termflow.mac", category: "workspace-shell-registry")

    /// Shell 索引项（弱引用持有 Shell，不延长生命周期）
    @MainActor
    struct Entry {
        weak var shell: TerminalSession?
        /// 归属 SSH Session（主会话 `TerminalSession.id`），只用于归属与展示
        let sessionID: UUID
        /// 服务器显示名（分组标题快照；sync 时刷新）
        var sessionName: String
        /// 会话内序号（1 基；仅展示，`shell1` / `shell2`）
        var shellIndex: Int
        /// 当前占用的 Workspace（nil = 空闲）
        var workspaceID: UUID?

        /// 终态失效（failed / closed）：不应再出现在选择器与广播目标里
        var isTerminallyDead: Bool {
            guard let phase = shell?.phase else { return true }
            if case .failed = phase { return true }
            return phase == .closed
        }
    }

    /// 索引变更外发（AppState 接线后转发 objectWillChange，驱动选择器/面板刷新）
    var onMutate: (() -> Void)?

    /// ShellID → 索引项
    private var entries: [UUID: Entry] = [:]
    /// 稳定展示顺序：一级标签顺序 ×（主会话、pane1…）
    private var order: [UUID] = []

    // MARK: 同步（唯一写入口；不新建、不断开，只刷新索引）

    /// 从终端 Session 列表聚合全部 Shell（主会话在前）。
    /// 已消失的 Shell（标签关闭 / pane 关闭）条目被移除；存活条目保留占用关系。
    func sync(from sessions: [TerminalSession]) {
        var nextEntries: [UUID: Entry] = [:]
        var nextOrder: [UUID] = []
        for session in sessions {
            let shells = [session] + session.panes
            let name = session.config.displayName
            for (index, shell) in shells.enumerated() {
                let previous = entries[shell.id]
                nextEntries[shell.id] = Entry(
                    shell: shell,
                    sessionID: session.id,
                    sessionName: name,
                    shellIndex: index + 1,
                    workspaceID: previous?.workspaceID
                )
                nextOrder.append(shell.id)
            }
        }
        let changed = nextOrder != order
            || nextEntries.count != entries.count
            || nextEntries.contains { key, new in
                guard let oldEntry = self.entries[key] else { return true }
                return oldEntry.sessionName != new.sessionName || oldEntry.shellIndex != new.shellIndex
            }
        entries = nextEntries
        order = nextOrder
        if changed {
            onMutate?()
        }
    }

    // MARK: 查询

    var count: Int { entries.count }

    /// 稳定顺序的全部 Shell 身份
    var shellIDs: [UUID] { order }

    func shell(_ id: UUID) -> TerminalSession? { entries[id]?.shell }

    func entry(_ id: UUID) -> Entry? { entries[id] }

    /// Shell 归属的 SSH Session 身份
    func sessionID(of shellID: UUID) -> UUID? { entries[shellID]?.sessionID }

    /// 某 Session 名下的全部 ShellID（稳定顺序）
    func shellIDs(inSession sessionID: UUID) -> [UUID] {
        order.filter { entries[$0]?.sessionID == sessionID }
    }

    /// 某 Session 的展示名（选择器分组标题）
    func sessionName(of sessionID: UUID) -> String? {
        order.lazy.compactMap { self.entries[$0] }
            .first { $0.sessionID == sessionID }?.sessionName
    }

    // MARK: 可用性（§3.2 选择器数据源）

    /// 某 Workspace 可用的 Shell：空闲（未被任何 Workspace 占用）或已被本 Workspace 占用。
    /// 终态失效（failed/closed）的 Shell 不算可用。
    func availableShellIDs(for workspaceID: UUID) -> [UUID] {
        order.filter { id in
            guard let entry = entries[id] else { return false }
            if entry.isTerminallyDead { return false }
            return entry.workspaceID == nil || entry.workspaceID == workspaceID
        }
    }

    /// Shell 是否被**其他** Workspace 占用（选择器显示不可选的依据）
    func isOccupiedByOther(_ shellID: UUID, workspaceID: UUID) -> Bool {
        guard let entry = entries[shellID] else { return false }
        if let holder = entry.workspaceID { return holder != workspaceID }
        return false
    }

    /// Shell 当前是否被本 Workspace 的某个 View 绑定之外的场景占用（诊断用）
    func workspaceID(occupying shellID: UUID) -> UUID? { entries[shellID]?.workspaceID }

    // MARK: 占用（Workspace 独占原则）

    /// Workspace 占用 Shell。已被其他 Workspace 占用时返回 false（不允许跨 Workspace 抢占）。
    @discardableResult
    func acquire(_ shellID: UUID, by workspaceID: UUID) -> Bool {
        guard var entry = entries[shellID] else { return false }
        if let holder = entry.workspaceID, holder != workspaceID {
            Self.log.notice("Shell \(shellID.uuidString.prefix(8), privacy: .public) 已被 Workspace \(holder.uuidString.prefix(8), privacy: .public) 占用，拒绝 \(workspaceID.uuidString.prefix(8), privacy: .public) 的占用请求")
            return false
        }
        if entry.workspaceID == workspaceID { return true }   // 幂等
        entry.workspaceID = workspaceID
        entries[shellID] = entry
        onMutate?()
        return true
    }

    /// Workspace 释放 Shell（关闭 View / 解绑时调用；幂等）
    func release(_ shellID: UUID, from workspaceID: UUID) {
        guard var entry = entries[shellID], entry.workspaceID == workspaceID else { return }
        entry.workspaceID = nil
        entries[shellID] = entry
        onMutate?()
    }

    /// Workspace 关闭：释放其占用的全部 Shell
    func releaseWorkspace(_ workspaceID: UUID) {
        var released = 0
        for (id, var entry) in entries where entry.workspaceID == workspaceID {
            entry.workspaceID = nil
            entries[id] = entry
            released += 1
        }
        if released > 0 {
            Self.log.notice("Workspace \(workspaceID.uuidString.prefix(8), privacy: .public) 关闭，释放 \(released, privacy: .public) 个 Shell 占用")
            onMutate?()
        }
    }

    /// Session 关闭：清理其所属 Shell 的索引与占用（不 disconnect——生命周期归 AppState）
    func releaseSession(_ sessionID: UUID) {
        let victims = order.filter { entries[$0]?.sessionID == sessionID }
        guard !victims.isEmpty else { return }
        for id in victims {
            entries.removeValue(forKey: id)
            order.removeAll { $0 == id }
        }
        Self.log.notice("Session \(sessionID.uuidString.prefix(8), privacy: .public) 关闭，清理 \(victims.count, privacy: .public) 个 Shell 索引")
        onMutate?()
    }

    // MARK: 诊断

    /// 弱引用已失效（Shell 对象已释放）的条目数（测试/诊断）
    var staleEntryCount: Int {
        entries.values.filter { $0.shell == nil }.count
    }

    /// 清理弱引用失效的条目（sync 也会顺带清理；这里供测试显式触发）
    func pruneStale() {
        let dead = entries.filter { $0.value.shell == nil }.map(\.key)
        guard !dead.isEmpty else { return }
        for id in dead {
            entries.removeValue(forKey: id)
            order.removeAll { $0 == id }
        }
        onMutate?()
    }

    /// Shell 的展示名（`shell2 · vim foo.txt`；分组标题同名的 OSC 标题不重复展示）
    func displayName(of shellID: UUID) -> String? {
        guard let entry = entries[shellID] else { return nil }
        let base = "shell\(entry.shellIndex)"
        let oscTitle = entry.shell?.title
        guard let title = oscTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !title.isEmpty, title != entry.sessionName else { return base }
        return "\(base) · \(title)"
    }
}
