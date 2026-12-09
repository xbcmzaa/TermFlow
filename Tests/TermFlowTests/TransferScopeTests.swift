import Testing
import Foundation
@testable import TermFlow

// MARK: - 传输中心作用域 / 归属 / 历史（P8-G）
//
// 覆盖任务书 §3 的判据要求：
//  - 当前工作区只显示**本工作区**的任务；
//  - 全部活动不受工作区筛选限制；
//  - 历史独立查询，成功/取消不再占用当前工作区；
//  - 失败任务已结束传输但仍需处理，必须保留在活动视图里；
//  - 归属来自创建时快照，**禁止**按名称/路径推测。
//
// 全部使用临时库文件，不触碰 ~/Library/Application Support/TermFlow。

@Suite struct TransferScopeRulesTests {

    private func job(_ kind: TransferJob.Kind = .upload,
                     state: TransferJob.State = .running,
                     createdAt: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> TransferJob {
        var job = TransferJob(kind: kind,
                              sourceName: "report.pdf",
                              destination: "/srv/data/report.pdf",
                              totalBytes: 1_024)
        job.state = state
        job.createdAt = createdAt
        return job
    }

    // MARK: 归属

    @Test func 归属_创建时快照写入四个字段() {
        var job = job()
        job.applyOrigin(.workspace("ws-a", label: "本地 ↔ 生产", pane: "left", protocolKind: .sftp),
                        fallback: .unknown)
        #expect(job.workspaceID == "ws-a")
        #expect(job.workspaceLabel == "本地 ↔ 生产")
        #expect(job.originPane == "left")
        #expect(job.protocolKind == .sftp)
    }

    @Test func 归属_协议未知时用调用方兜底而非写成unknown() {
        var localCopy = TransferJob(kind: .localCopy, sourceName: "a", destination: "b", totalBytes: nil)
        localCopy.applyOrigin(.unattributed, fallback: .local)
        #expect(localCopy.protocolKind == .local)

        var sftp = job()
        sftp.applyOrigin(.unattributed, fallback: .sftp)
        #expect(sftp.protocolKind == .sftp)
        // 无归属 ≠ 有归属：workspaceID 仍必须为空
        #expect(sftp.workspaceID == nil)
    }

    @Test func 归属_非双栏发起的任务没有栏位() {
        var job = job()
        job.applyOrigin(.connection(.rdp), fallback: .rdp)
        #expect(job.workspaceID == nil)
        #expect(job.originPane == nil)
        #expect(job.protocolKind == .rdp)
    }

    // MARK: 作用域矩阵

    @Test func 当前工作区_只收进行中与失败待处理() {
        let active: [TransferJob.State] = [.queued, .running, .pausing, .paused,
                                           .cancelling, .interrupted]
        for state in active {
            var job = job(state: state)
            job.applyOrigin(.workspace("ws-a", pane: "left", protocolKind: .sftp), fallback: .sftp)
            #expect(job.matches(scope: .workspace, workspaceID: "ws-a"), "\(state) 应在当前工作区")
            #expect(job.matches(scope: .active, workspaceID: nil), "\(state) 应在全部活动")
            #expect(!job.matches(scope: .history, workspaceID: nil), "\(state) 不该进历史")
        }
        // 失败：已结束但需处理
        var failed = job(state: .failed("磁盘已满"))
        failed.applyOrigin(.workspace("ws-a", pane: "left", protocolKind: .sftp), fallback: .sftp)
        #expect(failed.matches(scope: .workspace, workspaceID: "ws-a"))
        #expect(failed.matches(scope: .active, workspaceID: nil))
        #expect(failed.matches(scope: .history, workspaceID: nil))

        // 成功 / 取消：只在历史
        for state in [TransferJob.State.done, .cancelled] {
            var finished = job(state: state)
            finished.applyOrigin(.workspace("ws-a", pane: "right", protocolKind: .sftp), fallback: .sftp)
            #expect(!finished.matches(scope: .workspace, workspaceID: "ws-a"), "\(state) 不该占用当前工作区")
            #expect(!finished.matches(scope: .active, workspaceID: nil), "\(state) 不该在全部活动")
            #expect(finished.matches(scope: .history, workspaceID: nil))
        }
    }

    @Test func 当前工作区_不认别人的任务() {
        var job = job()
        job.applyOrigin(.workspace("ws-a", pane: "left", protocolKind: .sftp), fallback: .sftp)
        #expect(!job.matches(scope: .workspace, workspaceID: "ws-b"))
        #expect(job.matches(scope: .workspace, workspaceID: "ws-a"))
    }

    @Test func 当前工作区_无归属的旧任务永不归入() {
        let legacy = job()   // workspaceID 默认 nil
        #expect(!legacy.matches(scope: .workspace, workspaceID: "ws-a"))
        #expect(!legacy.matches(scope: .workspace, workspaceID: nil))
        #expect(legacy.matches(scope: .active, workspaceID: nil), "无归属不影响它在全部活动里出现")
    }

    @Test func 归属_禁止按路径或名称推测() {
        // 任务内容里出现另一个工作区的名字与路径，但归属仍是创建时记录的 ws-a
        var job = job()
        job.sourceName = "ws-b-project.tar"
        job.sourcePath = "/Users/tester/ws-b/ws-b-project.tar"
        job.targetPath = "/srv/ws-b/ws-b-project.tar"
        job.targetLabel = "tester@ws-b:/srv/ws-b"
        job.applyOrigin(.workspace("ws-a", label: "本地 ↔ ws-b", pane: "left", protocolKind: .sftp),
                        fallback: .sftp)

        #expect(!job.matches(scope: .workspace, workspaceID: "ws-b"))
        #expect(job.matches(scope: .workspace, workspaceID: "ws-a"))
    }

    @Test func 全部活动_跨工作区汇总() {
        var a = job()
        a.applyOrigin(.workspace("ws-a", pane: "left", protocolKind: .sftp), fallback: .sftp)
        var b = job(state: .paused)
        b.applyOrigin(.workspace("ws-b", pane: "right", protocolKind: .rdp), fallback: .rdp)
        var legacy = job(state: .interrupted)
        legacy.protocolKind = .unknown   // v23 之前落库、协议未记录

        let all = [a, b, legacy].filter { $0.matches(scope: .active, workspaceID: nil) }
        #expect(all.count == 3, "三个不同工作区/无归属的任务都应在全部活动里")
        #expect(Set(all.map(\.protocolKind)) == [.sftp, .rdp, .unknown])
        #expect(all.filter { $0.belongsTo(workspaceID: "ws-a") }.count == 1)
    }
}

// MARK: - 历史查询

@Suite struct TransferHistoryQueryTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)   // 固定"现在"，不依赖真实时钟

    private func job(_ name: String,
                     protocolKind: TransferProtocol = .sftp,
                     kind: TransferJob.Kind = .upload,
                     state: TransferJob.State = .done,
                     createdAt: Date? = nil,
                     source: UUID? = nil,
                     target: UUID? = nil) -> TransferJob {
        var job = TransferJob(kind: kind,
                              sourceName: name,
                              destination: "/srv/data/\(name)",
                              totalBytes: 10)
        job.state = state
        job.protocolKind = protocolKind
        job.sourceConnectionID = source
        job.targetConnectionID = target
        if let createdAt { job.createdAt = createdAt }
        return job
    }

    @Test func 空查询判定() {
        #expect(TransferHistoryQuery().isEmpty)
        #expect(!TransferHistoryQuery(window: .today).isEmpty)
        #expect(TransferHistoryQuery(searchText: "  ").isEmpty, "纯空白等同于没有筛选条件")
    }

    @Test func 时间窗_按创建时间过滤() {
        let fresh = job("新.pdf", createdAt: now.addingTimeInterval(-3600))
        let week = job("本周.pdf", createdAt: now.addingTimeInterval(-3 * 86_400))
        let month = job("本月.pdf", createdAt: now.addingTimeInterval(-20 * 86_400))
        let old = job("去年.pdf", createdAt: now.addingTimeInterval(-400 * 86_400))
        let all = [fresh, week, month, old]

        #expect(TransferHistoryQuery(window: .today).filter(all, now: now).count == 1)
        #expect(TransferHistoryQuery(window: .week).filter(all, now: now).count == 2)
        #expect(TransferHistoryQuery(window: .month).filter(all, now: now).count == 3)
        #expect(TransferHistoryQuery(window: .all).filter(all, now: now).count == 4)
    }

    @Test func 协议与方向与连接筛选() {
        let conn = UUID()
        let sftpUpload = job("a.pdf", protocolKind: .sftp, kind: .upload, source: UUID(), target: conn)
        let rdpDownload = job("b.pdf", protocolKind: .rdp, kind: .download, source: conn, target: UUID())
        let localCopy = job("c.pdf", protocolKind: .local, kind: .localCopy)
        let all = [sftpUpload, rdpDownload, localCopy]

        #expect(TransferHistoryQuery(protocolKind: .rdp).filter(all, now: now).map(\.sourceName) == ["b.pdf"])
        #expect(TransferHistoryQuery(kind: .localCopy).filter(all, now: now).map(\.sourceName) == ["c.pdf"])
        // 连接：源或目标命中都算（RDP 那条的目标是本连接）
        #expect(TransferHistoryQuery(connectionID: conn).filter(all, now: now).count == 2)
        // 本机复制没有连接身份，不该被任何连接筛选命中
        #expect(TransferHistoryQuery(connectionID: UUID()).filter(all, now: now).isEmpty)
    }

    @Test func 关键词_覆盖来源目标与标签() {
        var target = job("x.bin")
        target.targetPath = "/srv/归档/2026/季度报告.xlsx"
        target.sourceLabel = "/Users/tester/桌面/季度报告.xlsx"
        let other = job("y.bin")

        let query = TransferHistoryQuery(searchText: "季度报告")
        #expect(query.filter([target, other], now: now).count == 1)
        #expect(TransferHistoryQuery(searchText: "季度报告.XLSX").filter([target], now: now).count == 1,
                "搜索应忽略大小写")
        #expect(TransferHistoryQuery(searchText: "不存在").filter([target], now: now).isEmpty)
    }

    @Test func 结果按创建时间倒序且同时间稳定() {
        let older = job("old.pdf", createdAt: now.addingTimeInterval(-100))
        let newer = job("new.pdf", createdAt: now.addingTimeInterval(-10))
        let twinA = job("twin-a.pdf", createdAt: now)
        let twinB = job("twin-b.pdf", createdAt: now)

        let result = TransferHistoryQuery().filter([older, newer, twinA, twinB], now: now)
        #expect(result.count == 4)
        #expect(result[0].createdAt == now)
        #expect(result[1].createdAt == now)
        // 同一时刻按 id 兜底，顺序确定（多次调用一致）
        let again = TransferHistoryQuery().filter([twinB, twinA, newer, older], now: now)
        #expect(result.map(\.id) == again.map(\.id))
        #expect(result.last?.sourceName == "old.pdf")
    }

    @Test func 组合筛选_取交集() {
        let conn = UUID()
        let hit = job("hit.pdf", protocolKind: .rdp, kind: .download,
                      createdAt: now.addingTimeInterval(-60), source: conn)
        let wrongProtocol = job("p.pdf", protocolKind: .sftp, kind: .download,
                                createdAt: now.addingTimeInterval(-60), source: conn)
        let tooOld = job("o.pdf", protocolKind: .rdp, kind: .download,
                         createdAt: now.addingTimeInterval(-40 * 86_400), source: conn)
        let wrongKind = job("k.pdf", protocolKind: .rdp, kind: .upload,
                            createdAt: now.addingTimeInterval(-60), source: conn)

        let query = TransferHistoryQuery(window: .week, protocolKind: .rdp,
                                         connectionID: conn, kind: .download, searchText: "hit")
        #expect(query.filter([hit, wrongProtocol, tooOld, wrongKind], now: now).map(\.sourceName) == ["hit.pdf"])
    }
}

