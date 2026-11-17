import Foundation

// MARK: - AI 安全审计事件（第一批安全修复 · 第五部分）
//
// 目标：在不动 ai_task / ai_task_step 的前提下，补充「审批、执行模式、授权撤销、策略命中」
// 等安全事件的独立、可追溯记录。
//
// 约束：
// - 独立表 ai_security_audit_event，不与对话/任务建外键，删除对话或任务不会级联删除审计；
// - 不记录 API Key、密码、私钥、完整命令或原始输出；
// - metadata 只允许有限的键值对，写入前统一经 AISensitiveInfoMasker 脱敏；
// - 写入失败不阻断主流程（审计不是业务前置条件），但会记录一条不含敏感值的最简日志。

enum AISecurityAuditEventType: String, CaseIterable, Identifiable, Sendable, Codable {
    var id: String { rawValue }
    /// 执行模式切换（含计划模式）
    case executionModeChanged = "execution_mode_changed"
    /// 审批请求创建
    case approvalRequested = "approval_requested"
    /// 用户批准
    case approvalApproved = "approval_approved"
    /// 用户拒绝
    case approvalRejected = "approval_rejected"
    /// 审批超时 / 取消
    case approvalExpired = "approval_expired"
    /// 授权撤销（任务取消、上下文失效、目标切换）
    case grantRevoked = "grant_revoked"
    /// sudo 授权请求
    case sudoRequested = "sudo_requested"
    /// sudo 授权结果
    case sudoResolved = "sudo_resolved"
    /// 安全策略命中（规则允许/审批要求）
    case policyHit = "policy_hit"
    /// 安全策略拒绝
    case policyDenied = "policy_denied"
    /// 高风险操作确认（用户批准高风险步骤）
    case highRiskConfirmed = "high_risk_confirmed"
    /// 任务取消
    case taskCancelled = "task_cancelled"
    /// 任务执行结果
    case taskFinished = "task_finished"
    /// 服务器身份校验失败（Host Key / 绑定）
    case serverIdentityCheckFailed = "server_identity_check_failed"
    /// 连接实例失效（审批后或执行前绑定失效）
    case connectionInstanceInvalidated = "connection_instance_invalidated"
    /// 重启后未完成任务被标记为 interrupted / unknown
    case taskRecoveredInterrupted = "task_recovered_interrupted"

    // MARK: Phase 9 新增
    /// 审批完整性密钥不可用（拒绝需要审批的操作，不降级）
    case approvalKeyUnavailable = "approval_key_unavailable"
    /// 审计记录导出
    case auditExported = "audit_exported"
    /// 审计记录按保留策略清理
    case auditRetentionCleanup = "audit_retention_cleanup"
    /// 创建安全策略
    case policyCreated = "policy_created"
    /// 修改安全策略（动作/范围/匹配条件）
    case policyUpdated = "policy_updated"
    /// 删除安全策略
    case policyDeleted = "policy_deleted"
    /// 启用安全策略
    case policyEnabled = "policy_enabled"
    /// 停用安全策略
    case policyDisabled = "policy_disabled"
    /// 命令凭据被识别并遮蔽（只记录数量，不记录内容）
    case commandSecretMasked = "command_secret_masked"
    /// 变更类操作已获准并即将下发（关键事件，写入失败则不执行）
    case executionStarted = "execution_started"

    /// 安全关键事件：写入失败必须阻断后续执行或触发补写队列
    var isCritical: Bool {
        switch self {
        case .approvalApproved, .approvalRejected, .highRiskConfirmed,
             .grantRevoked, .sudoResolved, .policyDenied, .policyHit,
             .executionModeChanged, .serverIdentityCheckFailed,
             .connectionInstanceInvalidated, .approvalKeyUnavailable,
             .policyCreated, .policyUpdated, .policyDeleted,
             .policyEnabled, .policyDisabled, .executionStarted:
            return true
        case .approvalRequested, .approvalExpired, .sudoRequested,
             .taskCancelled, .taskFinished, .taskRecoveredInterrupted,
             .auditExported, .auditRetentionCleanup, .commandSecretMasked:
            return false
        }
    }

