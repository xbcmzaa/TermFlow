import XCTest
@testable import TermFlow

@MainActor
final class OpsPhase8Tests: XCTestCase {

    private var directory: URL!
    private var databasePath: String!
    private var defaults: UserDefaults!
    private var defaultsSuite: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ops-phase8-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("termflow.sqlite").path
        defaultsSuite = "termflow.ops.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
        defaults.removePersistentDomain(forName: defaultsSuite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func openRepository() throws -> (OpsRepository, SQLiteDatabase) {
        let db = try AppDatabase.openDatabase(at: databasePath)
        return (OpsRepository(database: db), db)
    }

    private func sample(configID: UUID = UUID(),
                        at date: Date = Date(),
                        cpu: Double = 10,
                        mem: Double = 40,
                        disk: Double = 30,
                        load: Double = 0.5,
                        disks: [OpsDiskPoint] = [],
                        netErrors: UInt64 = 0) -> OpsMetricSample {
        var sample = OpsMetricSample(configID: configID, collectedAt: date)
        sample.cpuCount = 4
        sample.cpuPercent = cpu
        sample.memUsedPercent = mem
        sample.memTotalBytes = 8 * 1_024 * 1_024 * 1_024
        sample.memUsedBytes = UInt64(Double(sample.memTotalBytes ?? 0) * mem / 100)
        sample.diskUsedPercent = disk
        sample.disks = disks
        sample.load1 = load
        sample.netRxErrors = netErrors
        sample.netTxErrors = 0
        return sample
    }

    // MARK: - Schema

    func testSchemaV15CreatesOpsTables() throws {
        let db = try AppDatabase.openDatabase(at: databasePath)
        XCTAssertEqual(try db.scalarInt("PRAGMA user_version"), 25)
        let tables = try db.query("SELECT name FROM sqlite_master WHERE type = 'table'",
                                  map: { $0.text(0) })
        for table in ["monitor_sample", "monitor_rollup", "alert_event", "automation_task",
                      "automation_run", "deployment_project", "deployment_run",
                      "report_record", "knowledge_entry", "maintenance_log"] {
            XCTAssertTrue(tables.contains(table), "v15 应创建 \(table)")
        }
        let projectColumns = try db.query("SELECT name FROM pragma_table_info('deployment_project')",
                                          map: { $0.text(0) })
        XCTAssertTrue(projectColumns.contains("deployCommand"))
        XCTAssertTrue(projectColumns.contains("frozenFingerprint"))
    }

    // MARK: - 健康分析

    func testHealthAnalysisFlagsCriticalDiskAndCPUWithEvidence() {
        let configID = UUID()
        let report = OpsHealthAnalyzer.analyze(OpsHealthContext(
            configID: configID,
            targetName: "web-1",
            sample: sample(cpu: 97, mem: 60, disk: 96,
                           disks: [OpsDiskPoint(mount: "/", usedBytes: 96_000, totalBytes: 100_000, percent: 96)]),
            history: [],
            now: Date()
        ))
        XCTAssertEqual(report.grade, .critical)
        XCTAssertLessThanOrEqual(report.score, 49)
        XCTAssertTrue(report.findings.contains { $0.kind == .cpu && $0.severity == .critical })
        XCTAssertTrue(report.findings.contains { $0.kind == .disk && $0.severity == .critical })
        XCTAssertFalse(report.facts.isEmpty, "事实数据必须来自真实采样")
        XCTAssertTrue(report.facts.allSatisfy { !$0.source.isEmpty })
        XCTAssertNil(report.aiNarrative, "AI 不可用时不能编造解释")
    }

    func testHealthAnalysisReportsInsufficientDataInsteadOfInventing() {
        let report = OpsHealthAnalyzer.analyze(OpsHealthContext(
            configID: UUID(), targetName: "empty", sample: nil, history: []
        ))
        XCTAssertEqual(report.grade, .insufficientData)
        XCTAssertEqual(report.score, 0)
        XCTAssertTrue(report.facts.isEmpty)
        XCTAssertTrue(report.summary.contains("数据不足"))
    }

    func testHealthAnalysisDetectsMemoryGrowthTrend() {
        let configID = UUID()
        let now = Date()
        var history: [OpsMetricSample] = []
        for index in 0..<6 {
            let date = now.addingTimeInterval(TimeInterval(-index * 300))
            history.append(sample(configID: configID, at: date, mem: 50 + Double(5 - index) * 3))
        }
        let current = sample(configID: configID, at: now, mem: 68)
        let report = OpsHealthAnalyzer.analyze(OpsHealthContext(
            configID: configID, targetName: "db-1", sample: current, history: history, now: now
        ))
        XCTAssertTrue(report.findings.contains { $0.kind == .memory && $0.title.contains("增长") })
        XCTAssertTrue(report.facts.contains { $0.kind == .history })
    }

    // MARK: - 告警

    func testAlertEngineFiresDeduplicatesAndRecovers() throws {
        let (repository, _) = try openRepository()
        let engine = AlertEngine(repository: repository, defaults: defaults)
        engine.updateRules([
            OpsAlertRule(id: "cpu", kind: .cpu, enabled: true, threshold: 80,
                         durationSeconds: 0, severity: .warning, suppressSeconds: 0)
        ])
        let configID = UUID()
        let hot = sample(configID: configID, cpu: 92)
        engine.ingest(sample: hot, configName: "web-1", history: [], now: Date())
        XCTAssertEqual(engine.activeEvents.count, 1)
        let firstID = engine.activeEvents[0].id

        engine.ingest(sample: sample(configID: configID, cpu: 93),
                      configName: "web-1", history: [], now: Date().addingTimeInterval(5))
        XCTAssertEqual(engine.activeEvents.count, 1, "持续异常不能重复生成告警")
        XCTAssertEqual(engine.activeEvents[0].id, firstID)

        engine.ingest(sample: sample(configID: configID, cpu: 20),
                      configName: "web-1", history: [], now: Date().addingTimeInterval(10))
        XCTAssertTrue(engine.activeEvents.isEmpty)
        XCTAssertTrue(engine.recentEvents.contains { $0.id == firstID && $0.state == .recovered })

        // 应用重启：状态从数据库恢复
        let reloaded = AlertEngine(repository: repository, defaults: defaults)
        XCTAssertTrue(reloaded.recentEvents.contains { $0.id == firstID && $0.state == .recovered })
    }

    func testAlertDurationRequiresSustainedCondition() throws {
        let (repository, _) = try openRepository()
        let engine = AlertEngine(repository: repository, defaults: defaults)
        engine.updateRules([
            OpsAlertRule(id: "disk", kind: .disk, enabled: true, threshold: 90,
                         durationSeconds: 120, severity: .critical, suppressSeconds: 0)
        ])
        let configID = UUID()
        let start = Date()
        engine.ingest(sample: sample(configID: configID, disk: 95),
                      configName: "db-1", history: [], now: start)
        XCTAssertTrue(engine.activeEvents.isEmpty, "未达到持续时间不应告警")
        engine.ingest(sample: sample(configID: configID, disk: 95),
                      configName: "db-1", history: [], now: start.addingTimeInterval(121))
        XCTAssertEqual(engine.activeEvents.count, 1)
    }

    // MARK: - 自动化权限冻结

    func testAutomationTaskFreezesPermissionAndRejectsSilentExpansion() throws {
        let (repository, _) = try openRepository()
        let runtime = OpsRuntimeService()
        let service = AutomationService(repository: repository, runtime: runtime,
                                        alerts: nil, reports: nil, health: nil)
        let configID = UUID()
        service.resolveConfigName = { id in id == configID ? "web-1" : nil }
        service.expectedFingerprint = { _ in "SHA256:frozen" }

        guard let task = service.createTask(name: "巡检", configID: configID,
                                            preset: .healthCheck, unit: "", path: "",
                                            port: 0, mode: .readOnly, allowedMutation: false,
                                            scheduleKind: .interval, intervalSeconds: 3_600) else {
            return XCTFail("任务应创建成功")
        }
        XCTAssertEqual(task.permission.mode, .readOnly)
        XCTAssertEqual(task.permission.allowedTools, [OpsTaskPreset.healthCheck.rawValue])
        XCTAssertEqual(task.frozenFingerprint, "SHA256:frozen")
        XCTAssertFalse(task.permission.allowedMutation)

        var expanded = task
        expanded.permission.mode = .fullAccess
        expanded.permission.allowedMutation = true
        XCTAssertNotNil(service.updateTask(expanded, expandConfirmed: false),
                        "扩大权限必须重新确认")

        var disguised = task
        disguised.permission.preset = .logCleanup
        XCTAssertNotNil(service.updateTask(disguised, expandConfirmed: false),
                        "改变操作范围必须重新确认")

        // 聊天模式变化不改变已冻结任务
        XCTAssertEqual(service.tasks.first?.permission.mode, .readOnly)
    }

    func testAutomationReadOnlyTaskBlocksMutatingPresetExecution() throws {
        let (repository, _) = try openRepository()
        let runtime = OpsRuntimeService()
        let service = AutomationService(repository: repository, runtime: runtime,
                                        alerts: nil, reports: nil, health: nil)
        let configID = UUID()
        service.resolveConfigName = { _ in "web-1" }
        guard let task = service.createTask(name: "清理", configID: configID,
                                            preset: .logCleanup, unit: "",
                                            path: "/var/log", port: 0,
                                            mode: .readOnly, allowedMutation: true,
                                            scheduleKind: .interval,
                                            intervalSeconds: 3_600) else {
            return XCTFail("任务应创建成功")
        }
        XCTAssertTrue(task.permission.preset.isMutating)
        XCTAssertFalse(task.permission.allowedMutation,
                       "只读模式下即使勾选变更也不能冻结为允许")
    }

    // MARK: - 数据保留

    func testRetentionPurgesOnlyExpiredSamples() throws {
        let (repository, _) = try openRepository()
        let configID = UUID()
        let now = Date()
        let old = sample(configID: configID, at: now.addingTimeInterval(-48 * 3_600))
        let fresh = sample(configID: configID, at: now)
        try repository.insertSample(old, tier: "raw")
        try repository.insertSample(fresh, tier: "raw")
        XCTAssertEqual(repository.sampleCount(tier: "raw"), 2)
        let removed = try repository.purgeSamples(tier: "raw",
                                                  before: now.addingTimeInterval(-24 * 3_600))
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(repository.sampleCount(tier: "raw"), 1)
    }

    // MARK: - 报告与知识库

    func testKnowledgeSearchPrioritizesVerifiedAndFiltersEnvironment() throws {
        let (repository, _) = try openRepository()
        let service = ReportKnowledgeService(repository: repository)
        let verified = service.recordKnowledge(title: "nginx 502", symptom: "upstream timeout",
                                                environment: "Ubuntu 22.04", solution: "调整 proxy_read_timeout",
                                                verification: .verified, tags: "nginx")
        _ = service.recordKnowledge(title: "nginx 502 未验证", symptom: "upstream timeout",
                                    environment: "CentOS 7", solution: "重启", verification: .unverified)
        let results = service.search(query: "nginx", environment: "Ubuntu")
        XCTAssertEqual(results.first?.id, verified.id)
        XCTAssertTrue(results.allSatisfy { $0.environment.contains("Ubuntu") })

        // 未验证内容不会被自动升级为已验证
        let draft = service.recordKnowledge(title: "草稿", symptom: "", environment: "x",
                                            solution: "y", verification: .unverified)
        XCTAssertEqual(service.knowledge.first { $0.id == draft.id }?.verification, .unverified)
    }

    func testReportPersistence() throws {
        let (repository, _) = try openRepository()
        let service = ReportKnowledgeService(repository: repository)
        _ = service.saveReport(kind: .health, configID: UUID(), configName: "web-1",
                               title: "健康报告", body: "# ok", facts: [])
        let reloaded = ReportKnowledgeService(repository: repository)
        XCTAssertTrue(reloaded.reports.contains { $0.kind == .health && $0.title == "健康报告" })
    }

    // MARK: - 多服务器

    func testBatchStateDistinguishesPartialSuccess() {
        let a = OpsBatchTargetResult(configID: UUID(), configName: "a", state: .completed,
                                     commandText: "", output: "", errorText: "",
                                     startedAt: Date(), finishedAt: Date(),
                                     connectionInstanceID: nil)
        let b = OpsBatchTargetResult(configID: UUID(), configName: "b", state: .failed,
                                     commandText: "", output: "", errorText: "",
                                     startedAt: Date(), finishedAt: Date(),
                                     connectionInstanceID: nil)
        let partial = OpsBatchRun(id: UUID(), operation: "巡检", mode: .readOnly,
                                  requestedConfigIDs: [a.configID, b.configID],
                                  results: [a, b], startedAt: Date(), finishedAt: Date())
        XCTAssertEqual(partial.state, .partial)
        let allFailed = OpsBatchRun(id: UUID(), operation: "巡检", mode: .readOnly,
                                    requestedConfigIDs: [b.configID], results: [b],
                                    startedAt: Date(), finishedAt: Date())
        XCTAssertEqual(allFailed.state, .failed)
    }

    func testProbeParserExtractsRealMetrics() {
        let output = """
        == LOAD ==
        0.52 0.41 0.33 1/120 999
        == MEM ==
        MemTotal:        8000000 kB
        MemAvailable:    4000000 kB
        SwapTotal:       1000000 kB
        SwapFree:         500000 kB
        == DISK ==
        Filesystem 1024-blocks Used Available Capacity Mounted on
        /dev/vda1     100000000 50000000 50000000      50% /
        == HOST ==
        web-1
        == OS ==
        PRETTY_NAME="Ubuntu 22.04.4 LTS"
        == CPUCOUNT ==
        4
        == TOP ==
          PID %CPU %MEM COMMAND
          123 42.0  6.1 nginx
        """
        guard let sample = HealthProbeParser.parse(output: output,
                                                   configID: UUID(),
                                                   collectedAt: Date()) else {
            return XCTFail("应解析出指标")
        }
        XCTAssertEqual(sample.load1 ?? 0, 0.52, accuracy: 0.001)
        XCTAssertEqual(sample.cpuCount, 4)
        XCTAssertEqual(sample.memUsedPercent ?? 0, 50, accuracy: 1)
        XCTAssertEqual(sample.disks.first?.mount, "/")
        XCTAssertEqual(sample.topByCPU.first?.command, "nginx")
        XCTAssertTrue(sample.hasCoreMetrics)
    }
}