// MARK: - 显示排序

@MainActor
@Suite struct TransferDisplayOrderTests {

    private func job(_ state: TransferJob.State, at offset: TimeInterval) -> TransferJob {
        var job = TransferJob(kind: .upload, sourceName: "f", destination: "d", totalBytes: 1)
        job.state = state
        job.createdAt = Date(timeIntervalSince1970: 1_700_000_000 + offset)
        return job
    }

    @Test func 运行中优先_其次排队_失败在前_终态垫底() {
        let done = job(.done, at: 100)
        let failed = job(.failed("x"), at: 90)
        let paused = job(.paused, at: 80)
        let queued = job(.queued, at: 70)
        let running = job(.running, at: 60)

        let sorted = [done, failed, paused, queued, running].sorted { TransferManager.displayOrder($0, $1) }
        #expect(sorted.map(\.state) == [.running, .queued, .paused, .failed("x"), .done])
    }

    @Test func 同级按创建时间倒序() {
        let older = job(.queued, at: 10)
        let newer = job(.queued, at: 20)
        let sorted = [older, newer].sorted { TransferManager.displayOrder($0, $1) }
        #expect(sorted.map(\.id) == [newer.id, older.id])
    }
}

// MARK: - 落库 → 重启 → 作用域（集成）

@MainActor
@Suite(.serialized)
struct TransferScopePersistenceTests {

