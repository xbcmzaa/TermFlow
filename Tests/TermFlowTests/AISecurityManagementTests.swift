import XCTest
import CryptoKit
@testable import TermFlow

// MARK: - Phase 9A：命令安全表示层

final class AICommandSecretMaskerTests: XCTestCase {

    func testMySQLShortPasswordIsMasked() {
        let result = AICommandSecretMasker.mask("mysql -u root -pS3cretPass db < backup.sql")
        XCTAssertTrue(result.text.contains("<已隐藏凭据>"))
        XCTAssertFalse(result.text.contains("S3cretPass"))
        XCTAssertTrue(result.text.contains("-u root"))
        XCTAssertTrue(result.text.contains("backup.sql"))
        XCTAssertGreaterThanOrEqual(result.hiddenCount, 1)
    }

    func testLongPasswordFormsAreMasked() {
        for command in [
            "tool --password=abc123 run",
            "tool --password abc123 run",
            "tool --token=tok_abcdef run",
            "DB_PASSWORD=hunter2 ./start.sh",
            "export API_KEY=sk-live-1234567890 && ./deploy"
        ] {
            let result = AICommandSecretMasker.mask(command)
            XCTAssertFalse(result.text.contains("abc123")
                           || result.text.contains("tok_abcdef")
                           || result.text.contains("hunter2")
                           || result.text.contains("sk-live-1234567890"),
                           "未遮蔽：\(command) -> \(result.text)")
            XCTAssertGreaterThanOrEqual(result.hiddenCount, 1)
        }
    }

    func testHeadersCookiesAndURLCredentialsAreMasked() {
        for command in [
            "curl -H 'Authorization: Bearer abcdefghijklmnop' https://api.example.com",
            "curl -H 'Cookie: session=abc123; theme=dark' https://example.com",
            "curl -u admin:secretpass https://example.com",
            "git clone https://user:supersecret@github.com/org/repo.git",
            "curl -H 'Authorization: Basic dXNlcjpwYXNz' https://example.com"
        ] {
            let result = AICommandSecretMasker.mask(command)
            XCTAssertGreaterThanOrEqual(result.hiddenCount, 1, "未识别：\(command)")
            XCTAssertFalse(result.text.contains("abcdefghijklmnop")
                           || result.text.contains("session=abc123")
                           || result.text.contains("secretpass")
                           || result.text.contains("supersecret")
                           || result.text.contains("dXNlcjpwYXNz"),
                           "未遮蔽：\(command) -> \(result.text)")
        }
    }

    func testSudoPipePasswordIsMasked() {
        let result = AICommandSecretMasker.mask("echo 'rootpass' | sudo -S systemctl restart nginx")
        XCTAssertFalse(result.text.contains("rootpass"))
        XCTAssertTrue(result.text.contains("sudo -S"))
    }

    func testPortFlagIsNotMistakenForPassword() {
        let result = AICommandSecretMasker.mask("ssh -p 2222 root@10.0.0.2")
        XCTAssertEqual(result.text, "ssh -p 2222 root@10.0.0.2")
        XCTAssertEqual(result.hiddenCount, 0)
    }

    func testCommandWithoutSecretsIsUnchanged() {
        let command = "systemctl status nginx --no-pager"
        let result = AICommandSecretMasker.mask(command)
        XCTAssertEqual(result.text, command)
        XCTAssertEqual(result.hiddenCount, 0)
    }

    func testMaskingIsIdempotent() {
        let once = AICommandSecretMasker.mask("mysql -u root -pP@ssw0rd db")
        let twice = AICommandSecretMasker.mask(once.text)
        XCTAssertEqual(once.text, twice.text)
        XCTAssertEqual(twice.hiddenCount, 0)
    }

