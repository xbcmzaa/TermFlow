import Testing
import Foundation
@testable import TermFlow

// MARK: - 传输历史保留与性能基准（TF-CODE-QUALITY Phase 3）
//
// 内存历史与数据库历史统一保留规则：保留上限 = historyRetentionLimit（默认 500，
// 与 TransferRepository.trimHistory 同口径），实际收敛边界 = 上限 + 迟滞带
// （max(16, 上限/8)）——越过边界才一次裁回上限，摊销逐条终态转换的裁剪开销。
// 活跃任务不参与裁剪。性能对照：historyRetentionLimit = 0 等价旧实现（内存无界）。
@MainActor
@Suite(.serialized)
struct TransferHistoryRetentionTests {

    /// 与 TransferManager.historyHysteresisBand 同口径
    private func hysteresisBand(for limit: Int) -> Int { max(16, limit / 8) }

    private func tempDBPath() -> String {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-retention-\(UUID().uuidString).sqlite").path
    }

    private func makeManager(limit: Int) -> (TransferManager, TransferRepository) {
        let path = tempDBPath()
        let db = try! AppDatabase.openDatabase(at: path)
        let repository = TransferRepository(db: db)
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.bootstrap(repository: repository)
        manager.historyRetentionLimit = limit
        return (manager, repository)
    }

    /// 构造一条任务（显式 createdAt 保证“保留最新”判定确定）
    private func job(name: String, createdAt: Date, state: TransferJob.State = .queued) -> TransferJob {
        var job = TransferJob(kind: .upload,
                              sourceName: name,
                              destination: "/srv/\(name)",
                              totalBytes: 1_000)
        job.state = state
        job.sessionID = UUID()
        job.createdAt = createdAt
        return job
    }

    @Test("终态任务超过保留边界：内存与 DB 同步裁剪最旧，活跃任务一律保留")
    func retentionPrunesOldestTerminalKeepsActive() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let limit = 50
        let band = hysteresisBand(for: limit)
        let (manager, repository) = makeManager(limit: limit)

        // 3 个活跃任务（排队）——绝不因裁剪丢失
        var activeIDs: [UUID] = []
        for i in 0..<3 {
            let job = self.job(name: "active-\(i)", createdAt: base.addingTimeInterval(Double(i)))
            activeIDs.append(manager.registerExternalJob(job))
        }
        // 200 个终态任务，创建时间递增（远超 上限+迟滞带，必然触发多轮裁剪）
        var ids: [UUID] = []
        for i in 0..<200 {
            let job = self.job(name: "t-\(i)", createdAt: base.addingTimeInterval(Double(100 + i)))
            let id = manager.registerExternalJob(job)
            ids.append(id)
            manager.finishExternalJob(id: id, state: .done)
        }

        let bound = limit + band
        let terminalInMemory = manager.jobs.filter(\.isTerminal).count
        #expect(terminalInMemory <= bound, "内存终态收敛到 上限+迟滞带，实际 \(terminalInMemory)")
        #expect(terminalInMemory >= limit, "至少保留上限条数，实际 \(terminalInMemory)")
        #expect(manager.history.count <= bound)
        // 活跃任务原样保留
        for id in activeIDs {
            #expect(manager.job(id) != nil, "活跃任务不得因历史裁剪丢失")
            #expect(manager.jobs.contains { $0.id == id })
        }
        // 保留的是最新的若干条：最早的任务必然被裁掉，最新的必然在
        #expect(manager.job(ids[0]) == nil, "最旧任务应被裁剪")
        #expect(manager.job(ids[199]) != nil, "最新任务应保留")
        // 数据库同一规则
        let dbHistory = repository.history(limit: 10_000)
        #expect(dbHistory.count <= bound, "DB 历史同步收敛，实际 \(dbHistory.count)")
        #expect(dbHistory.count >= limit, "DB 至少保留上限条数，实际 \(dbHistory.count)")

