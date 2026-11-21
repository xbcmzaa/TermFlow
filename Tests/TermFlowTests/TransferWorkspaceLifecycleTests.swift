import Testing
import Foundation
@testable import TermFlow

// MARK: - 工作区归属的生命周期（TF-FMTS-FINAL-02 §7）
//
// 这里要回答的不是「筛选函数对不对」，而是三个真实场景：
//  1. 关掉文件工作区，任务还在不在？
//  2. 重开同一工作区（新窗口实例），会不会把上一个窗口的任务认领回来？
//  3. 同一连接开两个窗口，会不会串任务？
//
// 当前 `workspace_id` 的语义是**窗口实例**（见 ADR-017 / 报告 §10）：
// 窗口 = 一次打开的文件工作区会话。刻意不做「按连接/路径猜回旧窗口」的推断，
// 因为同连接多窗口时任何推断都会串任务；宁可让旧任务留在「未分类」。

@MainActor
@Suite(.serialized)
struct TransferWorkspaceLifecycleTests {

    private func job(_ name: String,
                     state: TransferJob.State,
                     workspace: String?) -> TransferJob {
        var job = TransferJob(kind: .upload, sourceName: name,
                              destination: "/srv/\(name)", totalBytes: 100)
        job.state = state
        job.sourcePath = "/Users/tester/\(name)"
        job.targetPath = "/srv/\(name)"
        job.workspaceID = workspace
        job.originPane = workspace == nil ? nil : "left"
        job.workspaceLabel = workspace == nil ? "" : "工作区 \(workspace ?? "")"
        return job
    }

    private func manager(jobs: [TransferJob]) -> TransferManager {
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.previewJobs(jobs)
        return manager
    }

    // MARK: - 关闭 / 重开

