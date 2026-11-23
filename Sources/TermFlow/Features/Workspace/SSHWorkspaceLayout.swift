import Foundation
import CoreGraphics

// MARK: - 工作区多视图布局（TF-WORKSPACE-MULTISESSION；前身为 TF-SSH-MULTIVIEW）
//
// 设计边界（v2：ViewID 身份模型）：
// - 布局由有序的 `WorkspaceView` 组成：**View 是布局里的位置身份（ViewID 稳定），
//   Shell 是被绑定的内容身份（ShellID 稳定）**——两者独立：
//   · 关闭 View（removing）只删 View，Shell 继续运行；
//   · 关闭 Shell（removingShells）删除所有绑定它的 View；
//   · 替换绑定（assigning）不动 View 身份；
//   · 交换 View（swapping）只动位置，不动 Shell。
// - 一个 Shell 同一时间最多被一个 View 绑定（`normalized` 去重保证）。
// - View 允许暂时为空（shellID == nil）：渲染为「添加 Shell」占位。
// - 布局不持有 TerminalSession / PTY 等运行时对象；Shell 是否存活由调用方传入
//   `liveShells` 集合判定，失效绑定会被置空（View 保留）。
// - 布局可引用不同 SSH Session 的 Shell；SessionID 只在展示层使用，不进布局。
//
// 版本：`version = 2`（v1 的 slots 下标模型永不读取，未知版本回退默认单视图）。

/// 工作区显示模式
enum SSHWorkspacePaneMode: String, Codable, CaseIterable, Sendable {
    /// 单视图：只显示焦点 View（保持原有单 Shell 体验）
    case single
    /// 左右分屏：两个 View 并排
    case splitHorizontal
    /// 上下分屏：两个 View 上下
    case splitVertical
    /// 网格：3 个以上 View 的自适应排布（最多 9 格）
    case grid

    var label: String {
        switch self {
        case .single: return "单视图"
        case .splitHorizontal: return "左右分屏"
        case .splitVertical: return "上下分屏"
        case .grid: return "网格视图"
        }
    }

    var symbol: String {
        switch self {
        case .single: return "rectangle"
        case .splitHorizontal: return "rectangle.split.2x1"
        case .splitVertical: return "rectangle.split.1x2"
        case .grid: return "square.grid.2x2"
        }
    }
}

/// 布局中的一个视图位置：ViewID 稳定，可暂不绑定 Shell。
struct WorkspaceView: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var shellID: UUID?

    init(id: UUID = UUID(), shellID: UUID? = nil) {
        self.id = id
        self.shellID = shellID
    }
}

/// 一个 Workspace 的多视图布局快照
struct SSHWorkspaceLayout: Codable, Equatable, Sendable {

    static let currentVersion = 2
    /// 单工作区最多同时管理的 View 数
    static let maxPanes = 9

    var version: Int = SSHWorkspaceLayout.currentVersion
    var mode: SSHWorkspacePaneMode = .single
    /// 双视图分割比例（0.2...0.8，按主轴计）
    var splitRatio: Double = 0.5
    /// 网格第一级列分割比例
    var columnRatio: Double = 0.5
    /// 网格行分割比例（存在多行时生效）
    var rowRatio: Double = 0.5
    /// 参与显示的 View（数组顺序 = 布局位置）
    var views: [WorkspaceView] = [WorkspaceView()]
    /// 焦点 View 身份
    var focusedViewID: UUID?

    init() {}

