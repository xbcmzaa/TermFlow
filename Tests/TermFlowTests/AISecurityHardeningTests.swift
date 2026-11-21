import Foundation
import Testing
import XCTest
@testable import TermFlow

// MARK: - 第一批 AI 安全修复（高风险部署审批 / 脱敏 / 审计 / 模型失效）
// 说明：本文件只覆盖可在本地确定性验证的逻辑；
// 真实 Provider / 真实服务器联调不在单元测试范围内（见实施文档「未验证事项」）。

struct AIHighRiskDeploymentPolicyTests {

    private func operation(_ kind: AIOperationKind, _ risk: AIRiskLevel, privileged: Bool = false) -> AIOperation {
        AIOperation(kind: kind, risk: risk, summary: "测试操作", isPrivileged: privileged)
    }

    @Test("完全访问 + 普通部署：自主执行")
    func fullAccessNormalDeploymentExecutes() {
        let decision = AIPermissionPolicy.decide(
            mode: .fullAccess,
            operation: operation(.deployment, .medium)
        )
        #expect(decision == .allow)
    }

    @Test("完全访问 + 高风险部署：必须高风险确认（不再自主执行）")
    func fullAccessHighRiskDeploymentRequiresApproval() {
        let decision = AIPermissionPolicy.decide(
            mode: .fullAccess,
            operation: operation(.deployment, .high)
        )
        #expect(decision == .requiresApproval(.highRisk))
    }

    @Test("完全访问 + 极高风险部署：同样必须确认")
    func fullAccessCriticalDeploymentRequiresApproval() {
        let decision = AIPermissionPolicy.decide(
            mode: .fullAccess,
            operation: operation(.deployment, .critical)
        )
        #expect(decision == .requiresApproval(.highRisk))
    }

    @Test("完全访问 + 破坏性操作：必须确认")
    func fullAccessDestructiveRequiresApproval() {
        let decision = AIPermissionPolicy.decide(
            mode: .fullAccess,
            operation: operation(.destructive, .critical)
        )
        #expect(decision == .requiresApproval(.highRisk))
    }

    @Test("完全访问 + sudo：独立 sudo 授权")
    func fullAccessSudoRequiresSudoApproval() {
        let decision = AIPermissionPolicy.decide(
            mode: .fullAccess,
            operation: operation(.privilegeEscalation, .critical, privileged: true)
        )
        #expect(decision == .requiresApproval(.sudo))
    }

    @Test("手动审批 + 高风险部署：高风险确认")
    func manualHighRiskDeploymentRequiresApproval() {
        let decision = AIPermissionPolicy.decide(
            mode: .manual,
            operation: operation(.deployment, .high)
        )
        #expect(decision == .requiresApproval(.highRisk))
    }

    @Test("只读 + 高风险部署：拒绝")
    func readOnlyHighRiskDeploymentDenied() {
        let decision = AIPermissionPolicy.decide(
            mode: .readOnly,
            operation: operation(.deployment, .high)
        )
        if case .deny = decision {
            // 预期
        } else {
            Issue.record("只读模式必须拒绝部署，实际：\(decision)")
        }
    }

    @Test("无法识别的操作：保守按高风险确认处理（完全访问下也不自主执行）")
    func unknownOperationIsConservative() {
        let decision = AIPermissionPolicy.decide(
            mode: .fullAccess,
            operation: operation(.unknown, .high)
        )
        #expect(decision == .requiresApproval(.highRisk))
    }
}

// MARK: - 敏感信息脱敏

struct AISensitiveInfoMaskerTests {

    private let secrets = [
        "sk-live-abcdefghijklmnop1234567890",
        "AKIAABCDEFGHIJKLMNOP",
        "ghp_abcdefghijklmnopqrstuvwxyz0123456789",
        "SuperSecretPassw0rd!"
    ]

    @Test("API Key / Token / 密码字段被遮蔽，字段名保留")
    func masksKeyValueFields() {
        let input = """
        api_key=sk-live-abcdefghijklmnop1234567890
        DB_PASSWORD=SuperSecretPassw0rd!
        Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.abcdefghij
        """
        let output = AISensitiveInfoMasker.masked(input)
        #expect(output.contains("api_key="))
        #expect(output.contains("DB_PASSWORD="))
        for secret in secrets where input.contains(secret) {
            #expect(!output.contains(secret), "输出中不应出现原值：\(secret)")
        }
        #expect(output.contains(AISensitiveInfoMasker.markerPrefix))
    }

