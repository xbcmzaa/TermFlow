import Foundation
import os

// MARK: - 广播输入管理器（TF-WORKSPACE-MULTISESSION Phase 4）
//
// 从 AppState 抽取的广播状态机（TF-BROADCAST-MULTISHELL 的载体搬家，不是第二套广播系统）：
// - 目标身份仍是 ShellID（`BroadcastTargetSet`）。
// - 分发计划仍是纯函数 `BroadcastDispatch.plan`。
// - 输入入口仍是 SwiftTerm 委托 `send(source:data:)` → AppState.broadcast 转发。
//
// Workspace 化路径：Manager 本身不绑定 Workspace——**每个 Workspace 持有自己的
// Manager 实例**（Phase 5 落地），`shellsProvider` 闭包由宿主注入：
// - App 级单 Workspace：provider = 全部 openTabs 的 Shell（现状语义）；
// - 多 Workspace：provider = 本 Workspace Shell Registry 可用 Shell。
//
// 注意：仅把逻辑抽成 Manager 不等于多窗口隔离——只有每个 Workspace 确实持有
// 独立实例、且目标集合只含本 Workspace 的 Shell，才算完成。

@MainActor
final class BroadcastManager: ObservableObject {

    static let log = Logger(subsystem: "com.termflow.mac", category: "broadcast")

    /// Shell 枚举数据源（宿主注入；返回当前可参与广播的 Shell 快照 + 会话对象）
    var shellsProvider: (() -> [(shell: BroadcastShell, session: TerminalSession)])?
    /// 状态变更外发（宿主转发 objectWillChange，驱动开关/面板/提示刷新）
    var onMutate: (() -> Void)?

    /// 广播模式开关：开启时键盘输入同步到「明确选中的 Shell 集合」
    @Published var isEnabled = false {
        didSet {
            guard isEnabled != oldValue else { return }
            // 首次开启（或此前从未选过目标）：默认选中当前全部已连接 Shell，
            // 保持 v0.11.0「一开就同步到其他终端」的手感。此后新建 Shell 不再自动加入。
            if isEnabled { seedIfNeeded() }
        }
    }
    /// 广播目标集合（Shell 身份 = TerminalSession.id；不含任何布局/View 下标）
    @Published private(set) var targets = BroadcastTargetSet()
    /// 广播开启失败 / 自动关闭的提示（由工作区弹窗展示，避免静默失败）
    @Published var notice: String?

    init(isEnabled: Bool = false, targets: BroadcastTargetSet = BroadcastTargetSet()) {
        self.isEnabled = isEnabled
        self.targets = targets
    }

    // MARK: 派生状态

    /// 已连接的 SSH Shell 数（含各标签分屏 pane）——开启广播至少需要 2 个
    var connectedShellCount: Int {
        records().reduce(0) { partial, record in
            partial + (record.shell.isConnected ? 1 : 0)
        }
    }

    /// 广播目标数量（UI 展示用；含当前断开但仍被选中的 Shell）
    var targetCount: Int { targets.count }

    /// 广播目标中当前真正能收到输入的 Shell 数
    var liveTargetCount: Int {
        shells.filter { targets.contains($0.id) && $0.isConnected }.count
    }

    /// 当前全部 SSH Shell 的只读快照（顺序 = 标签顺序 ×（主会话、pane1…））
    var shells: [BroadcastShell] { records().map(\.shell) }

    /// 全部 Shell 按会话分组（目标面板直接渲染；顺序随标签顺序稳定）
    var shellGroups: [(sessionID: UUID, sessionName: String, shells: [BroadcastShell])] {
        var order: [UUID] = []
        var names: [UUID: String] = [:]
        var grouped: [UUID: [BroadcastShell]] = [:]
        for shell in shells {
            if grouped[shell.sessionID] == nil {
                order.append(shell.sessionID)
                names[shell.sessionID] = shell.sessionName
            }
            grouped[shell.sessionID, default: []].append(shell)
        }
        return order.map { (sessionID: $0, sessionName: names[$0] ?? "", shells: grouped[$0] ?? []) }
    }

    // MARK: 目标操作

    func isTarget(_ shellID: UUID) -> Bool { targets.contains(shellID) }

    /// 加入 / 移出广播目标（单点操作；不改变开关状态）
    func setTarget(_ shellID: UUID, isOn: Bool) {
        if isOn { targets.insert(shellID) } else { targets.remove(shellID) }
        onMutate?()
    }

    func toggleTarget(_ shellID: UUID) {
        setTarget(shellID, isOn: !targets.contains(shellID))
    }

    /// 全选当前可接收范围（仅已连接 Shell：未连接的选了也收不到，只会制造假象）
    func selectAll() {
        let ids = shells.filter(\.isConnected).map(\.id)
        targets = BroadcastTargetSet(ids)
        onMutate?()
    }

    /// 取消全选（开关保持用户原状态；不会有任何 Shell 收到广播输入）
    func clearAll() {
        targets.removeAll()
        onMutate?()
    }

    /// Shell 被移出当前工作区布局但仍存活（「移除视图」）：
    /// 不能再静默接收本工作区的广播，从目标集合移除。
    func noteShellsLeftWorkspace(_ shellIDs: [UUID]) {
        guard !shellIDs.isEmpty else { return }
        for id in shellIDs { targets.remove(id) }
        reconcile(reason: "shell-left-workspace")
    }

