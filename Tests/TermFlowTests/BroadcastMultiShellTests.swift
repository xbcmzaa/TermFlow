import Testing
import Foundation
@testable import TermFlow

// MARK: - 广播输入扩展（TF-BROADCAST-MULTISHELL）测试
//
// 分两层：
// 1. `BroadcastDispatch` / `BroadcastTargetSet` 纯逻辑（无连接、无 UI）；
// 2. `AppState` 上的目标选择与生命周期（恢复态 Shell，不建真实连接）。
// 真实 PTY 的端到端分发在 `Phase3ConnectFlowTests` 里（本地 SSH 服务器）。
@Suite(.serialized)
@MainActor
struct BroadcastMultiShellTests {

    // MARK: 测试环境

    private struct Fixture {
        let dir: URL
        let store: SessionStore
        let knownHosts: KnownHostsStore
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-broadcast-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        WorkspaceService.overrideDatabase = db
        return Fixture(dir: dir,
                       store: SessionStore(database: db),
                       knownHosts: KnownHostsStore(database: db))
    }

    private func teardown(_ fixture: Fixture) {
        WorkspaceService.overrideDatabase = nil
        try? FileManager.default.removeItem(at: fixture.dir)
    }

    private func config(name: String) -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = "127.0.0.1"
        config.port = 1
        config.auth = .key
        config.keyPath = "/nonexistent/id_ed25519"
        return config
    }

    /// 给主会话挂一个**不连接**的 pane（纯结构；广播只认 connected，不会真写 PTY）
    @discardableResult
    private func addIdlePane(to session: TerminalSession,
                             config: SessionConfig) -> TerminalSession {
        let pane = TerminalSession(
            config: config,
            credentials: .keyFile(config.keyPath, passphrase: nil),
            hostKeyDecider: { _ in true }
        )
        pane.isRestored = true
        session.panes.append(pane)
        return pane
    }

    private func makeShell(_ id: UUID, session: UUID = UUID(), name: String = "srv",
                           index: Int = 1, connected: Bool = true,
                           dead: Bool = false) -> BroadcastShell {
        BroadcastShell(id: id, sessionID: session, sessionName: name,
                       shellIndex: index, oscTitle: nil,
                       isConnected: connected, isTerminallyDead: dead)
    }

    // MARK: - A. 同一 SSH 会话多 Shell（分发计划）

    @Test("同一会话 4 个 Shell 只选 2 个：只有被选的收到")
    func dispatchOnlySelectedShellsInSameSession() {
        let s = UUID()
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let shells = [makeShell(a, session: s, index: 1),
                      makeShell(b, session: s, index: 2),
                      makeShell(c, session: s, index: 3),
                      makeShell(d, session: s, index: 4)]
        let plan = BroadcastDispatch.plan(selected: [a, c], source: nil, shells: shells)
        #expect(Set(plan.delivered) == Set([a, c]))
        #expect(plan.delivered.count == 2, "不得重复投递")
        #expect(plan.skipped.isEmpty)
    }

    @Test("全选后所有已连接 Shell 都收到；取消全选后没人收到")
    func dispatchSelectAllAndClear() {
        let s = UUID()
        let ids = [UUID(), UUID(), UUID()]
        let shells = ids.enumerated().map { makeShell($0.element, session: s, index: $0.offset + 1) }

        let all = BroadcastDispatch.plan(selected: Set(ids), source: nil, shells: shells)
        #expect(Set(all.delivered) == Set(ids))

        let none = BroadcastDispatch.plan(selected: [], source: nil, shells: shells)
        #expect(none.delivered.isEmpty)
    }

    @Test("焦点 Shell 与目标不一致：来源 Shell 不会被二次投递")
    func dispatchExcludesInputSource() {
        let s = UUID()
        let focus = UUID(), b = UUID()
        let shells = [makeShell(focus, session: s, index: 1), makeShell(b, session: s, index: 2)]
        // 焦点也在目标集合里（用户显式勾选）——仍不能重复收到
        let plan = BroadcastDispatch.plan(selected: [focus, b], source: focus, shells: shells)
        #expect(plan.delivered == [b])
        #expect(plan.skipped[focus] == .inputSource)
    }

    @Test("目标失效只跳过自己：缺失 / 未连接的 Shell 不影响其他目标")
    func dispatchIsolatesInvalidTargets() {
        let s = UUID()
        let live = UUID(), offline = UUID()
        let ghost = UUID()
        let shells = [makeShell(live, session: s, index: 1),
                      makeShell(offline, session: s, index: 2, connected: false)]
        let plan = BroadcastDispatch.plan(selected: [live, offline, ghost], source: nil, shells: shells)
        #expect(plan.delivered == [live])
        #expect(plan.skipped[offline] == .disconnected)
        #expect(plan.skipped[ghost] == .missing)
    }

    // MARK: - B. 多 SSH 会话

    @Test("同一集合可混合两个会话的 Shell；只选部分会话时另一会话不参与")
    func dispatchMixedSessions() {
        let s1 = UUID(), s2 = UUID()
        let a = UUID(), b = UUID(), x = UUID()
        let shells = [makeShell(a, session: s1, name: "A", index: 1),
                      makeShell(b, session: s1, name: "A", index: 2),
                      makeShell(x, session: s2, name: "B", index: 1)]

        let mixed = BroadcastDispatch.plan(selected: [a, x], source: nil, shells: shells)
        #expect(Set(mixed.delivered) == Set([a, x]))

        let onlyFirst = BroadcastDispatch.plan(selected: [a, b], source: b, shells: shells)
        #expect(onlyFirst.delivered == [a], "B 会话未选中，不得收到")
    }

    // MARK: - 目标集合语义

    @Test("目标集合：去重、增删、按有效集合裁剪")
    func targetSetBasics() {
        let a = UUID(), b = UUID(), c = UUID()
        var set = BroadcastTargetSet([a, a, b])
        #expect(set.count == 2, "集合天然去重")

        set.toggle(a)
        #expect(!set.contains(a))
        set.toggle(a)
        #expect(set.contains(a))

        let pruned = set.retain([a])
        #expect(pruned)
        #expect(set.count == 1)
        #expect(set.contains(a))
        let prunedAgain = set.retain([a])
        #expect(!prunedAgain, "无变化时不报告裁剪")
    }

    // MARK: - C. AppState：单 Workspace 选择与生命周期（TF-CODE-QUALITY Phase 1：按 Workspace 隔离）

    @Test("开启广播默认选中全部已连接 Shell；之后新建 Shell 不自动加入")
    func newShellDoesNotJoinAutomatically() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let cfg = config(name: "多壳机")
        fixture.store.upsert(cfg)
        appState.openNewTerminal(cfg, restored: true)
        guard case .terminal(let main)? = appState.activeTab else {
            Issue.record("应有终端标签")
            return
        }
        let (_, broadcast) = appState.registerTestWorkspace(shells: [main])

        // 恢复态会话不是 connected：不开默认种子（真实开启门槛在 toggleBroadcastInput）
        broadcast.isEnabled = true
        #expect(broadcast.targetCount == 0)

        // 显式选中主 Shell 后再新建 pane：新 Shell 不得自动进入目标
        broadcast.setTarget(main.id, isOn: true)
        #expect(broadcast.targetCount == 1)
        let pane = addIdlePane(to: main, config: cfg)
        #expect(broadcast.targetCount == 1, "新建 Shell 不自动加入广播")
        #expect(!broadcast.isTarget(pane.id))
    }

    @Test("关闭目标 Shell 自动移除；关闭非目标 Shell 不影响其他目标")
    func closingShellsPrunesTargets() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let cfg = config(name: "裁剪机")
        fixture.store.upsert(cfg)
        appState.openNewTerminal(cfg, restored: true)
        guard case .terminal(let main)? = appState.activeTab else {
            Issue.record("应有终端标签")
            return
        }
        let p1 = addIdlePane(to: main, config: cfg)
        let p2 = addIdlePane(to: main, config: cfg)
        let (_, broadcast) = appState.registerTestWorkspace(shells: [main, p1, p2])

        broadcast.isEnabled = true
        broadcast.setTarget(p1.id, isOn: true)
        broadcast.setTarget(p2.id, isOn: true)
        #expect(broadcast.targetCount == 2)

        // 关闭非目标 Shell（主会话不在目标里）；占用归属在 sync 前仍可查 → 路由清理
        appState.closePane(of: main, paneID: p2.id)
        #expect(broadcast.isTarget(p1.id))
        #expect(broadcast.targetCount == 1, "只清理被关闭的那个 Shell")

        appState.closePane(of: main, paneID: p1.id)
        #expect(broadcast.targetCount == 0)
        #expect(!broadcast.isEnabled, "目标全部失效 → 自动退出广播")
        #expect(broadcast.notice != nil, "自动退出必须有可见提示")
    }

    @Test("Shell 移出工作区布局（仍存活）后不再接收本工作区广播")
    func shellLeavingLayoutDropsTarget() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let cfg = config(name: "移出机")
        fixture.store.upsert(cfg)
        appState.openNewTerminal(cfg, restored: true)
        guard case .terminal(let main)? = appState.activeTab else {
            Issue.record("应有终端标签")
            return
        }
        let pane = addIdlePane(to: main, config: cfg)
        let (_, broadcast) = appState.registerTestWorkspace(shells: [main, pane])
        broadcast.isEnabled = true
        broadcast.setTarget(pane.id, isOn: true)
        broadcast.setTarget(main.id, isOn: true)

        broadcast.noteShellsLeftWorkspace([pane.id])
        #expect(!broadcast.isTarget(pane.id))
        #expect(broadcast.isTarget(main.id), "其他目标不受影响")
        #expect(main.panes.contains { $0.id == pane.id }, "只是移出布局，Shell 仍存活")
    }

    @Test("切换焦点 / 重排 Shell 顺序不改变目标集合")
    func focusAndReorderKeepTargets() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let cfg = config(name: "焦点机")
        fixture.store.upsert(cfg)
        appState.openNewTerminal(cfg, restored: true)
        guard case .terminal(let main)? = appState.activeTab else {
            Issue.record("应有终端标签")
            return
        }
        let p1 = addIdlePane(to: main, config: cfg)
        let p2 = addIdlePane(to: main, config: cfg)
        let (_, broadcast) = appState.registerTestWorkspace(shells: [main, p1, p2])
        broadcast.isEnabled = true
        broadcast.setTarget(p1.id, isOn: true)

        // 切换焦点（AppState 侧的活动标签 + 视图侧 focus 都不进目标集合）
        appState.activeTabID = main.id
        #expect(broadcast.targetCount == 1)
        #expect(broadcast.isTarget(p1.id))

        // 重排 pane 顺序（布局展示层动作）：身份不变 → 目标不变
        main.panes = [p2, p1]
        #expect(broadcast.targetCount == 1)
        #expect(broadcast.isTarget(p1.id))
        #expect(!broadcast.isTarget(p2.id))
    }

    @Test("断开一个会话：其他会话的 Shell 仍是目标；新增会话不自动加入")
    func sessionLifecycleKeepsOtherTargets() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let cfgA = config(name: "会话A")
        let cfgB = config(name: "会话B")
        fixture.store.upsert(cfgA)
        fixture.store.upsert(cfgB)
        appState.openNewTerminal(cfgA, restored: true)
        appState.openNewTerminal(cfgB, restored: true)

        guard case .terminal(let a)? = appState.openTabs.first,
              case .terminal(let b)? = appState.openTabs.last else {
            Issue.record("应有两个终端标签")
            return
        }
        let (_, broadcast) = appState.registerTestWorkspace(shells: [a, b])
        broadcast.isEnabled = true
        broadcast.setTarget(a.id, isOn: true)
        broadcast.setTarget(b.id, isOn: true)
        #expect(broadcast.targetCount == 2)

        // 关掉 A 的标签：只清理 A 的 Shell
        appState.closeTab(id: a.id)
        #expect(broadcast.targetCount == 1)
        #expect(broadcast.isTarget(b.id))

        // 新增另一个会话（恢复态）：不自动加入
        appState.openNewTerminal(cfgA, restored: true)
        #expect(broadcast.targetCount == 1, "新会话不得自动加入广播")
    }

    @Test("广播目标分组按会话归属展示（数量与名称可见）")
    func targetGroupsExposeNamesAndCount() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let cfg = config(name: "分组机")
        fixture.store.upsert(cfg)
        appState.openNewTerminal(cfg, restored: true)
        guard case .terminal(let main)? = appState.activeTab else {
            Issue.record("应有终端标签")
            return
        }
        let pane = addIdlePane(to: main, config: cfg)
        let (_, broadcast) = appState.registerTestWorkspace(shells: [main, pane])
        broadcast.isEnabled = true
        broadcast.setTarget(main.id, isOn: true)

        let groups = broadcast.shellGroups
        #expect(groups.count == 1)
        #expect(groups.first?.sessionName == "分组机")
        #expect(groups.first?.shells.count == 2, "主会话 + 1 个 pane")
        #expect(groups.first?.shells.map(\.shellIndex) == [1, 2])
    }

    // MARK: - D. 多 Workspace 隔离（TF-CODE-QUALITY Phase 1 必须新增测试）

    /// 注入假枚举源（绕过真实 phase，让分发计划认为 Shell 已连接）；
    /// 投递目标是真实 TerminalSession（send 走暂存通道，不产生副作用）
    private func fakeConnectedProvider(_ records: [(shell: BroadcastShell, session: TerminalSession)])
    -> () -> [(shell: BroadcastShell, session: TerminalSession)] {
        { records }
    }

    @Test("同一 AppState 两个 Workspace：开关、目标集合、Shell 列表互相独立")
    func twoWorkspacesInOneAppStateAreIsolated() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let cfgA = config(name: "甲机")
        let cfgB = config(name: "乙机")
        fixture.store.upsert(cfgA)
        fixture.store.upsert(cfgB)
        appState.openNewTerminal(cfgA, restored: true)
        appState.openNewTerminal(cfgB, restored: true)
        guard case .terminal(let a)? = appState.openTabs.first,
              case .terminal(let b)? = appState.openTabs.last else {
            Issue.record("应有两个终端标签")
            return
        }

        // 各占一个 Workspace（画布独占语义）
        let (wsA, managerA) = appState.registerTestWorkspace(shells: [a])
        let (wsB, managerB) = appState.registerTestWorkspace(shells: [b])

        // Shell 枚举源只暴露本 Workspace 占用的 Shell
        #expect(managerA.shells.map(\.id) == [a.id], "A 不得看到 B 的 Shell")
        #expect(managerB.shells.map(\.id) == [b.id], "B 不得看到 A 的 Shell")

        // A 开广播并选 Shell a；B 保持关闭
        managerA.isEnabled = true
        managerA.setTarget(a.id, isOn: true)
        #expect(managerA.isEnabled)
        #expect(!managerB.isEnabled)

        // A 修改目标集合不改变 B
        managerA.setTarget(b.id, isOn: true)
        #expect(managerA.targetCount == 2)
        #expect(managerB.targetCount == 0)

        // B 的开关动作只影响自己
        managerB.isEnabled = true
        managerB.setTarget(b.id, isOn: true)
        #expect(managerB.targetCount == 1)
        managerB.isEnabled = false
        #expect(managerA.isEnabled, "B 关广播不影响 A")
    }

    @Test("同一 AppState 两个 Workspace：输入只到达本 Workspace 的目标（不跨窗串扰）")
    func broadcastInputRoutesToOwningWorkspaceOnly() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let cfgA = config(name: "路由甲")
        let cfgB = config(name: "路由乙")
        fixture.store.upsert(cfgA)
        fixture.store.upsert(cfgB)
        appState.openNewTerminal(cfgA, restored: true)
        appState.openNewTerminal(cfgB, restored: true)
        guard case .terminal(let a)? = appState.openTabs.first,
              case .terminal(let b)? = appState.openTabs.last else {
            Issue.record("应有两个终端标签")
            return
        }

        let (_, managerA) = appState.registerTestWorkspace(shells: [a])
        let (_, managerB) = appState.registerTestWorkspace(shells: [b])

        // 假枚举源：让分发计划视为已连接（其余真实对象不变）
        let shellA = makeShell(a.id, session: a.id, name: "路由甲")
        let ghostB = makeShell(UUID(), session: b.id, name: "幽灵B")
        managerA.isEnabled = true
        managerA.setTarget(a.id, isOn: true)
        managerA.setTarget(ghostB.id, isOn: true)
        managerA.shellsProvider = fakeConnectedProvider([(shell: shellA, session: a),
                                                         (shell: ghostB, session: b)])
        let shellB = makeShell(b.id, session: b.id, name: "路由乙")
        managerB.isEnabled = true
        managerB.setTarget(shellB.id, isOn: true)
        managerB.shellsProvider = fakeConnectedProvider([(shell: shellB, session: b)])

        // 从 a 输入 → 路由到 A 的 manager → 目标 = ghostB（源 a 被排除），delivered == 1
        let deliveredFromA = appState.broadcastInput(Array("A-KEY".utf8), from: a.id)
        #expect(deliveredFromA == 1, "A 的输入只按 A 的目标分发")

        // 从 b 输入 → 路由到 B 的 manager：唯一目标是源 shellB 本身 → 排除后 0。
        // （若错误路由到 A，A 的两个假目标都不是源 → 会得到 2，断言可区分）
        let deliveredFromB = appState.broadcastInput(Array("B-KEY".utf8), from: b.id)
        #expect(deliveredFromB == 0, "B 的输入按 B 自己的目标分发，不得落到 A 的目标集合")
        #expect(managerA.targetCount == 2, "B 的输入不改变 A 的目标集合")

        // B 关闭广播后：b 的输入不再分发
        managerB.isEnabled = false
        #expect(appState.broadcastInput(Array("B-KEY2".utf8), from: b.id) == 0)
    }

    @Test("关闭 Workspace 只清理自己的广播状态，不影响其他 Workspace")
    func closingWorkspaceDoesNotAffectOthers() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let cfgA = config(name: "关窗甲")
        let cfgB = config(name: "关窗乙")
        fixture.store.upsert(cfgA)
        fixture.store.upsert(cfgB)
        appState.openNewTerminal(cfgA, restored: true)
        appState.openNewTerminal(cfgB, restored: true)
        guard case .terminal(let a)? = appState.openTabs.first,
              case .terminal(let b)? = appState.openTabs.last, a.id != b.id else {
            Issue.record("应有两个终端标签")
            return
        }

        let (wsA, managerA) = appState.registerTestWorkspace(shells: [a])
        let (wsB, managerB) = appState.registerTestWorkspace(shells: [b])

        managerA.isEnabled = true
        managerA.setTarget(a.id, isOn: true)
        managerB.isEnabled = true
        managerB.setTarget(b.id, isOn: true)

        // 模拟窗口 A 关闭：注销 A 的广播状态
        appState.unregisterWorkspaceBroadcast(for: wsA)
        #expect(appState.workspaceBroadcasts[wsA] == nil)
        #expect(appState.workspaceBroadcasts[wsB] === managerB)
        #expect(managerB.isEnabled, "B 的广播不受 A 关窗影响")
        #expect(managerB.isTarget(b.id), "B 的目标不受 A 关窗影响")

        // 注销后的 Workspace 不再参与生命周期收敛与输入路由
        appState.reconcileBroadcastTargets(reason: "after-unregister")
        #expect(managerB.isTarget(b.id))
        #expect(appState.broadcastInput(Array("X".utf8), from: a.id) == 0,
                "已注销 Workspace 的 Shell 不得再分发广播")
    }

    @Test("注销 Workspace 会清空 Manager 的开关、目标与 Shell 枚举源")
    func unregisterDetachesManagerState() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let manager = BroadcastManager()
        let wsID = UUID()
        appState.registerWorkspaceBroadcast(manager, for: wsID)
        manager.shellsProvider = { [] }
        manager.isEnabled = true
        manager.setTarget(UUID(), isOn: true)
        #expect(manager.targetCount == 1)

        appState.unregisterWorkspaceBroadcast(for: wsID)

        #expect(appState.workspaceBroadcasts[wsID] == nil)
        #expect(!manager.isEnabled, "注销后开关必须关闭")
        #expect(manager.targetCount == 0, "注销后目标必须清空")
        #expect(manager.shellsProvider == nil, "注销后不得再持有 Shell 枚举源")
    }

    @Test("Shell 断开后：引用它的 Workspace 目标全部被清理（reconcile 遍历全部 Workspace）")
    func disconnectedShellPrunedFromAllWorkspaces() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let appState = AppState(store: fixture.store)

        let cfg = config(name: "断开机")
        fixture.store.upsert(cfg)
        appState.openNewTerminal(cfg, restored: true)
        guard case .terminal(let main)? = appState.activeTab else {
            Issue.record("应有终端标签")
            return
        }
        let pane = addIdlePane(to: main, config: cfg)
        let (_, managerA) = appState.registerTestWorkspace(shells: [main, pane])
        let wsB = UUID()
        let managerB = BroadcastManager()
        appState.registerWorkspaceBroadcast(managerB, for: wsB)

        managerA.isEnabled = true
        managerA.setTarget(pane.id, isOn: true)
        managerA.setTarget(main.id, isOn: true)
        managerB.isEnabled = true
        managerB.setTarget(main.id, isOn: true)

        // pane 离开工作区（真实路径 = closePane 前的占用路由）
        appState.closePane(of: main, paneID: pane.id)
        #expect(!managerA.isTarget(pane.id), "pane 断开后 A 的目标被清理")
        #expect(managerA.isTarget(main.id), "A 的其他目标不受影响")
        #expect(managerB.isTarget(main.id), "B 的无关目标不受影响")

        // 关闭整个会话：全部 Workspace 的对应目标被 reconcile 清理
        appState.closeTab(id: main.id)
        #expect(!managerA.isTarget(main.id))
        #expect(!managerB.isTarget(main.id))
    }
}