    @Test("JSON 结构保留可读性，仅敏感值被替换")
    func masksJSONWithoutBreakingShape() {
        let input = #"{"user":"deploy","password":"P@ssw0rd123","port":22,"token":"abcd1234efgh5678"}"#
        let output = AISensitiveInfoMasker.masked(input)
        #expect(output.contains("\"user\":\"deploy\""))
        #expect(output.contains("\"port\":22"))
        #expect(!output.contains("P@ssw0rd123"))
        #expect(!output.contains("abcd1234efgh5678"))
        #expect(output.hasPrefix("{") && output.hasSuffix("}"))
    }

    @Test("同一敏感值在不同输出中遮蔽形式一致")
    func maskingIsDeterministic() {
        let a = AISensitiveInfoMasker.masked("password=hunter2hunter2")
        let b = AISensitiveInfoMasker.masked("DB password: hunter2hunter2")
        #expect(AISensitiveInfoMasker.marker(for: "hunter2hunter2") == AISensitiveInfoMasker.marker(for: "hunter2hunter2"))
        #expect(a.contains(AISensitiveInfoMasker.marker(for: "hunter2hunter2")))
        #expect(b.contains(AISensitiveInfoMasker.marker(for: "hunter2hunter2")))
    }

    @Test("SSH 私钥整块遮蔽")
    func masksPrivateKeyBlock() {
        let input = """
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQAAAAAAAAAB
        AAAAB3NzaC1yc2EAAAADAQABAAABgQ==
        -----END OPENSSH PRIVATE KEY-----
        """
        let output = AISensitiveInfoMasker.masked(input)
        #expect(!output.contains("b3BlbnNzaC1rZXktdjE"))
        #expect(!output.contains("BEGIN OPENSSH PRIVATE KEY"))
    }

    @Test("含认证信息的 URL 仅遮蔽密码段")
    func masksURLCredentials() {
        let input = "postgres://admin:pgPassw0rd@db.internal:5432/app"
        let output = AISensitiveInfoMasker.masked(input)
        #expect(output.contains("postgres://admin:"))
        #expect(output.contains("@db.internal:5432/app"))
        #expect(!output.contains("pgPassw0rd"))
    }

    @Test("非敏感输出保持完整")
    func preservesPlainOutput() {
        let input = """
        total       16G  8.0G  7.0G  54% /
        load average: 0.12, 0.09, 0.05
        nginx: worker process
        """
        #expect(AISensitiveInfoMasker.masked(input) == input)
    }

    @Test("截断输出丢弃可能被切断的尾行，避免半截密钥逃逸")
    func truncatedOutputDropsTailLine() {
        let input = """
        api_key=sk-live-abcdefghijklmnop1234567890
        partial=sk-live-abcdefghijklmn
        """
        let output = AISensitiveInfoMasker.masked(input, truncated: true)
        #expect(!output.contains("sk-live-abcdefghijkl"))
        #expect(output.contains("api_key="))
    }

    @Test("stdout 与 stderr 共用同一规则且同一标记")
    func stdoutAndStderrUseSameRules() {
        let stdout = "token=abcdef0123456789"
        let stderr = "token: abcdef0123456789"
        let maskedOut = AISensitiveInfoMasker.masked(stdout)
        let maskedErr = AISensitiveInfoMasker.masked(stderr)
        let marker = AISensitiveInfoMasker.marker(for: "abcdef0123456789")
        #expect(maskedOut.contains(marker))
        #expect(maskedErr.contains(marker))
    }