    func testBuilderSeparatesExecutionAndPersistedText() throws {
        let arguments = try AIToolArguments(json: #"{"command":"mysql -u root -pTopSecret db -e 'select 1'"}"#)
        let plan = try AIToolCommandBuilder.plan(tool: "execute_shell_command", arguments: arguments)
        XCTAssertTrue(plan.command.contains("TopSecret"), "执行原文必须保留")
        XCTAssertFalse(plan.displayText.contains("TopSecret"), "审批/落库文本不能包含密码")
        XCTAssertTrue(plan.displayText.contains("<已隐藏凭据>"))
        XCTAssertGreaterThanOrEqual(plan.hiddenSecretCount, 1)
    }

    func testFileWriteContentIsMaskedForDisplayButNotForExecution() throws {
        let json = #"{"path":"/etc/app/config.env","content":"DB_PASSWORD=hunter2\nTOKEN=abc123\n","createDirectories":false}"#
        let plan = try AIToolCommandBuilder.plan(tool: "create_remote_file",
                                                 arguments: AIToolArguments(json: json))
        XCTAssertTrue(plan.command.contains("hunter2"))
        XCTAssertFalse(plan.displayText.contains("hunter2"))
        XCTAssertFalse(plan.displayText.contains("abc123"))
        XCTAssertEqual(plan.targetPath, "/etc/app/config.env")
    }

    func testMultiLineScriptMasksAllCredentials() {
        let script = """
        #!/bin/bash
        export DB_PASSWORD=hunter2
        mysql -u root -pRootPass db
        curl -H "Authorization: Bearer abcdefghijklmnop" https://api.example.com
        """
        let result = AICommandSecretMasker.mask(script)
        XCTAssertFalse(result.text.contains("hunter2"))
        XCTAssertFalse(result.text.contains("RootPass"))
        XCTAssertFalse(result.text.contains("abcdefghijklmnop"))
        XCTAssertGreaterThanOrEqual(result.hiddenCount, 3)
        XCTAssertTrue(result.text.contains("#!/bin/bash"))
    }
}

// MARK: - Phase 9A：HMAC 审批摘要

final class AIApprovalDigestHMACTests: XCTestCase {

    private let key = SymmetricKey(data: Data(repeating: 0x5A, count: 32))

    override func tearDown() {
        AIApprovalDigest.keyProviderOverride = nil
        super.tearDown()
    }

    private func digest(command: String,
                        fingerprint: String = "fp1") -> String {
        AIApprovalDigest.make(toolName: "execute_shell_command",
                              commandText: command,
                              targetConfigID: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
                              connectionInstanceID: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
                              taskID: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
                              stepID: UUID(uuidString: "44444444-4444-4444-4444-444444444444")!,
                              contextFingerprint: fingerprint)
    }

    func testDigestIsDeterministicAnd64Characters() {
        AIApprovalDigest.keyProviderOverride = { self.key }
        let first = digest(command: "systemctl restart nginx")
        let second = digest(command: "systemctl restart nginx")
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 64)
        XCTAssertTrue(first.allSatisfy(\.isHexDigit))
    }

    func testCommandChangeInvalidatesDigest() {
        AIApprovalDigest.keyProviderOverride = { self.key }
        XCTAssertNotEqual(digest(command: "systemctl restart nginx"),
                          digest(command: "systemctl stop nginx"))
    }

    func testPolicyFingerprintChangeInvalidatesDigest() {
        AIApprovalDigest.keyProviderOverride = { self.key }
        XCTAssertNotEqual(digest(command: "rm -rf /tmp/x", fingerprint: "aaa"),
                          digest(command: "rm -rf /tmp/x", fingerprint: "bbb"))
    }

    func testKeyRotationChangesDigest() {
        AIApprovalDigest.keyProviderOverride = { self.key }
        let first = digest(command: "systemctl restart nginx")
        AIApprovalDigest.keyProviderOverride = {
            SymmetricKey(data: Data(repeating: 0x11, count: 32))
        }
        let rotated = digest(command: "systemctl restart nginx")
        XCTAssertNotEqual(first, rotated)
        XCTAssertNotEqual(String(first.prefix(16)), String(rotated.prefix(16)))
    }

    func testUnavailableKeyReturnsEmptyDigest() {
        AIApprovalDigest.keyProviderOverride = { nil }
        XCTAssertEqual(digest(command: "systemctl restart nginx"), "")
        XCTAssertFalse(AIApprovalDigest.isKeyAvailable())
    }
}

// MARK: - Phase 9C：策略求值与优先级

final class AISecurityPolicyEvaluatorTests: XCTestCase {

