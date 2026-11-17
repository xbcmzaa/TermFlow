import XCTest
@testable import TermFlow

// MARK: - Phase 9 最终安全补测（跨模块）
//
// 说明：这里全部是 Mock / 临时数据库验证，不代表真实服务器环境测试。
// - 部署命令加密：使用注入的 SecretVault（临时 UserDefaults + 临时密钥文件）；
// - 执行链验证：MockExecutionTransport，不建立真实 SSH 连接；
// - 审计可靠性：临时 SQLite + 临时 JSONL 补写文件。

// MARK: - Phase 8 部署命令加密与持久化出口

@MainActor
final class Phase9DeploymentCommandVaultTests: XCTestCase {

    private var directory: URL!
    private var db: SQLiteDatabase!
    private var vault: SecretVault!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("phase9-vault-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        db = try AppDatabase.openDatabase(at: directory.appendingPathComponent("termflow.sqlite").path)
        let defaults = UserDefaults(suiteName: "phase9-vault-\(UUID().uuidString)")!
        vault = SecretVault(defaults: defaults,
                            keychainService: "phase9.test.\(UUID().uuidString)",
                            masterKeyFileURL: directory.appendingPathComponent("master.key"))
        OpsCommandVault.vaultOverride = vault
        // 隔离共享审计写入，避免测试事件进入用户真实审计库
        AISecurityAuditLog.shared.repository = AISecurityAuditRepository(database: db)
    }