    /// 兼容旧编码数据：v1（slots 下标）或未知版本一律回退默认布局
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let version = (try? container.decode(Int.self, forKey: .version)) ?? 0
        if version != SSHWorkspaceLayout.currentVersion {
            self = SSHWorkspaceLayout()
            return
        }
        self.version = version
        mode = (try? container.decode(SSHWorkspacePaneMode.self, forKey: .mode)) ?? .single
        splitRatio = (try? container.decode(Double.self, forKey: .splitRatio)) ?? 0.5
        columnRatio = (try? container.decode(Double.self, forKey: .columnRatio)) ?? 0.5
        rowRatio = (try? container.decode(Double.self, forKey: .rowRatio)) ?? 0.5
        views = (try? container.decode([WorkspaceView].self, forKey: .views)) ?? [WorkspaceView()]
        focusedViewID = try? container.decode(UUID.self, forKey: .focusedViewID)
    }

    // MARK: 查询

    /// 焦点 View（焦点缺失时回落首个 View，不产生新布局值）
    var resolvedFocusedView: WorkspaceView? {
        views.first { $0.id == focusedViewID } ?? views.first
    }

    /// 焦点 View 当前绑定的 Shell（可能为 nil：空 View）
    var focusedShellID: UUID? { resolvedFocusedView?.shellID }

    /// 当前被绑定的全部 Shell 身份
    var boundShellIDs: Set<UUID> { Set(views.compactMap(\.shellID)) }

    /// 绑定某 Shell 的 View（一个 Shell 最多被一个 View 绑定）
    func view(binding shellID: UUID) -> WorkspaceView? {
        views.first { $0.shellID == shellID }
    }

    func view(byID id: UUID) -> WorkspaceView? {
        views.first { $0.id == id }
    }

    /// 「尚未被任何 View 绑定」的 Shell（保持传入顺序）
    func availableShells(allShells: [UUID]) -> [UUID] {
        let bound = boundShellIDs
        return allShells.filter { !bound.contains($0) }
    }

    // MARK: 规范化

    /// 按当前实际存活 Shell 收敛布局：去重绑定、删除失效 View、收敛焦点、限制格数。
    /// 任何外部输入（持久化脏数据 / Shell 被关闭 / 数量减少）都必须先过这里。
    ///
    /// 语义（任务书 §2.2-6「Shell 被关闭时，所有引用它的 View 必须清理」）：
    /// - 绑定的 Shell 已不在存活集合 → **删除该 View**（不是留空位）；
    /// - 同一 Shell 出现多次 → 首个胜出，后续置空（防御性，正常路径不会发生）；
    /// - 全部 View 消失 → 回落一个空 View + 单视图。
    func normalized(liveShells: Set<UUID>) -> SSHWorkspaceLayout {
        var next = self
        if next.version != Self.currentVersion {
            next = SSHWorkspaceLayout()
        }
        var seen = Set<UUID>()
        var cleaned: [WorkspaceView] = []
        cleaned.reserveCapacity(next.views.count)
        for view in next.views.prefix(Self.maxPanes) {
            guard let shell = view.shellID else {
                cleaned.append(view)            // 显式空位保留
                continue
            }
            if !liveShells.contains(shell) {
                continue                        // Shell 已关 → 删除引用它的 View
            }
            if seen.insert(shell).inserted {
                cleaned.append(view)
            } else {
                cleaned.append(WorkspaceView(id: view.id, shellID: nil))  // 重复绑定置空
            }
        }
        if cleaned.isEmpty {
            cleaned = [WorkspaceView()]
        }
        next.views = cleaned
        // 只剩一个 View：分屏/网格没有意义，回到单视图
        if next.views.count <= 1 { next.mode = .single }
        // 焦点必须指向存在的 View
        if !next.views.contains(where: { $0.id == next.focusedViewID }) {
            next.focusedViewID = next.views.first?.id
        }
        next.splitRatio = Self.clampRatio(next.splitRatio)
        next.columnRatio = Self.clampRatio(next.columnRatio)
        next.rowRatio = Self.clampRatio(next.rowRatio)
        return next
    }

    static func clampRatio(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(0.8, max(0.2, value))
    }

    // MARK: 模式切换

    /// 切到某模式：View 身份尽量保留（复用既有 ViewID，数量按目标模式增删），
    /// 绑定按「焦点 Shell 优先 → 其余按传入顺序」重新排布。
    ///
    /// - Parameters:
    ///   - shells: 当前全部存活 Shell（有序；顺序只决定补齐顺序，不影响身份）
    ///   - focusShellID: 希望置于首位的 Shell（可为 nil）
    func switching(to mode: SSHWorkspacePaneMode, shells: [UUID], focusShellID: UUID?) -> SSHWorkspaceLayout {
        var next = normalized(liveShells: Set(shells))
        next.mode = mode
        let wanted: Int
        switch mode {
        case .single: wanted = 1
        case .splitHorizontal, .splitVertical: wanted = 2
        case .grid: wanted = min(Self.maxPanes, max(shells.count, 1))
        }
        // View 数量调整：多删尾部、少补空位（保留既有 ViewID）。
        // 焦点 View 必须活下来并留在首位——它就是要展示的那一格：删掉再补新 View 会让
        // 渲染层重建终端 NSView（屏幕与回滚历史出现闪空），且焦点身份也跟着变。
        if next.views.count > wanted {
            var kept = next.views
            if let focusedIndex = kept.firstIndex(where: { $0.id == next.focusedViewID }),
               focusedIndex >= wanted {
                let focusedView = kept.remove(at: focusedIndex)
                kept.insert(focusedView, at: 0)
            }
            next.views = Array(kept.prefix(wanted))
        }
        while next.views.count < wanted { next.views.append(WorkspaceView()) }
        // 绑定重排：焦点 Shell 优先，其余按传入顺序补齐
        var ordered: [UUID] = []
        if let focus = focusShellID, shells.contains(focus) { ordered.append(focus) }
        for shell in shells where !ordered.contains(shell) { ordered.append(shell) }
        for index in next.views.indices {
            next.views[index].shellID = index < ordered.count ? ordered[index] : nil
        }
        next.focusedViewID = next.views.first?.id
        return next.normalized(liveShells: Set(shells))
    }

    /// 把 Shell 加入布局：已绑定 → 只切焦点；未绑定 → 追加新 View（末位）。
    /// - Parameter autoSplit: 显式分屏（新建 Shell / 点二级标签）传 true：
    ///   单视图下加入第二个 Shell 自动升级为网格，否则新 Shell 看不见。
    ///   切换一级会话标签时传 false：保持用户当前视图模式（默认单视图），
    ///   只把新 Session 的主 Shell 设为焦点，不再擅自把窗口切成网格。
    func adding(shell: UUID, autoSplit: Bool = true) -> SSHWorkspaceLayout {
        var next = self
        if let existing = next.view(binding: shell) {
            next.focusedViewID = existing.id
            return next
        }
        guard next.views.count < Self.maxPanes else { return next }
        let view = WorkspaceView(shellID: shell)
        next.views.append(view)
        next.focusedViewID = view.id
        if autoSplit, next.mode == .single, next.views.count > 1 {
            next.mode = .grid
        }
        return next
    }

    /// 把 Shell 绑定到指定 View（替换 / 清空）。
    /// Shell 已绑在别的 View 时采用**移动语义**：旧 View 置空（Shell 不重建、不重复占用）。
    /// 焦点随操作切到该 View。
    func assigning(viewID: UUID, shell: UUID?) -> SSHWorkspaceLayout {
        var next = self
        guard let index = next.views.firstIndex(where: { $0.id == viewID }) else { return next }
        if let shell {
            // 移动语义：先清掉别的 View 对该 Shell 的绑定
            for i in next.views.indices where i != index && next.views[i].shellID == shell {
                next.views[i].shellID = nil
            }
        }
        next.views[index].shellID = shell
        next.focusedViewID = viewID
        return next
    }

    /// 关闭一个 View（Shell 保留，可重新放入）。
    /// 全部 View 被关后补一个空 View；只剩 1 个 View 时收敛为单视图；焦点修复。
    func removing(viewID: UUID) -> SSHWorkspaceLayout {
        var next = self
        next.views.removeAll { $0.id == viewID }
        if next.views.isEmpty {
            next.views = [WorkspaceView()]
        }
        if next.views.count <= 1 {
            next.mode = .single
        }
        if !next.views.contains(where: { $0.id == next.focusedViewID }) {
            next.focusedViewID = next.views.first?.id
        }
        return next
    }

    /// Shell 被真正关闭：删除所有绑定它的 View（任务书 §3.3「关闭 Shell → 删除关联 View」）。
    /// 其余 View 的绑定不受影响（ShellID 身份天然免疫下标前移）。
    func removingShells(_ shellIDs: Set<UUID>) -> SSHWorkspaceLayout {
        var next = self
        next.views.removeAll { view in
            view.shellID.map(shellIDs.contains) ?? false
        }
        if next.views.isEmpty {
            next.views = [WorkspaceView()]
        }
        if next.views.count <= 1 {
            next.mode = .single
        }
        if !next.views.contains(where: { $0.id == next.focusedViewID }) {
            next.focusedViewID = next.views.first?.id
        }
        return next
    }

    /// 交换两个 View 的位置（只动位置，不动绑定；View 身份不变）
    func swapping(_ viewA: UUID, _ viewB: UUID) -> SSHWorkspaceLayout {
        var next = self
        guard let a = next.views.firstIndex(where: { $0.id == viewA }),
              let b = next.views.firstIndex(where: { $0.id == viewB }) else { return next }
        next.views.swapAt(a, b)
        return next
    }

    /// 把 View 移动到目标位置（其余 View 依次顺移）
    func moving(viewID: UUID, to targetIndex: Int) -> SSHWorkspaceLayout {
        var next = self
        guard let from = next.views.firstIndex(where: { $0.id == viewID }),
              targetIndex >= 0, targetIndex < next.views.count, from != targetIndex else { return next }
        let view = next.views.remove(at: from)
        next.views.insert(view, at: targetIndex)
        return next
    }

    // MARK: 网格排布（纯函数，可单测）

    /// 按格数决定列数：1→1、2→2、3~4→2、5~9→3
    static func gridColumns(for count: Int) -> Int {
        switch count {
        case ..<1: return 1
        case 1: return 1
        case 2: return 2
        case 3...4: return 2
        default: return 3
        }
    }

    static func gridRows(for count: Int) -> Int {
        let cols = gridColumns(for: count)
        return Int(ceil(Double(max(count, 1)) / Double(cols)))
    }

    /// 每个网格单元的归属行列（用于渲染时按行分组）
    static func gridIndex(for position: Int, count: Int) -> (row: Int, column: Int) {
        let cols = gridColumns(for: count)
        return (row: position / cols, column: position % cols)
    }
}