    private let serverID = UUID()

    private func context(command: String = "systemctl restart nginx",
                         kind: AIOperationKind = .serviceChange,
                         risk: AIRiskLevel = .medium,
                         privileged: Bool = false,
                         group: String = "",
                         path: String? = nil,
                         tool: String = "execute_shell_command") -> AISecurityPolicyContext {
        AISecurityPolicyContext(toolName: tool,
                                commandText: command,
                                targetConfigID: serverID,
                                targetGroupID: group,
                                targetGroupName: group,
                                path: path,
                                resolvedPath: path,
                                pathUncertain: false,
                                kind: kind,
                                risk: risk,
                                isPrivileged: privileged)
    }

    private func policy(_ action: AISecurityPolicyAction,
                        category: AISecurityPolicyCategory = .command,
                        scope: AISecurityPolicyScope = .global,
                        scopeValue: String = "",
                        match: AISecurityPolicyMatchKind = .any,
                        value: String = "",
                        enabled: Bool = true) -> AISecurityPolicy {
        AISecurityPolicy(name: "\(action.rawValue)-\(category.rawValue)",
                         enabled: enabled,
                         scope: scope,
                         scopeValue: scopeValue,
                         category: category,
                         action: action,
                         matchKind: match,
                         matchValue: value)
    }

    func testNoPolicyMeansNoAdditionalRestriction() {
        let evaluation = AISecurityPolicyEvaluator.evaluate(context: context(), policies: [])
        XCTAssertEqual(evaluation.action, .none)
        XCTAssertEqual(evaluation.fingerprint, "none")
    }

    func testDenyWinsOverApprovalAndAllow() {
        let evaluation = AISecurityPolicyEvaluator.evaluate(
            context: context(),
            policies: [policy(.allow), policy(.approval), policy(.deny)]
        )
        XCTAssertEqual(evaluation.action, .deny)
        XCTAssertEqual(evaluation.matchedPolicyIDs.count, 3)
    }

    func testApprovalWinsOverAllow() {
        let evaluation = AISecurityPolicyEvaluator.evaluate(
            context: context(),
            policies: [policy(.allow), policy(.approval)]
        )
        XCTAssertEqual(evaluation.action, .approval)
    }

