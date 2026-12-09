import Testing
import Foundation
@testable import TermFlow

// MARK: - RDP 文件传输适配（P8-G）
//
// RDP 的 CLIPRDR 由协议核心搬字节，适配层的职责只有一件：
// 把引擎回调翻译成**同一个**传输中心里的真实任务。
// 这里验证：任务登记、真实进度、完成进历史、取消/失败收尾、断开按中断记账，
// 以及"只有通告、没有字节"时绝不建任务。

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

    private func upload(_ adapter: RDPTransferAdapter, sent: UInt64, total: UInt64) {
        adapter.handle(RDPFileTransferEvent(
            direction: .upload, fileName: nil, fileIndex: 0, fileCount: 0,
            transferred: sent, total: total, state: .progress, message: nil))
    }

    private func finishUpload(_ adapter: RDPTransferAdapter, total: UInt64,
                              state: RDPFileTransferEvent.State = .completed,
                              message: String? = nil) {
        adapter.handle(RDPFileTransferEvent(
            direction: .upload, fileName: nil, fileIndex: 0, fileCount: 0,
            transferred: state == .completed ? total : 0, total: total,
            state: state, message: message))
    }

    private func download(_ adapter: RDPTransferAdapter, transferID: Int,
                          sent: UInt64, total: UInt64) {
        adapter.handle(RDPFileTransferEvent(
            direction: .download, fileName: "a.zip", fileIndex: 0, fileCount: 1,
            transferred: sent, total: total, state: .progress, message: nil))
    }

    @Test func 仅通告不登记任务_避免永久等待中() {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        let connection = UUID()

        adapter.localFilesAnnounced(count: 3, totalBytes: 12_345,
                                    connectionID: connection,
                                    connectionLabel: "办公机 192.168.1.20")

        // 用户实证：远程→本机粘贴落地后，Finder 回写本机粘贴板会被当作
        // 「本地复制」再通告——此时若建 queued 任务就永远等不到首块内容。
        #expect(manager.jobs.isEmpty, "「已通告」不是传输任务，不能登记排队行")
        manager.shutdown()
    }

    @Test func 旧版本遗留的等待中RDP任务被如实收尾为中断() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        var legacy = TransferJob(kind: .upload,
                                 sourceName: "RDP 文件发送",
                                 destination: "远程桌面",
                                 totalBytes: 100)
        legacy.state = .queued
        legacy.applyOrigin(.connection(.rdp), fallback: .rdp)
        let id = manager.registerExternalJob(legacy)
        #expect(manager.job(id)?.state == .queued)

        adapter.localFilesAnnounced(count: 1, totalBytes: 100,
                                    connectionID: UUID(), connectionLabel: "办公机")

        // 修复前会留下这样一条永远等不到远程粘贴的任务行；现在如实收尾，
        // 既不假装完成，也不无限等待。
        #expect(manager.job(id)?.state == .interrupted)
        manager.shutdown()
    }

    @Test func 首块真实内容到达才建任务并进入传输中() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        let connection = UUID()
        adapter.localFilesAnnounced(count: 3, totalBytes: 12_345,
                                    connectionID: connection,
                                    connectionLabel: "办公机 192.168.1.20")
        upload(adapter, sent: 400, total: 12_345)

        let job = try #require(manager.jobs.first)
        #expect(job.kind == .upload)
        #expect(job.state == .running)
        #expect(job.protocolKind == .rdp)
        #expect(job.totalBytes == 12_345)
        #expect(job.sourceConnectionID == connection)
        #expect(job.targetConnectionID == connection)
        #expect(job.sourceLabel.contains("3 项"))
        #expect(job.destination.contains("远程桌面"))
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
        #expect(manager.jobs.isEmpty)

        upload(adapter, sent: 400, total: 1_000)
        // 进度更新走 0.08s 节流的发布，断言读内存真相而不是发布快照
        let id = try #require(manager.jobs.first).id
        var job = try #require(manager.job(id))
        #expect(job.state == .running)
        #expect(job.transferredBytes == 400)
        #expect(abs(job.progress - 0.4) < 0.0001)

        // 乱序/重复回调不把进度算超
        upload(adapter, sent: 300, total: 1_000)
        upload(adapter, sent: 800, total: 1_000)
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
        upload(adapter, sent: 1_024, total: 2_048)
        finishUpload(adapter, total: 2_048)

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

    @Test func 取消后任务如实记为已取消且不残留在活动列表() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        adapter.localFilesAnnounced(count: 1, totalBytes: 4_096,
                                    connectionID: UUID(), connectionLabel: "办公机")
        upload(adapter, sent: 1_024, total: 4_096)
        let id = try #require(manager.jobs.first).id

        adapter.cancelActiveTransfer(direction: .upload)
        let job = try #require(manager.job(id))
        #expect(job.state == .cancelled)
        #expect(job.finishedAt != nil)
        #expect(!job.isActiveOrPending, "取消后必须离开进度区，不能停在 25%")
        manager.shutdown()
    }

    @Test func 失败后任务带明确原因并收尾() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        adapter.localFilesAnnounced(count: 1, totalBytes: 1_000,
                                    connectionID: UUID(), connectionLabel: "办公机")
        upload(adapter, sent: 300, total: 1_000)
        finishUpload(adapter, total: 1_000, state: .failed, message: "接收 a.zip 失败")

        let job = try #require(manager.jobs.first)
        #expect(job.state == .failed("接收 a.zip 失败"))
        #expect(job.finishedAt != nil)
        manager.shutdown()
    }

    @Test func 新批次开始_旧批次按中断收尾不覆盖() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)

        adapter.localFilesAnnounced(count: 1, totalBytes: 1_000,
                                    connectionID: UUID(), connectionLabel: "办公机")
        upload(adapter, sent: 500, total: 1_000)
        // 用户又复制了别的文件并粘贴：总数变化 = 新批次
        adapter.localFilesAnnounced(count: 1, totalBytes: 3_000,
                                    connectionID: UUID(), connectionLabel: "办公机")
        upload(adapter, sent: 1_000, total: 3_000)

        let all = manager.jobs
        #expect(all.count == 2)
        let old = try #require(all.first { $0.totalBytes == 1_000 })
        #expect(old.state == .interrupted, "被新批次顶掉的旧任务要如实记中断，不能停在半路")
        let current = try #require(all.first { $0.totalBytes == 3_000 })
        // 进度发布有 0.08s 节流：断言读内存真相，而不是可能滞后一拍的发布快照
        let currentTruth = try #require(manager.job(current.id))
        #expect(currentTruth.state == .running)
        #expect(currentTruth.transferredBytes == 1_000)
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
        #expect(manager.jobs.isEmpty, "通告本身不建任务，重复通告更不能")
        manager.shutdown()
    }

    @Test func 连接断开_进行中批次记为中断且仍可重试() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        adapter.localFilesAnnounced(count: 1, totalBytes: 900,
                                    connectionID: UUID(), connectionLabel: "办公机")
        upload(adapter, sent: 300, total: 900)
        adapter.connectionClosed()

        let job = try #require(manager.jobs.first)
        #expect(job.state == .interrupted)
        #expect(job.isActiveOrPending, "中断任务必须还留在活动列表里，用户要能重试")
        #expect(job.matches(scope: .active, workspaceID: nil))
        manager.shutdown()
    }

    @Test func 下载方向按真实字节展示进度并可收尾() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        adapter.remoteFilesAvailable(count: 1, transferID: 7, totalBytes: 8_192,
                                     connectionID: UUID(), connectionLabel: "办公机")

        let registered = try #require(manager.jobs.first)
        #expect(registered.kind == .download)
        #expect(registered.state == .running)
        #expect(registered.totalBytes == 8_192)

        download(adapter, transferID: 7, sent: 4_096, total: 8_192)
        var job = try #require(manager.job(registered.id))
        #expect(job.transferredBytes == 4_096)
        #expect(abs(job.progress - 0.5) < 0.0001)

        adapter.handle(RDPFileTransferEvent(
            direction: .download, fileName: nil, fileIndex: 0, fileCount: 1,
            transferred: 8_192, total: 8_192, state: .completed, message: nil))
        job = try #require(manager.job(registered.id))
        #expect(job.state == .done)
        #expect(job.transferredBytes == 8_192)
        manager.shutdown()
    }

    @Test func 取消后的残留进度不会复活任务() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        adapter.remoteFilesAvailable(count: 1, transferID: 5, totalBytes: 1_000,
                                     connectionID: UUID(), connectionLabel: "办公机")
        download(adapter, transferID: 5, sent: 200, total: 1_000)
        let id = try #require(manager.jobs.first).id

        adapter.cancelActiveTransfer(direction: .download)
        // 取消生效前协议端可能还有一拍进度回调，不能凭空再建一条任务
        download(adapter, transferID: 5, sent: 400, total: 1_000)

        #expect(manager.jobs.count == 1)
        #expect(manager.job(id)?.state == .cancelled)
        manager.shutdown()
    }

    @Test func 远程文件落地回写粘贴板不会多出任务() {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        // 用户实证路径：远程复制文件 → 本机粘贴成功 → Finder 把落地文件写回
        // 本机粘贴板 → 0.5s 轮询把它当作「本地复制」再通告服务器。
        adapter.remoteFilesAvailable(count: 1, transferID: 9, totalBytes: 4_096,
                                     connectionID: UUID(), connectionLabel: "办公机")
        adapter.localFilesAnnounced(count: 1, totalBytes: 4_096,
                                    connectionID: UUID(), connectionLabel: "办公机")
        #expect(manager.jobs.count == 1,
                "落地回写不是新的发送批次，不能多出第二条任务")
        manager.shutdown()
    }

    @Test func 没有前置通告的孤立进度也能如实记账() throws {
        let manager = makeManager()
        let adapter = makeAdapter(manager)
        // 例如通告回调因故丢失：进度仍以真实字节为准补一条任务
        upload(adapter, sent: 600, total: 1_200)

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
        upload(adapter, sent: 100, total: 100)
        finishUpload(adapter, total: 100)
        #expect(manager.jobs(scope: .history, workspaceID: nil).count == 1)

        #expect(manager.clearHistory(TransferHistoryQuery(protocolKind: .rdp)) == 1)
        #expect(manager.jobs(scope: .history, workspaceID: nil).isEmpty)
        manager.shutdown()
    }
}

