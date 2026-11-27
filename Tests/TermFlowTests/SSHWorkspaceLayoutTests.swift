import Testing
import Foundation
@testable import TermFlow

/// Workspace 多视图布局模型（TF-WORKSPACE-MULTISESSION Phase 1；前身 TF-SSH-MULTIVIEW Phase 2/3）
///
/// 这些测试只覆盖纯数据逻辑（不依赖 SSH、不依赖窗口）：
/// 脏数据收敛、模式切换、View/Shell 绑定增删、网格排布、持久化往返。
/// 「多个 Shell 同时显示」的渲染证据在 MultiviewSnapshotTests 里。
///
/// 核心不变式（v2 ViewID 身份模型）：
/// - ViewID 在生命周期内稳定（删除/替换/交换都不改变其他 View 的身份）；
/// - ShellID 在生命周期内稳定（关闭 Shell 只删绑定它的 View，其余绑定原样保留）；
/// - 一个 Shell 同一时间最多被一个 View 绑定。
@Suite("Workspace 多视图布局")
struct SSHWorkspaceLayoutTests {

    /// 造 n 个假 Shell 身份
    private func shells(_ n: Int) -> [UUID] {
        (0..<n).map { _ in UUID() }
    }

    /// 快速构造布局：views = 按传入 Shell 顺序绑定（nil 表示空位）
    private func makeLayout(mode: SSHWorkspacePaneMode = .grid,
                            bindings: [UUID?],
                            focus: UUID?? = nil) -> SSHWorkspaceLayout {
        var layout = SSHWorkspaceLayout()
        layout.mode = mode
        layout.views = bindings.map { WorkspaceView(shellID: $0) }
        let focusShell = focus == nil ? bindings.compactMap { $0 }.first : (focus! ?? nil)
        layout.focusedViewID = focusShell.flatMap { shell in
            layout.views.first { $0.shellID == shell }?.id
        } ?? layout.views.first?.id
        return layout
    }

    private func boundIDs(_ layout: SSHWorkspaceLayout) -> [UUID] {
        layout.views.compactMap(\.shellID)
    }

    // MARK: 收敛

    @Test("脏数据安全降级：重复绑定/失效绑定/未知版本")
    func normalizedCleansDirtyData() {
        let a = UUID(), b = UUID()
        var raw = SSHWorkspaceLayout()
        raw.views = [WorkspaceView(shellID: a), WorkspaceView(shellID: a), WorkspaceView(shellID: b)]
        raw.focusedViewID = UUID()      // 焦点越界
        let fixed = raw.normalized(liveShells: [a, b])
        #expect(boundIDs(fixed) == [a, b], "重复绑定去重（首个胜出），保持首次出现顺序")
        #expect(fixed.views.count == 3, "重复项不再绑定 Shell 但 View 保留为空位（正常路径无重复，防御性置空）")
        #expect(fixed.views[1].shellID == nil, "第二个 a 视为重复 → 置空")
        #expect(fixed.views[2].shellID == b)
        #expect(fixed.focusedViewID == fixed.views.first?.id, "焦点越界时回落到首个 View")

        // Shell 已关闭：删除引用它的 View（任务书 §2.2-6）
        let closed = makeLayout(mode: .grid, bindings: [a, b])
        let afterClose = closed.normalized(liveShells: [b])
        #expect(boundIDs(afterClose) == [b])
        #expect(afterClose.views.count == 1, "绑定已关 Shell 的 View 必须被清理")

        var future = SSHWorkspaceLayout()
        future.version = 99
        future.mode = .grid
        future.views = [WorkspaceView(shellID: a)]
        let downgraded = future.normalized(liveShells: [a])
        #expect(downgraded.version == SSHWorkspaceLayout.currentVersion)
        #expect(downgraded.mode == .single, "未知版本一律降级单视图，不猜字段语义")
    }

    @Test("只剩一个 View 时自动回到单视图；空 View 也算 View")
    func singleViewForcesSingleMode() {
        let a = UUID()
        var layout = SSHWorkspaceLayout()
        layout.mode = .grid
        layout.views = [WorkspaceView(shellID: a)]
        #expect(layout.normalized(liveShells: [a]).mode == .single)

        // 两个 View（一个空位）仍保持网格——空位是合法布局内容
        var two = SSHWorkspaceLayout()
        two.mode = .grid
        two.views = [WorkspaceView(shellID: a), WorkspaceView()]
        #expect(two.normalized(liveShells: [a]).mode == .grid)
    }

