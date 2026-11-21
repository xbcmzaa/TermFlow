import Foundation

// MARK: - 传输任务仓储（TF-FMTS）
//
// 复用 AppDatabase（SQLite），只新增 `transfer_job` 表，不建第二套数据库。
// 访问域：MainActor（与既有 Store 层一致）；SQLiteDatabase 自身非 Sendable，
// 因此所有读写都在主线程完成，网络/IO 在 Worker 的 nonisolated 域。
//
// 写入策略（见 ADR-010）：
//  - 状态变更 / 任务创建 → 立即落库；
//  - 进度 → 由 TransferManager 节流（≤1Hz）落库，避免频繁写盘。

@MainActor
final class TransferRepository {

    private let db: SQLiteDatabase

    /// ISO8601（含毫秒），与 created_at 字符串排序一致
    nonisolated(unsafe) private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init(db: SQLiteDatabase) {
        self.db = db
    }

    /// 生产库（打开失败时为 nil；调用方降级为内存态，不阻塞传输）
    static func sharedOrNil() -> TransferRepository? {
        guard let db = try? AppDatabase.shared() else { return nil }
        return TransferRepository(db: db)
    }

    // MARK: - 写

    /// 插入或全量覆盖（按 id）
    func upsert(_ job: TransferJob) {
        let sql = """
        INSERT OR REPLACE INTO transfer_job (
            id, kind, state, session_id, source_connection_id, target_connection_id,
            source_label, target_label, source_path, target_path, file_name, is_directory,
            total_bytes, transferred_bytes, error_message, retry_count,
            created_at, started_at, finished_at,
            resume_source_size, resume_source_modified, resume_offset, atomic_replace,
            temp_path,
            protocol, workspace_id, origin_pane, workspace_label
        ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        """
        let errorText: String
        if case .failed(let message) = job.state { errorText = message } else { errorText = "" }
        let args: [SQLValue] = [
            .text(job.id.uuidString),
            .text(Self.encodeKind(job.kind)),
            .text(Self.encodeState(job.state)),
            job.sessionID.map { .text($0.uuidString) } ?? .null,
            job.sourceConnectionID.map { .text($0.uuidString) } ?? .null,
            job.targetConnectionID.map { .text($0.uuidString) } ?? .null,
            .text(job.sourceLabel),
            .text(job.targetLabel),
            job.sourcePath.map { .text($0) } ?? .null,
            job.targetPath.map { .text($0) } ?? .null,
            .text(job.sourceName),
            .int(job.isDirectory ? 1 : 0),
            job.totalBytes.map { .int(Int64($0)) } ?? .null,
            .int(Int64(job.transferredBytes)),
            .text(errorText),
            .int(Int64(job.retryCount)),
            .text(Self.format(job.createdAt)),
            job.startedAt.map { .text(Self.format($0)) } ?? .null,
            job.finishedAt.map { .text(Self.format($0)) } ?? .null,
            job.resumeSourceSize.map { .int(Int64($0)) } ?? .null,
            job.resumeSourceModified.map { .text(Self.format($0)) } ?? .null,
            .int(Int64(job.resumeOffset)),
            .int(job.atomicReplace ? 1 : 0),
            job.tempPath.map { .text($0) } ?? .null,
            .text(job.protocolKind.rawValue),
            job.workspaceID.map { .text($0) } ?? .null,
            job.originPane.map { .text($0) } ?? .null,
            .text(job.workspaceLabel),
        ]
        do {
            _ = try db.run(sql, args)
        } catch {
            NSLog("TermFlow: transfer_job 写入失败 \(job.id): \(error)")
        }
    }

    /// 启动时把上次未收尾的任务标记为 interrupted（可恢复），返回已更新的任务
    @discardableResult
    func markUnfinishedAsInterrupted() -> [TransferJob] {
        var interrupted: [TransferJob] = []
        for var job in loadActive() {
            job.state = .interrupted
            job.bytesPerSecond = 0
            upsert(job)
            interrupted.append(job)   // 必须返回改写后的快照，否则内存态仍显示 running/cancelling
        }
        return interrupted
    }

    /// 仅更新进度（高频写用；字段少、避免整行覆盖）
    func updateProgress(id: UUID, transferred: UInt64, total: UInt64?) {
        let sql = "UPDATE transfer_job SET transferred_bytes = ?, total_bytes = ? WHERE id = ?"
        let args: [SQLValue] = [
            .int(Int64(transferred)),
            total.map { .int(Int64($0)) } ?? .null,
            .text(id.uuidString),
        ]
        _ = try? db.run(sql, args)
    }

    func delete(id: UUID) {
        _ = try? db.run("DELETE FROM transfer_job WHERE id = ?", [.text(id.uuidString)])
    }

    /// 清空终态历史（保留进行中/暂停/中断）
    func clearFinished() {
        _ = try? db.run("""
        DELETE FROM transfer_job
        WHERE state IN ('done','cancelled','failed')
        """)
    }

    /// 历史保留上限：超出按创建时间删除最旧（默认 500）
    func trimHistory(keeping limit: Int = 500) {
        guard limit > 0 else { return }
        _ = try? db.run("""
        DELETE FROM transfer_job
        WHERE state IN ('done','cancelled','failed')
          AND id NOT IN (
            SELECT id FROM transfer_job
            WHERE state IN ('done','cancelled','failed')
            ORDER BY created_at DESC LIMIT \(limit)
          )
        """)
    }