    // MARK: 开关

    /// 广播输入开关（带连接数校验）：不足 2 个已连接 Shell 时给出提示且不开启
    func toggleBroadcastInput() {
        if isEnabled {
            isEnabled = false
            return
        }
        let count = connectedShellCount
        guard count > 1 else {
            notice = "广播输入至少需要 2 个已连接的 SSH 终端（当前 \(count) 个）"
            return
        }
        isEnabled = true
        // 目标为空（从未选过 / 全部被清理）：给一个可用起点，并在面板里明示数量
        if targets.isEmpty { seedIfNeeded() }
    }

    // MARK: 分发

    /// 把输入字节分发到「已选目标」，排除本次输入来源 Shell（避免重复写入）。
    ///
    /// 语义边界：
    /// - 只在广播开启时分发；关闭时输入只走焦点 Shell 的正常通道。
    /// - 每个目标独立判定（缺失 / 未连接只跳过自己），单个目标失效不影响其他目标。
    /// - 同一份 `[UInt8]` 原样投递，不拆分、不截断；同一 Shell 一次事件最多收一次。
    /// - 分发失败原因写 `broadcast` 日志（Console.app 可查），不静默吞掉。
    /// - Returns: 实际投递的 Shell 数（测试与诊断用）
    @discardableResult
    func dispatch(_ data: [UInt8], excluding source: UUID?) -> Int {
        guard isEnabled, !data.isEmpty else { return 0 }
        let shellRecords = records()
        let plan = BroadcastDispatch.plan(selected: targets.shellIDs,
                                          source: source,
                                          shells: shellRecords.map(\.shell))
        // ShellID → record 字典一次建立（TF-CODE-QUALITY Phase 6）：
        // 消除逐目标 first(where:) 线性查找——32 目标时 O(n²) → O(n)。
        // Registry 独占语义下 ShellID 理论不重复；防御性去重保持首条。
        let recordByID = Dictionary(shellRecords.map { ($0.shell.id, $0) },
                                    uniquingKeysWith: { first, _ in first })
        var delivered = 0
        for id in plan.delivered {
            guard let record = recordByID[id] else { continue }
            record.session.send(data)
            delivered += 1
        }
        if !plan.skipped.isEmpty {
            let detail = plan.skipped
                .map { "\($0.key.uuidString.prefix(8))=\($0.value.rawValue)" }
                .sorted()
                .joined(separator: ",")
            Self.log.debug("broadcast: delivered=\(delivered, privacy: .public) skipped=[\(detail, privacy: .public)]")
        }
        return delivered
    }

    // MARK: 生命周期收敛

    /// Workspace 注销（窗口关闭）：清空全部广播状态并断开 Shell 枚举源。
    /// 目的：即使宿主视图被系统延迟释放，已关闭 Workspace 的 Manager 也不会
    /// 保留目标集合 / 开关 / 对 Shell 的引用，更不可能继续分发输入。
    func detachWorkspace() {
        isEnabled = false
        targets.removeAll()
        notice = nil
        shellsProvider = nil
        onMutate = nil
    }

    /// 清理已不存在 / 已移出工作区的目标；目标全失效则自动退出广播。
    ///
    /// 只在**生命周期事件**（关闭、移出视图、相位变化）触发，不在每次按键时触发，
    /// 避免重连瞬间把广播关掉。`idle`（工作区恢复的占位会话）不算失效——
    /// 它还没连过，用户随时可以点连接。
    func reconcile(reason: String = "lifecycle") {
        let shellRecords = records()
        let liveIDs = Set(shellRecords.map(\.shell.id))
        let pruned = targets.retain(liveIDs)
        if pruned, !targets.isEmpty {
            Self.log.debug("broadcast: pruned targets (\(reason, privacy: .public))")
        }
        guard isEnabled else { return }
        guard !targets.isEmpty else {
            isEnabled = false
            notice = "广播目标已全部失效（关闭或移出视图），广播输入已自动关闭"
            return
        }
        let selected = shellRecords.filter { targets.contains($0.shell.id) }.map(\.shell)
        if !selected.isEmpty, selected.allSatisfy(\.isTerminallyDead) {
            isEnabled = false
            notice = "广播目标的连接均已断开，广播输入已自动关闭"
        }
    }

    /// 相位变化后的轻量收敛（广播关闭时零成本返回）
    func reconcileAfterPhaseChange() {
        guard isEnabled else { return }
        reconcile(reason: "phase")
    }

    // MARK: 内部

    /// Shell 身份 → 会话对象 + 归属元数据（一次遍历，避免 UI 与分发各建一套索引）
    private func records() -> [(shell: BroadcastShell, session: TerminalSession)] {
        shellsProvider?() ?? []
    }

    /// 首次开启时给一份可用默认：全部已连接 Shell（含焦点；焦点输入走自身通道，
    /// 分发时按 source 去重）。只在集合为空时补，不会覆盖用户已有选择。
    private func seedIfNeeded() {
        guard targets.isEmpty else { return }
        let ids = shells.filter(\.isConnected).map(\.id)
        guard !ids.isEmpty else { return }
        targets = BroadcastTargetSet(ids)
    }
}