    // v0.31.1 命令中心核查：网络设备配置类输出（命令中心标注 sensitive 的
    // show running-config / display current-configuration 一旦经 AI 工具执行，
    // 输出进入模型前必经本脱敏器）的典型敏感形态实际遮蔽验证
    @Test("设备配置输出的密码与 enable secret 被遮蔽")
    func masksDeviceConfigSecrets() {
        let input = """
        hostname core-sw01
        enable secret 5 $1$mSBz$hOqZqK8v9w2xY3zA4B5C6
        username admin password S3cretPass9
        snmp-server community public RO
        !
        """
        let output = AISensitiveInfoMasker.masked(input)
        // 字段名与结构保留（host 名、RO 关键字仍可读）
        #expect(output.contains("hostname core-sw01"))
        #expect(output.contains("enable secret 5"))
        #expect(output.contains("username admin"))
        // 空格分隔密钥形态（v0.31.1 补充规则）：密码值被确定性遮蔽，原值不残留
        #expect(!output.contains("S3cretPass9"))
        #expect(!output.contains("$1$mSBz"))
        #expect(output.contains(AISensitiveInfoMasker.marker(for: "S3cretPass9")))
        #expect(output.contains(AISensitiveInfoMasker.marker(for: "$1$mSBz$hOqZqK8v9w2xY3zA4B5C6")))
        // SNMP 团体字（含读写权限）值遮蔽、字段名保留
        #expect(output.contains("community"))
        #expect(!output.contains("public RO"),
                "SNMP 团体字值必须遮蔽（读写团体字等同于访问凭据）")
    }
}

// MARK: - 安全审计事件持久化

@MainActor
final class AISecurityAuditTests: XCTestCase {

    private var directory: URL!
    private var databasePath: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-security-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("termflow.sqlite").path
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func openDatabase() throws -> SQLiteDatabase {
        try AppDatabase.openDatabase(at: databasePath)
    }

    func testSchemaVersionAndAuditTable() throws {
        let db = try openDatabase()
        let version = try db.query("PRAGMA user_version") { $0.int(0) }.first ?? 0
        XCTAssertEqual(version, 23)
        let tables = try db.query("SELECT name FROM sqlite_master WHERE type='table'") { $0.text(0) }
        XCTAssertTrue(tables.contains("ai_security_audit_event"))
        // 任务与对话表仍在，迁移未破坏既有结构
        XCTAssertTrue(tables.contains("ai_task"))
        XCTAssertTrue(tables.contains("ai_task_step"))
    }

    func testInsertAndQueryEvents() throws {
        let db = try openDatabase()
        let repository = AISecurityAuditRepository(database: db)
        let conversationID = UUID()
        try repository.insert(AISecurityAuditEvent(
            type: .approvalApproved,
            conversationID: conversationID,
            approvalMode: .manual,
            operationCategory: "deployment",
            riskLevel: "high",
            policyDecision: "requires_approval",
            approvalStatus: "approved",
            result: "granted"
        ))
        try repository.insert(AISecurityAuditEvent(
            type: .executionModeChanged,
            conversationID: conversationID,
            metadata: "from=readOnly; to=fullAccess"
        ))
        let events = try repository.events(conversationID: conversationID)
        XCTAssertEqual(events.count, 2)
        XCTAssertEqual(events.first?.type, .executionModeChanged)
        XCTAssertEqual(try repository.count(type: .approvalApproved), 1)
    }

    func testMetadataIsSanitizedBeforePersisting() throws {
        let db = try openDatabase()
        let repository = AISecurityAuditRepository(database: db)
        try repository.insert(AISecurityAuditEvent(
            type: .policyHit,
            metadata: "note=password=SuperSecret123"
        ))
        let stored = try repository.recentEvents(limit: 1).first?.metadata ?? ""
        XCTAssertFalse(stored.contains("SuperSecret123"))
        XCTAssertTrue(stored.contains(AISensitiveInfoMasker.markerPrefix))
    }

    func testDeletingConversationKeepsAuditEvents() throws {
        let db = try openDatabase()
        let repository = AISecurityAuditRepository(database: db)
        let conversationID = UUID()
        try AIConversationRepository(database: db).insertConversation(
            AIConversation(id: conversationID, title: "安全审计", createdAt: Date(), updatedAt: Date())
        )
        try repository.insert(AISecurityAuditEvent(
            type: .approvalRejected,
            conversationID: conversationID,
            approvalStatus: "rejected"
        ))
        try db.run("DELETE FROM ai_conversation WHERE id = ?", [.text(conversationID.uuidString)])
        let remaining = try repository.events(conversationID: conversationID)
        XCTAssertEqual(remaining.count, 1, "删除对话不得级联删除安全审计事件")
    }
}

// MARK: - 会话模型失效保护

@MainActor
final class AIConversationModelFailureTests: XCTestCase {