// MARK: - 持久化（A 层：服务器配置级形态模板）

/// 跨启动保留的**形态模板**：只有模式与比例。
///
/// 三层状态的归属（TF-WORKSPACE-MULTISESSION §6.2）：
/// - A 配置级（本类型，持久化到 UserDefaults）：默认布局模式、分屏方向/比例。
/// - B Workspace 级（`SSHWorkspaceLayoutRegistry`，内存）：View 结构、View↔Shell 绑定、
///   焦点、比例。**不落盘**——ViewID 与 ShellID 都是运行态身份，恢复时不得复用旧 ID。
/// - C Shell 运行态（`TerminalSession`）：SSH 连接、PTY、VT 屏幕与 scrollback，从不序列化。
struct SSHWorkspaceLayoutTemplate: Codable, Equatable, Sendable {

    /// v2：默认视图模式回到单视图。旧版（v1）模板可能因历史「加会话自动升网格」
    /// 被写成网格，升级后一律按单视图重新播种（用户仍可手动切换并保存）。
    static let currentVersion = 2

    var version: Int = SSHWorkspaceLayoutTemplate.currentVersion
    var mode: SSHWorkspacePaneMode = .single
    var splitRatio: Double = 0.5
    var columnRatio: Double = 0.5
    var rowRatio: Double = 0.5

