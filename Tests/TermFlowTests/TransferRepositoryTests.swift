import Testing
import Foundation
@testable import TermFlow

// MARK: - 传输仓储与数据库迁移专项测试（TF-FMTS Phase 3E）
//
// 全部使用临时库文件，绝不触碰 ~/Library/Application Support/TermFlow。

@MainActor
@Suite(.serialized)
struct TransferRepositoryTests {

    private func tempDBPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-db-\(UUID().uuidString).sqlite").path
    }

    private func makeJob(kind: TransferJob.Kind = .upload,
                         state: TransferJob.State = .queued) -> TransferJob {
        var job = TransferJob(kind: kind,
                              sourceName: "报告 v2.bin",
                              destination: "/srv/data/报告 v2.bin",
                              totalBytes: 1_234_567)
        job.state = state
        job.sessionID = UUID()
        job.sourceConnectionID = UUID()
        job.targetConnectionID = UUID()
        job.sourceLabel = "/Users/tester/报告 v2.bin"
        job.targetLabel = "tester@host:/srv/data/报告 v2.bin"
        job.sourcePath = "/Users/tester/报告 v2.bin"
        job.targetPath = "/srv/data/报告 v2.bin"
        job.transferredBytes = 456_789
        job.retryCount = 2
        job.resumeSourceSize = 1_234_567
        job.resumeSourceModified = Date(timeIntervalSince1970: 1_700_000_000.123)
        job.resumeOffset = 456_789
        job.atomicReplace = false
        job.tempPath = "/srv/data/报告 v2.bin.termflow-part-abcd1234"
        job.startedAt = Date(timeIntervalSince1970: 1_700_000_100)
        return job
    }

    // MARK: - 迁移

    @Test func 迁移_新建库为v24且包含传输表与索引() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        let db = try AppDatabase.openDatabase(at: path)
        #expect(try db.scalarInt("PRAGMA user_version") == 26)

        let tables = try db.query("SELECT name FROM sqlite_master WHERE type='table'", map: { $0.text(0) })
        #expect(tables.contains("transfer_job"))
        #expect(tables.contains("session"))

        let indexes = try db.query("SELECT name FROM sqlite_master WHERE type='index'", map: { $0.text(0) })
        #expect(indexes.contains("idx_transfer_job_created"))
        #expect(indexes.contains("idx_transfer_job_state"))

        let columns = try db.query("SELECT name FROM pragma_table_info('transfer_job')", map: { $0.text(0) })
        for expected in ["id", "kind", "state", "session_id", "source_connection_id",
                         "target_connection_id", "source_label", "target_label",
                         "source_path", "target_path", "file_name", "is_directory",
                         "total_bytes", "transferred_bytes", "error_message", "retry_count",
                         "created_at", "started_at", "finished_at",
                         "resume_source_size", "resume_source_modified",
                         "resume_offset", "atomic_replace", "temp_path"] {
            #expect(columns.contains(expected), "缺少列 \(expected)")
        }
    }

    @Test func 迁移_v21库升级补齐传输表且不丢既有数据() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        // 1) 先建到 v22，再降级模拟 v21 时代的库
        do {
            let db = try AppDatabase.openDatabase(at: path)
            try db.exec("CREATE TABLE probe_legacy (id TEXT PRIMARY KEY, payload TEXT)")
            try db.exec("INSERT INTO probe_legacy (id, payload) VALUES ('p1', '保留我')")
            try db.exec("DROP TABLE transfer_job")
            try db.exec("PRAGMA user_version = 21")
        }

        // 2) 重新打开：迁移应只补表，不动其他表
        let db = try AppDatabase.openDatabase(at: path)
        #expect(try db.scalarInt("PRAGMA user_version") == 26)
        let tables = try db.query("SELECT name FROM sqlite_master WHERE type='table'", map: { $0.text(0) })
        #expect(tables.contains("transfer_job"))
        let payload = try db.query("SELECT payload FROM probe_legacy WHERE id = 'p1'", map: { $0.text(0) })
        #expect(payload == ["保留我"])

        // 3) 幂等：再次打开不报错、版本不变
        let again = try AppDatabase.openDatabase(at: path)
        #expect(try again.scalarInt("PRAGMA user_version") == 26)
    }

    @Test func 迁移_半迁移库缺少temp_path时自动补齐() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        // 模拟早期 v22 草案：表已存在但没有 temp_path 列
        do {
            let db = try AppDatabase.openDatabase(at: path)
            try db.exec("ALTER TABLE transfer_job DROP COLUMN temp_path")
            let columns = try db.query("SELECT name FROM pragma_table_info('transfer_job')",
                                       map: { $0.text(0) })
            #expect(!columns.contains("temp_path"), "前提：列已被移除")
        }

        let reopened = try AppDatabase.openDatabase(at: path)
        let columns = try reopened.query("SELECT name FROM pragma_table_info('transfer_job')",
                                         map: { $0.text(0) })
        #expect(columns.contains("temp_path"), "重新打开后应自动补列（幂等迁移）")
        #expect(try reopened.scalarInt("PRAGMA user_version") == 26)
    }

    @Test func 迁移_重复打开不产生重复表或报错() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        for _ in 0..<3 {
            let db = try AppDatabase.openDatabase(at: path)
            #expect(try db.scalarInt("PRAGMA user_version") == 26)
        }
    }

    // MARK: - 读写往返

    @Test func 写入重载_ID与元数据完全一致() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try AppDatabase.openDatabase(at: path)
        let repo = TransferRepository(db: db)

        let job = makeJob(state: .running)
        repo.upsert(job)

        // 用新仓储实例重新读取（模拟重启后加载）
        let reloaded = TransferRepository(db: db).loadActive()
        #expect(reloaded.count == 1)
        guard let loaded = reloaded.first else { return }

        #expect(loaded.id == job.id)
        #expect(loaded.kind == .upload)
        #expect(loaded.state == .running)
        #expect(loaded.sourceName == job.sourceName)
        #expect(loaded.targetPath == job.targetPath)
        #expect(loaded.sourcePath == job.sourcePath)
        #expect(loaded.sessionID == job.sessionID)
        #expect(loaded.sourceConnectionID == job.sourceConnectionID)
        #expect(loaded.targetConnectionID == job.targetConnectionID)
        #expect(loaded.sourceLabel == job.sourceLabel)
        #expect(loaded.targetLabel == job.targetLabel)
        #expect(loaded.totalBytes == job.totalBytes)
        #expect(loaded.transferredBytes == job.transferredBytes)
        #expect(loaded.retryCount == job.retryCount)
        #expect(loaded.resumeOffset == job.resumeOffset)
        #expect(loaded.resumeSourceSize == job.resumeSourceSize)
        #expect(loaded.atomicReplace == false)
        #expect(loaded.tempPath == job.tempPath, "临时文件路径必须持久化，否则重启后无法续传")
        #expect(loaded.startedAt != nil)
        // 时间戳按毫秒精度往返
        if let a = loaded.resumeSourceModified, let b = job.resumeSourceModified {
            #expect(abs(a.timeIntervalSince(b)) < 0.01)
        } else {
            Issue.record("resumeSourceModified 丢失")
        }
    }

    @Test func 失败态_错误信息可往返() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let repo = TransferRepository(db: try AppDatabase.openDatabase(at: path))

        var job = makeJob(state: .failed("磁盘空间不足"))
        job.finishedAt = Date()
        repo.upsert(job)

        let history = repo.history()
        #expect(history.count == 1)
        guard case .failed(let message)? = history.first?.state else {
            Issue.record("失败态未正确解码：\(String(describing: history.first?.state))")
            return
        }
        #expect(message == "磁盘空间不足")
    }

    @Test func 中断识别_未收尾任务重载为interrupted且保留进度() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let repo = TransferRepository(db: try AppDatabase.openDatabase(at: path))

        var running = makeJob(state: .running)
        running.transferredBytes = 900_000
        repo.upsert(running)
        let paused = makeJob(state: .paused)
        repo.upsert(paused)

        let interrupted = repo.markUnfinishedAsInterrupted()
        #expect(interrupted.count == 2)
        #expect(interrupted.allSatisfy { $0.state == .interrupted })

        let active = repo.loadActive()
        #expect(active.count == 2)
        #expect(active.allSatisfy { $0.state == .interrupted })
        #expect(active.contains { $0.transferredBytes == 900_000 }, "进度不应被清空")
        #expect(repo.history().isEmpty, "中断任务不应进入终态历史")
    }

    @Test func 进度更新_只改进度不动状态() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let repo = TransferRepository(db: try AppDatabase.openDatabase(at: path))

        let job = makeJob(state: .running)
        repo.upsert(job)
        repo.updateProgress(id: job.id, transferred: 2_000_000, total: 2_000_000)

        guard let loaded = repo.loadActive().first else { Issue.record("任务丢失"); return }
        #expect(loaded.state == .running)
        #expect(loaded.transferredBytes == 2_000_000)
        #expect(loaded.totalBytes == 2_000_000)
        #expect(loaded.sourceLabel == job.sourceLabel)
    }

    @Test func 历史_按时间倒序且遵守上限() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let repo = TransferRepository(db: try AppDatabase.openDatabase(at: path))

        var dates: [Date] = []
        for index in 0..<5 {
            var job = makeJob(state: .done)
            job.createdAt = Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            dates.append(job.createdAt)
            repo.upsert(job)
        }
        let all = repo.history(limit: 10)
        #expect(all.count == 5)
        #expect(all.map(\.createdAt) == dates.reversed(), "历史应为新→旧")
        #expect(repo.history(limit: 2).count == 2)
        #expect(repo.countAll() == 5)
    }

    @Test func 清空终态_保留进行中与暂停() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let repo = TransferRepository(db: try AppDatabase.openDatabase(at: path))

        repo.upsert(makeJob(state: .done))
        repo.upsert(makeJob(state: .failed("x")))
        repo.upsert(makeJob(state: .cancelled))
        repo.upsert(makeJob(state: .paused))
        repo.upsert(makeJob(state: .queued))

        repo.clearFinished()
        #expect(repo.countAll() == 2)
        #expect(repo.loadActive().count == 2)
        #expect(repo.history().isEmpty)
    }

    @Test func 历史裁剪_只裁终态且保留最新N条() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let repo = TransferRepository(db: try AppDatabase.openDatabase(at: path))

        for index in 0..<6 {
            var job = makeJob(state: .done)
            job.createdAt = Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            repo.upsert(job)
        }
        repo.upsert(makeJob(state: .paused))
        repo.trimHistory(keeping: 2)

        #expect(repo.history().count == 2)
        #expect(repo.loadActive().count == 1, "进行中任务不应被裁剪")
        #expect(repo.countAll() == 3)
    }
}