    func testScopeMatching() {
        let groupPolicy = policy(.deny, scope: .group, scopeValue: "生产")
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(group: "生产"), policies: [groupPolicy]).action, .deny)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(group: "测试"), policies: [groupPolicy]).action, .none)

        let serverPolicy = policy(.deny, scope: .server, scopeValue: serverID.uuidString)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(), policies: [serverPolicy]).action, .deny)
        let other = policy(.deny, scope: .server, scopeValue: UUID().uuidString)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(), policies: [other]).action, .none)
    }

    func testCommandRegexMatchesRawCommand() {
        let denyRM = policy(.deny, match: .commandRegex, value: #"\brm\s+-rf\b"#)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(command: "rm -rf /var/tmp/x"), policies: [denyRM]).action, .deny)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(command: "ls -al"), policies: [denyRM]).action, .none)
    }

    func testInvalidRegexIsIgnored() {
        let broken = policy(.deny, match: .commandRegex, value: "([")
        XCTAssertFalse(broken.isConfigurationValid)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(command: "rm -rf /"), policies: [broken]).action, .none)
    }

    func testPathPrefixMatchesOnlyFileToolsAndBoundary() {
        let denyEtc = policy(.deny, category: .fileWrite, match: .pathPrefix, value: "/etc/")
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(command: "", kind: .fileWrite,
                             path: "/etc/nginx/nginx.conf", tool: "update_remote_file"),
            policies: [denyEtc]).action, .deny)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(command: "", kind: .fileWrite,
                             path: "/etc/nginx.conf", tool: "update_remote_file"),
            policies: [denyEtc]).action, .deny)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(command: "", kind: .fileWrite,
                             path: "/etc-backup/nginx.conf", tool: "update_remote_file"),
            policies: [denyEtc]).action, .none)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(command: "", kind: .fileWrite,
                             path: "/var/www/index.html", tool: "update_remote_file"),
            policies: [denyEtc]).action, .none)
    }

    func testCategoryDerivation() {
        let highRisk = policy(.deny, category: .highRisk)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(risk: .high), policies: [highRisk]).action, .deny)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(risk: .medium), policies: [highRisk]).action, .none)

        let privilege = policy(.deny, category: .privilege)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(privileged: true), policies: [privilege]).action, .deny)

        let deployment = policy(.deny, category: .deployment)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(kind: .deployment), policies: [deployment]).action, .deny)

        let unknown = policy(.deny, category: .unknown)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(kind: .unknown, risk: .high), policies: [unknown]).action, .deny)

        let systemConfig = policy(.deny, category: .systemConfig)
        XCTAssertEqual(AISecurityPolicyEvaluator.evaluate(
            context: context(command: "", kind: .fileWrite,
                             path: "/etc/ssh/sshd_config", tool: "update_remote_file"),
            policies: [systemConfig]).action, .deny)
    }

    func testDisabledPolicyDoesNotApply() {
        let evaluation = AISecurityPolicyEvaluator.evaluate(
            context: context(),
            policies: [policy(.deny, enabled: false)]
        )
        XCTAssertEqual(evaluation.action, .none)
    }

    func testFingerprintChangesWhenMatchedPolicyChanges() {
        var rule = policy(.deny)
        let before = AISecurityPolicyEvaluator.evaluate(context: context(), policies: [rule])
        rule.updatedAt = Date().addingTimeInterval(10)
        let after = AISecurityPolicyEvaluator.evaluate(context: context(), policies: [rule])
        XCTAssertNotEqual(before.fingerprint, after.fingerprint)
    }

    func testPolicyCannotOverrideSystemBoundaries() {
        let mutating = AIOperation(kind: .serviceChange, risk: .medium,
                                   summary: "服务变更", isPrivileged: false)
        let highRisk = AIOperation(kind: .deployment, risk: .high,
                                   summary: "高风险部署", isPrivileged: false)
        let allow = AISecurityPolicyEvaluation(action: .allow,
                                               matchedPolicyIDs: [UUID()],
                                               matchedNames: ["允许规则"],
                                               fingerprint: "allow")

        // allow 不放宽只读模式
        guard case .deny = AIPermissionPolicy.decide(mode: .readOnly,
                                                     operation: mutating,
                                                     securityPolicy: allow) else {
            return XCTFail("只读模式必须仍然拒绝变更")
        }
        // allow 不取消高风险确认
        guard case .requiresApproval(.highRisk) = AIPermissionPolicy.decide(
            mode: .fullAccess, operation: highRisk, securityPolicy: allow) else {
            return XCTFail("高风险部署必须仍然要求确认")
        }
    }

    func testPolicyApprovalEscalatesAndDenyBlocks() {
        let mutating = AIOperation(kind: .serviceChange, risk: .medium,
                                   summary: "服务变更", isPrivileged: false)
        let approval = AISecurityPolicyEvaluation(action: .approval,
                                                  matchedPolicyIDs: [UUID()],
                                                  matchedNames: ["审批规则"],
                                                  fingerprint: "approval")
        guard case .requiresApproval(.standard) = AIPermissionPolicy.decide(
            mode: .fullAccess, operation: mutating, securityPolicy: approval) else {
            return XCTFail("完全访问下用户策略应升级为逐条审批")
        }
        let deny = AISecurityPolicyEvaluation(action: .deny,
                                              matchedPolicyIDs: [UUID()],
                                              matchedNames: ["拒绝规则"],
                                              fingerprint: "deny")
        guard case .deny(let denial) = AIPermissionPolicy.decide(
            mode: .fullAccess, operation: mutating, securityPolicy: deny) else {
            return XCTFail("用户拒绝策略必须生效")
        }
        XCTAssertEqual(denial.code, "user_policy_deny")
        XCTAssertTrue(denial.message.contains("拒绝规则"))
    }
}

// MARK: - Phase 9B/9C：仓储、审计查询、导出与清理

@MainActor
final class AISecurityManagementRepositoryTests: XCTestCase {

