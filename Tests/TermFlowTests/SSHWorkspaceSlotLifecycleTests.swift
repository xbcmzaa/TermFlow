import Testing
import Foundation
@testable import TermFlow

/// Workspace 多视图：空位选择 / 引用清理 / Workspace 隔离
/// （TF-WORKSPACE-MULTISESSION Phase 1/2；前身 TF-SSH-MULTIVIEW-FINAL-01 §1 §2 §4）
///
/// 这一组用真实的 `TerminalSession` 与 `AppState`，验证「只改展示关系、不动连接」
/// 这条边界确实成立——纯数值断言在 SSHWorkspaceLayoutTests 里。
///
/// 注意：不会真的建立 SSH 连接（host 指向 127.0.0.1:1 且不调用 start()），
/// 所以这里验证的是对象生命周期与引用关系，不是网络行为。
@MainActor
@Suite("Workspace 多视图空位与引用清理")
struct SSHWorkspaceSlotLifecycleTests {

    // MARK: 夹具

    private func makeConfig(name: String = "空位测试机") -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = "127.0.0.1"
        config.port = 1
        return config
    }

    /// 主会话 + `paneCount` 个分屏 Shell（未连接）
    private func makeSession(panes paneCount: Int) -> TerminalSession {
        let config = makeConfig()
        let main = TerminalSession(config: config,
                                   credentials: .password("x"),
                                   hostKeyDecider: { _ in false })
        for _ in 0..<paneCount {
            main.panes.append(TerminalSession(config: config,
                                              credentials: .password("x"),
                                              hostKeyDecider: { _ in false }))
        }
        return main
    }

    private func makeAppState() throws -> (AppState, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-slot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("t.sqlite").path))
        return (AppState(store: SessionStore(database: db)), dir)
    }

    /// 布局绑定 → 真实 Shell 身份（用于断言「布局没有指向错的 Shell」）
    private func boundShells(_ layout: SSHWorkspaceLayout,
                             in session: TerminalSession) -> [UUID] {
        let all = [session] + session.panes
        return layout.views.compactMap { id in
            id.shellID.flatMap { shell in all.first(where: { $0.id == shell })?.id }
        }
    }

    /// 按传入 Shell 顺序构造布局
    private func layout(_ mode: SSHWorkspacePaneMode,
                        shells: [TerminalSession],
                        focus: TerminalSession?) -> SSHWorkspaceLayout {
        var layout = SSHWorkspaceLayout()
        layout.mode = mode
        layout.views = shells.map { WorkspaceView(shellID: $0.id) }
        let focusShell = (focus ?? shells.first)?.id
        layout.focusedViewID = focusShell.flatMap { shell in
            layout.views.first { $0.shellID == shell }?.id
        } ?? layout.views.first?.id
        return layout.normalized(liveShells: Set(([shells.first] + shells).compactMap { $0 }.map(\.id)))
    }

    // MARK: §1 空位选择已有 Shell

    @Test("空位填入已有 Shell：不新建连接，布局多一格，Shell 总数不变")
    func fillingSlotDoesNotCreateConnection() throws {
        let session = makeSession(panes: 3)          // 4 个 Shell
        let list = [session] + session.panes
        let base = layout(.grid, shells: [session, session.panes[0]], focus: session)
        let before = session.panes.count

        #expect(base.availableShells(allShells: list.map(\.id)) ==
                [session.panes[1].id, session.panes[2].id])
        let target = session.panes[1].id
        let filled = base.adding(shell: target)

        #expect(boundShells(filled, in: session) ==
                [session.id, session.panes[0].id, session.panes[1].id])
        #expect(filled.focusedShellID == target)
        #expect(session.panes.count == before, "选择已有 Shell 绝不能新建 SSH 连接")
    }

    @Test("同一 Shell 不能绑定两个 View")
    func sameShellCannotOccupyTwoViews() {
        let session = makeSession(panes: 2)
        let base = layout(.grid,
                          shells: [session, session.panes[0], session.panes[1]],
                          focus: session)
        let again = base.adding(shell: session.panes[0].id)
        #expect(boundShells(again, in: session).count == 3)
        #expect(Set(boundShells(again, in: session)).count == boundShells(again, in: session).count,
                "同一个 Shell 的 ID 不能绑定两次")
        #expect(again.focusedShellID == session.panes[0].id, "重复添加只切焦点")
    }

    // MARK: §1 移除视图 ≠ 关闭 Shell

    @Test("移除 View 只改展示关系：Shell 仍在、仍可被放回来")
    func removingViewKeepsShellAlive() {
        let session = makeSession(panes: 2)          // 3 个 Shell
        let base = layout(.grid,
                          shells: [session, session.panes[0], session.panes[1]],
                          focus: session)
        let viewID = base.views[1].id

        let removed = base.removing(viewID: viewID)
        #expect(boundShells(removed, in: session) == [session.id, session.panes[1].id])
        #expect(session.panes.count == 2, "移除 View 不关闭连接")
        #expect(removed.availableShells(allShells: [session.id, session.panes[0].id, session.panes[1].id])
                == [session.panes[0].id], "被移除的 Shell 变成可再放入的候选")

        let restored = removed.adding(shell: session.panes[0].id)
        #expect(boundShells(restored, in: session) == [session.id, session.panes[1].id, session.panes[0].id])
    }

    // MARK: §1 关闭 Shell 后的布局引用

    @Test("关闭 Shell：绑定它的 View 被删除，其余 View 原样保留（无需重映射）")
    func closingShellRemovesOnlyItsViews() throws {
        let (appState, dir) = try makeAppState()
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = makeSession(panes: 3)          // A B C D
        let ids = [session] + session.panes
        let before = layout(.grid, shells: ids, focus: ids[2])   // 焦点 C
        let idsBefore = before.views.map(\.id)

        // 关闭 B（idx=1），走真实 closePane
        appState.closePane(of: session, paneID: ids[1].id)
        let after = before.removingShells([ids[1].id])

        #expect(session.panes.count == 2)
        #expect(boundShells(after, in: session) == [ids[0].id, ids[2].id, ids[3].id],
                "收紧后仍必须是 A C D，不能指向错位对象")
        #expect(after.views.map(\.id) == [idsBefore[0], idsBefore[2], idsBefore[3]],
                "只有 B 的 View 被删，其他 View 身份不变")
        #expect(after.focusedShellID == ids[2].id, "焦点 Shell（C）不受影响")

        session.disconnect()
    }

    @Test("关闭布局外的 Shell：布局里的 Shell 一个都不能丢")
    func closingHiddenShellKeepsVisibleOnes() throws {
        let (appState, dir) = try makeAppState()
        defer { try? FileManager.default.removeItem(at: dir) }

        let session = makeSession(panes: 3)          // A B C D
        let ids = [session] + session.panes
        let before = layout(.grid, shells: [ids[0], ids[2]], focus: ids[2])  // 只显示 A、C

        appState.closePane(of: session, paneID: ids[1].id)   // 关 B（布局外）
        let after = before.removingShells([ids[1].id])

        #expect(boundShells(after, in: session) == [ids[0].id, ids[2].id],
                "C 不能因为 B 被关而从布局里消失")
        session.disconnect()
    }

    // MARK: §2 两个 Workspace 互不影响

    @Test("两个 Workspace：布局各自独立，互不覆盖")
    func twoWorkspacesKeepIndependentLayouts() {
        let workspaceA = UUID(), workspaceB = UUID()
        let session = makeSession(panes: 3)
        let ids = [session] + session.panes
        var workspaceARegistry = SSHWorkspaceLayoutRegistry()
        var workspaceBRegistry = SSHWorkspaceLayoutRegistry()
        let live = Set(ids.map(\.id))

        let grid = layout(.grid, shells: ids, focus: session)
        workspaceARegistry.set(grid, for: workspaceA, liveShells: live)

        // B Workspace 还没播种：不能看到 A 的布局
        #expect(!workspaceBRegistry.hasLayout(for: workspaceB))
        let untouched = workspaceBRegistry.layout(for: workspaceB, liveShells: live)
        #expect(untouched.mode == .single && untouched.boundShellIDs.isEmpty && untouched.views.count == 1,
                "Workspace B 不能读到 Workspace A 的布局")

        let split = layout(.splitHorizontal, shells: [ids[1], ids[0]], focus: ids[1])
        workspaceBRegistry.set(split, for: workspaceB, liveShells: live)

        #expect(workspaceARegistry.layout(for: workspaceA, liveShells: live).mode == .grid)
        #expect(workspaceBRegistry.layout(for: workspaceB, liveShells: live).mode == .splitHorizontal)

        // A 关掉：只清自己那份
        workspaceARegistry.remove(for: workspaceA)
        #expect(!workspaceARegistry.hasLayout(for: workspaceA))
        #expect(workspaceBRegistry.hasLayout(for: workspaceB), "A 关闭不能清掉 B 的布局")
    }

    // MARK: §2 布局恢复不创建重复 Shell

    @Test("按模板恢复：不新建 Shell、不重复占位")
    func restoreFromTemplateDoesNotCreateShells() {
        let session = makeSession(panes: 3)          // 4 个 Shell
        let ids = [session] + session.panes
        var template = SSHWorkspaceLayoutTemplate()
        template.mode = .grid

        let workspaceID = UUID()
        var registry = SSHWorkspaceLayoutRegistry()
        registry.seedIfNeeded(for: workspaceID, template: template,
                              shells: ids.map(\.id), focusShellID: ids[2].id)
        let seeded = registry.layout(for: workspaceID, liveShells: Set(ids.map(\.id)))

        #expect(session.panes.count == 3, "恢复只决定怎么摆，不能新建连接")
        #expect(boundShells(seeded, in: session).count == 4)
        #expect(Set(seeded.boundShellIDs).count == seeded.boundShellIDs.count)
        #expect(seeded.focusedShellID == ids[2].id)

        // 再播种一次不能覆盖运行态
        var other = SSHWorkspaceLayoutTemplate()
        other.mode = .single
        registry.seedIfNeeded(for: workspaceID, template: other,
                              shells: ids.map(\.id), focusShellID: session.id)
        #expect(registry.layout(for: workspaceID, liveShells: Set(ids.map(\.id))).mode == .grid)
        #expect(session.panes.count == 3)
    }

    @Test("模板要求的分屏数超过实际 Shell：自动降级，不补假 Shell")
    func templateDegradesWhenShellsAreMissing() {
        let session = makeSession(panes: 0)          // 只有主会话
        var template = SSHWorkspaceLayoutTemplate()
        template.mode = .grid

        let workspaceID = UUID()
        var registry = SSHWorkspaceLayoutRegistry()
        registry.seedIfNeeded(for: workspaceID, template: template,
                              shells: [session.id], focusShellID: session.id)
        let seeded = registry.layout(for: workspaceID, liveShells: [session.id])

        #expect(seeded.mode == .single)
        #expect(boundShells(seeded, in: session) == [session.id])
        #expect(session.panes.isEmpty)
    }
}