    var label: String {
        switch self {
        case .executionModeChanged: return "执行模式变更"
        case .approvalRequested: return "审批请求"
        case .approvalApproved: return "审批通过"
        case .approvalRejected: return "审批拒绝"
        case .approvalExpired: return "审批超时/取消"
        case .grantRevoked: return "授权撤销"
        case .sudoRequested: return "sudo 授权请求"
        case .sudoResolved: return "sudo 授权结果"
        case .policyHit: return "策略放行"
        case .policyDenied: return "策略拒绝"
        case .highRiskConfirmed: return "高风险确认"
        case .taskCancelled: return "任务取消"
        case .taskFinished: return "任务结束"
        case .serverIdentityCheckFailed: return "服务器身份校验失败"
        case .connectionInstanceInvalidated: return "连接实例失效"
        case .taskRecoveredInterrupted: return "重启任务恢复"
        case .approvalKeyUnavailable: return "审批密钥不可用"
        case .auditExported: return "审计导出"
        case .auditRetentionCleanup: return "审计清理"
        case .policyCreated: return "创建策略"
        case .policyUpdated: return "修改策略"
        case .policyDeleted: return "删除策略"
        case .policyEnabled: return "启用策略"
        case .policyDisabled: return "停用策略"
        case .commandSecretMasked: return "命令凭据遮蔽"
        case .executionStarted: return "执行开始"
        }
    }

    /// 列表与筛选使用的分组（只做展示分类，不参与权限判断）
    var groupLabel: String {
        switch self {
        case .policyCreated, .policyUpdated, .policyDeleted,
             .policyEnabled, .policyDisabled:
            return "策略变更"
        case .approvalRequested, .approvalApproved, .approvalRejected,
             .approvalExpired, .grantRevoked, .highRiskConfirmed,
             .sudoRequested, .sudoResolved, .approvalKeyUnavailable:
            return "审批与授权"
        case .policyHit, .policyDenied:
            return "策略判定"
        case .taskCancelled, .taskFinished, .taskRecoveredInterrupted:
            return "任务"
        case .serverIdentityCheckFailed, .connectionInstanceInvalidated:
            return "连接安全"
        case .executionModeChanged, .commandSecretMasked, .executionStarted:
            return "配置与数据保护"
        case .auditExported, .auditRetentionCleanup:
            return "审计管理"
        }
    }
}

struct AISecurityAuditEvent: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    let type: AISecurityAuditEventType
    let timestamp: Date
    var conversationID: UUID?
    var taskID: UUID?
    var taskStepID: UUID?
    var targetConfigID: UUID?
    var runtimeSessionID: UUID?
    var connectionInstanceID: UUID?
    var approvalMode: AIApprovalMode?
    var operationCategory: String
    var riskLevel: String
    var policyDecision: String
    var approvalStatus: String
    var result: String
    var reason: String
    /// 有限的、已脱敏的结构化补充信息（"key=value; key=value"）
    var metadata: String

    init(id: UUID = UUID(),
         type: AISecurityAuditEventType,
         timestamp: Date = Date(),
         conversationID: UUID? = nil,
         taskID: UUID? = nil,
         taskStepID: UUID? = nil,
         targetConfigID: UUID? = nil,
         runtimeSessionID: UUID? = nil,
         connectionInstanceID: UUID? = nil,
         approvalMode: AIApprovalMode? = nil,
         operationCategory: String = "",
         riskLevel: String = "",
         policyDecision: String = "",
         approvalStatus: String = "",
         result: String = "",
         reason: String = "",
         metadata: String = "") {
        self.id = id
        self.type = type
        self.timestamp = timestamp
        self.conversationID = conversationID
        self.taskID = taskID
        self.taskStepID = taskStepID
        self.targetConfigID = targetConfigID
        self.runtimeSessionID = runtimeSessionID
        self.connectionInstanceID = connectionInstanceID
        self.approvalMode = approvalMode
        self.operationCategory = operationCategory
        self.riskLevel = riskLevel
        self.policyDecision = policyDecision
        self.approvalStatus = approvalStatus
        self.result = result
        self.reason = reason
        self.metadata = metadata
    }
}

