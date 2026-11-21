import XCTest
@testable import TermFlow

/// Phase 8 验收审计回归测试（只补审计中发现缺陷的回归，不修改既有断言）。
@MainActor
final class OpsPhase8AuditTests: XCTestCase {

    private var directory: URL!
    private var databasePath: String!
    private var defaults: UserDefaults!
    private var defaultsSuite: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ops-audit-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("termflow.sqlite").path
        defaultsSuite = "termflow.ops.audit.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)
        defaults.removePersistentDomain(forName: defaultsSuite)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: directory)
    }

    private func openRepository() throws -> OpsRepository {
        let db = try AppDatabase.openDatabase(at: databasePath)
        return OpsRepository(database: db)
    }

    private func permission(preset: OpsTaskPreset,
                            mode: AIApprovalMode = .readOnly,
                            allowedMutation: Bool = false,
                            unit: String = "") -> OpsPermissionSnapshot {
        OpsPermissionSnapshot(mode: mode, preset: preset, unit: unit, path: "",
                              port: 0, allowedMutation: allowedMutation,
                              riskCeiling: preset.isMutating ? .high : .low,
                              allowedTools: [preset.rawValue], frozenAt: Date())
    }

    private func task(id: UUID = UUID(),
                      configID: UUID,
                      configName: String = "web-1",
                      preset: OpsTaskPreset = .healthCheck,
                      unit: String = "",
                      nextRunAt: Date?,
                      intervalSeconds: Double = 3_600,
                      fingerprint: String? = nil) -> OpsAutomationTask {
        OpsAutomationTask(id: id, name: "审计任务", enabled: true,
                          configID: configID, configName: configName,
                          scheduleKind: .interval, intervalSeconds: intervalSeconds,
                          nextRunAt: nextRunAt,
                          permission: permission(preset: preset, unit: unit),
                          frozenFingerprint: fingerprint,
                          createdAt: Date(), updatedAt: Date(),
                          lastRunAt: nil, lastState: nil)
    }

    private func makeService(_ repository: OpsRepository) -> AutomationService {
        AutomationService(repository: repository, runtime: OpsRuntimeService(),
                          alerts: nil, reports: nil, health: nil)
    }

    // MARK: - 8D 错过任务补执行

    func testMissedRunWithinGraceReschedulesWithoutFakeSkippedRecord() throws {
        let repository = try openRepository()
        let configID = UUID()
        let now = Date()
        let stored = task(configID: configID,
                          nextRunAt: now.addingTimeInterval(-300))
        try repository.upsertAutomationTask(stored)

        let service = makeService(repository)
        service.loadTasks()
        service.reconcileMissedRuns(now: now)

        let reloaded = try XCTUnwrap(repository.automationTasks().first)
        XCTAssertEqual(reloaded.nextRunAt?.timeIntervalSince1970 ?? 0,
                       now.timeIntervalSince1970, accuracy: 1,
                       "宽限内错过必须把 nextRunAt 拉到现在，保证只补执行一次")
        XCTAssertTrue(repository.recentAutomationRuns(limit: 10).isEmpty,
                      "补执行不应写一条假的 skipped 记录")
    }

    func testMissedRunBeyondGraceIsSkippedAndRescheduled() throws {
        let repository = try openRepository()
        let now = Date()
        try repository.upsertAutomationTask(task(
            configID: UUID(),
            nextRunAt: now.addingTimeInterval(-7_200),
            intervalSeconds: 3_600))

        let service = makeService(repository)
        service.loadTasks()
        service.reconcileMissedRuns(now: now)

        let runs = repository.recentAutomationRuns(limit: 10)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.state, .skipped)
        XCTAssertTrue(runs.first?.summary.contains("跳过") ?? false)
        let reloaded = try XCTUnwrap(repository.automationTasks().first)
        XCTAssertGreaterThan(reloaded.nextRunAt ?? .distantPast, now,
                             "超出宽限应顺延到下一个周期，不能立即补跑")
    }

    // MARK: - 8D 重启恢复

    func testRecoveryDistinguishesAwaitingApprovalFromRunning() throws {
        let repository = try openRepository()
        let configID = UUID()
        let stored = task(configID: configID, nextRunAt: nil)
        try repository.upsertAutomationTask(stored)

        let approvalRun = OpsAutomationRun(
            id: UUID(), automationTaskID: stored.id, aiTaskID: nil,
            startedAt: Date().addingTimeInterval(-60), finishedAt: nil,
            state: .awaitingApproval, summary: "等待用户批准", errorText: "",
            attempt: 0)
        let runningRun = OpsAutomationRun(
            id: UUID(), automationTaskID: stored.id, aiTaskID: nil,
            startedAt: Date().addingTimeInterval(-30), finishedAt: nil,
            state: .running, summary: "开始执行", errorText: "", attempt: 0)
        try repository.insertAutomationRun(approvalRun)
        try repository.insertAutomationRun(runningRun)

        let service = makeService(repository)
        service.recoverInterruptedRuns()

        let runs = repository.recentAutomationRuns(limit: 10)
        let approval = try XCTUnwrap(runs.first { $0.id == approvalRun.id })
        XCTAssertEqual(approval.state, .blocked, "等待审批期间没有下发命令，不能宣称远端未知")
        XCTAssertNil(approval.remoteState)
        XCTAssertTrue(approval.errorText.contains("未执行"))

        let running = try XCTUnwrap(runs.first { $0.id == runningRun.id })
        XCTAssertEqual(running.state, .interrupted)
        XCTAssertEqual(running.remoteState, .unknown)
        XCTAssertTrue(running.errorText.contains("未自动重试"))
    }

    // MARK: - 8D 被阻止任务不顺延会导致每 10 秒重复

    func testBlockedRunAdvancesScheduleToAvoidTenSecondLoop() async throws {
        let repository = try openRepository()
        let configID = UUID()
        let now = Date()
        let stored = task(configID: configID, preset: .serviceCheck, unit: "",
                          nextRunAt: now.addingTimeInterval(-1))
        try repository.upsertAutomationTask(stored)

        let service = makeService(repository)
        service.resolveConfigName = { _ in "web-1" }
        service.loadTasks()
        await service.run(taskID: stored.id, isRetry: false)

        let runs = repository.recentAutomationRuns(limit: 10)
        XCTAssertEqual(runs.count, 1)
        XCTAssertEqual(runs.first?.state, .failed)
        let reloaded = try XCTUnwrap(repository.automationTasks().first)
        XCTAssertGreaterThan(reloaded.nextRunAt ?? .distantPast, now,
                             "参数错误等失败也必须顺延，不能被 tick 每 10 秒重复触发")
        XCTAssertEqual(reloaded.lastState, .failed)
    }

    // MARK: - 8D 目标服务器变更必须重新确认

    func testAutomationTargetChangeRequiresReconfirmation() throws {
        let repository = try openRepository()
        let service = makeService(repository)
        let configA = UUID()
        let configB = UUID()
        service.resolveConfigName = { id in
            id == configA ? "web-a" : (id == configB ? "web-b" : nil)
        }
        service.expectedFingerprint = { id in
            id == configA ? "SHA256:a" : (id == configB ? "SHA256:b" : nil)
        }
        let created = try XCTUnwrap(service.createTask(
            name: "巡检", configID: configA, preset: .healthCheck,
            unit: "", path: "", port: 0, mode: .readOnly,
            allowedMutation: false, scheduleKind: .interval, intervalSeconds: 3_600))

        var retargeted = created
        retargeted.configID = configB
        retargeted.configName = "web-b"
        XCTAssertNotNil(service.updateTask(retargeted, expandConfirmed: false),
                        "修改目标服务器必须重新确认")
        XCTAssertEqual(service.tasks.first?.configID, configA,
                       "未确认时不能把任务改到另一台服务器")

        XCTAssertNil(service.updateTask(retargeted, expandConfirmed: true))
        let saved = try XCTUnwrap(repository.automationTasks().first)
        XCTAssertEqual(saved.configID, configB)
        XCTAssertEqual(saved.frozenFingerprint, "SHA256:b",
                       "确认改绑后应冻结新服务器的指纹")
    }

    // MARK: - 8E 回滚查找（应用重启后缓存为空）

    func testRollbackFindsRunByProjectAfterRestart() async throws {
        let repository = try openRepository()
        let configA = UUID()
        let configB = UUID()
        let service = DeploymentService(repository: repository,
                                        runtime: OpsRuntimeService(), reports: nil)
        service.resolveConfigName = { id in
            id == configA ? "web-a" : (id == configB ? "web-b" : nil)
        }
        _ = service.createProject(name: "项目 A", configID: configA)
        let projectB = try XCTUnwrap(service.createProject(name: "项目 B", configID: configB))
        let run = OpsDeploymentRun(
            id: UUID(), projectID: projectB.id, configID: configB,
            version: "v1", state: .completed, precheckResult: "", healthResult: "",
            diffText: "", backupNote: "", rollbackOf: nil, taskID: nil,
            createdAt: Date(), finishedAt: Date())
        try repository.insertDeploymentRun(run)

        // 模拟应用重启：新实例的 runs 缓存为空
        let restarted = DeploymentService(repository: repository,
                                          runtime: OpsRuntimeService(), reports: nil)
        await restarted.rollback(runID: run.id, mode: .readOnly)
        XCTAssertEqual(restarted.lastError, "该项目未配置回滚命令，无法自动回滚。请人工恢复备份。",
                       "重启后仍应能定位到非首个项目的部署记录")
    }

    func testRollbackBlocksOnFingerprintMismatch() async throws {
        let repository = try openRepository()
        let configID = UUID()
        let service = DeploymentService(repository: repository,
                                        runtime: OpsRuntimeService(), reports: nil)
        service.resolveConfigName = { _ in "web-1" }
        service.expectedFingerprint = { _ in "SHA256:new" }
        var project = try XCTUnwrap(service.createProject(name: "项目", configID: configID))
        project.rollbackCommand = "cp /tmp/a /tmp/b"
        project.frozenFingerprint = "SHA256:old"
        service.save(project)

        let run = OpsDeploymentRun(
            id: UUID(), projectID: project.id, configID: configID,
            version: "v1", state: .completed, precheckResult: "", healthResult: "",
            diffText: "", backupNote: "", rollbackOf: nil, taskID: nil,
            createdAt: Date(), finishedAt: Date())
        try repository.insertDeploymentRun(run)

        await service.rollback(runID: run.id, mode: .readOnly)
        XCTAssertTrue(service.lastError?.contains("身份已变化") ?? false,
                      "回滚同样必须校验冻结的 Host Key 指纹")
    }

    func testDeploymentTargetChangeRequiresRebindConfirmation() throws {
        let repository = try openRepository()
        let service = DeploymentService(repository: repository,
                                        runtime: OpsRuntimeService(), reports: nil)
        let configA = UUID()
        let configB = UUID()
        service.resolveConfigName = { id in
            id == configA ? "web-a" : (id == configB ? "web-b" : nil)
        }
        service.expectedFingerprint = { id in
            id == configA ? "SHA256:a" : (id == configB ? "SHA256:b" : nil)
        }
        var project = try XCTUnwrap(service.createProject(name: "项目", configID: configA))
        project.configID = configB
        project.configName = "web-b"

        XCTAssertNotNil(service.save(project), "变更部署目标必须重新确认")
        XCTAssertEqual(service.projects.first?.configID, configA)

        XCTAssertNil(service.save(project, rebindConfirmed: true))
        let saved = try XCTUnwrap(repository.deploymentProjects().first)
        XCTAssertEqual(saved.configID, configB)
        XCTAssertEqual(saved.frozenFingerprint, "SHA256:b")
    }

    // MARK: - 审批授权隔离（无 SSH，仅审批队列）

    func testApprovalGrantCannotCrossTargetsAndIsSingleUse() async {
        let manager = AIApprovalManager()
        let targetA = UUID()
        let targetB = UUID()
        let connectionA = UUID()
        let taskID = UUID()
        let stepID = UUID()
        let digest = AIApprovalDigest.make(toolName: "batch_diskCheck",
                                           commandText: "df -kP",
                                           targetConfigID: targetA,
                                           connectionInstanceID: connectionA,
                                           taskID: taskID, stepID: stepID)
        let request = AIApprovalRequest(
            conversationID: UUID(), taskID: taskID, stepID: stepID,
            targetConfigID: targetA, connectionInstanceID: connectionA,
            targetName: "web-a", targetHost: "10.0.0.1", toolName: "batch_diskCheck",
            title: "批量：磁盘检查", commandText: "df -kP", purpose: "巡检",
            impact: "只读", operationKind: .readOnly, risk: .low,
            level: .standard, digest: digest)

        let waiter = Task { await manager.request(request) }
        await Task.yield()
        XCTAssertTrue(manager.decide(requestID: request.id, approved: true))
        let decision = await waiter.value
        XCTAssertTrue(decision.isApproved)

        // 服务器 A 的授权不能用于服务器 B
        XCTAssertFalse(manager.consumeGrant(requestID: request.id, taskID: taskID,
                                            stepID: stepID, targetConfigID: targetB,
                                            connectionInstanceID: connectionA,
                                            toolName: request.toolName, digest: digest))
        // 授权只消费一次
        XCTAssertTrue(manager.consumeGrant(requestID: request.id, taskID: taskID,
                                           stepID: stepID, targetConfigID: targetA,
                                           connectionInstanceID: connectionA,
                                           toolName: request.toolName, digest: digest))
        XCTAssertFalse(manager.consumeGrant(requestID: request.id, taskID: taskID,
                                            stepID: stepID, targetConfigID: targetA,
                                            connectionInstanceID: connectionA,
                                            toolName: request.toolName, digest: digest))
    }

    // MARK: - v14 → v15 部分迁移可恢复

    func testPartialV15MigrationAddsMissingColumnOnReopen() throws {
        let db = try AppDatabase.openDatabase(at: databasePath)
        do {
            try db.exec("ALTER TABLE automation_task DROP COLUMN frozenFingerprint")
        } catch {
            throw XCTSkip("当前 SQLite 不支持 DROP COLUMN，跳过部分迁移模拟")
        }
        try db.exec("PRAGMA user_version = 14")

        let reopened = try AppDatabase.openDatabase(at: databasePath)
        let columns = try reopened.query(
            "SELECT name FROM pragma_table_info('automation_task')", map: { $0.text(0) })
        XCTAssertTrue(columns.contains("frozenFingerprint"),
                      "版本提升前必须真正补齐缺列，不能吞掉 ALTER 失败")
        XCTAssertEqual(try reopened.scalarInt("PRAGMA user_version"), 23)
    }

    // MARK: - 部署记录纳入保留策略

    func testDeploymentRunsArePurgedByRetention() throws {
        let repository = try openRepository()
        let configID = UUID()
        let project = OpsDeploymentProject(
            id: UUID(), name: "项目", configID: configID, configName: "web-1",
            version: "v1", notes: "", precheckCommand: "", deployCommand: "",
            healthCommand: "", backupCommand: "", rollbackCommand: "",
            diffCommand: "", targetPath: "", frozenFingerprint: nil,
            createdAt: Date(), updatedAt: Date())
        try repository.upsertDeploymentProject(project)

        let old = OpsDeploymentRun(
            id: UUID(), projectID: project.id, configID: configID, version: "v1",
            state: .completed, precheckResult: "", healthResult: "", diffText: "",
            backupNote: "", rollbackOf: nil, taskID: nil,
            createdAt: Date().addingTimeInterval(-40 * 86_400), finishedAt: Date())
        let fresh = OpsDeploymentRun(
            id: UUID(), projectID: project.id, configID: configID, version: "v2",
            state: .completed, precheckResult: "", healthResult: "", diffText: "",
            backupNote: "", rollbackOf: nil, taskID: nil,
            createdAt: Date(), finishedAt: Date())
        try repository.insertDeploymentRun(old)
        try repository.insertDeploymentRun(fresh)

        let removed = try repository.purgeDeploymentRuns(
            before: Date().addingTimeInterval(-30 * 86_400))
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(repository.deploymentRuns(projectID: project.id).count, 1)
    }
}
