import Testing
import Foundation
@testable import TermFlow

// MARK: - RDP 文件传输适配（P8-G）
//
// RDP 的 CLIPRDR 由 FreeRDP 自己搬字节，适配层的职责只有一件：
// 把引擎回调翻译成**同一个**传输中心里的真实任务。
// 这里验证：任务登记、真实进度、完成进历史、断开按中断记账、
// 以及"远程→本机没有进度回调时绝不伪造任务"。

@MainActor
@Suite(.serialized)
struct RDPTransferAdapterTests {

    private func makeManager() -> TransferManager {
        TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                        quarantineStore: InMemoryQuarantineStore())
    }

    private func makeAdapter(_ manager: TransferManager) -> RDPTransferAdapter {
        RDPTransferAdapter(manager: manager)
    }

    @Test func 通告后登记排队任务且协议为RDP() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        let connection = UUID()

        adapter.localFilesAnnounced(count: 3, totalBytes: 12_345,
                                    connectionID: connection,
                                    connectionLabel: "办公机 192.168.1.20")

        let job = try #require(manager.jobs.first)
        #expect(job.kind == .upload)
        #expect(job.state == .queued)
        #expect(job.protocolKind == .rdp)
        #expect(job.totalBytes == 12_345)
        #expect(job.sourceConnectionID == connection)
        #expect(job.targetConnectionID == connection)
        #expect(job.sourceLabel.contains("3 项"))
        #expect(job.destination.contains("远程桌面"))
        // 不是双栏发起的任务：没有工作区归属，靠"全部活动"看
        #expect(job.workspaceID == nil)
        #expect(!job.matches(scope: .workspace, workspaceID: "ws-a"))
        #expect(job.matches(scope: .active, workspaceID: nil))
        manager.shutdown()
    }

    @Test func 第一块内容到达才转传输中并累计真实字节() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        adapter.localFilesAnnounced(count: 1, totalBytes: 1_000,
                                    connectionID: UUID(), connectionLabel: "办公机")

        let id = try #require(manager.jobs.first).id
        adapter.uploadProgress(sent: 400, total: 1_000)
        // 进度更新走 0.08s 节流的发布，断言读内存真相而不是发布快照
        var job = try #require(manager.job(id))
        #expect(job.state == .running)
        #expect(job.transferredBytes == 400)
        #expect(abs(job.progress - 0.4) < 0.0001)

        // 乱序/重复回调不把进度算超
        adapter.uploadProgress(sent: 300, total: 1_000)
        adapter.uploadProgress(sent: 800, total: 1_000)
        job = try #require(manager.job(id))
        #expect(job.transferredBytes == 800)
        #expect(manager.jobs.count == 1, "同一批次不能拆成多条任务")
        manager.shutdown()
    }

    @Test func 完成回调后进历史并离开活动列表() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        adapter.localFilesAnnounced(count: 2, totalBytes: 2_048,
                                    connectionID: UUID(), connectionLabel: "办公机")
        adapter.uploadProgress(sent: 1_024, total: 2_048)
        adapter.uploadProgress(sent: 2_048, total: 2_048)

        #expect(manager.jobs(scope: .active, workspaceID: nil).isEmpty)
        let history = manager.jobs(scope: .history, workspaceID: nil)
        #expect(history.count == 1)
        let job = try #require(history.first)
        #expect(job.state == .done)
        #expect(job.transferredBytes == 2_048)
        #expect(job.finishedAt != nil)
        // 历史筛选按协议可查
        #expect(TransferHistoryQuery(protocolKind: .rdp).filter(history).count == 1)
        #expect(TransferHistoryQuery(protocolKind: .sftp).filter(history).isEmpty)
        manager.shutdown()
    }

    @Test func 新批次开始_旧批次按中断收尾不覆盖() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)

        adapter.localFilesAnnounced(count: 1, totalBytes: 1_000,
                                    connectionID: UUID(), connectionLabel: "办公机")
        adapter.uploadProgress(sent: 500, total: 1_000)
        // 用户又复制了别的文件并粘贴：总数变化 = 新批次
        adapter.localFilesAnnounced(count: 1, totalBytes: 3_000,
                                    connectionID: UUID(), connectionLabel: "办公机")
        adapter.uploadProgress(sent: 1_000, total: 3_000)

        let all = manager.jobs
        #expect(all.count == 2)
        let old = try #require(all.first { $0.totalBytes == 1_000 })
        #expect(old.state == .interrupted, "被新批次顶掉的旧任务要如实记中断，不能停在半路")
        let current = try #require(all.first { $0.totalBytes == 3_000 })
        #expect(current.state == .running)
        #expect(current.transferredBytes == 1_000)
        manager.shutdown()
    }

    @Test func 重复通告同一批不重复建任务() {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        let connection = UUID()

        adapter.localFilesAnnounced(count: 1, totalBytes: 500,
                                    connectionID: connection, connectionLabel: "办公机")
        adapter.localFilesAnnounced(count: 1, totalBytes: 500,
                                    connectionID: connection, connectionLabel: "办公机")
        #expect(manager.jobs.count == 1)
        manager.shutdown()
    }

    @Test func 连接断开_进行中批次记为中断且仍可重试() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        adapter.localFilesAnnounced(count: 1, totalBytes: 900,
                                    connectionID: UUID(), connectionLabel: "办公机")
        adapter.uploadProgress(sent: 300, total: 900)
        adapter.connectionClosed()

        let job = try #require(manager.jobs.first)
        #expect(job.state == .interrupted)
        #expect(job.isActiveOrPending, "中断任务必须还留在活动列表里，用户要能重试")
        #expect(job.matches(scope: .active, workspaceID: nil))
        manager.shutdown()
    }

    @Test func 远程到本机没有进度回调时不伪造任务() {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        adapter.remoteFilesAvailable(count: 5)
        #expect(manager.jobs.isEmpty, "拿不到逐字节进度就不登记进度任务，避免假百分比")
        manager.shutdown()
    }

    @Test func 没有前置通告的孤立进度也能如实记账() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        // 例如通告回调因故丢失：进度仍以真实字节为准补一条任务
        adapter.uploadProgress(sent: 600, total: 1_200)

        let registered = try #require(manager.jobs.first)
        let job = try #require(manager.job(registered.id))
        #expect(job.protocolKind == .rdp)
        #expect(job.state == .running)
        #expect(job.transferredBytes == 600)
        #expect(job.totalBytes == 1_200)
        manager.shutdown()
    }

    @Test func RDP任务可被批量历史清理() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        adapter.localFilesAnnounced(count: 1, totalBytes: 100,
                                    connectionID: UUID(), connectionLabel: "办公机")
        adapter.uploadProgress(sent: 100, total: 100)
        #expect(manager.jobs(scope: .history, workspaceID: nil).count == 1)

        #expect(manager.clearHistory(TransferHistoryQuery(protocolKind: .rdp)) == 1)
        #expect(manager.jobs(scope: .history, workspaceID: nil).isEmpty)
        manager.shutdown()
    }
}