/// 审计列表筛选条件（Phase 9B）。所有字段为空表示不限制。
struct AISecurityAuditFilter: Equatable, Sendable {
    var from: Date?
    var to: Date?
    var targetConfigID: UUID?
    var conversationID: UUID?
    var taskID: UUID?
    var types: Set<AISecurityAuditEventType> = []
    /// AIRiskLevel.rawValue
    var riskLevels: Set<String> = []
    /// allow / approval / deny（对应策略判定结果）
    var decisions: Set<String> = []
    var keyword: String = ""

    var isEmpty: Bool {
        from == nil && to == nil && targetConfigID == nil && conversationID == nil
            && taskID == nil && types.isEmpty && riskLevels.isEmpty
            && decisions.isEmpty
            && keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

@MainActor
final class AISecurityAuditRepository {

    private static let columns = """
        id, eventType, timestamp, conversationID, taskID, taskStepID,
        targetConfigID, runtimeSessionID, connectionInstanceID,
        approvalMode, operationCategory, riskLevel, policyDecision,
        approvalStatus, result, reason, metadata
        """

    private let db: SQLiteDatabase

    init(database: SQLiteDatabase) {
        self.db = database
    }

    func insert(_ event: AISecurityAuditEvent) throws {
        try db.run(
            """
            INSERT INTO ai_security_audit_event(
                id, eventType, timestamp, conversationID, taskID, taskStepID,
                targetConfigID, runtimeSessionID, connectionInstanceID,
                approvalMode, operationCategory, riskLevel, policyDecision,
                approvalStatus, result, reason, metadata
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(event.id.uuidString),
                .text(event.type.rawValue),
                .real(event.timestamp.timeIntervalSince1970),
                event.conversationID.map { SQLValue.text($0.uuidString) } ?? .null,
                event.taskID.map { SQLValue.text($0.uuidString) } ?? .null,
                event.taskStepID.map { SQLValue.text($0.uuidString) } ?? .null,
                event.targetConfigID.map { SQLValue.text($0.uuidString) } ?? .null,
                event.runtimeSessionID.map { SQLValue.text($0.uuidString) } ?? .null,
                event.connectionInstanceID.map { SQLValue.text($0.uuidString) } ?? .null,
                .text(event.approvalMode?.rawValue ?? ""),
                .text(event.operationCategory),
                .text(event.riskLevel),
                .text(event.policyDecision),
                .text(event.approvalStatus),
                .text(event.result),
                .text(AISensitiveInfoMasker.persisted(event.reason)),
                .text(AISensitiveInfoMasker.persisted(event.metadata))
            ]
        )
    }

    func events(conversationID: UUID, limit: Int = 200) throws -> [AISecurityAuditEvent] {
        try db.query(
            """
            SELECT id, eventType, timestamp, conversationID, taskID, taskStepID,
                   targetConfigID, runtimeSessionID, connectionInstanceID,
                   approvalMode, operationCategory, riskLevel, policyDecision,
                   approvalStatus, result, reason, metadata
            FROM ai_security_audit_event
            WHERE conversationID = ?
            ORDER BY timestamp DESC
            LIMIT ?
            """,
            [.text(conversationID.uuidString), .int(Int64(limit))],
            map: Self.mapRow
        )
    }

    func recentEvents(limit: Int = 200) throws -> [AISecurityAuditEvent] {
        try db.query(
            """
            SELECT id, eventType, timestamp, conversationID, taskID, taskStepID,
                   targetConfigID, runtimeSessionID, connectionInstanceID,
                   approvalMode, operationCategory, riskLevel, policyDecision,
                   approvalStatus, result, reason, metadata
            FROM ai_security_audit_event
            ORDER BY timestamp DESC
            LIMIT ?
            """,
            [.int(Int64(limit))],
            map: Self.mapRow
        )
    }

    func count(type: AISecurityAuditEventType) throws -> Int {
        let value = try db.query(
            "SELECT COUNT(*) FROM ai_security_audit_event WHERE eventType = ?",
            [.text(type.rawValue)]
        ) { $0.int(0) }.first ?? 0
        return Int(value)
    }

    // MARK: Phase 9B：筛选 / 分页 / 详情 / 清理

    func events(filter: AISecurityAuditFilter,
                limit: Int = 100,
                offset: Int = 0) throws -> [AISecurityAuditEvent] {
        let (whereSQL, args) = Self.whereClause(filter)
        return try db.query(
            """
            SELECT \(Self.columns)
            FROM ai_security_audit_event
            WHERE \(whereSQL)
            ORDER BY timestamp DESC, rowid DESC
            LIMIT ? OFFSET ?
            """,
            args + [.int(Int64(max(1, limit))), .int(Int64(max(0, offset)))],
            map: Self.mapRow
        )
    }

    func count(filter: AISecurityAuditFilter) throws -> Int {
        let (whereSQL, args) = Self.whereClause(filter)
        let value = try db.query(
            "SELECT COUNT(*) FROM ai_security_audit_event WHERE \(whereSQL)",
            args
        ) { $0.int(0) }.first ?? 0
        return Int(value)
    }

    func event(id: UUID) throws -> AISecurityAuditEvent? {
        try db.query(
            """
            SELECT \(Self.columns)
            FROM ai_security_audit_event
            WHERE id = ?
            LIMIT 1
            """,
            [.text(id.uuidString)],
            map: Self.mapRow
        ).first
    }

    /// 同一任务下的所有事件（按时间正序，供详情页前后关联）
    func events(taskID: UUID, limit: Int = 200) throws -> [AISecurityAuditEvent] {
        try db.query(
            """
            SELECT \(Self.columns)
            FROM ai_security_audit_event
            WHERE taskID = ?
            ORDER BY timestamp ASC, rowid ASC
            LIMIT ?
            """,
            [.text(taskID.uuidString), .int(Int64(max(1, limit)))],
            map: Self.mapRow
        )
    }

    func countEvents(before date: Date) throws -> Int {
        let value = try db.query(
            "SELECT COUNT(*) FROM ai_security_audit_event WHERE timestamp < ?",
            [.real(date.timeIntervalSince1970)]
        ) { $0.int(0) }.first ?? 0
        return Int(value)
    }

    func oldestTimestamp() throws -> Date? {
        let value = try db.query(
            "SELECT MIN(timestamp) FROM ai_security_audit_event"
        ) { $0.double(0) }.first ?? 0
        return value > 0 ? Date(timeIntervalSince1970: value) : nil
    }

    func newestTimestamp() throws -> Date? {
        let value = try db.query(
            "SELECT MAX(timestamp) FROM ai_security_audit_event"
        ) { $0.double(0) }.first ?? 0
        return value > 0 ? Date(timeIntervalSince1970: value) : nil
    }

    /// 策略命中记录数（事件 metadata 中记录了命中的策略 ID）
    func countPolicyMatches(policyID: UUID) throws -> Int {
        let value = try db.query(
            "SELECT COUNT(*) FROM ai_security_audit_event WHERE metadata LIKE ?",
            [.text("%\(policyID.uuidString)%")]
        ) { $0.int(0) }.first ?? 0
        return Int(value)
    }

    func events(policyID: UUID, limit: Int = 100) throws -> [AISecurityAuditEvent] {
        try db.query(
            """
            SELECT \(Self.columns)
            FROM ai_security_audit_event
            WHERE metadata LIKE ?
            ORDER BY timestamp DESC, rowid DESC
            LIMIT ?
            """,
            [.text("%\(policyID.uuidString)%"), .int(Int64(max(1, limit)))],
            map: Self.mapRow
        )
    }

    /// 按保留边界清理（只删除早于 date 的记录；不触碰任务/对话数据）
    @discardableResult
    func deleteEvents(before date: Date) throws -> Int {
        Int(try db.run(
            "DELETE FROM ai_security_audit_event WHERE timestamp < ?",
            [.real(date.timeIntervalSince1970)]
        ))
    }

    private static func whereClause(_ filter: AISecurityAuditFilter) -> (String, [SQLValue]) {
        var clauses: [String] = ["1 = 1"]
        var args: [SQLValue] = []

        if let from = filter.from {
            clauses.append("timestamp >= ?")
            args.append(.real(from.timeIntervalSince1970))
        }
        if let to = filter.to {
            clauses.append("timestamp <= ?")
            args.append(.real(to.timeIntervalSince1970))
        }
        if let target = filter.targetConfigID {
            clauses.append("targetConfigID = ?")
            args.append(.text(target.uuidString))
        }
        if let conversation = filter.conversationID {
            clauses.append("conversationID = ?")
            args.append(.text(conversation.uuidString))
        }
        if let task = filter.taskID {
            clauses.append("taskID = ?")
            args.append(.text(task.uuidString))
        }
        if !filter.types.isEmpty {
            let sorted = filter.types.map(\.rawValue).sorted()
            clauses.append("eventType IN (\(placeholders(sorted.count)))")
            args.append(contentsOf: sorted.map { SQLValue.text($0) })
        }
        if !filter.riskLevels.isEmpty {
            let sorted = filter.riskLevels.sorted()
            clauses.append("riskLevel IN (\(placeholders(sorted.count)))")
            args.append(contentsOf: sorted.map { SQLValue.text($0) })
        }
        if !filter.decisions.isEmpty {
            var parts: [String] = []
            if filter.decisions.contains("allow") {
                parts.append("policyDecision = 'allow'")
            }
            if filter.decisions.contains("approval") {
                parts.append("(policyDecision LIKE 'requires%' OR approvalStatus IN ('pending', 'approved'))")
            }
            if filter.decisions.contains("deny") {
                parts.append("(policyDecision = 'deny' OR result IN ('blocked', 'rejected') OR approvalStatus = 'rejected')")
            }
            if !parts.isEmpty {
                clauses.append("(" + parts.joined(separator: " OR ") + ")")
            }
        }
        let keyword = filter.keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keyword.isEmpty {
            clauses.append("""
                (reason LIKE ? ESCAPE '\\' OR metadata LIKE ? ESCAPE '\\'
                 OR operationCategory LIKE ? ESCAPE '\\' OR result LIKE ? ESCAPE '\\'
                 OR policyDecision LIKE ? ESCAPE '\\')
                """)
            let escaped = keyword
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "%", with: "\\%")
                .replacingOccurrences(of: "_", with: "\\_")
            let pattern = "%\(escaped)%"
            args.append(contentsOf: Array(repeating: SQLValue.text(pattern), count: 5))
        }
        return (clauses.joined(separator: " AND "), args)
    }

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ", ")
    }

    private static func mapRow(_ row: SQLRow) -> AISecurityAuditEvent {
        AISecurityAuditEvent(
            id: UUID(uuidString: row.text(0)) ?? UUID(),
            type: AISecurityAuditEventType(rawValue: row.text(1)) ?? .policyHit,
            timestamp: Date(timeIntervalSince1970: row.double(2)),
            conversationID: UUID(uuidString: row.text(3)),
            taskID: UUID(uuidString: row.text(4)),
            taskStepID: UUID(uuidString: row.text(5)),
            targetConfigID: UUID(uuidString: row.text(6)),
            runtimeSessionID: UUID(uuidString: row.text(7)),
            connectionInstanceID: UUID(uuidString: row.text(8)),
            approvalMode: AIApprovalMode(rawValue: row.text(9)),
            operationCategory: row.text(10),
            riskLevel: row.text(11),
            policyDecision: row.text(12),
            approvalStatus: row.text(13),
            result: row.text(14),
            reason: row.text(15),
            metadata: row.text(16)
        )
    }
}

/// 全局审计入口：聊天执行链与运维执行链共用，写入失败不影响业务。
@MainActor
final class AISecurityAuditLog: ObservableObject {

    static let shared = AISecurityAuditLog()

    /// 测试可注入独立数据库；生产懒加载 AppDatabase.shared()
    var repository: AISecurityAuditRepository? {
        didSet { didAttemptResolve = repository != nil }
    }

    /// 测试可注入补写队列；生产使用全局 JSONL 队列
    var spool: AISecurityAuditSpool? = AISecurityAuditSpool.shared

    /// 最近一次写入失败（不包含事件内容；UI 在审计页如实提示）
    @Published private(set) var lastWriteFailure: String?
    @Published private(set) var writeFailureCount: Int = 0
    /// 尚未补写的关键事件数量
    @Published private(set) var pendingSpoolCount: Int = 0

    private var didAttemptResolve = false
    private var isFlushing = false

    private init() {}

    /// 审计页/测试访问同一仓储（只读查询与受控清理）
    var sharedRepository: AISecurityAuditRepository? {
        resolveRepository()
    }

    /// 普通事件：写入失败转入补写队列，不阻断业务
    func record(_ event: AISecurityAuditEvent) {
        if event.type.isCritical {
            _ = recordCritical(event)
            return
        }
        if !writeOnce(event) {
            spool?.append(event)
            updatePendingCount()
            noteFailure("审计事件写入失败（type=\(event.type.rawValue)），已进入补写队列")
        }
    }

    /// 关键事件：重试后仍失败则进入补写队列并返回 false。
    /// 调用方（审批决议、策略变更、执行前门禁）必须据此阻断或回滚。
    @discardableResult
    func recordCritical(_ event: AISecurityAuditEvent) -> Bool {
        for attempt in 0..<3 {
            if writeOnce(event) {
                flushSpool()
                return true
            }
            if attempt < 2 { Thread.sleep(forTimeInterval: 0.01) }
        }
        spool?.append(event)
        updatePendingCount()
        noteFailure("关键审计事件写入失败（type=\(event.type.rawValue)），已进入补写队列")
        return false
    }

    /// 回灌补写队列；可在启动时与关键写入成功后调用
    func flushSpool() {
        guard !isFlushing, let spool else { return }
        let pending = spool.loadAll()
        guard !pending.isEmpty else {
            updatePendingCount()
            return
        }
        isFlushing = true
        defer { isFlushing = false }
        var remaining: [AISecurityAuditEvent] = []
        for event in pending {
            if !writeOnce(event) { remaining.append(event) }
        }
        spool.rewrite(remaining)
        updatePendingCount()
        if !remaining.isEmpty {
            noteFailure("审计补写仍有 \(remaining.count) 条未写入")
        }
    }

    private func writeOnce(_ event: AISecurityAuditEvent) -> Bool {
        guard let repository = resolveRepository() else { return false }
        do {
            try repository.insert(event)
            return true
        } catch {
            return false
        }
    }

    private func updatePendingCount() {
        pendingSpoolCount = spool?.count ?? 0
    }

    private func noteFailure(_ message: String) {
        lastWriteFailure = message
        writeFailureCount += 1
        NSLog("TermFlow: %@", message)
    }

    func record(type: AISecurityAuditEventType,
                conversationID: UUID? = nil,
                taskID: UUID? = nil,
                taskStepID: UUID? = nil,
                targetConfigID: UUID? = nil,
                runtimeSessionID: UUID? = nil,
                connectionInstanceID: UUID? = nil,
                approvalMode: AIApprovalMode? = nil,
                operationCategory: String = "",
                riskLevel: String = "",
                policyDecision: String = "",
                approvalStatus: String = "",
                result: String = "",
                reason: String = "",
                metadata: String = "") {
        record(AISecurityAuditEvent(
            type: type,
            conversationID: conversationID,
            taskID: taskID,
            taskStepID: taskStepID,
            targetConfigID: targetConfigID,
            runtimeSessionID: runtimeSessionID,
            connectionInstanceID: connectionInstanceID,
            approvalMode: approvalMode,
            operationCategory: operationCategory,
            riskLevel: riskLevel,
            policyDecision: policyDecision,
            approvalStatus: approvalStatus,
            result: result,
            reason: reason,
            metadata: metadata
        ))
    }

    private func resolveRepository() -> AISecurityAuditRepository? {
        if let repository { return repository }
        guard !didAttemptResolve else { return nil }
        didAttemptResolve = true
        guard let db = try? AppDatabase.shared() else { return nil }
        let repo = AISecurityAuditRepository(database: db)
        repository = repo
        return repo
    }
}