    override func tearDownWithError() throws {
        OpsCommandVault.vaultOverride = nil
        AISecurityAuditLog.shared.repository = nil
        vault = nil
        db = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func project(deploy: String = "mysqldump -u root -pSuperSecret db > /tmp/db.sql",
                         health: String = "curl -H 'Authorization: Bearer abcdefghijklmnop' https://example.com") -> OpsDeploymentProject {
        OpsDeploymentProject(
            id: UUID(), name: "测试部署", configID: UUID(), configName: "服务器 A",
            version: "v1", notes: "",
            precheckCommand: "test -d /srv/app",
            deployCommand: deploy,
            healthCommand: health,
            backupCommand: "tar -czf /tmp/app.tgz /srv/app --password=backupPass",
            rollbackCommand: "tar -xzf /tmp/app.tgz -C /srv",
            diffCommand: "diff -u /srv/app/a /srv/app/b",
            targetPath: "/srv/app", frozenFingerprint: nil,
            createdAt: Date(), updatedAt: Date()
        )
    }

    private func rawCommandColumns() throws -> [String] {
        try db.query(
            """
            SELECT precheckCommand, deployCommand, healthCommand,
                   backupCommand, rollbackCommand, diffCommand
            FROM deployment_project
            """
        ) { row in
            (0..<6).map { row.text($0) }
        }.flatMap { $0 }
    }

    func testDeploymentCommandsAreEncryptedAtRest() throws {
        let repository = OpsRepository(database: db)
        let original = project()
        try repository.upsertDeploymentProject(original)

        let raw = try rawCommandColumns()
        XCTAssertEqual(raw.count, 6)
        XCTAssertTrue(raw.allSatisfy { $0 == OpsCommandVault.marker },
                      "数据库命令列只能保存引用标记")
        let joined = raw.joined()
        XCTAssertFalse(joined.contains("SuperSecret"))
        XCTAssertFalse(joined.contains("abcdefghijklmnop"))
        XCTAssertFalse(joined.contains("backupPass"))
        XCTAssertTrue(vault.has(account: OpsCommandVault.account(projectID: original.id)))
    }

    func testDeploymentCommandsRestoreAfterReload() throws {
        let repository = OpsRepository(database: db)
        let original = project()
        try repository.upsertDeploymentProject(original)

        // 新仓储实例 = 应用重启后的读取路径
        let reloaded = OpsRepository(database: db).deploymentProjects().first
        let project = try XCTUnwrap(reloaded)
        XCTAssertEqual(project.deployCommand, original.deployCommand, "恢复后执行命令必须与原文一致")
        XCTAssertEqual(project.healthCommand, original.healthCommand)
        XCTAssertEqual(project.backupCommand, original.backupCommand)
        XCTAssertFalse(project.commandsUnavailable)
        // 脱敏文本与执行原文必须不同：证明没有把脱敏结果用于执行
        XCTAssertNotEqual(AICommandSecretMasker.masked(project.deployCommand), project.deployCommand)
    }

    func testLegacyPlaintextRowsAreMigrated() throws {
        let id = UUID()
        let now = Date().timeIntervalSince1970
        try db.run(
            """
            INSERT INTO deployment_project(
                id, name, configID, configName, version, notes, precheckCommand,
                deployCommand, healthCommand, backupCommand, rollbackCommand,
                diffCommand, targetPath, frozenFingerprint, createdAt, updatedAt
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [.text(id.uuidString), .text("旧项目"), .text(UUID().uuidString), .text("服务器"),
             .text("v1"), .text(""), .text(""),
             .text("mysql -u root -pLegacySecret db < dump.sql"), .text(""),
             .text(""), .text(""), .text(""), .text("/srv"), .null,
             .real(now), .real(now)]
        )

        // 打开仓储即触发一次性迁移
        let repository = OpsRepository(database: db)
        let raw = try rawCommandColumns()
        XCTAssertFalse(raw.joined().contains("LegacySecret"), "迁移后数据库不得保留明文")
        XCTAssertTrue(raw.filter { !$0.isEmpty }.allSatisfy { $0 == OpsCommandVault.marker })

        let loaded = try XCTUnwrap(repository.deploymentProjects().first)
        XCTAssertEqual(loaded.deployCommand, "mysql -u root -pLegacySecret db < dump.sql")
    }

    func testMissingVaultEntryFailsClosed() throws {
        let repository = OpsRepository(database: db)
        let original = project()
        try repository.upsertDeploymentProject(original)
        vault.delete(account: OpsCommandVault.account(projectID: original.id))

        let loaded = try XCTUnwrap(repository.deploymentProjects().first)
        XCTAssertTrue(loaded.commandsUnavailable)
        XCTAssertTrue(loaded.deployCommand.isEmpty)
        XCTAssertNotNil(loaded.commandVaultError)

        var attempted = loaded
        attempted.deployCommand = "echo should-not-save"
        XCTAssertThrowsError(try repository.upsertDeploymentProject(attempted),
                             "密文不可用时不能覆盖原命令")
    }

    func testRestoredDeploymentCommandExecutesWithOriginalText() async throws {
        let repository = OpsRepository(database: db)
        var original = project()
        // 只读命令：不触发审批等待，仍经过同一条 AIExecutionGateway 执行链
        original.precheckCommand = "mysql -u root -pSuperSecret -e 'select 1'"
        try repository.upsertDeploymentProject(original)
        let restored = try XCTUnwrap(OpsRepository(database: db).deploymentProjects().first)
        XCTAssertEqual(restored.precheckCommand, "mysql -u root -pSuperSecret -e 'select 1'")

        let transport = MockExecutionTransport()
        let runtime = OpsRuntimeService(transport: transport,
                                        securityPolicyEvaluator: { _ in .none })
        let target = TestFixtures.target(configID: restored.configID)
        var config = target.config
        config.id = restored.configID
        config.proto = .ssh
        runtime.resolveConfig = { _ in config }
        runtime.makeTarget = { _ in target }
        runtime.expectedFingerprint = { _ in "test-fingerprint" }

        let result = await runtime.run(
            runID: UUID(),
            configID: restored.configID,
            toolName: "execute_shell_command",
            title: "部署前检查",
            command: restored.precheckCommand,
            purpose: "只读检查",
            impact: "无",
            declaredOperation: AIOperation(kind: .readOnly, risk: .low,
                                           summary: "只读查询", isPrivileged: false),
            mode: .readOnly
        )
        XCTAssertTrue(result.executed, "恢复后的命令应能正常执行")
        let sent = try XCTUnwrap(transport.requests.first?.command)
        XCTAssertEqual(sent, restored.precheckCommand,
                       "执行必须使用解密后的原始命令，不能使用脱敏文本")
        XCTAssertFalse(sent.contains(AICommandSecretMasker.placeholder))
    }

    func testAutomationRunSnapshotIsMaskedAtPersistenceBoundary() throws {
        let repository = OpsRepository(database: db)
        let taskID = UUID()
        // automation_run 对 automation_task 有外键：先建一个最小任务
        let task = OpsAutomationTask(
            id: taskID, name: "测试任务", enabled: false,
            configID: UUID(), configName: "服务器 A",
            scheduleKind: .interval, intervalSeconds: 3_600,
            nextRunAt: nil,
            permission: OpsPermissionSnapshot(mode: .manual, preset: .healthCheck,
                                              unit: "", path: "", port: 22,
                                              allowedMutation: false, riskCeiling: .medium,
                                              allowedTools: [], frozenAt: Date()),
            frozenFingerprint: nil, createdAt: Date(), updatedAt: Date(),
            lastRunAt: nil, lastState: nil
        )
        try repository.upsertAutomationTask(task)
        let run = OpsAutomationRun(
            id: UUID(), automationTaskID: taskID, aiTaskID: nil,
            startedAt: Date(), finishedAt: Date(), state: .failed,
            summary: "失败", errorText: "token=abc123 无效",
            attempt: 1,
            commandText: "mysqldump -u root -pAutoSecret db",
            resultText: "password=hunter2\nAuthorization: Bearer abcdefghijklmnop",
            permissionSummary: "手动批准", remoteState: nil
        )
        try repository.insertAutomationRun(run)

        let stored = try db.query(
            "SELECT commandText, resultText, errorText FROM automation_run"
        ) { row in (row.text(0), row.text(1), row.text(2)) }
        let tuple = try XCTUnwrap(stored.first)
        XCTAssertFalse(tuple.0.contains("AutoSecret"))
        XCTAssertFalse(tuple.1.contains("hunter2"))
        XCTAssertFalse(tuple.1.contains("abcdefghijklmnop"))
        XCTAssertFalse(tuple.2.contains("abc123"))
        XCTAssertTrue(tuple.0.contains(AICommandSecretMasker.placeholder))
    }

    func testAllTaskPersistenceExitsMaskCommandSecrets() throws {
        let repository = AITaskRepository(database: db)
        let target = TestFixtures.target()
        let (varTask, step) = TestFixtures.taskAndStep(mode: .manual, target: target)
        var task = varTask
        task.userRequest = "帮我执行 mysql -u root -pUserRequestSecret db"
        task.planSummary = "计划：DB_PASSWORD=hunter2 连接数据库"
        var sensitiveStep = step
        sensitiveStep.commandText = "mysql -u root -pStepSecret db < dump.sql"
        sensitiveStep.stdout = "Authorization: Bearer abcdefghijklmnop"
        sensitiveStep.stderr = "TOKEN=stderrSecret"
        sensitiveStep.errorMessage = "password=errorSecret"
        sensitiveStep.stdoutTruncated = true
        task.steps = [sensitiveStep]
        try repository.insert(task)

        let taskRow = try db.query("SELECT userRequest, planSummary FROM ai_task") { row in
            (row.text(0), row.text(1))
        }
        let stepRow = try db.query(
            "SELECT commandText, stdout, stderr, errorMessage FROM ai_task_step"
        ) { row in (row.text(0), row.text(1), row.text(2), row.text(3)) }
        let taskValues = try XCTUnwrap(taskRow.first)
        let stepValues = try XCTUnwrap(stepRow.first)
        let all = [taskValues.0, taskValues.1, stepValues.0, stepValues.1, stepValues.2, stepValues.3]
            .joined(separator: "\n")
        for secret in ["UserRequestSecret", "hunter2", "StepSecret",
                       "abcdefghijklmnop", "stderrSecret", "errorSecret"] {
            XCTAssertFalse(all.contains(secret), "持久化出口仍包含明文：\(secret)")
        }
        // 截断输出的半截尾行必须被丢弃
        XCTAssertFalse(stepValues.1.contains("abcdefghijklmnop"))
    }

    func testAuditExportMasksCommandFormSecrets() {
        let event = AISecurityAuditEvent(
            type: .policyDenied,
            reason: "rule_deny:mysql -u root -pRuleSecret db",
            metadata: "command=mysqldump -uroot -pMetaSecret db; password=hunter2"
        )
        let csv = AISecurityAuditExporter.csv([event], serverNames: [:])
        let json = try? AISecurityAuditExporter.json([event], serverNames: [:])
        let jsonText = json.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        for text in [csv, jsonText] {
            XCTAssertFalse(text.contains("RuleSecret"))
            XCTAssertFalse(text.contains("MetaSecret"))
            XCTAssertFalse(text.contains("hunter2"))
        }
    }

    func testAuditInsertMasksReasonAndMetadata() throws {
        let repository = AISecurityAuditRepository(database: db)
        try repository.insert(AISecurityAuditEvent(
            type: .policyDenied,
            reason: "rule_deny:mysql -pReasonSecret db",
            metadata: "run=mysqldump -pMetaSecret db"
        ))
        let stored = try XCTUnwrap(db.query(
            "SELECT reason, metadata FROM ai_security_audit_event"
        ) { row in row.text(0) + "|" + row.text(1) }.first)
        XCTAssertFalse(stored.contains("ReasonSecret"))
        XCTAssertFalse(stored.contains("MetaSecret"))
    }
}

// MARK: - 审计可靠性、路径、分组、策略与审批

@MainActor
final class Phase9SecurityReliabilityTests: XCTestCase {

    private var directory: URL!
    private var db: SQLiteDatabase!
    private var auditRepository: AISecurityAuditRepository!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("phase9-reliability-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        db = try AppDatabase.openDatabase(at: directory.appendingPathComponent("termflow.sqlite").path)
        auditRepository = AISecurityAuditRepository(database: db)
        AISecurityAuditLog.shared.repository = auditRepository
    }

    override func tearDownWithError() throws {
        AISecurityAuditLog.shared.repository = nil
        AISecurityAuditLog.shared.spool = .shared
        auditRepository = nil
        db = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func context(path: String?,
                         resolved: String? = nil,
                         uncertain: Bool = false,
                         groupID: String = "") -> AISecurityPolicyContext {
        AISecurityPolicyContext(toolName: "create_remote_file",
                                commandText: "",
                                targetConfigID: UUID(),
                                targetGroupID: groupID,
                                targetGroupName: groupID,
                                path: path,
                                resolvedPath: resolved,
                                pathUncertain: uncertain,
                                kind: .fileWrite,
                                risk: .medium,
                                isPrivileged: false)
    }

    private func pathPolicy(_ action: AISecurityPolicyAction, prefix: String) -> AISecurityPolicy {
        AISecurityPolicy(name: "\(action.rawValue)-\(prefix)",
                         scope: .global,
                         category: .fileWrite,
                         action: action,
                         matchKind: .pathPrefix,
                         matchValue: prefix)
    }

    // MARK: 5/6. 关键审计可靠性

    func testCriticalAuditFailureIsSpooledAndReplayed() throws {
        let spoolURL = directory.appendingPathComponent("spool.jsonl")
        let spool = AISecurityAuditSpool(fileURL: spoolURL)
        AISecurityAuditLog.shared.spool = spool

        let brokenPath = directory.appendingPathComponent("broken.sqlite").path
        let broken = try AppDatabase.openDatabase(at: brokenPath)
        try broken.exec("DROP TABLE ai_security_audit_event")
        AISecurityAuditLog.shared.repository = AISecurityAuditRepository(database: broken)

        let event = AISecurityAuditEvent(type: .executionStarted, result: "starting")
        XCTAssertFalse(AISecurityAuditLog.shared.recordCritical(event),
                       "数据库不可写时必须返回失败，供调用方阻断执行")
        XCTAssertEqual(spool.loadAll().count, 1, "关键事件必须进入补写队列")

        // 恢复数据库后回灌
        AISecurityAuditLog.shared.repository = auditRepository
        AISecurityAuditLog.shared.flushSpool()
        XCTAssertEqual(spool.loadAll().count, 0)
        let count = try db.scalarInt(
            "SELECT COUNT(*) FROM ai_security_audit_event WHERE eventType = 'execution_started'"
        )
        XCTAssertEqual(count, 1)
    }

    func testConcurrentAuditEventsKeepTheirOwnTaskAndServer() async throws {
        let serverA = UUID()
        let serverB = UUID()
        let taskA = UUID()
        let taskB = UUID()
        let log = AISecurityAuditLog.shared

        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                for index in 0..<20 {
                    _ = log.recordCritical(AISecurityAuditEvent(
                        type: .policyHit, taskID: taskA, targetConfigID: serverA,
                        result: "executed", metadata: "index=\(index)"
                    ))
                }
            }
            group.addTask { @MainActor in
                for index in 0..<20 {
                    _ = log.recordCritical(AISecurityAuditEvent(
                        type: .policyHit, taskID: taskB, targetConfigID: serverB,
                        result: "executed", metadata: "index=\(index)"
                    ))
                }
            }
        }

        let a = try auditRepository.events(taskID: taskA)
        let b = try auditRepository.events(taskID: taskB)
        XCTAssertEqual(a.count, 20)
        XCTAssertEqual(b.count, 20)
        XCTAssertTrue(a.allSatisfy { $0.targetConfigID == serverA })
        XCTAssertTrue(b.allSatisfy { $0.targetConfigID == serverB })
    }

    func testPolicyChangeRollsBackWhenCriticalAuditFails() throws {
        let brokenPath = directory.appendingPathComponent("broken2.sqlite").path
        let broken = try AppDatabase.openDatabase(at: brokenPath)
        try broken.exec("DROP TABLE ai_security_audit_event")
        AISecurityAuditLog.shared.repository = AISecurityAuditRepository(database: broken)
        AISecurityAuditLog.shared.spool = AISecurityAuditSpool(
            fileURL: directory.appendingPathComponent("policy-spool.jsonl"))

        let policyRepository = AISecurityPolicyRepository(database: db)
        let store = AISecurityPolicyStore()
        store.configure(repository: policyRepository)
        let policy = AISecurityPolicy(name: "禁止删除", scope: .global,
                                      category: .command, action: .deny,
                                      matchKind: .commandRegex, matchValue: #"\brm\s+-rf\b"#)
        XCTAssertFalse(store.add(policy), "关键审计不可写时必须拒绝保存策略")
        XCTAssertTrue(try policyRepository.loadAll().isEmpty, "策略必须回滚，不能留下无审计的生效规则")
        XCTAssertTrue(store.policies.isEmpty)
    }

    // MARK: 7/8. 路径安全

    func testDotDotCannotBypassDenyRule() {
        let policy = pathPolicy(.deny, prefix: "/etc")
        for path in ["/etc/../etc/passwd", "/tmp/../etc/ssh/sshd_config",
                     "//etc//passwd", "/etc/./ssh/sshd_config"] {
            let evaluation = AISecurityPolicyEvaluator.evaluate(
                context: self.context(path: path), policies: [policy])
            XCTAssertEqual(evaluation.action, .deny, "路径绕过：\(path)")
        }
    }

    func testUncertainOrSymlinkPathFailsClosed() {
        let deny = pathPolicy(.deny, prefix: "/etc")
        // 远端解析失败 / 相对路径：deny 保守命中
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(path: "relative/../../etc/passwd", uncertain: true),
            policies: [deny]).action, .deny)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(path: "/var/www/link", resolved: nil, uncertain: true),
            policies: [deny]).action, .deny, "符号链接解析失败时不得放过 deny")

        // allow 规则在路径不确定时不得命中（本地路径文本看起来也不匹配，真实目标未知）
        let allow = pathPolicy(.allow, prefix: "/etc")
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(path: "/var/www/link", resolved: nil, uncertain: true),
            policies: [allow]).action, AISecurityPolicyEvaluation.Action.none)
    }

    func testResolvedSymlinkTargetMatchesDeny() {
        let deny = pathPolicy(.deny, prefix: "/etc")
        let evaluation = AISecurityPolicyEvaluator.evaluate(
            context: context(path: "/var/www/link", resolved: "/etc/shadow", uncertain: false),
            policies: [deny])
        XCTAssertEqual(evaluation.action, .deny)
    }

    func testRemoteResolutionOutputParsingRejectsUnsafeValues() {
        XCTAssertEqual(AISecurePath.parseResolvedOutput("/etc/passwd\n"), "/etc/passwd")
        XCTAssertNil(AISecurePath.parseResolvedOutput("relative/path"))
        XCTAssertNil(AISecurePath.parseResolvedOutput("/etc/a\n/etc/b"))
        XCTAssertNil(AISecurePath.parseResolvedOutput(""))
    }

    // MARK: 9. 分组身份稳定性

    private func storedGroupID(of sessionID: UUID) -> String? {
        try? db.query("SELECT groupID FROM session WHERE id = ?",
                      [.text(sessionID.uuidString)]) { $0.text(0) }.first
    }

    private func storedGroupCount(named name: String) -> Int {
        Int((try? db.scalarInt("SELECT COUNT(*) FROM server_group WHERE name = ?",
                               [.text(name)])) ?? 0)
    }

    func testGroupIdentitySurvivesRenameAndRejectsReuseAfterDelete() throws {
        let store = SessionStore(database: db)
        var a = SessionConfig()
        a.host = "10.0.1.1"
        a.group = "生产"
        store.upsert(a)
        let originalID = try XCTUnwrap(storedGroupID(of: a.id))
        XCTAssertFalse(originalID.isEmpty)

        XCTAssertTrue(store.renameGroup("生产", to: "生产环境"))
        XCTAssertEqual(storedGroupID(of: a.id), originalID, "重命名不得改变 groupID")

        // 同一分组的两台服务器共享同一 ID
        var b = SessionConfig()
        b.host = "10.0.1.2"
        b.group = "生产环境"
        store.upsert(b)
        XCTAssertEqual(storedGroupID(of: b.id), originalID)

        // 分组删除（最后一个会话被删）后身份回收
        store.delete(id: a.id)
        store.delete(id: b.id)
        XCTAssertEqual(storedGroupCount(named: "生产环境"), 0)

        // 同名重建 → 新 ID，旧策略不会误套用
        var c = SessionConfig()
        c.host = "10.0.1.3"
        c.group = "生产环境"
        store.upsert(c)
        let rebuiltID = try XCTUnwrap(storedGroupID(of: c.id))
        XCTAssertNotEqual(rebuiltID, originalID)

        let oldPolicy = AISecurityPolicy(name: "旧分组拒绝", scope: .group, scopeValue: originalID,
                                         category: .command, action: .deny)
        let evaluation = AISecurityPolicyEvaluator.evaluate(
            context: AISecurityPolicyContext(toolName: "execute_shell_command",
                                             commandText: "systemctl restart nginx",
                                             targetConfigID: c.id,
                                             targetGroupID: rebuiltID,
                                             targetGroupName: "生产环境",
                                             path: nil, resolvedPath: nil, pathUncertain: false,
                                             kind: .serviceChange, risk: .medium,
                                             isPrivileged: false),
            policies: [oldPolicy])
        XCTAssertEqual(evaluation.action, AISecurityPolicyEvaluation.Action.none,
                       "旧规则不得应用到重建后的同名分组")
    }

    func testMovingServerChangesGroupIdentity() throws {
        let store = SessionStore(database: db)
        var a = SessionConfig()
        a.host = "10.0.2.1"
        a.group = "A"
        store.upsert(a)
        let groupA = try XCTUnwrap(storedGroupID(of: a.id))

        a.group = " B "
        store.upsert(a)
        let groupB = try XCTUnwrap(storedGroupID(of: a.id))
        XCTAssertNotEqual(groupA, groupB)
        XCTAssertFalse(groupB.isEmpty, "移动分组后必须继承目标分组的稳定 ID")
        XCTAssertEqual(store.sessions.first?.group, "B", "分组名应去除首尾空白")
        XCTAssertEqual(storedGroupCount(named: "A"), 0, "空分组应被回收")
    }

    // MARK: 10/11. 未知操作与正则安全

    func testUnknownOperationNeverDefaultsToAllow() {
        let operation = AIOperation(kind: .unknown, risk: .medium,
                                    summary: "无法识别", isPrivileged: false)
        if case .deny = AIPermissionPolicy.decide(mode: .readOnly, operation: operation) {
            // 预期
        } else {
            XCTFail("只读模式下未知操作必须拒绝")
        }
        if case .requiresApproval(.highRisk) = AIPermissionPolicy.decide(mode: .manual, operation: operation) {
            // 预期
        } else {
            XCTFail("手动模式未知操作必须要求高风险确认")
        }
        if case .requiresApproval(.highRisk) = AIPermissionPolicy.decide(mode: .fullAccess, operation: operation) {
            // 预期
        } else {
            XCTFail("完全访问模式未知操作仍需高风险确认")
        }
    }

    func testNestedQuantifierRegexIsRejected() {
        let dangerous = AISecurityPolicy(name: "危险正则", scope: .global,
                                         category: .command, action: .deny,
                                         matchKind: .commandRegex, matchValue: "(a+)+$")
        XCTAssertFalse(dangerous.isConfigurationValid)
        let longPattern = String(repeating: "a", count: AIPatternSafety.maxPatternLength + 1)
        let tooLong = AISecurityPolicy(name: "超长", scope: .global,
                                       category: .command, action: .deny,
                                       matchKind: .commandRegex, matchValue: longPattern)
        XCTAssertFalse(tooLong.isConfigurationValid)

        // 即使绕过校验直接求值，也不参与匹配，不会进入回溯
        let evaluation = AISecurityPolicyEvaluator.evaluate(
            context: AISecurityPolicyContext(toolName: "execute_shell_command",
                                             commandText: String(repeating: "a", count: 5_000),
                                             targetConfigID: UUID(),
                                             targetGroupID: "", targetGroupName: "",
                                             path: nil, resolvedPath: nil, pathUncertain: false,
                                             kind: .serviceChange, risk: .medium, isPrivileged: false),
            policies: [dangerous])
        XCTAssertEqual(evaluation.action, AISecurityPolicyEvaluation.Action.none)
    }

    // MARK: 12. 策略更新后旧审批不能绕过

    func testGrantFromOldPolicyCannotBypassUpdatedPolicy() async throws {
        let approvals = AIApprovalManager(waitTimeout: 5)
        let request = AIApprovalRequest(
            conversationID: UUID(), taskID: UUID(), stepID: UUID(),
            targetConfigID: UUID(), connectionInstanceID: UUID(),
            targetName: "服务器", targetHost: "10.0.0.9",
            toolName: "execute_shell_command", title: "执行",
            commandText: "systemctl restart nginx",
            purpose: "测试", impact: "测试",
            operationKind: .serviceChange, risk: .medium,
            level: .standard, digest: "old-policy-digest"
        )
        let waiter = Task { @MainActor in await approvals.request(request) }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(approvals.decide(requestID: request.id, approved: true))
        let decision = await waiter.value
        XCTAssertEqual(decision, .approved)

        let base = (taskID: request.taskID, stepID: request.stepID,
                    configID: request.targetConfigID, instance: request.connectionInstanceID,
                    tool: request.toolName)
        // 策略更新后摘要变化 → 旧授权不能用于新摘要
        XCTAssertFalse(approvals.consumeGrant(requestID: request.id,
                                              taskID: base.taskID, stepID: base.stepID,
                                              targetConfigID: base.configID,
                                              connectionInstanceID: base.instance,
                                              toolName: base.tool,
                                              digest: "new-policy-digest"))
        // 原摘要仍然单次有效（未被错误消费）
        XCTAssertTrue(approvals.consumeGrant(requestID: request.id,
                                             taskID: base.taskID, stepID: base.stepID,
                                             targetConfigID: base.configID,
                                             connectionInstanceID: base.instance,
                                             toolName: base.tool,
                                             digest: "old-policy-digest"))
        // 单次消费
        XCTAssertFalse(approvals.consumeGrant(requestID: request.id,
                                              taskID: base.taskID, stepID: base.stepID,
                                              targetConfigID: base.configID,
                                              connectionInstanceID: base.instance,
                                              toolName: base.tool,
                                              digest: "old-policy-digest"))
    }
}