    func testModelUnavailableNoticeDoesNotReplaceConversationModel() {
        let store = AIAssistantStore()
        let conversationID = store.activeConversationID
        // 模拟会话明确选择过模型（身份必须在失效后保留）
        store.setModelSelection(providerID: UUID(), modelID: "model-a")
        let providerID = store.activeProviderID
        let modelID = store.activeModelID

        store.reportConversationModelUnavailable()

        XCTAssertEqual(store.activeProviderID, providerID, "不得静默清除会话模型")
        XCTAssertEqual(store.activeModelID, modelID, "不得静默替换会话模型")
        let last = store.activeConversation?.messages.last
        XCTAssertEqual(last?.role, .system)
        XCTAssertTrue(last?.content.contains("原会话模型已不可用") == true)
        XCTAssertEqual(store.activeConversationID, conversationID)
    }

    func testModelUnavailableNoticeIsNotDuplicated() {
        let store = AIAssistantStore()
        store.reportConversationModelUnavailable()
        store.reportConversationModelUnavailable()
        let notices = store.activeConversation?.messages.filter {
            $0.role == .system && $0.content.contains("原会话模型已不可用")
        } ?? []
        XCTAssertEqual(notices.count, 1)
    }
}

// MARK: - 脱敏边界（跨行 / 分段 / 截断 / 非 UTF-8 / 多字段同行）

struct AISensitiveInfoMaskerEdgeCaseTests {

    @Test("同一行多个敏感字段分别遮蔽，其余内容保留")
    func masksMultipleFieldsOnSameLine() {
        let input = #"export API_KEY=abcd1234efgh5678 DB_PASSWORD=hunter2hunter2 PORT=5432"#
        let output = AISensitiveInfoMasker.masked(input)
        #expect(!output.contains("abcd1234efgh5678"))
        #expect(!output.contains("hunter2hunter2"))
        #expect(output.contains("PORT=5432"))
    }

    @Test("跨行 YAML 凭据：只遮蔽值，缩进与键名保留")
    func masksYAMLBlock() {
        let input = """
        database:
          host: db.internal
          username: admin
          password: yamlSecretValue
        """
        let output = AISensitiveInfoMasker.masked(input)
        #expect(output.contains("  host: db.internal"))
        #expect(output.contains("  password: "))
        #expect(!output.contains("yamlSecretValue"))
    }

    @Test("分段输出：同一凭据在两段输出中使用同一标记")
    func segmentedOutputsShareMarker() {
        let first = "阶段一回显：API_KEY=segmentSecretValue01"
        let second = "阶段二回显：api_key: segmentSecretValue01"
        let marker = AISensitiveInfoMasker.marker(for: "segmentSecretValue01")
        #expect(AISensitiveInfoMasker.masked(first).contains(marker))
        #expect(AISensitiveInfoMasker.masked(second).contains(marker))
    }

    @Test("截断边界：尾部半截密钥随尾行一起丢弃")
    func truncationBoundaryDropsPartialToken() {
        let full = """
        echo ok
        api_key=sk-live-abcdefghijklmnop1234567890
        trailing=sk-live-partial
        """
        let output = AISensitiveInfoMasker.masked(full, truncated: true)
        #expect(!output.contains("sk-live"))
        #expect(output.contains("echo ok"))
    }

    @Test("非 UTF-8 替换字符混排时仍能识别敏感字段")
    func masksAroundReplacementCharacters() {
        let input = "\u{FFFD}\u{FFFD}password: mixedSecret123\u{FFFD}\n"
        let output = AISensitiveInfoMasker.masked(input)
        #expect(!output.contains("mixedSecret123"))
        #expect(output.contains("password: "))
    }

    @Test("长度不足的 Token 片段不作为平台 Token 识别（避免误伤普通文本）")
    func shortTokenFragmentsAreNotTreatedAsSecrets() {
        let input = "build id sk-abc"
        #expect(AISensitiveInfoMasker.masked(input) == input)
    }
}

// MARK: - 审批 → 审计事件联动（不重复、不串对话）

@MainActor
final class AISecurityAuditWiringTests: XCTestCase {