    private func tempDBPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-scope-\(UUID().uuidString).sqlite").path
    }

    private func makeManager() -> TransferManager {
        TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                        quarantineStore: InMemoryQuarantineStore())
    }

    private func seed(_ repo: TransferRepository,
                      name: String,
                      state: TransferJob.State,
                      workspace: String?,
                      protocolKind: TransferProtocol,
                      createdAt: Date) {
        var job = TransferJob(kind: .upload, sourceName: name,
                              destination: "/srv/\(name)", totalBytes: 100)
        job.state = state
        job.createdAt = createdAt
        job.sourcePath = "/Users/tester/\(name)"
        job.targetPath = "/srv/\(name)"
        job.workspaceID = workspace
        job.originPane = workspace == nil ? nil : "left"
        job.workspaceLabel = workspace == nil ? "" : "工作区 \(workspace!)"
        job.protocolKind = protocolKind
        repo.upsert(job)
    }

    @Test func 重启后归属与协议完整恢复_旧记录显示未分类() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try AppDatabase.openDatabase(at: path)
        let repo = TransferRepository(db: db)

        let now = Date()
        seed(repo, name: "本工作区.bin", state: .done, workspace: "ws-a", protocolKind: .sftp,
             createdAt: now.addingTimeInterval(-10))
        seed(repo, name: "别人工作区.bin", state: .done, workspace: "ws-b", protocolKind: .rdp,
             createdAt: now.addingTimeInterval(-20))
        seed(repo, name: "旧任务.bin", state: .done, workspace: nil, protocolKind: .sftp,
             createdAt: now.addingTimeInterval(-30))

        let manager = makeManager()
        manager.bootstrap(repository: repo)

        let history = manager.jobs(scope: .history, workspaceID: nil)
        #expect(history.count == 3)

        let restored = try #require(history.first { $0.sourceName == "别人工作区.bin" })
        #expect(restored.workspaceID == "ws-b")
        #expect(restored.protocolKind == .rdp)
        #expect(restored.originPane == "left")
        #expect(restored.workspaceLabel == "工作区 ws-b")

        // 当前工作区过滤：只有 ws-a
        let scoped = manager.jobs(scope: .workspace, workspaceID: "ws-a")
        #expect(scoped.isEmpty, "成功的任务不该占用当前工作区")

        // 未分类计数（旧记录）
        #expect(manager.unattributedFinishedCount == 1)
        #expect(!manager.hasActiveJobs(workspaceID: "ws-a"))
        manager.shutdown()
    }

    @Test func 当前工作区_跨重启保留归属且失败任务仍可见() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try AppDatabase.openDatabase(at: path)
        let repo = TransferRepository(db: db)

        let now = Date()
        seed(repo, name: "失败.bin", state: .failed("磁盘已满"), workspace: "ws-a",
             protocolKind: .sftp, createdAt: now.addingTimeInterval(-5))
        seed(repo, name: "进行中.bin", state: .running, workspace: "ws-a",
             protocolKind: .rdp, createdAt: now.addingTimeInterval(-10))
        seed(repo, name: "别人.bin", state: .running, workspace: "ws-b",
             protocolKind: .sftp, createdAt: now.addingTimeInterval(-15))
        seed(repo, name: "完成.bin", state: .done, workspace: "ws-a",
             protocolKind: .local, createdAt: now.addingTimeInterval(-20))

        let manager = makeManager()
        manager.bootstrap(repository: repo)

        let mine = manager.jobs(scope: .workspace, workspaceID: "ws-a")
        #expect(mine.map(\.sourceName).sorted() == ["失败.bin", "进行中.bin"].sorted())
        // 失败任务必须还能看到错误信息（重试入口依赖它）
        let failed = try #require(mine.first { $0.sourceName == "失败.bin" })
        if case .failed(let message) = failed.state {
            #expect(message == "磁盘已满")
        } else {
            Issue.record("失败任务的状态没有保留错误信息")
        }
        // 运行中任务重启后被标记为 interrupted（可恢复），仍在当前工作区
        let interrupted = try #require(mine.first { $0.sourceName == "进行中.bin" })
        #expect(interrupted.state == .interrupted)
        #expect(interrupted.protocolKind == .rdp)

        #expect(manager.hasActiveJobs(workspaceID: "ws-a"))
        #expect(!manager.hasActiveJobs(workspaceID: "ws-c"))

        // 全部活动不受工作区限制
        #expect(manager.jobs(scope: .active, workspaceID: nil).count == 3)
        // 历史只放已结束的
        #expect(manager.jobs(scope: .history, workspaceID: nil).count == 2)
        manager.shutdown()
    }

    @Test func 清理历史_只删已结束且尊重筛选条件() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try AppDatabase.openDatabase(at: path)
        let repo = TransferRepository(db: db)

        let now = Date()
        seed(repo, name: "rdp-done.bin", state: .done, workspace: "ws-a",
             protocolKind: .rdp, createdAt: now.addingTimeInterval(-10))
        seed(repo, name: "sftp-done.bin", state: .done, workspace: "ws-a",
             protocolKind: .sftp, createdAt: now.addingTimeInterval(-20))
        seed(repo, name: "sftp-failed.bin", state: .failed("网络中断"), workspace: "ws-a",
             protocolKind: .sftp, createdAt: now.addingTimeInterval(-30))
        seed(repo, name: "sftp-running.bin", state: .running, workspace: "ws-a",
             protocolKind: .sftp, createdAt: now.addingTimeInterval(-40))

        let manager = makeManager()
        manager.bootstrap(repository: repo)
        #expect(manager.jobs(scope: .history, workspaceID: nil).count == 3)

        // 只清 RDP 的历史
        let removed = manager.clearHistory(TransferHistoryQuery(protocolKind: .rdp))
        #expect(removed == 1)
        #expect(manager.jobs(scope: .history, workspaceID: nil).map(\.sourceName).sorted()
                == ["sftp-done.bin", "sftp-failed.bin"])
        // 活动任务一条都不该被清掉
        #expect(manager.jobs(scope: .active, workspaceID: nil).count == 2)

        // 清全部历史：失败任务仍需重试/看错误，默认保留
        #expect(manager.clearHistory() == 1, "只删已完成的那条")
        #expect(manager.jobs(scope: .history, workspaceID: nil).map(\.sourceName) == ["sftp-failed.bin"])
        #expect(manager.pendingFailureCount() == 1)
        #expect(manager.jobs(scope: .active, workspaceID: nil).count == 2, "失败与中断都还在活动列表")
        #expect(repo.countAll() == 2, "失败与未结束任务都不能被批量清理删掉")

        // 显式包括失败时才一并清理
        #expect(manager.clearHistory(includingFailed: true) == 1)
        #expect(manager.jobs(scope: .history, workspaceID: nil).isEmpty)
        #expect(manager.jobs(scope: .active, workspaceID: nil).count == 1, "中断任务仍保留可恢复")
        #expect(repo.countAll() == 1)
        manager.shutdown()
    }
}