    private var directory: URL!
    private var databasePath: String!
    private var db: SQLiteDatabase!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-security-management-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("termflow.sqlite").path
        db = try AppDatabase.openDatabase(at: databasePath)
    }

    override func tearDownWithError() throws {
        db = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func event(_ type: AISecurityAuditEventType = .policyHit,
                       timestamp: Date = Date(),
                       server: UUID? = nil,
                       decision: String = "allow",
                       risk: String = "medium",
                       result: String = "executed",
                       reason: String = "",
                       metadata: String = "") -> AISecurityAuditEvent {
        AISecurityAuditEvent(type: type,
                             timestamp: timestamp,
                             targetConfigID: server,
                             operationCategory: "command",
                             riskLevel: risk,
                             policyDecision: decision,
                             result: result,
                             reason: reason,
                             metadata: metadata)
    }

    func testSchemaVersionAndPolicyTable() throws {
        XCTAssertEqual(try db.scalarInt("PRAGMA user_version"), 25)
        let columns = try db.query("SELECT name FROM pragma_table_info('ai_security_policy')") {
            $0.text(0)
        }
        XCTAssertTrue(columns.contains("scopeType"))
        XCTAssertTrue(columns.contains("matchKind"))
    }

    func testPolicyStorePersistsAndAudits() throws {
        let repository = AISecurityPolicyRepository(database: db)
        let store = AISecurityPolicyStore()
        var audited: [AISecurityAuditEvent] = []
        store.auditSink = { audited.append($0) }
        store.configure(repository: repository)

        var rule = AISecurityPolicy(name: "禁止 rm",
                                    scope: .global,
                                    category: .command,
                                    action: .deny,
                                    matchKind: .commandRegex,
                                    matchValue: #"\brm\s+-rf\b"#)
        XCTAssertTrue(store.add(rule))
        XCTAssertEqual(try AISecurityPolicyRepository(database: db).loadAll().count, 1)
        XCTAssertEqual(audited.last?.type, .policyCreated)

        rule.action = .approval
        XCTAssertTrue(store.update(rule))
        XCTAssertEqual(try AISecurityPolicyRepository(database: db).loadAll().first?.action, .approval)
        XCTAssertEqual(audited.last?.type, .policyUpdated)

        XCTAssertTrue(store.setEnabled(false, id: rule.id))
        XCTAssertEqual(audited.last?.type, .policyDisabled)
        XCTAssertEqual(try AISecurityPolicyRepository(database: db).loadAll().first?.enabled, false)

        XCTAssertTrue(store.remove(id: rule.id))
        XCTAssertEqual(audited.last?.type, .policyDeleted)
        XCTAssertTrue(try AISecurityPolicyRepository(database: db).loadAll().isEmpty)
    }

    func testInvalidPolicyIsRejectedBeforePersistence() throws {
        let store = AISecurityPolicyStore()
        store.configure(repository: AISecurityPolicyRepository(database: db))
        let broken = AISecurityPolicy(name: "坏正则", scope: .global, category: .command,
                                      action: .deny, matchKind: .commandRegex,
                                      matchValue: "([")
        XCTAssertFalse(store.add(broken))
        XCTAssertTrue(try AISecurityPolicyRepository(database: db).loadAll().isEmpty)

        let missingScope = AISecurityPolicy(name: "缺范围", scope: .group, scopeValue: "",
                                            category: .command, action: .deny)
        XCTAssertFalse(store.add(missingScope))
    }

    func testAuditFilteringAndPaging() throws {
        let repository = AISecurityAuditRepository(database: db)
        let serverA = UUID()
        let serverB = UUID()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for index in 0..<120 {
            let item = event(index % 3 == 0 ? .policyDenied : .policyHit,
                             timestamp: base.addingTimeInterval(Double(index)),
                             server: index % 2 == 0 ? serverA : serverB,
                             decision: index % 3 == 0 ? "deny" : "allow",
                             risk: index % 10 == 0 ? "high" : "medium",
                             result: index % 3 == 0 ? "blocked" : "executed",
                             reason: index == 7 ? "needle-reason" : "",
                             metadata: index == 9 ? "policy=\(serverA.uuidString)" : "")
            try repository.insert(item)
        }

        var filter = AISecurityAuditFilter()
        filter.targetConfigID = serverA
        XCTAssertEqual(try repository.count(filter: filter), 60)
        let page1 = try repository.events(filter: filter, limit: 50, offset: 0)
        let page2 = try repository.events(filter: filter, limit: 50, offset: 50)
        XCTAssertEqual(page1.count, 50)
        XCTAssertEqual(page2.count, 10)
        XCTAssertTrue(Set(page1.map(\.id)).isDisjoint(with: Set(page2.map(\.id))))
        XCTAssertGreaterThan(page1.first!.timestamp, page1.last!.timestamp)

        filter = AISecurityAuditFilter()
        filter.decisions = ["deny"]
        XCTAssertEqual(try repository.count(filter: filter), 40)

        filter = AISecurityAuditFilter()
        filter.types = [.policyDenied]
        XCTAssertEqual(try repository.count(filter: filter), 40)

        filter = AISecurityAuditFilter()
        filter.riskLevels = ["high"]
        XCTAssertEqual(try repository.count(filter: filter), 12)

        filter = AISecurityAuditFilter()
        filter.keyword = "needle"
        XCTAssertEqual(try repository.count(filter: filter), 1)

        filter = AISecurityAuditFilter()
        filter.keyword = "100%"
        XCTAssertEqual(try repository.count(filter: filter), 0, "LIKE 通配符必须被转义")
    }

    func testTaskAssociationAndPolicyMatches() throws {
        let repository = AISecurityAuditRepository(database: db)
        let taskID = UUID()
        let ruleID = UUID()
        for index in 0..<3 {
            var item = event(timestamp: Date().addingTimeInterval(Double(index)))
            item.taskID = taskID
            item.metadata = "policies=\(ruleID.uuidString); names=规则"
            try repository.insert(item)
        }
        XCTAssertEqual(try repository.events(taskID: taskID).count, 3)
        XCTAssertEqual(try repository.countPolicyMatches(policyID: ruleID), 3)
        XCTAssertEqual(try repository.countPolicyMatches(policyID: UUID()), 0)
    }

    func testExportCSVMasksValuesAndEscapes() throws {
        let server = AIServerRef(id: UUID(), name: "生产, A", host: "10.0.0.1",
                                 username: "root", group: "生产", groupID: "g-prod")
        let item = event(server: server.id, metadata: "password=hunter2; note=\"引号\"")
        let csv = AISecurityAuditExporter.csv([item], servers: [server])
        XCTAssertTrue(csv.contains("生产, A"))
        XCTAssertFalse(csv.contains("hunter2"))
        XCTAssertTrue(csv.contains("已脱敏"))
        XCTAssertTrue(csv.hasPrefix("时间,事件类型"))
        XCTAssertTrue(csv.contains("\"\"") || csv.contains("\""))
    }

    func testExportJSONContainsStructuredFields() throws {
        let server = AIServerRef(id: UUID(), name: "测试", host: "10.0.0.2",
                                 username: "root", group: "", groupID: "")
        let item = event(server: server.id, metadata: "token=abc123")
        let data = try AISecurityAuditExporter.json([item], servers: [server])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let events = try XCTUnwrap(json["events"] as? [[String: Any]])
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?["serverName"] as? String, "测试")
        XCTAssertFalse((events.first?["metadata"] as? String ?? "").contains("abc123"))
    }

    func testFileExportWritesCompleteFile() throws {
        let repository = AISecurityAuditRepository(database: db)
        try repository.insert(event())
        try repository.insert(event())
        let url = directory.appendingPathComponent("audit.csv")
        let count = try AISecurityAuditExporter.export(filter: AISecurityAuditFilter(),
                                                       format: .csv,
                                                       servers: [],
                                                       repository: repository,
                                                       recordAudit: false,
                                                       to: url)
        XCTAssertEqual(count, 2)
        let text = try String(contentsOf: url, encoding: .utf8)
        XCTAssertEqual(text.components(separatedBy: "\r\n").filter { !$0.isEmpty }.count, 3)
    }

    func testAsyncExportWritesCompleteFileOffMainThread() async throws {
        let repository = AISecurityAuditRepository(database: db)
        try repository.insert(event(metadata: "password=hunter2"))
        let url = directory.appendingPathComponent("audit-async.json")
        let count = try await AISecurityAuditExporter.exportAsync(
            filter: AISecurityAuditFilter(),
            format: .json,
            servers: [],
            repository: repository,
            to: url,
            recordAudit: false
        )
        XCTAssertEqual(count, 1)
        let data = try Data(contentsOf: url)
        let json = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(json.contains("hunter2"))
        XCTAssertTrue(json.contains("\"events\""))
    }

    func testRetentionCleanupOnlyDeletesOldRecords() throws {        let repository = AISecurityAuditRepository(database: db)
        let now = Date()
        try repository.insert(event(timestamp: Calendar.current.date(byAdding: .day, value: -60, to: now)!))
        try repository.insert(event(timestamp: Calendar.current.date(byAdding: .day, value: -45, to: now)!))
        try repository.insert(event(timestamp: Calendar.current.date(byAdding: .day, value: -5, to: now)!))
        let preview = AISecurityAuditRetention.preview(days: 30, now: now, repository: repository)
        XCTAssertEqual(preview?.count, 2)
        let deleted = try AISecurityAuditRetention.cleanup(days: 30, now: now,
                                                           repository: repository, recordAudit: false)
        XCTAssertEqual(deleted, 2)
        XCTAssertEqual(try repository.count(filter: AISecurityAuditFilter()), 1)
    }

    func testAuditSurvivesConversationDeletion() throws {
        let repository = AISecurityAuditRepository(database: db)
        let conversationID = UUID()
        var item = event()
        item.conversationID = conversationID
        try repository.insert(item)
        try db.run("DELETE FROM ai_conversation WHERE id = ?", [.text(conversationID.uuidString)])
        XCTAssertEqual(try repository.count(filter: AISecurityAuditFilter()), 1)
    }
}