    private var directory: URL!
    private var databasePath: String!
    private var repository: AISecurityAuditRepository!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-audit-wiring-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("termflow.sqlite").path
        repository = AISecurityAuditRepository(database: try AppDatabase.openDatabase(at: databasePath))
        AISecurityAuditLog.shared.repository = repository
    }

    override func tearDown() async throws {
        AISecurityAuditLog.shared.repository = nil
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeRequest(conversationID: UUID = UUID(),
                             taskID: UUID = UUID(),
                             stepID: UUID = UUID(),
                             targetConfigID: UUID = UUID(),
                             connectionInstanceID: UUID = UUID(),
                             level: AIApprovalLevel = .highRisk,
                             kind: AIOperationKind = .deployment,
                             risk: AIRiskLevel = .high) -> AIApprovalRequest {
        AIApprovalRequest(
            conversationID: conversationID,
            taskID: taskID,
            stepID: stepID,
            targetConfigID: targetConfigID,
            connectionInstanceID: connectionInstanceID,
            targetName: "测试服务器",
            targetHost: "10.0.0.9",
            toolName: "run_command",
            title: "高风险部署",
            commandText: "kubectl apply -f deploy.yaml",
            purpose: "部署",
            impact: "可能中断服务",
            operationKind: kind,
            risk: risk,
            level: level,
            digest: AIApprovalDigest.make(toolName: "run_command",
                                          commandText: "kubectl apply -f deploy.yaml",
                                          targetConfigID: targetConfigID,
                                          connectionInstanceID: connectionInstanceID,
                                          taskID: taskID,
                                          stepID: stepID)
        )
    }

    private func count(_ type: AISecurityAuditEventType) throws -> Int {
        try repository.count(type: type)
    }

    func testHighRiskApprovalWritesRequestApprovedAndConfirmationExactlyOnce() async throws {
        let manager = AIApprovalManager(waitTimeout: 5)
        let conversationID = UUID()
        let request = makeRequest(conversationID: conversationID)

        let waiter = Task { @MainActor in await manager.request(request) }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(manager.pendingRequests.count, 1)

        manager.decide(requestID: request.id, approved: true)
        let decision = await waiter.value
        XCTAssertEqual(decision, .approved)

        XCTAssertEqual(try count(.approvalRequested), 1)
        XCTAssertEqual(try count(.approvalApproved), 1)
        XCTAssertEqual(try count(.highRiskConfirmed), 1)
        XCTAssertEqual(try count(.approvalRejected), 0)

        let events = try repository.events(conversationID: conversationID)
        XCTAssertEqual(events.count, 3)
        XCTAssertTrue(events.allSatisfy { $0.conversationID == conversationID })
        XCTAssertTrue(events.allSatisfy { $0.targetConfigID == request.targetConfigID })
    }

    func testRejectionWritesNoHighRiskConfirmation() async throws {
        let manager = AIApprovalManager(waitTimeout: 5)
        let request = makeRequest()
        let waiter = Task { @MainActor in await manager.request(request) }
        try await Task.sleep(for: .milliseconds(40))
        manager.decide(requestID: request.id, approved: false)
        _ = await waiter.value

        XCTAssertEqual(try count(.approvalRejected), 1)
        XCTAssertEqual(try count(.highRiskConfirmed), 0)
        XCTAssertEqual(try count(.grantRevoked), 0)
    }

    func testCancellingPendingApprovalIsRecordedAsExpiredAndRevokeIsNotDuplicated() async throws {
        let manager = AIApprovalManager(waitTimeout: 5)
        let conversationID = UUID()
        let request = makeRequest(conversationID: conversationID)
        let waiter = Task { @MainActor in await manager.request(request) }
        try await Task.sleep(for: .milliseconds(40))

        manager.cancelAll(conversationID: conversationID, decision: .cancelled)
        _ = await waiter.value

        XCTAssertEqual(try count(.approvalExpired), 1)
        XCTAssertEqual(try count(.approvalApproved), 0)
        // 没有已发放授权，不应产生 grantRevoked
        XCTAssertEqual(try count(.grantRevoked), 0)
    }

    func testRevokeGrantsIsRecordedOncePerTask() async throws {
        let manager = AIApprovalManager(waitTimeout: 5)
        let taskID = UUID()
        let request = makeRequest(taskID: taskID)
        let waiter = Task { @MainActor in await manager.request(request) }
        try await Task.sleep(for: .milliseconds(40))
        manager.decide(requestID: request.id, approved: true)
        _ = await waiter.value

        manager.revokeGrants(taskID: taskID)
        manager.revokeGrants(taskID: taskID)
        XCTAssertEqual(try count(.grantRevoked), 1)
    }
}
