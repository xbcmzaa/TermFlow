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

    // MARK: - AppState：选择与生命周期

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

        // 恢复态会话不是 connected：不开默认种子（真实开启门槛在 toggleBroadcastInput）
        appState.broadcastEnabled = true
        #expect(appState.broadcastTargetCount == 0)

        // 显式选中主 Shell 后再新建 pane：新 Shell 不得自动进入目标
        appState.setBroadcastTarget(main.id, isOn: true)
        #expect(appState.broadcastTargetCount == 1)
        let pane = addIdlePane(to: main, config: cfg)
        #expect(appState.broadcastTargetCount == 1, "新建 Shell 不自动加入广播")
        #expect(!appState.isBroadcastTarget(pane.id))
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

        appState.broadcastEnabled = true
        appState.setBroadcastTarget(p1.id, isOn: true)
        appState.setBroadcastTarget(p2.id, isOn: true)
        #expect(appState.broadcastTargetCount == 2)

        // 关闭非目标 Shell（主会话不在目标里）
        appState.closePane(of: main, paneID: p2.id)
        #expect(appState.isBroadcastTarget(p1.id))
        #expect(appState.broadcastTargetCount == 1, "只清理被关闭的那个 Shell")

        appState.closePane(of: main, paneID: p1.id)
        #expect(appState.broadcastTargetCount == 0)
        #expect(!appState.broadcastEnabled, "目标全部失效 → 自动退出广播")
        #expect(appState.broadcastNotice != nil, "自动退出必须有可见提示")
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
        appState.broadcastEnabled = true
        appState.setBroadcastTarget(pane.id, isOn: true)
        appState.setBroadcastTarget(main.id, isOn: true)

        appState.noteShellsLeftWorkspace([pane.id])
        #expect(!appState.isBroadcastTarget(pane.id))
        #expect(appState.isBroadcastTarget(main.id), "其他目标不受影响")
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
        appState.broadcastEnabled = true
        appState.setBroadcastTarget(p1.id, isOn: true)

        // 切换焦点（AppState 侧的活动标签 + 视图侧 focus 都不进目标集合）
        appState.activeTabID = main.id
        #expect(appState.broadcastTargetCount == 1)
        #expect(appState.isBroadcastTarget(p1.id))

        // 重排 pane 顺序（布局展示层动作）：身份不变 → 目标不变
        main.panes = [p2, p1]
        #expect(appState.broadcastTargetCount == 1)
        #expect(appState.isBroadcastTarget(p1.id))
        #expect(!appState.isBroadcastTarget(p2.id))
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
        appState.broadcastEnabled = true
        appState.setBroadcastTarget(a.id, isOn: true)
        appState.setBroadcastTarget(b.id, isOn: true)
        #expect(appState.broadcastTargetCount == 2)

        // 关掉 A 的标签：只清理 A 的 Shell
        appState.closeTab(id: a.id)
        #expect(appState.broadcastTargetCount == 1)
        #expect(appState.isBroadcastTarget(b.id))

        // 新增另一个会话（恢复态）：不自动加入
        appState.openNewTerminal(cfgA, restored: true)
        #expect(appState.broadcastTargetCount == 1, "新会话不得自动加入广播")
    }

    @Test("两个工作区（两个 AppState）目标集合互不污染")
    func workspacesDoNotShareTargets() throws {
        let fixture = try makeFixture()
        defer { teardown(fixture) }
        let first = AppState(store: fixture.store)
        let second = AppState(store: fixture.store)

        let cfg = config(name: "同服务器")
        fixture.store.upsert(cfg)
        first.openNewTerminal(cfg, restored: true)
        second.openNewTerminal(cfg, restored: true)
        guard case .terminal(let a)? = first.activeTab,
              case .terminal(let b)? = second.activeTab else {
            Issue.record("两个工作区都应有终端")
            return
        }
        #expect(a.id != b.id, "两个工作区是两个独立 Shell")

        first.broadcastEnabled = true
        first.setBroadcastTarget(a.id, isOn: true)
        second.broadcastEnabled = true
        second.setBroadcastTarget(b.id, isOn: true)

        #expect(first.broadcastTargetCount == 1)
        #expect(second.broadcastTargetCount == 1)
        #expect(first.isBroadcastTarget(a.id))
        #expect(!first.isBroadcastTarget(b.id), "另一个工作区的 Shell 不得混入")
        #expect(second.isBroadcastTarget(b.id))
        #expect(!second.isBroadcastTarget(a.id))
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
        addIdlePane(to: main, config: cfg)
        appState.broadcastEnabled = true
        appState.setBroadcastTarget(main.id, isOn: true)

        let groups = appState.broadcastShellGroups
        #expect(groups.count == 1)
        #expect(groups.first?.sessionName == "分组机")
        #expect(groups.first?.shells.count == 2, "主会话 + 1 个 pane")
        #expect(groups.first?.shells.map(\.shellIndex) == [1, 2])
    }
}