// MARK: - Phase 9A/9C：网关强制执行

@MainActor
final class AIExecutionGatewayPolicyTests: XCTestCase {

    private let key = SymmetricKey(data: Data(repeating: 0x33, count: 32))
    private var validator: MockBindingValidator!

    override func setUp() {
        super.setUp()
        AIApprovalDigest.keyProviderOverride = { self.key }
        validator = MockBindingValidator()
    }

    override func tearDown() {
        AIApprovalDigest.keyProviderOverride = nil
        validator = nil
        super.tearDown()
    }

    private func evaluation(_ action: AISecurityPolicyEvaluation.Action,
                            fingerprint: String = "fp") -> AISecurityPolicyEvaluation {
        AISecurityPolicyEvaluation(action: action,
                                   matchedPolicyIDs: action == .none ? [] : [UUID()],
                                   matchedNames: action == .none ? [] : ["测试规则"],
                                   fingerprint: fingerprint)
    }

    private func gateway(_ transport: MockExecutionTransport) -> AIExecutionGateway {
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        gateway.bindingValidator = validator
        return gateway
    }

    func testPolicyDenyBlocksFullAccessExecution() async throws {
        let transport = MockExecutionTransport()
        let gateway = gateway(transport)
        gateway.securityPolicyEvaluator = { _ in self.evaluation(.deny) }
        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .fullAccess, target: target)
        let outcome = await gateway.execute(
            plan: TestFixtures.plan(),
            task: task,
            step: step,
            mode: .fullAccess,
            target: target,
            binding: TestFixtures.binding(conversationID: task.conversationID, target: target)
        )
        XCTAssertNil(outcome.result)
        XCTAssertTrue(outcome.errorText?.contains("安全策略") == true)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testPolicyAllowDoesNotBypassManualApproval() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        gateway.bindingValidator = validator
        gateway.securityPolicyEvaluator = { _ in self.evaluation(.allow) }
        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .manual, target: target)
        let waiter = Task { @MainActor in
            await gateway.execute(plan: TestFixtures.plan(),
                                  task: task, step: step, mode: .manual,
                                  target: target,
                                  binding: TestFixtures.binding(conversationID: task.conversationID,
                                                                target: target))
        }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(approvals.pendingRequests.count, 1)
        approvals.decide(requestID: try XCTUnwrap(approvals.pendingRequests.first).id, approved: false)
        let outcome = await waiter.value
        XCTAssertNil(outcome.result)
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testPolicyApprovalEscalatesFullAccess() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        gateway.bindingValidator = validator
        gateway.securityPolicyEvaluator = { _ in self.evaluation(.approval) }
        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .fullAccess, target: target)
        let waiter = Task { @MainActor in
            await gateway.execute(plan: TestFixtures.plan(),
                                  task: task, step: step, mode: .fullAccess,
                                  target: target,
                                  binding: TestFixtures.binding(conversationID: task.conversationID,
                                                                target: target))
        }
        try await Task.sleep(for: .milliseconds(40))
        let request = try XCTUnwrap(approvals.pendingRequests.first)
        XCTAssertEqual(request.level, .standard)
        approvals.decide(requestID: request.id, approved: true)
        let outcome = await waiter.value
        XCTAssertEqual(outcome.result?.exitCode, 0)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testPolicyChangeAfterApprovalInvalidatesGrant() async throws {
        final class EvaluatorBox {
            var calls = 0
        }
        let box = EvaluatorBox()
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        gateway.bindingValidator = validator
        gateway.securityPolicyEvaluator = { _ in
            box.calls += 1
            return box.calls == 1 ? self.evaluation(.allow, fingerprint: "before")
                                  : self.evaluation(.deny, fingerprint: "after")
        }
        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .manual, target: target)
        let waiter = Task { @MainActor in
            await gateway.execute(plan: TestFixtures.plan(),
                                  task: task, step: step, mode: .manual,
                                  target: target,
                                  binding: TestFixtures.binding(conversationID: task.conversationID,
                                                                target: target))
        }
        try await Task.sleep(for: .milliseconds(40))
        let request = try XCTUnwrap(approvals.pendingRequests.first)
        approvals.decide(requestID: request.id, approved: true)
        let outcome = await waiter.value
        XCTAssertNil(outcome.result)
        XCTAssertTrue(outcome.errorText?.contains("策略已变更") == true)
        XCTAssertTrue(transport.requests.isEmpty)
        XCTAssertFalse(approvals.hasGrant(requestID: request.id))
    }

    func testApprovalShowsMaskedCommandButExecutesRaw() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        gateway.bindingValidator = validator
        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .manual, target: target)
        let plan = try AIToolCommandBuilder.plan(
            tool: "execute_shell_command",
            arguments: AIToolArguments(json: #"{"command":"mysqladmin -u root -pTopSecret shutdown"}"#)
        )
        let waiter = Task { @MainActor in
            await gateway.execute(plan: plan, task: task, step: step, mode: .manual,
                                  target: target,
                                  binding: TestFixtures.binding(conversationID: task.conversationID,
                                                                target: target))
        }
        try await Task.sleep(for: .milliseconds(40))
        let request = try XCTUnwrap(approvals.pendingRequests.first)
        XCTAssertFalse(request.commandText.contains("TopSecret"))
        XCTAssertTrue(request.commandText.contains("<已隐藏凭据>"))
        XCTAssertGreaterThanOrEqual(request.hiddenSecretCount, 1)
        approvals.decide(requestID: request.id, approved: true)
        let outcome = await waiter.value
        XCTAssertEqual(outcome.result?.exitCode, 0)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertTrue(transport.requests[0].command.contains("TopSecret"),
                      "执行必须使用原始命令，不能下发脱敏文本")
    }

    func testMissingApprovalKeyBlocksInsteadOfDowngrading() async throws {
        AIApprovalDigest.keyProviderOverride = { nil }
        let transport = MockExecutionTransport()
        let gateway = gateway(transport)
        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .manual, target: target)
        let outcome = await gateway.execute(
            plan: TestFixtures.plan(),
            task: task,
            step: step,
            mode: .manual,
            target: target,
            binding: TestFixtures.binding(conversationID: task.conversationID, target: target)
        )
        XCTAssertNil(outcome.result)
        XCTAssertTrue(outcome.errorText?.contains("密钥") == true)
        XCTAssertTrue(transport.requests.isEmpty)
    }
}
