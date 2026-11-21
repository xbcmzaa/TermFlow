import Testing
import Foundation
@testable import TermFlow

/// Workspace Shell Registry（TF-WORKSPACE-MULTISESSION Phase 2）
///
/// 验证身份索引与占用约束：聚合、归属、独占、释放、失效清理。
/// 不建立真实 SSH 连接；Shell 生命周期仍由 AppState/TerminalSession 承有，
/// Registry 只做弱引用索引（本组用例显式验证「Registry 不延长 Shell 生命周期」）。
@MainActor
@Suite("Workspace Shell Registry")
struct WorkspaceShellRegistryTests {

    // MARK: 夹具

    private func makeSession(name: String, panes: Int) -> TerminalSession {
        var config = SessionConfig()
        config.name = name
        config.host = "127.0.0.1"
        config.port = 1
        let main = TerminalSession(config: config,
                                   credentials: .password("x"),
                                   hostKeyDecider: { _ in false })
        for _ in 0..<panes {
            main.panes.append(TerminalSession(config: config,
                                              credentials: .password("x"),
                                              hostKeyDecider: { _ in false }))
        }
        return main
    }

    private var mutationCount = 0

    // MARK: 聚合与归属

    @Test("聚合多 Session：主会话在前、会话内序号与归属正确")
    func syncAggregatesMultipleSessions() {
        let web = makeSession(name: "Web-01", panes: 2)      // web1 web2 web3
        let db = makeSession(name: "DB-01", panes: 1)        // db1 db2
        let registry = WorkspaceShellRegistry()
        registry.sync(from: [web, db])

        #expect(registry.count == 5)
        let ids = registry.shellIDs
        #expect(ids == [web.id, web.panes[0].id, web.panes[1].id, db.id, db.panes[0].id],
                "顺序 = 一级标签顺序 ×（主会话、pane1…）")
        #expect(registry.sessionID(of: web.panes[1].id) == web.id, "pane 归属主会话")
        #expect(registry.sessionID(of: db.panes[0].id) == db.id)
        #expect(registry.sessionName(of: web.id) == "Web-01")
        #expect(registry.shellIDs(inSession: db.id).count == 2)
        #expect(registry.displayName(of: db.panes[0].id) == "shell2")
        #expect(registry.shell(web.panes[0].id) === web.panes[0])
    }

    @Test("重复 sync 刷新展示元数据，不产生重复条目")
    func resyncIsIdempotent() {
        let web = makeSession(name: "Web-01", panes: 1)
        let registry = WorkspaceShellRegistry()
        registry.sync(from: [web])
        registry.sync(from: [web])
        #expect(registry.count == 2)
        #expect(registry.shellIDs.count == 2)
    }

    // MARK: 占用（Workspace 独占原则）

    @Test("acquire/release：占用、幂等、跨 Workspace 冲突拒绝")
    func acquireReleaseSemantics() {
        let web = makeSession(name: "Web-01", panes: 1)
        let registry = WorkspaceShellRegistry()
        registry.sync(from: [web])
        let workspaceA = UUID(), workspaceB = UUID()
        let shellID = web.panes[0].id

        #expect(registry.acquire(shellID, by: workspaceA), "空闲 Shell 可被占用")
        #expect(registry.isOccupiedByOther(shellID, workspaceID: workspaceB),
                "其他 Workspace 看到的是被占用")
        #expect(!registry.isOccupiedByOther(shellID, workspaceID: workspaceA))
        #expect(registry.acquire(shellID, by: workspaceA), "同 Workspace 重复占用幂等")
        #expect(!registry.acquire(shellID, by: workspaceB), "跨 Workspace 冲突必须拒绝")
        #expect(registry.workspaceID(occupying: shellID) == workspaceA)

        registry.release(shellID, from: workspaceB)          // 非持有者释放 → 无效果
        #expect(registry.workspaceID(occupying: shellID) == workspaceA)
        registry.release(shellID, from: workspaceA)
        #expect(registry.workspaceID(occupying: shellID) == nil, "释放后回到空闲")
        #expect(registry.isOccupiedByOther(shellID, workspaceID: workspaceB) == false)
    }

    @Test("availableShellIDs：只列空闲或本 Workspace 占用的 Shell，终态失效除外")
    func availableShellsFiltering() {
        let web = makeSession(name: "Web-01", panes: 1)
        let db = makeSession(name: "DB-01", panes: 0)
        let registry = WorkspaceShellRegistry()
        registry.sync(from: [web, db])
        let workspaceA = UUID(), workspaceB = UUID()

        #expect(registry.availableShellIDs(for: workspaceA).count == 3, "全部空闲")

        registry.acquire(web.id, by: workspaceA)
        registry.acquire(web.panes[0].id, by: workspaceB)
        let available = registry.availableShellIDs(for: workspaceA)
        #expect(available == [web.id, db.id], "A 看到：自己占用的 web 主会话 + 空闲的 DB；B 占用的 pane 被排除")
        #expect(registry.availableShellIDs(for: workspaceB) == [web.panes[0].id, db.id],
                "B 只看到自己占用的 + 空闲的")
    }

    @Test("releaseWorkspace：Workspace 关闭释放其全部占用")
    func releaseWorkspaceClearsOwnership() {
        let web = makeSession(name: "Web-01", panes: 2)
        let registry = WorkspaceShellRegistry()
        registry.sync(from: [web])
        let workspaceA = UUID(), workspaceB = UUID()

        registry.acquire(web.id, by: workspaceA)
        registry.acquire(web.panes[1].id, by: workspaceA)
        registry.acquire(web.panes[0].id, by: workspaceB)

        registry.releaseWorkspace(workspaceA)
        #expect(registry.workspaceID(occupying: web.id) == nil)
        #expect(registry.workspaceID(occupying: web.panes[1].id) == nil)
        #expect(registry.workspaceID(occupying: web.panes[0].id) == workspaceB,
                "不影响其他 Workspace 的占用")
    }

    // MARK: 生命周期（Shell 关闭 / Session 关闭 / 弱引用失效）

    @Test("Session 关闭：releaseSession 清理其全部 Shell 索引与占用，不影响其他 Session")
    func releaseSessionScopesToItsShells() {
        let web = makeSession(name: "Web-01", panes: 1)
        let db = makeSession(name: "DB-01", panes: 1)
        let registry = WorkspaceShellRegistry()
        registry.sync(from: [web, db])
        let workspaceA = UUID()
        registry.acquire(web.panes[0].id, by: workspaceA)

        registry.releaseSession(web.id)
        #expect(registry.shell(web.id) == nil && registry.shell(web.panes[0].id) == nil)
        #expect(registry.sessionID(of: web.panes[0].id) == nil)
        #expect(registry.shell(db.id) != nil, "不影响其他 Session")
        #expect(registry.shell(db.panes[0].id) != nil)
        #expect(registry.shellIDs(inSession: db.id).count == 2)
    }

    @Test("sync 反映 Shell 增删：pane 关闭后索引消失；占用关系随条目清理")
    func syncReflectsShellAddRemove() {
        let web = makeSession(name: "Web-01", panes: 1)
        let registry = WorkspaceShellRegistry()
        registry.sync(from: [web])
        let workspaceA = UUID()
        registry.acquire(web.panes[0].id, by: workspaceA)

        // 关闭 pane（真实路径：从 panes 移除，主会话对象不变）
        let paneID = web.panes[0].id
        web.panes.removeFirst()
        registry.sync(from: [web])
        #expect(registry.shell(paneID) == nil, "关闭的 pane 从索引消失")
        #expect(registry.count == 1)

        // 新建 pane：sync 收录，占用关系为空（新建 Shell 默认不占用）
        let newPane = TerminalSession(config: web.config, credentials: .password("x"),
                                      hostKeyDecider: { _ in false })
        web.panes.append(newPane)
        registry.sync(from: [web])
        #expect(registry.shell(newPane.id) === newPane)
        #expect(registry.workspaceID(occupying: newPane.id) == nil)
        #expect(registry.shellIndex(entryOf: newPane.id) == 2, "序号按会话内位置刷新")
    }

    @Test("Registry 弱引用：Shell 释放后条目失效，不延长生命周期")
    func weakReferencesDoNotExtendLifetime() {
        var shell: TerminalSession? = makeSession(name: "临时机", panes: 0)
        let registry = WorkspaceShellRegistry()
        registry.sync(from: [shell!])
        let shellID = shell!.id
        #expect(registry.count == 1)

        // 释放强引用：Registry 不得让 Shell 存活
        let capturedID = shellID
        shell = nil
        registry.pruneStale()
        #expect(registry.count == 0, "弱引用失效的条目应被清理")
        #expect(registry.shell(capturedID) == nil)
        #expect(registry.staleEntryCount == 0)
    }

    @Test("终态失效判定：failed / closed 不算可用")
    func terminallyDeadExcludedFromAvailability() {
        let web = makeSession(name: "Web-01", panes: 1)
        let registry = WorkspaceShellRegistry()
        registry.sync(from: [web])
        let workspaceA = UUID()

        #expect(!registry.entry(web.id)!.isTerminallyDead, "idle 不算终态失效")
        #expect(registry.availableShellIDs(for: workspaceA).count == 2)

        web.panes[0].disconnect()     // → .closed
        registry.sync(from: [web])
        #expect(registry.entry(web.panes[0].id)!.isTerminallyDead)
        #expect(!registry.availableShellIDs(for: workspaceA).contains(web.panes[0].id),
                "终态失效的 Shell 不出现在可用列表")
        #expect(registry.availableShellIDs(for: workspaceA) == [web.id])
    }
}

extension WorkspaceShellRegistry {
    /// 测试辅助：读取条目的会话内序号
    func shellIndex(entryOf shellID: UUID) -> Int? {
        entry(shellID)?.shellIndex
    }
}