        try? FileManager.default.removeItem(atPath: tempDBPath())
    }

    @Test("裁剪后任务状态正确：保留任务可查、进度不回退")
    func stateCorrectAfterPrune() throws {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let limit = 10
        let band = hysteresisBand(for: limit)
        let (manager, _) = makeManager(limit: limit)

        // 40 条远超 上限+迟滞带(26)，必然触发裁剪
        for i in 0..<40 {
            var job = self.job(name: "p-\(i)", createdAt: base.addingTimeInterval(Double(i)))
            let id = manager.registerExternalJob(job)
            manager.startExternalJob(id: id)
            manager.updateExternalProgress(id: id, transferred: 800, total: 1_000)
            job.transferredBytes = 800
            manager.finishExternalJob(id: id, state: i < 15 ? .done : .failed("模拟失败"))
        }
        #expect(manager.history.count <= limit + band,
                "历史收敛到 上限+迟滞带，实际 \(manager.history.count)")
        #expect(manager.history.count >= limit)
        // 保留的任务状态与进度保持真实值（没有被裁剪逻辑改写）：
        // 后 25 条（较新）是失败任务，最新的一定保留在历史里
        let newest = manager.history.first { $0.state.isFailed }
        #expect(newest != nil, "较新的失败任务应保留在历史里")
        if let kept = manager.history.first {
            #expect(kept.transferredBytes == 800, "进度不因裁剪变化")
        }

        try? FileManager.default.removeItem(atPath: tempDBPath())
    }

    // MARK: 性能基准（对照：limit = 0 等价旧无界内存行为）

    private func bench(historyLimit: Int, jobCount: Int) -> (registerMs: Double, progressMs: Double, historyMs: Double, memoryJobs: Int) {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let (manager, _) = makeManager(limit: historyLimit)

        let jobs = (0..<jobCount).map {
            self.job(name: "b-\($0)", createdAt: base.addingTimeInterval(Double($0)))
        }

        func ms(_ body: () -> Void) -> Double {
            let start = Date()
            body()
            return Date().timeIntervalSince(start) * 1_000
        }

        var ids: [UUID] = []
        ids.reserveCapacity(jobCount)
        let registerMs = ms {
            for job in jobs {
                ids.append(manager.registerExternalJob(job))
            }
        }
        let progressMs = ms {
            for (i, id) in ids.enumerated() {
                manager.updateExternalProgress(id: id, transferred: UInt64(i), total: 1_000)
            }
        }
        let historyMs = ms {
            // 全部进入终态：limit=0（旧行为）内存保留全部 5000 条终态任务；
            // limit=500（新行为）收敛到 500——内存有界性在此直接可见
            for id in ids {
                manager.finishExternalJob(id: id, state: .done)
            }
        }

        return (registerMs, progressMs, historyMs, manager.jobs.count)
    }

    @Test("性能基准：100/500/1000/5000 条（limit=0 旧行为 vs limit=500 新行为）")
    func performanceBenchmarks() {
        let limit = 500
        let band = hysteresisBand(for: limit)
        for count in [100, 500, 1000, 5000] {
            let old = bench(historyLimit: 0, jobCount: count)
            let new = bench(historyLimit: limit, jobCount: count)
            print("[TF-CODE-QUALITY P3] N=\(count) | 旧(无界): 注册 \(String(format: "%.1f", old.registerMs))ms 进度 \(String(format: "%.1f", old.progressMs))ms 收尾+历史 \(String(format: "%.1f", old.historyMs))ms 内存 \(old.memoryJobs) 条 | 新(上限500+迟滞): 注册 \(String(format: "%.1f", new.registerMs))ms 进度 \(String(format: "%.1f", new.progressMs))ms 收尾+历史 \(String(format: "%.1f", new.historyMs))ms 内存 \(new.memoryJobs) 条")
            // 内存有界性：新策略收敛到 上限+迟滞带（旧行为无界增长）
            #expect(new.memoryJobs <= limit + band,
                    "新策略内存必须有界（≤ \(limit + band)），实际 \(new.memoryJobs)")
            if count > limit + band {
                #expect(new.memoryJobs < old.memoryJobs,
                        "N=\(count) 时新策略内存应显著低于旧行为（\(new.memoryJobs) vs \(old.memoryJobs)）")
            }
            // 性能无回退：新策略相对旧行为允许有限开销（摊销裁剪 + 有界内存维护）
            #expect(new.historyMs <= old.historyMs * 2 + 150,
                    "收尾+历史相对旧行为回退过大：旧 \(String(format: "%.0f", old.historyMs))ms 新 \(String(format: "%.0f", new.historyMs))ms")
        }
    }
}