@MainActor
@Suite(.serialized)
struct RDPFilePromiseDelegateTests {

    @Test func 下载未完成时等待_完成后按文件名兑现() {
        let delegate = RDPFilePromiseDelegate()
        let target = URL(fileURLWithPath: "/tmp/远端文件.zip")
        var result: Result<URL, Error>?
        delegate.waitForFile("远端文件.zip") { result = $0 }
        #expect(result == nil, "未完成时不能提前兑现，否则会拿到不存在的文件")

        delegate.resolve(files: ["远端文件.zip": target])
        guard case .success(let url)? = result else {
            Issue.record("下载完成后应兑现承诺")
            return
        }
        #expect(url == target)
    }

    @Test func 取消时等待中的粘贴得到明确错误() {
        let delegate = RDPFilePromiseDelegate()
        var result: Result<URL, Error>?
        delegate.waitForFile("a.zip") { result = $0 }

        delegate.reject(RDPFilePromiseError.cancelled)
        guard case .failure(let error)? = result else {
            Issue.record("取消后不能继续等待")
            return
        }
        #expect((error as? RDPFilePromiseError)?.errorDescription?.contains("取消") == true)
    }

    @Test func 新批次重置后不会拿到上一批文件() {
        let delegate = RDPFilePromiseDelegate()
        delegate.reject(RDPFilePromiseError.cancelled)
        delegate.reset()

        var result: Result<URL, Error>?
        delegate.waitForFile("a.zip") { result = $0 }
        delegate.resolve(files: ["a.zip": URL(fileURLWithPath: "/tmp/a.zip")])
        guard case .success? = result else {
            Issue.record("新批次的同名文件应正常兑现")
            return
        }
    }
}