    init() {}

    /// 从任意布局快照里抽取形态（丢弃 View 结构与焦点）
    init(_ layout: SSHWorkspaceLayout) {
        mode = layout.mode
        splitRatio = SSHWorkspaceLayout.clampRatio(layout.splitRatio)
        columnRatio = SSHWorkspaceLayout.clampRatio(layout.columnRatio)
        rowRatio = SSHWorkspaceLayout.clampRatio(layout.rowRatio)
    }

    /// 按当前 Shell 集与焦点派生一份可用布局。
    ///
    /// 只读模板、不创建任何 Shell：Shell 不够时 `switching` 会自动降级（例如
    /// 模板是网格但只有 1 个 Shell → 单视图）。
    func makeLayout(shells: [UUID], focusShellID: UUID?) -> SSHWorkspaceLayout {
        var base = SSHWorkspaceLayout()
        base.mode = mode
        base.splitRatio = splitRatio
        base.columnRatio = columnRatio
        base.rowRatio = rowRatio
        return base.switching(to: mode, shells: shells, focusShellID: focusShellID)
    }
}

/// 布局持久化：按「服务器配置」存一份形态模板（A 层）。
///
/// 恢复时不凭记录新建连接：Shell 集来自 Workspace 实际聚合，模板只决定
/// 「用哪种模式摆这些 Shell」，Shell 不够就降级。
enum SSHWorkspaceLayoutStore {