    @Test func 关闭工作区_任务还在全部活动里但不属于任何当前工作区() {
        let registry = TransferWorkspaceRegistry()
        registry.activate(workspaceID: "win-1", label: "本地 ↔ 生产")
        let manager = manager(jobs: [
            job("运行中.bin", state: .running, workspace: "win-1"),
            job("失败.bin", state: .failed("磁盘满"), workspace: "win-1"),
        ])
        let currentID = registry.current?.id
        #expect(manager.jobs(scope: .workspace, workspaceID: currentID).count == 2)

        // 关窗：只是「当前工作区」没了，任务本身不能消失
        registry.deactivate(workspaceID: "win-1")
        #expect(registry.current == nil)
        #expect(manager.jobs(scope: .active, workspaceID: registry.current?.id).count == 2,
                "关闭窗口后任务必须仍在全部活动里")
        let noWindow = registry.current?.id
        #expect(manager.jobs(scope: .workspace, workspaceID: noWindow).isEmpty,
                "没有当前工作区时，当前工作区视图应为空（而不是把所有任务都算进来）")
        manager.shutdown()
    }

    @Test func 重开工作区_新窗口不认领旧窗口的任务() {
        let registry = TransferWorkspaceRegistry()
        registry.activate(workspaceID: "win-1", label: "本地 ↔ 生产")
        let manager = manager(jobs: [job("上一个窗口.bin", state: .running, workspace: "win-1")])
        registry.deactivate(workspaceID: "win-1")

        // 重新打开同一个工作区 = 新的窗口实例（新 id），不是复用旧 id
        registry.activate(workspaceID: "win-2", label: "本地 ↔ 生产")
        let claimed = manager.jobs(scope: .workspace, workspaceID: registry.current?.id)
        #expect(claimed.isEmpty, "新窗口不能把旧窗口的任务认领回来")
        #expect(manager.jobs(scope: .active, workspaceID: nil).count == 1, "旧任务仍在全部活动")
        manager.shutdown()
    }

    // MARK: - 多窗口 / 同连接

    @Test func 同一连接两个窗口_互不串任务且关闭互不影响() {
        let registry = TransferWorkspaceRegistry()
        registry.activate(workspaceID: "win-a", label: "连接X ↔ 本地")
        registry.updateConnections(workspaceID: "win-a", label: "连接X ↔ 本地",
                                   left: UUID(uuidString: "00000000-0000-0000-0000-00000000000A"),
                                   right: nil)
        // 第二个窗口用**同一个连接**：窗口标识不同，连接标识相同
        registry.activate(workspaceID: "win-b", label: "连接X ↔ 本地")
        registry.updateConnections(workspaceID: "win-b", label: "连接X ↔ 本地",
                                   left: UUID(uuidString: "00000000-0000-0000-0000-00000000000A"),
                                   right: nil)

        let manager = manager(jobs: [
            job("A窗口任务.bin", state: .running, workspace: "win-a"),
            job("B窗口任务.bin", state: .running, workspace: "win-b"),
        ])

        #expect(registry.current?.id == "win-b", "最后打开的窗口才是当前工作区")
        let currentID = registry.current?.id
        let inB = manager.jobs(scope: .workspace, workspaceID: currentID)
        #expect(inB.map(\.sourceName) == ["B窗口任务.bin"], "同一连接不能把两个窗口混成一个")

        // 关掉 A：current 是 B，A 的 deactivate 不能把 B 清掉
        registry.deactivate(workspaceID: "win-a")
        #expect(registry.current?.id == "win-b", "关闭非当前窗口不应影响当前工作区")
        #expect(manager.jobs(scope: .workspace, workspaceID: "win-a").count == 1,
                "A 的任务仍归属 A")
        #expect(manager.jobs(scope: .active, workspaceID: nil).count == 2)
        manager.shutdown()
    }

    @Test func 关闭当前窗口_回落到另一个仍打开的工作区() {
        let registry = TransferWorkspaceRegistry()
        registry.activate(workspaceID: "win-a", label: "A")
        registry.activate(workspaceID: "win-b", label: "B")
        #expect(registry.current?.id == "win-b")
        registry.deactivate(workspaceID: "win-b")
        // 关掉当前窗口后，当前工作区回落到另一个**仍打开**的窗口，
        // 而不是直接变成「没有打开工作区」（那会让用户以为任务全丢了）
        #expect(registry.current?.id == "win-a")
        registry.deactivate(workspaceID: "win-a")
        #expect(registry.current == nil)
        manager(jobs: []).shutdown()
    }

    // MARK: - 重启

    @Test func 重启后当前工作区为空_但任务归属与历史不丢() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-lifecycle-\(UUID().uuidString).sqlite").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try AppDatabase.openDatabase(at: path)
        let repo = TransferRepository(db: db)

        let running = job("重启前运行中.bin", state: .running, workspace: "win-1")
        repo.upsert(running)
        let done = job("重启前完成.bin", state: .done, workspace: "win-1")
        repo.upsert(done)
        let orphan = job("无归属旧任务.bin", state: .done, workspace: nil)
        repo.upsert(orphan)

        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.bootstrap(repository: repo)

        // 重启后还没有窗口打开 → 没有「当前工作区」
        #expect(manager.jobs(scope: .workspace, workspaceID: nil).isEmpty)
        #expect(manager.jobs(scope: .active, workspaceID: nil).count == 1,
                "重启前的进行中任务应恢复为可处理状态")
        #expect(manager.jobs(scope: .history, workspaceID: nil).count == 2)

        let restored = try #require(manager.jobs(scope: .history, workspaceID: nil)
            .first { $0.sourceName == "重启前完成.bin" })
        #expect(restored.workspaceID == "win-1", "重启不改变已记录的归属")

        // 重新打开窗口：旧的 win-1 任务不进入新窗口
        let registry = TransferWorkspaceRegistry()
        registry.activate(workspaceID: "win-9", label: "重开")
        let reopened = registry.current?.id
        #expect(manager.jobs(scope: .workspace, workspaceID: reopened).isEmpty)
        #expect(manager.unattributedFinishedCount == 1, "无归属旧任务仍按未分类统计")
        manager.shutdown()
    }
}