    @Test("比例越界与非有限值被夹取/回落")
    func ratioClamped() {
        var layout = SSHWorkspaceLayout()
        layout.splitRatio = 0.95
        layout.columnRatio = -3
        layout.rowRatio = .nan
        let a = UUID()
        layout.views = [WorkspaceView(shellID: a), WorkspaceView()]
        let fixed = layout.normalized(liveShells: [a])
        #expect(fixed.splitRatio == 0.8)
        #expect(fixed.columnRatio == 0.2)
        #expect(fixed.rowRatio == 0.5, "NaN 回落到均分")
    }

    // MARK: 模式切换

    @Test("切模式决定可见 Shell：焦点优先、其余按序补齐；View 数量按模式增删")
    func switchingModes() {
        let list = shells(4)
        let single = SSHWorkspaceLayout().switching(to: .single, shells: list, focusShellID: list[2])
        #expect(boundIDs(single) == [list[2]] && single.mode == .single)
        #expect(single.views.count == 1)

        let split = SSHWorkspaceLayout().switching(to: .splitHorizontal, shells: list, focusShellID: list[2])
        #expect(boundIDs(split) == [list[2], list[0]], "焦点在最前，其余从序首补齐")
        #expect(split.mode == .splitHorizontal)
        #expect(split.views.count == 2)

        let grid = SSHWorkspaceLayout().switching(to: .grid, shells: list, focusShellID: list[1])
        #expect(boundIDs(grid) == [list[1], list[0], list[2], list[3]])
        #expect(grid.mode == .grid)
    }