    // MARK: - 读

    /// 非终态任务（queued/running/pausing/paused/cancelling/interrupted）
    func loadActive() -> [TransferJob] {
        let sql = """
        SELECT * FROM transfer_job
        WHERE state IN ('queued','running','pausing','paused','cancelling','interrupted')
        ORDER BY created_at ASC
        """
        return (try? db.query(sql, map: Self.decode)) ?? []
    }

    /// 传输历史（终态），新→旧
    func history(limit: Int = 200) -> [TransferJob] {
        let sql = """
        SELECT * FROM transfer_job
        WHERE state IN ('done','cancelled','failed')
        ORDER BY created_at DESC LIMIT \(max(1, limit))
        """
        return (try? db.query(sql, map: Self.decode)) ?? []
    }

    func countAll() -> Int {
        (try? db.scalarInt("SELECT COUNT(*) FROM transfer_job")).map(Int.init) ?? 0
    }

    // MARK: - 编解码

    private static func decode(_ row: SQLRow) -> TransferJob {
        // 列序号与 upsert 的 INSERT 列表一致
        let id = UUID(uuidString: row.text(0)) ?? UUID()
        let kind = decodeKind(row.text(1))
        let state = decodeState(row.text(2), error: row.text(14))
        var job = TransferJob(
            id: id,
            kind: kind,
            sourceName: row.text(10),
            destination: row.text(9),
            totalBytes: row.text(12).isEmpty ? nil : UInt64(row.int(12))
        )
        job.state = state
        job.sessionID = UUID(uuidString: row.text(3))
        job.sourceConnectionID = UUID(uuidString: row.text(4))
        job.targetConnectionID = UUID(uuidString: row.text(5))
        job.sourceLabel = row.text(6)
        job.targetLabel = row.text(7)
        job.sourcePath = row.text(8).isEmpty ? nil : row.text(8)
        job.targetPath = row.text(9).isEmpty ? nil : row.text(9)
        job.isDirectory = row.int(11) == 1
        job.transferredBytes = UInt64(max(0, row.int(13)))
        job.retryCount = Int(row.int(15))
        job.createdAt = parse(row.text(16)) ?? Date()
        job.startedAt = parse(row.text(17))
        job.finishedAt = parse(row.text(18))
        job.resumeSourceSize = row.text(19).isEmpty ? nil : UInt64(row.int(19))
        job.resumeSourceModified = parse(row.text(20))
        job.resumeOffset = UInt64(max(0, row.int(21)))
        job.atomicReplace = row.int(22) != 0
        job.tempPath = row.text(23).isEmpty ? nil : row.text(23)
        // v23 追加在表尾（ALTER TABLE 追加列），列序号固定为 24…27。
        // 旧记录（v23 之前写入）protocol 由 DEFAULT 'sftp' 兜底、workspace 为空——
        // 空归属一律按「未分类」处理，不得凭路径推测。
        job.protocolKind = TransferProtocol(rawValue: row.text(24)) ?? .unknown
        job.workspaceID = row.text(25).isEmpty ? nil : row.text(25)
        job.originPane = row.text(26).isEmpty ? nil : row.text(26)
        job.workspaceLabel = row.text(27)
        // 旧字段（断点续传）与 source/target 的方向**相反**才是对的：
        // 下载任务的 sourcePath 是远端、targetPath 是本地。
        // 之前无条件 source→local / target→remote 会把下载的方向写反，
        // 重启后按 localPath/remotePath 续传会朝错误的一端发请求（P8-G 修正）。
        job.localPath = kind == .download ? job.targetPath : job.sourcePath
        job.remotePath = kind == .download ? job.sourcePath : job.targetPath
        job.bytesPerSecond = 0
        return job
    }

    private static func format(_ date: Date) -> String {
        formatter.string(from: date)
    }

    private static func parse(_ text: String) -> Date? {
        guard !text.isEmpty else { return nil }
        return formatter.date(from: text)
    }

    private static func encodeKind(_ kind: TransferJob.Kind) -> String {
        switch kind {
        case .upload: return "upload"
        case .download: return "download"
        case .remoteToRemote: return "remoteToRemote"
        case .localCopy: return "localCopy"
        }
    }

    private static func decodeKind(_ text: String) -> TransferJob.Kind {
        switch text {
        case "download": return .download
        case "remoteToRemote": return .remoteToRemote
        case "localCopy": return .localCopy
        default: return .upload
        }
    }

    private static func encodeState(_ state: TransferJob.State) -> String {
        switch state {
        case .queued: return "queued"
        case .running: return "running"
        case .done: return "done"
        case .failed: return "failed"
        case .cancelling: return "cancelling"
        case .cancelled: return "cancelled"
        case .pausing: return "pausing"
        case .paused: return "paused"
        case .interrupted: return "interrupted"
        }
    }

    private static func decodeState(_ text: String, error: String) -> TransferJob.State {
        switch text {
        case "running": return .running
        case "done": return .done
        case "failed": return .failed(error.isEmpty ? "传输失败" : error)
        case "cancelling": return .cancelling
        case "cancelled": return .cancelled
        case "pausing": return .pausing
        case "paused": return .paused
        case "interrupted": return .interrupted
        default: return .queued
        }
    }
}
