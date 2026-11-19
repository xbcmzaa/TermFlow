import Testing
import Foundation
@testable import TermFlow

// MARK: - 重启恢复专项测试（Phase 3E 数据库恢复链路）
//
// 验证：落库 → 重启加载 → interrupted 识别 → 不自动执行 → 显式恢复续传。

@MainActor
@Suite(.serialized)
struct TransferRecoveryTests {

    private func makeRepo() throws -> (TransferRepository, String) {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-rec-\(UUID().uuidString).sqlite").path
        let db = try AppDatabase.openDatabase(at: path)
        return (TransferRepository(db: db), path)
    }

    private func makeManager() -> TransferManager {
        TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                        quarantineStore: InMemoryQuarantineStore())
    }

    @Test func 重启后中断任务不自动执行_显式恢复后完成() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (repo, dbPath) = try makeRepo()
        defer { try? FileManager.default.removeItem(atPath: dbPath) }

        let payload = TransferFixtures.payload(bytes: 500_000, seed: 77)
        let local = h.localURL("restart.bin")
        try TransferFixtures.write(payload, to: local)
        let remoteTarget = h.remotePath("restart.bin")

        // 模拟「上次运行中断」：任务已落库且状态为 running
        var job = TransferJob(kind: .upload,
                              sourceName: "restart.bin",
                              destination: remoteTarget,
                              totalBytes: UInt64(payload.count))
        job.state = .running
        job.sourcePath = local.path
        job.targetPath = remoteTarget
        job.localPath = local.path
        job.remotePath = remoteTarget
        job.sessionID = h.session.config.id
        job.sourceConnectionID = h.session.config.id
        job.startedAt = Date()
        repo.upsert(job)

        // 重启：新 Manager 从同一仓储加载
        let manager = makeManager()
        manager.bootstrap(repository: repo)
        #expect(manager.job(job.id)?.state == .interrupted, "重启后应识别为 interrupted")

        // 不自动执行：等一段时间后仍是 interrupted，且远端没有产生目标文件
        try? await Task.sleep(for: .milliseconds(400))
        #expect(manager.job(job.id)?.state == .interrupted, "中断任务不应被自动重跑")
        #expect(!FileManager.default.fileExists(atPath: remoteTarget), "中断任务不应自行写目标文件")

        // 显式恢复：经 sessionProvider 重建会话后继续
        manager.sessionProvider = { _ in h.session }
        manager.retry(job.id)
        _ = await TransferWait.until(timeout: 20) {
            manager.job(job.id)?.state == .done || (manager.job(job.id)?.state.isFailed ?? false)
        }
        #expect(manager.job(job.id)?.state == .done,
                "恢复失败：\(String(describing: manager.job(job.id)?.state))")
        #expect(TransferFixtures.sha256(URL(fileURLWithPath: remoteTarget))
                == TransferFixtures.sha256(local))
        #expect(manager.job(job.id)?.retryCount == 1)
    }

    @Test func 重启后按记录偏移续传_不重复不丢失() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (repo, dbPath) = try makeRepo()
        defer { try? FileManager.default.removeItem(atPath: dbPath) }

        let payload = TransferFixtures.payload(bytes: 900_000, seed: 79)
        let local = h.localURL("partial.bin")
        try TransferFixtures.write(payload, to: local)
        let remoteTarget = h.remotePath("partial.bin")

        var job = TransferJob(kind: .upload,
                              sourceName: "partial.bin",
                              destination: remoteTarget,
                              totalBytes: UInt64(payload.count))
        let temp = remoteTarget + ".termflow-part-\(String(job.id.uuidString.prefix(8)))"
        // 预置远端临时文件的前 300KB（模拟上次已传部分）
        try Data(payload.prefix(300_000)).write(to: URL(fileURLWithPath: temp))

        job.state = .interrupted
        job.sourcePath = local.path
        job.targetPath = remoteTarget
        job.localPath = local.path
        job.remotePath = remoteTarget
        job.sessionID = h.session.config.id
        job.sourceConnectionID = h.session.config.id
        job.tempPath = temp
        job.transferredBytes = 300_000
        job.resumeOffset = 300_000
        job.resumeSourceSize = UInt64(payload.count)
        job.resumeSourceModified = LocalTransferHandle.modified(at: local)
        repo.upsert(job)

        let manager = makeManager()
        manager.bootstrap(repository: repo)
        #expect(manager.job(job.id)?.resumeOffset == 300_000)

        manager.sessionProvider = { _ in h.session }
        manager.retry(job.id)
        _ = await TransferWait.until(timeout: 20) {
            manager.job(job.id)?.state == .done || (manager.job(job.id)?.state.isFailed ?? false)
        }
        #expect(manager.job(job.id)?.state == .done,
                "续传失败：\(String(describing: manager.job(job.id)?.state))")
        #expect(manager.job(job.id)?.resumeOffset == 300_000, "应沿用记录偏移而不是从 0 开始")
        #expect(TransferFixtures.sha256(URL(fileURLWithPath: remoteTarget))
                == TransferFixtures.sha256(local), "续传后内容错位（重复或丢失）")
    }

    @Test func 重启后临时文件长度不符_放弃续传从头重传() async throws {
        let h = try await TransferHarness.make()
        defer { Task { await h.shutdown() } }
        let (repo, dbPath) = try makeRepo()
        defer { try? FileManager.default.removeItem(atPath: dbPath) }

        let payload = TransferFixtures.payload(bytes: 400_000, seed: 81)
        let local = h.localURL("mismatch.bin")
        try TransferFixtures.write(payload, to: local)
        let remoteTarget = h.remotePath("mismatch.bin")

        var job = TransferJob(kind: .upload,
                              sourceName: "mismatch.bin",
                              destination: remoteTarget,
                              totalBytes: UInt64(payload.count))
        let temp = remoteTarget + ".termflow-part-\(String(job.id.uuidString.prefix(8)))"
        // 临时文件比记录偏移短 → 必须放弃续传
        try Data(payload.prefix(100_000)).write(to: URL(fileURLWithPath: temp))

        job.state = .interrupted
        job.sourcePath = local.path
        job.targetPath = remoteTarget
        job.localPath = local.path
        job.remotePath = remoteTarget
        job.sessionID = h.session.config.id
        job.sourceConnectionID = h.session.config.id
        job.tempPath = temp
        job.transferredBytes = 250_000
        job.resumeOffset = 250_000
        job.resumeSourceSize = UInt64(payload.count)
        job.resumeSourceModified = LocalTransferHandle.modified(at: local)
        repo.upsert(job)

        let manager = makeManager()
        manager.bootstrap(repository: repo)
        manager.sessionProvider = { _ in h.session }
        manager.retry(job.id)
        _ = await TransferWait.until(timeout: 20) {
            manager.job(job.id)?.state == .done || (manager.job(job.id)?.state.isFailed ?? false)
        }
        #expect(manager.job(job.id)?.state == .done,
                "重传失败：\(String(describing: manager.job(job.id)?.state))")
        #expect(manager.job(job.id)?.tempPath != nil)
        #expect(TransferFixtures.sha256(URL(fileURLWithPath: remoteTarget))
                == TransferFixtures.sha256(local), "长度校验失败后必须整文件重传")
    }
}