    @Test("切模式保留既有 ViewID：切换前后同一位置的 View 身份不变")
    func switchingKeepsViewIdentity() {
        let list = shells(4)
        let split = SSHWorkspaceLayout().switching(to: .splitHorizontal, shells: list, focusShellID: list[0])
        let idsBefore = split.views.map(\.id)
        let grid = split.switching(to: .grid, shells: list, focusShellID: list[1])
        let idsAfter = grid.views.map(\.id)
        #expect(Array(idsAfter.prefix(idsBefore.count)) == idsBefore,
                "ViewID 不因布局变化而改变（数量扩展时追加新 View）")
    }

    @Test("只有 1 个 Shell 时切双视图：绑定 1 个 + 1 个空位（空位是合法布局内容）")
    func splitWithOneShellKeepsEmptyView() {
        let only = shells(1)
        let layout = SSHWorkspaceLayout().switching(to: .splitHorizontal, shells: only, focusShellID: only[0])
        #expect(layout.mode == .splitHorizontal)
        #expect(boundIDs(layout) == [only[0]], "唯一的 Shell 保持绑定")
        #expect(layout.views.count == 2 && layout.views[1].shellID == nil, "另一格为空位（渲染添加占位）")
        #expect(layout.focusedShellID == only[0])
    }

    // MARK: 增删（View 与 Shell 两条独立路径）

    @Test("添加 Shell 不改变视图模式：默认保持单视图；重复添加只切焦点")
    func addingShell() {
        let list = shells(2)
        var layout = SSHWorkspaceLayout()           // 默认空 View + 单视图
        layout = layout.adding(shell: list[0])
        layout = layout.adding(shell: list[1])
        #expect(layout.mode == .single, "新增 Shell 不得自动升级为网格/分屏")
        #expect(boundIDs(layout) == [list[0], list[1]])
        #expect(layout.focusedShellID == list[1])

        // 重复添加只切焦点，不产生重复绑定
        layout = layout.adding(shell: list[0])
        #expect(boundIDs(layout) == [list[0], list[1]])
        #expect(layout.focusedShellID == list[0])

        // 用户主动切到网格后继续新增 Shell：必须保持用户选择，不得强行切回单视图
        let extra = shells(3)[2]
        let grid = layout.switching(to: .grid, shells: list, focusShellID: list[0])
            .adding(shell: extra)
        #expect(grid.mode == .grid, "用户主动选择的多视图必须保持")
        #expect(grid.boundShellIDs.contains(extra))
    }

    @Test("移除 View：Shell 保留（可重新放入），焦点回落，其他 View 身份不变")
    func removingViewKeepsShell() {
        let list = shells(4)
        let base = makeLayout(mode: .grid, bindings: [list[0], list[1], list[2]])
        let idsBefore = base.views.map(\.id)

        let next = base.removing(viewID: base.views[2].id)
        #expect(boundIDs(next) == [list[0], list[1]], "移除 View 只解绑，不动 Shell")
        #expect(next.focusedShellID == list[0], "焦点回落首个 View")
        #expect(next.views.map(\.id) == Array(idsBefore.dropLast()), "其他 View 身份不变")

        // Shell 可以被重新放入（availableShells 包含它）
        #expect(next.availableShells(allShells: list).contains(list[2]))
        let restored = next.adding(shell: list[2])
        #expect(boundIDs(restored) == [list[0], list[1], list[2]], "重新放入 = 追加到布局末尾")
        #expect(restored.focusedShellID == list[2])

        // 删到只剩一个 View → 单视图
        let one = next.removing(viewID: next.views[1].id)
        #expect(one.views.count == 1)
        #expect(one.mode == .single)
    }

    @Test("关闭 Shell：删除绑定它的 View，其余 View 的绑定原样保留（无需重映射）")
    func removingShellsPreservesOtherBindings() {
        let list = shells(4)                    // A B C D
        let base = makeLayout(mode: .grid, bindings: [list[0], list[1], list[2], list[3]], focus: list[3])
        let idsBefore = base.views.map(\.id)

        // 关闭 B：A C D 的 View 与绑定原样保留（v1 下标模型需要 compacting，这里天然不需要）
        let after = base.removingShells([list[1]])
        #expect(boundIDs(after) == [list[0], list[2], list[3]])
        #expect(after.views.map(\.id) == [idsBefore[0], idsBefore[2], idsBefore[3]],
                "只有 B 的 View 被删，其他 View 身份不变")
        #expect(after.focusedShellID == list[3], "焦点 Shell（D）不受影响")

        // 关闭布局外的 Shell：布局内绑定一个都不能丢
        let hidden = makeLayout(mode: .grid, bindings: [list[0], list[2]], focus: list[2])
        let afterHidden = hidden.removingShells([list[1]])
        #expect(boundIDs(afterHidden) == [list[0], list[2]], "C 不能因为 B 被关而消失")

        // 全部关光：回落一个空 View + 单视图
        let empty = base.removingShells(Set(list))
        #expect(empty.views.count == 1 && empty.views[0].shellID == nil)
        #expect(empty.mode == .single)
    }

    @Test("替换绑定（assigning）：View 身份不变；移动语义；被顶替 View 变空位")
    func assigningReplacesBinding() {
        let list = shells(4)
        let base = makeLayout(mode: .grid, bindings: [list[0], list[1]], focus: list[0])
        let targetID = base.views[0].id
        let otherID = base.views[1].id

        // 把 shell2 绑到 View1：View1 身份不变、焦点切过去、View2 变空位
        let replaced = base.assigning(viewID: targetID, shell: list[1])
        #expect(replaced.views[0].id == targetID)
        #expect(replaced.views[0].shellID == list[1])
        #expect(replaced.views[1].shellID == nil, "移动语义：旧宿主置空，Shell 不重复占用")
        #expect(replaced.focusedViewID == targetID)
        #expect(boundIDs(replaced).count == 1, "同一 Shell 不能同时被两个 View 绑定")

        // 清空绑定（shell = nil）：View 保留为空位
        let cleared = base.assigning(viewID: targetID, shell: nil)
        #expect(cleared.views[0].shellID == nil && cleared.views[0].id == targetID)
        #expect(cleared.focusedViewID == targetID)
        #expect(cleared.views[1].shellID == list[1], "不影响其他 View")

        _ = otherID
    }

    @Test("交换两个 View：位置互换、绑定跟随 View、身份不变")
    func swappingViews() {
        let list = shells(3)
        let base = makeLayout(mode: .grid, bindings: [list[0], list[1], list[2]], focus: list[0])
        let ids = base.views.map(\.id)
        let swapped = base.swapping(ids[0], ids[2])
        #expect(swapped.views.map(\.id) == [ids[2], ids[1], ids[0]], "只动位置")
        #expect(boundIDs(swapped) == [list[2], list[1], list[0]], "绑定跟随 View")
        #expect(swapped.focusedViewID == base.focusedViewID, "焦点属于 View，交换位置不夺焦点")
    }

    @Test("移动 View 到目标位置")
    func movingView() {
        let list = shells(3)
        let base = makeLayout(mode: .grid, bindings: [list[0], list[1], list[2]])
        let ids = base.views.map(\.id)
        let moved = base.moving(viewID: ids[2], to: 0)
        #expect(moved.views.map(\.id) == [ids[2], ids[0], ids[1]])
    }

    @Test("上限 9 格：超出部分不进入布局")
    func maxNineViews() {
        var layout = SSHWorkspaceLayout()
        layout.views = (0..<12).map { _ in WorkspaceView(shellID: UUID()) }
        let fixed = layout.normalized(liveShells: Set(layout.views.compactMap(\.shellID)))
        #expect(fixed.views.count == 9)
    }

    // MARK: 网格排布

    @Test("网格列数：1→1、2→2、3~4→2、5~9→3")
    func gridColumnsRule() {
        #expect(SSHWorkspaceLayout.gridColumns(for: 1) == 1)
        #expect(SSHWorkspaceLayout.gridColumns(for: 2) == 2)
        #expect(SSHWorkspaceLayout.gridColumns(for: 3) == 2)
        #expect(SSHWorkspaceLayout.gridColumns(for: 4) == 2)
        #expect(SSHWorkspaceLayout.gridColumns(for: 5) == 3)
        #expect(SSHWorkspaceLayout.gridColumns(for: 9) == 3)
    }

    @Test("网格行数覆盖 1~9")
    func gridRowsRule() {
        #expect(SSHWorkspaceLayout.gridRows(for: 1) == 1)
        #expect(SSHWorkspaceLayout.gridRows(for: 2) == 1)
        #expect(SSHWorkspaceLayout.gridRows(for: 3) == 2)
        #expect(SSHWorkspaceLayout.gridRows(for: 4) == 2)
        #expect(SSHWorkspaceLayout.gridRows(for: 6) == 2)
        #expect(SSHWorkspaceLayout.gridRows(for: 9) == 3)
    }

    @Test("网格索引按行优先")
    func gridIndexRowMajor() {
        #expect(SSHWorkspaceLayout.gridIndex(for: 0, count: 4) == (0, 0))
        #expect(SSHWorkspaceLayout.gridIndex(for: 1, count: 4) == (0, 1))
        #expect(SSHWorkspaceLayout.gridIndex(for: 2, count: 4) == (1, 0))
        #expect(SSHWorkspaceLayout.gridIndex(for: 8, count: 9) == (2, 2))
    }

    // MARK: 空位添加（FINAL-01 §1）

    @Test("可用 Shell：只列未被绑定的，已展示的不重复出现")
    func availableShellsListsOnlyUnbound() {
        let list = shells(4)
        let base = makeLayout(mode: .grid, bindings: [list[0], list[2]])
        #expect(base.availableShells(allShells: list) == [list[1], list[3]])
        #expect(SSHWorkspaceLayout().availableShells(allShells: [list[0]]) == [list[0]])
        #expect(SSHWorkspaceLayout().availableShells(allShells: []).isEmpty)
    }

    @Test("空位选择已有 Shell：填入后可见、可聚焦，且不产生第二条绑定")
    func fillingEmptySlotWithExistingShell() {
        let list = shells(4)
        let base = makeLayout(mode: .grid, bindings: [list[0], list[2]], focus: list[0])

        let filled = base.adding(shell: list[3])
        #expect(boundIDs(filled) == [list[0], list[2], list[3]], "追加到布局末尾 = 落在第一个空位")
        #expect(filled.focusedShellID == list[3], "填入后焦点跟到该 Shell")
        #expect(filled.availableShells(allShells: list) == [list[1]])

        // 同一个 Shell 再填一次：只切焦点，绝不重复绑定（一个 Shell 只能在一个位置）
        let again = filled.adding(shell: list[3])
        #expect(boundIDs(again) == [list[0], list[2], list[3]])
        #expect(again.view(binding: list[3]) != nil)
    }

    @Test("空位选择器不会越过 9 格上限")
    func fillingStopsAtMaxPanes() {
        let list = shells(12)
        var layout = SSHWorkspaceLayout()
        layout.mode = .grid
        layout.views = list.prefix(9).map { WorkspaceView(shellID: $0) }
        let filled = layout.adding(shell: list[9])
        #expect(filled.views.count == 9, "已满 9 格时不再追加")
        #expect(!filled.boundShellIDs.contains(list[9]))
    }

    @Test("跨 Session 混合绑定：布局模型不关心 Shell 属于哪个 Session")
    func crossSessionBindings() {
        // 身份层验证：布局只存 UUID，Session 归属由 Registry/调用方解析（Phase 2）
        let web = shells(3), db = shells(2)
        let mixed = makeLayout(mode: .grid,
                           bindings: [web[0], web[1], db[0], db[1]],
                           focus: db[0])
        #expect(boundIDs(mixed) == [web[0], web[1], db[0], db[1]])
        #expect(mixed.focusedShellID == db[0])
        #expect(mixed.availableShells(allShells: web + db) == [web[2]])
    }

    // MARK: 持久化（A 层：形态模板）

    @Test("形态模板往返：模式与比例保留，View 结构/焦点不进模板")
    func templateStoreRoundTrip() {
        let configID = UUID()
        let suite = UserDefaults(suiteName: "SSHWorkspaceLayoutTests-\(UUID().uuidString)")!
        defer { SSHWorkspaceLayoutStore.remove(configID: configID, defaults: suite) }

        let list = shells(3)
        var layout = SSHWorkspaceLayout()
        layout.mode = .splitVertical
        layout.views = [WorkspaceView(shellID: list[1]), WorkspaceView(shellID: list[0])]
        layout.splitRatio = 0.33
        layout.columnRatio = 0.42
        layout.focusedViewID = list[1]
        SSHWorkspaceLayoutStore.saveTemplate(SSHWorkspaceLayoutTemplate(layout),
                                             configID: configID, defaults: suite)

        let loaded = SSHWorkspaceLayoutStore.loadTemplate(configID: configID, defaults: suite)
        #expect(loaded.mode == .splitVertical)
        #expect(abs(loaded.splitRatio - 0.33) < 0.0001)
        #expect(abs(loaded.columnRatio - 0.42) < 0.0001)

        // 模板里没有 View 结构概念：派生布局时按当前 Shell 集重新决定
        let derived = loaded.makeLayout(shells: list, focusShellID: list[1])
        #expect(boundIDs(derived) == [list[1], list[0]], "双视图模板只摆 2 格：焦点优先，其余按序补齐")
        #expect(derived.mode == .splitVertical)
        #expect(derived.focusedShellID == list[1])

        suite.set(Data("not-json".utf8),
                  forKey: "termflow.pane.template.\(configID.uuidString)")
        #expect(SSHWorkspaceLayoutStore.loadTemplate(configID: configID, defaults: suite)
                == SSHWorkspaceLayoutTemplate(), "损坏数据回落默认模板，不能崩")

        // 旧版（v2）模板可能来自历史「加 Shell 自动升网格」，升级后必须回落单视图，
        // 否则恢复会话会再次自动进入多视图。
        let legacy = #"{"version":2,"mode":"grid","splitRatio":0.5,"columnRatio":0.5,"rowRatio":0.5}"#
        suite.set(Data(legacy.utf8),
                  forKey: "termflow.pane.template.\(configID.uuidString)")
        let migrated = SSHWorkspaceLayoutStore.loadTemplate(configID: configID, defaults: suite)
        #expect(migrated.mode == .single, "旧版模板不得在恢复时自动进入多视图")
    }

    @Test("模板只含模式与比例：不落盘任何 View/Shell/运行时字段")
    func templateShapeIsConfigLevelOnly() throws {
        let list = shells(3)
        let layout = makeLayout(mode: .grid, bindings: [list[0], list[1], list[2]], focus: list[2])
        let data = try JSONEncoder().encode(SSHWorkspaceLayoutTemplate(layout))
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("view"), "View 结构是 Workspace 运行态，不能进配置级模板")
        #expect(!json.contains("shell"))
        #expect(!json.lowercased().contains("focus"))
        #expect(!json.lowercased().contains("session"))
        #expect(!json.lowercased().contains("pty"))
    }

    @Test("模板恢复不创建重复绑定：绑定唯一且都在存活集合内")
    func templateRestoreHasNoDuplicates() {
        for count in 1...SSHWorkspaceLayout.maxPanes {
            for mode in SSHWorkspacePaneMode.allCases {
                let list = shells(count)
                var template = SSHWorkspaceLayoutTemplate()
                template.mode = mode
                let restored = template.makeLayout(shells: list, focusShellID: list[count - 1])
                    .normalized(liveShells: Set(list))
                #expect(Set(restored.boundShellIDs).count == restored.boundShellIDs.count,
                        "\(mode.rawValue)/\(count) 出现重复绑定")
                #expect(restored.boundShellIDs.allSatisfy { list.contains($0) })
                // 焦点 View 绑定焦点 Shell（单 Shell 降级时也成立）
                #expect(restored.focusedShellID == nil || restored.focusedShellID == list[count - 1])
            }
        }
    }

    // MARK: Registry（B 层：WorkspaceID 键）

    @Test("Registry 按 WorkspaceID 隔离：两个 Workspace 互不覆盖")
    func registryIsolatedByWorkspace() {
        let workspaceA = UUID(), workspaceB = UUID()
        let list = shells(4)
        var registry = SSHWorkspaceLayoutRegistry()

        let grid = makeLayout(mode: .grid, bindings: Array(list), focus: list[0])
        registry.set(grid, for: workspaceA, liveShells: Set(list))

        #expect(!registry.hasLayout(for: workspaceB))
        let untouched = registry.layout(for: workspaceB, liveShells: Set(list))
        #expect(untouched.mode == .single && untouched.boundShellIDs.isEmpty && untouched.views.count == 1,
                "Workspace B 不能读到 Workspace A 的布局")

        let split = makeLayout(mode: .splitHorizontal, bindings: [list[1], list[0]])
        registry.set(split, for: workspaceB, liveShells: Set(list))

        #expect(registry.layout(for: workspaceA, liveShells: Set(list)).mode == .grid)
        #expect(registry.layout(for: workspaceB, liveShells: Set(list)).mode == .splitHorizontal)

        registry.remove(for: workspaceA)
        #expect(!registry.hasLayout(for: workspaceA))
        #expect(registry.hasLayout(for: workspaceB), "A 关闭不能清掉 B 的布局")
    }

    @Test("Registry 播种：模板决定形态，Shell 不够自动降级；重复播种不覆盖运行态")
    func registrySeeding() {
        let list = shells(4)
        var template = SSHWorkspaceLayoutTemplate()
        template.mode = .grid

        let workspaceID = UUID()
        var registry = SSHWorkspaceLayoutRegistry()
        registry.seedIfNeeded(for: workspaceID, template: template, shells: list, focusShellID: list[2])
        let seeded = registry.layout(for: workspaceID, liveShells: Set(list))

        #expect(seeded.mode == .grid)
        #expect(seeded.boundShellIDs.count == 4)
        #expect(seeded.focusedShellID == list[2])

        var other = SSHWorkspaceLayoutTemplate()
        other.mode = .single
        registry.seedIfNeeded(for: workspaceID, template: other, shells: list, focusShellID: list[0])
        #expect(registry.layout(for: workspaceID, liveShells: Set(list)).mode == .grid,
                "已有运行态时播种不覆盖")

        // Shell 关光后：播种语义等价于收敛为空位
        registry.set(seeded, for: workspaceID, liveShells: [])
        let collapsed = registry.layout(for: workspaceID, liveShells: [])
        #expect(collapsed.mode == .single)
        #expect(collapsed.views.count == 1 && collapsed.views[0].shellID == nil)
    }
}