    private static let prefix = "termflow.pane.template."

    static func loadTemplate(configID: UUID, defaults: UserDefaults = .standard) -> SSHWorkspaceLayoutTemplate {
        guard let data = defaults.data(forKey: prefix + configID.uuidString),
              let template = try? JSONDecoder().decode(SSHWorkspaceLayoutTemplate.self, from: data),
              template.version == SSHWorkspaceLayoutTemplate.currentVersion else {
            return SSHWorkspaceLayoutTemplate()
        }
        return template
    }

    static func saveTemplate(_ template: SSHWorkspaceLayoutTemplate,
                             configID: UUID,
                             defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(template) else { return }
        defaults.set(data, forKey: prefix + configID.uuidString)
    }

    /// 测试/清理用
    static func remove(configID: UUID, defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: prefix + configID.uuidString)
    }

    /// 旧版（整份布局含槽位/焦点）的键名前缀；仅用于清理，不再读取
    static let legacyPrefix = "termflow.pane.layout."
}

// MARK: - Workspace 运行级布局状态（B 层）

/// 一个 Workspace 内的布局状态。
///
/// 刻意做成值类型、由视图 `@State` 持有：两个 Workspace/窗口各有一份，天然不会互相覆盖。
/// 键 = **WorkspaceID**（不再是主会话 ID——布局属于 Workspace，不属于 Session）。
struct SSHWorkspaceLayoutRegistry {

    private var layouts: [UUID: SSHWorkspaceLayout] = [:]

    var isEmpty: Bool { layouts.isEmpty }
    var count: Int { layouts.count }

    func hasLayout(for workspaceID: UUID) -> Bool {
        layouts[workspaceID] != nil
    }

    func layout(for workspaceID: UUID, liveShells: Set<UUID>) -> SSHWorkspaceLayout {
        (layouts[workspaceID] ?? SSHWorkspaceLayout()).normalized(liveShells: liveShells)
    }

    mutating func set(_ layout: SSHWorkspaceLayout, for workspaceID: UUID, liveShells: Set<UUID>) {
        layouts[workspaceID] = layout.normalized(liveShells: liveShells)
    }

    /// 首次进入 Workspace 时用配置级模板播种；已有运行态时不覆盖。
    mutating func seedIfNeeded(for workspaceID: UUID,
                               template: SSHWorkspaceLayoutTemplate,
                               shells: [UUID],
                               focusShellID: UUID?) {
        guard layouts[workspaceID] == nil else { return }
        layouts[workspaceID] = template.makeLayout(shells: shells, focusShellID: focusShellID)
            .normalized(liveShells: Set(shells))
    }

    mutating func remove(for workspaceID: UUID) {
        layouts.removeValue(forKey: workspaceID)
    }
}