// MARK: - schema v23 迁移

@MainActor
@Suite(.serialized)
struct TransferAttributionMigrationTests {

    private func tempDBPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-mig23-\(UUID().uuidString).sqlite").path
    }

    @Test func 新建库直接是v24且带归属四列与两个索引() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try AppDatabase.openDatabase(at: path)

        #expect(try db.scalarInt("PRAGMA user_version") == 26)
        let columns = try db.query("SELECT name FROM pragma_table_info('transfer_job')", map: { $0.text(0) })
        for expected in ["protocol", "workspace_id", "origin_pane", "workspace_label"] {
            #expect(columns.contains(expected), "缺少列 \(expected)")
        }
        let indexes = try db.query("SELECT name FROM sqlite_master WHERE type='index'", map: { $0.text(0) })
        #expect(indexes.contains("idx_transfer_job_workspace"))
        #expect(indexes.contains("idx_transfer_job_protocol"))
    }

    @Test func v22库升级_旧记录协议兜底sftp且归属为空() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }

        // 1) 先建到 v23，再退回 v22 的形态（去掉归属列与索引），并写一条"旧任务"
        do {
            let db = try AppDatabase.openDatabase(at: path)
            try db.exec("DROP INDEX IF EXISTS idx_transfer_job_workspace")
            try db.exec("DROP INDEX IF EXISTS idx_transfer_job_protocol")
            for column in ["protocol", "workspace_id", "origin_pane", "workspace_label"] {
                try db.exec("ALTER TABLE transfer_job DROP COLUMN \(column)")
            }
            try db.exec("""
            INSERT INTO transfer_job (id, kind, state, source_label, target_label,
                                      source_path, target_path, file_name, created_at)
            VALUES ('11111111-2222-3333-4444-555555555555', 'upload', 'done',
                    '/Users/tester/旧.bin', 'tester@host:/srv/旧.bin',
                    '/Users/tester/旧.bin', '/srv/旧.bin', '旧.bin',
                    '2025-01-02T03:04:05.000Z')
            """)
            try db.exec("PRAGMA user_version = 22")
        }

        // 2) 重新打开：补齐列，旧记录 protocol 走 DEFAULT 'sftp'、workspace 为空
        let db = try AppDatabase.openDatabase(at: path)
        #expect(try db.scalarInt("PRAGMA user_version") == 26)

        let repo = TransferRepository(db: db)
        let history = repo.history()
        let legacy = try #require(history.first)
        #expect(legacy.protocolKind == .sftp, "旧记录默认按 SFTP 处理")
        #expect(legacy.workspaceID == nil, "归属不明必须留空，不能猜")
        #expect(legacy.originPane == nil)
        #expect(legacy.workspaceLabel == "")
        // 归属不明 → 不进任何「当前工作区」，但仍在历史里可查
        #expect(!legacy.matches(scope: .workspace, workspaceID: "ws-a"))
        #expect(legacy.matches(scope: .history, workspaceID: nil))

        // 3) 幂等：再打开一次不报错、版本不变、旧记录不丢
        let again = try AppDatabase.openDatabase(at: path)
        #expect(try again.scalarInt("PRAGMA user_version") == 26)
        #expect(TransferRepository(db: again).countAll() == 1)
    }

    @Test func 下载任务重载后本地与远端方向不颠倒() throws {
        let path = tempDBPath()
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try AppDatabase.openDatabase(at: path)
        let repo = TransferRepository(db: db)

        var job = TransferJob(kind: .download, sourceName: "远端.bin",
                              destination: "/Users/tester/远端.bin", totalBytes: 10)
        job.state = .interrupted
        job.sourcePath = "/srv/data/远端.bin"                 // 远端
        job.targetPath = "/Users/tester/远端.bin"             // 本地
        job.localPath = job.targetPath
        job.remotePath = job.sourcePath
        repo.upsert(job)

        let loaded = try #require(repo.loadActive().first)
        #expect(loaded.localPath == "/Users/tester/远端.bin", "续传要用本地路径当落点")
        #expect(loaded.remotePath == "/srv/data/远端.bin", "续传要从远端取数")
    }
}
