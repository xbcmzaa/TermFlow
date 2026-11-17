import Foundation
import CryptoKit

// MARK: - AI 安全策略（Phase 9C）
//
// 用户可配置的策略只做三件事：收紧权限（deny）、要求审批（approval）、或保持模式原有判定（allow）。
// - allow 不是「自主执行」授权：不会放宽只读模式的拒绝，也不会取消高风险强制审批；
// - 所有系统级强制边界（敏感文件、破坏性操作、sudo、高风险）仍在 AIPermissionPolicy 中先行判定；
// - 规则在 AIExecutionGateway 每次执行前读取，聊天通道与 Phase 8 后台自动化共用同一入口。

enum AISecurityPolicyScope: String, Codable, CaseIterable, Identifiable, Sendable {
    case global
    case group
    case server

    var id: String { rawValue }

    var label: String {
        switch self {
        case .global: return "全局"
        case .group: return "服务器分组"
        case .server: return "单台服务器"
        }
    }
}

enum AISecurityPolicyAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case allow
    case approval
    case deny

    var id: String { rawValue }

    var label: String {
        switch self {
        case .allow: return "允许"
        case .approval: return "需要审批"
        case .deny: return "拒绝"
        }
    }

    var systemImage: String {
        switch self {
        case .allow: return "checkmark.circle"
        case .approval: return "hand.raised"
        case .deny: return "nosign"
        }
    }

    /// 安全强度（用于冲突解释：deny > approval > allow）
    var strength: Int {
        switch self {
        case .allow: return 0
        case .approval: return 1
        case .deny: return 2
        }
    }
}

enum AISecurityPolicyCategory: String, Codable, CaseIterable, Identifiable, Sendable {
    case command
    case fileRead
    case fileWrite
    case package
    case service
    case deployment
    case systemConfig
    case privilege
    case highRisk
    case unknown

    var id: String { rawValue }

    var label: String {
        switch self {
        case .command: return "命令执行"
        case .fileRead: return "文件读取"
        case .fileWrite: return "文件写入"
        case .package: return "软件包管理"
        case .service: return "服务管理"
        case .deployment: return "部署操作"
        case .systemConfig: return "系统配置"
        case .privilege: return "权限提升"
        case .highRisk: return "高风险操作"
        case .unknown: return "未识别操作"
        }
    }

    /// 当前网关确实能执行的类别。未列出的类别（如网络访问、文件删除）不提供可保存配置。
    static var enforceable: [AISecurityPolicyCategory] {
        allCases
    }
}

enum AISecurityPolicyMatchKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case any
    case commandRegex
    case pathPrefix

    var id: String { rawValue }

    var label: String {
        switch self {
        case .any: return "类别内全部操作"
        case .commandRegex: return "命令正则匹配"
        case .pathPrefix: return "路径前缀匹配"
        }
    }
}

struct AISecurityPolicy: Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var enabled: Bool
    var scope: AISecurityPolicyScope
    /// 全局为空；分组为分组名；单机为稳定的 SessionConfig.id
    var scopeValue: String
    var category: AISecurityPolicyCategory
    var action: AISecurityPolicyAction
    var matchKind: AISecurityPolicyMatchKind
    var matchValue: String
    let createdAt: Date
    var updatedAt: Date

    init(id: UUID = UUID(),
         name: String,
         enabled: Bool = true,
         scope: AISecurityPolicyScope,
         scopeValue: String = "",
         category: AISecurityPolicyCategory,
         action: AISecurityPolicyAction,
         matchKind: AISecurityPolicyMatchKind = .any,
         matchValue: String = "",
         createdAt: Date = Date(),
         updatedAt: Date = Date()) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.scope = scope
        self.scopeValue = scopeValue
        self.category = category
        self.action = action
        self.matchKind = matchKind
        self.matchValue = matchValue
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    var isRegexValid: Bool {
        guard matchKind == .commandRegex else { return true }
        return AIPatternSafety.isSafe(matchValue)
    }

    var isConfigurationValid: Bool {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if scope != .global, scopeValue.isEmpty { return false }
        if matchKind != .any, matchValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        return isRegexValid
    }

    /// 策略摘要（审计与冲突提示使用；不含命令内容与凭据）
    var summary: String {
        var parts = [scope.label]
        if scope != .global { parts.append(scopeValue) }
        parts.append(category.label)
        parts.append(action.label)
        if matchKind != .any {
            parts.append("\(matchKind.label):\(matchValue)")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - 执行上下文与判定

struct AISecurityPolicyContext: Equatable, Sendable {
    let toolName: String
    /// 实际执行命令（只在内存中使用；只用于匹配，不落库）
    let commandText: String
    let targetConfigID: UUID
    /// 稳定分组 ID（策略作用范围绑定此值）
    let targetGroupID: String
    /// 分组显示名（只用于审计展示）
    let targetGroupName: String
    let path: String?
    /// 远端解析后的真实路径（readlink -f）；无法解析时 nil
    let resolvedPath: String?
    /// 路径无法可靠确认（相对路径、越界、远端解析失败）
    let pathUncertain: Bool
    let kind: AIOperationKind
    let risk: AIRiskLevel
    let isPrivileged: Bool
}

struct AISecurityPolicyEvaluation: Equatable, Sendable {
    enum Action: String, Sendable {
        case none
        case allow
        case approval
        case deny
    }

    let action: Action
    let matchedPolicyIDs: [UUID]
    let matchedNames: [String]
    /// 命中的适用规则内容指纹；策略变化会导致审批摘要失效
    let fingerprint: String

    static let none = AISecurityPolicyEvaluation(action: .none,
                                                 matchedPolicyIDs: [],
                                                 matchedNames: [],
                                                 fingerprint: "none")
}

enum AISecurityPolicyEvaluator {

    /// 固定优先级：系统强制边界（在 AIPermissionPolicy 内先行）> 拒绝 > 需要审批 > 允许。
    static func evaluate(context: AISecurityPolicyContext,
                         policies: [AISecurityPolicy]) -> AISecurityPolicyEvaluation {
        let categories = categories(for: context)
        var matched: [AISecurityPolicy] = []
        for policy in policies where policy.enabled && policy.isConfigurationValid {
            guard isScopeApplicable(policy, context: context) else { continue }
            guard categories.contains(policy.category) else { continue }
            guard isMatchApplicable(policy, context: context) else { continue }
            matched.append(policy)
        }
        guard !matched.isEmpty else { return .none }

        let strongest = matched.map(\.action.strength).max() ?? 0
        let action: AISecurityPolicyEvaluation.Action
        if strongest >= AISecurityPolicyAction.deny.strength {
            action = .deny
        } else if strongest >= AISecurityPolicyAction.approval.strength {
            action = .approval
        } else {
            action = .allow
        }
        let sorted = matched.sorted { $0.id.uuidString < $1.id.uuidString }
        return AISecurityPolicyEvaluation(
            action: action,
            matchedPolicyIDs: sorted.map(\.id),
            matchedNames: sorted.map(\.name),
            fingerprint: fingerprint(sorted)
        )
    }

    /// 是否需要远端路径解析（存在与本次操作类别/作用范围匹配的路径规则时）
    static func hasApplicablePathPolicy(context: AISecurityPolicyContext,
                                        policies: [AISecurityPolicy]) -> Bool {
        let cats = categories(for: context)
        return policies.contains {
            $0.enabled && $0.matchKind == .pathPrefix && cats.contains($0.category)
                && isScopeApplicable($0, context: context)
        }
    }

    /// 操作所属的策略类别集合
    static func categories(for context: AISecurityPolicyContext) -> Set<AISecurityPolicyCategory> {
        var result: Set<AISecurityPolicyCategory> = []
        let fileTools: Set<String> = [
            "read_remote_file", "list_remote_directory", "inspect_config",
            "compare_remote_file", "create_remote_file", "update_remote_file",
            "backup_remote_file"
        ]
        if !context.commandText.isEmpty, !fileTools.contains(context.toolName) {
            result.insert(.command)
        }
        switch context.kind {
        case .readOnly:
            break
        case .fileWrite:
            result.insert(.fileWrite)
        case .packageChange:
            result.insert(.package)
        case .serviceChange:
            result.insert(.service)
        case .deployment:
            result.insert(.deployment)
        case .destructive:
            result.insert(.highRisk)
        case .privilegeEscalation:
            result.insert(.privilege)
        case .unknown:
            result.insert(.unknown)
        }
        switch context.toolName {
        case "read_remote_file", "list_remote_directory", "inspect_config", "compare_remote_file":
            result.insert(.fileRead)
        case "create_remote_file", "update_remote_file", "backup_remote_file":
            result.insert(.fileWrite)
        case "install_package", "remove_package":
            result.insert(.package)
        case "start_service", "stop_service", "restart_service",
             "enable_service", "disable_service":
            result.insert(.service)
        default:
            break
        }
        if context.risk >= .high { result.insert(.highRisk) }
        if context.isPrivileged { result.insert(.privilege) }
        if let path = context.path, isSensitiveSystemPath(path) {
            result.insert(.systemConfig)
        }
        if context.kind == .destructive, context.path == nil {
            result.insert(.systemConfig)
        }
        return result
    }

    private static func isScopeApplicable(_ policy: AISecurityPolicy,
                                          context: AISecurityPolicyContext) -> Bool {
        switch policy.scope {
        case .global:
            return true
        case .group:
            // 只按稳定 groupID 匹配；分组已删除/重建时旧 ID 不会命中新分组
            guard !context.targetGroupID.isEmpty else { return false }
            return policy.scopeValue == context.targetGroupID
        case .server:
            return policy.scopeValue == context.targetConfigID.uuidString
        }
    }

    private static func isMatchApplicable(_ policy: AISecurityPolicy,
                                          context: AISecurityPolicyContext) -> Bool {
        switch policy.matchKind {
        case .any:
            return true
        case .commandRegex:
            guard !context.commandText.isEmpty,
                  AIPatternSafety.isSafe(policy.matchValue),
                  let regex = try? NSRegularExpression(pattern: policy.matchValue) else {
                return false
            }
            let input = AIPatternSafety.truncatedForMatching(context.commandText)
            let range = NSRange(input.startIndex..<input.endIndex, in: input)
            return regex.firstMatch(in: input, options: [], range: range) != nil
        case .pathPrefix:
            let prefix = normalizePath(policy.matchValue)
            guard !prefix.isEmpty else { return false }
            let candidates = [context.path, context.resolvedPath]
                .compactMap { $0.map(normalizePath) }
            let matched = candidates.contains { path in
                path == prefix || path.hasPrefix(prefix.hasSuffix("/") ? prefix : prefix + "/")
            }
            if matched { return true }
            // 无法确认真实路径时：拒绝/审批规则保守命中，允许规则不命中，
            // 避免相对路径、越界路径或符号链接解析失败绕过 deny。
            if context.pathUncertain, policy.action != .allow { return true }
            return false
        }
    }

    /// 与执行网关使用同一套词法规范化（重复分隔符、"."、".."），
    /// 防止 `/etc/../etc/passwd` 之类的写法绕过路径前缀规则。
    private static func normalizePath(_ value: String) -> String {
        AISecurePath.normalize(value).canonical
    }

    private static func isSensitiveSystemPath(_ path: String) -> Bool {
        let lower = path.lowercased()
        let prefixes = ["/etc/", "/boot/", "/usr/lib/systemd/", "/lib/systemd/",
                        "/root/.ssh/", "/etc/ssh/"]
        return prefixes.contains { lower.hasPrefix($0) || lower.contains($0) }
    }

    private static func fingerprint(_ policies: [AISecurityPolicy]) -> String {
        let payload = policies.map {
            "\($0.id.uuidString)|\($0.updatedAt.timeIntervalSince1970)|\($0.action.rawValue)"
        }.joined(separator: "\u{1F}")
        let digest = SHA256.hash(data: Data(payload.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(16))
    }
}

// MARK: - 仓储（schema v18）

@MainActor
final class AISecurityPolicyRepository {

    private let db: SQLiteDatabase

    init(database: SQLiteDatabase) {
        self.db = database
    }

    func loadAll() throws -> [AISecurityPolicy] {
        try db.query(
            """
            SELECT id, name, enabled, scopeType, scopeValue, category, action,
                   matchKind, matchValue, createdAt, updatedAt
            FROM ai_security_policy
            ORDER BY createdAt ASC, rowid ASC
            """,
            map: Self.mapRow
        )
    }

    func insert(_ policy: AISecurityPolicy) throws {
        try db.run(
            """
            INSERT INTO ai_security_policy(
                id, name, enabled, scopeType, scopeValue, category, action,
                matchKind, matchValue, createdAt, updatedAt
            ) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                .text(policy.id.uuidString),
                .text(policy.name),
                .int(policy.enabled ? 1 : 0),
                .text(policy.scope.rawValue),
                .text(policy.scopeValue),
                .text(policy.category.rawValue),
                .text(policy.action.rawValue),
                .text(policy.matchKind.rawValue),
                .text(policy.matchValue),
                .real(policy.createdAt.timeIntervalSince1970),
                .real(policy.updatedAt.timeIntervalSince1970)
            ]
        )
    }

    func update(_ policy: AISecurityPolicy) throws {
        try db.run(
            """
            UPDATE ai_security_policy
            SET name = ?, enabled = ?, scopeType = ?, scopeValue = ?, category = ?,
                action = ?, matchKind = ?, matchValue = ?, updatedAt = ?
            WHERE id = ?
            """,
            [
                .text(policy.name),
                .int(policy.enabled ? 1 : 0),
                .text(policy.scope.rawValue),
                .text(policy.scopeValue),
                .text(policy.category.rawValue),
                .text(policy.action.rawValue),
                .text(policy.matchKind.rawValue),
                .text(policy.matchValue),
                .real(policy.updatedAt.timeIntervalSince1970),
                .text(policy.id.uuidString)
            ]
        )
    }

    func delete(id: UUID) throws {
        try db.run("DELETE FROM ai_security_policy WHERE id = ?", [.text(id.uuidString)])
    }

    private static func mapRow(_ row: SQLRow) -> AISecurityPolicy {
        AISecurityPolicy(
            id: UUID(uuidString: row.text(0)) ?? UUID(),
            name: row.text(1),
            enabled: row.int(2) != 0,
            scope: AISecurityPolicyScope(rawValue: row.text(3)) ?? .global,
            scopeValue: row.text(4),
            category: AISecurityPolicyCategory(rawValue: row.text(5)) ?? .command,
            action: AISecurityPolicyAction(rawValue: row.text(6)) ?? .deny,
            matchKind: AISecurityPolicyMatchKind(rawValue: row.text(7)) ?? .any,
            matchValue: row.text(8),
            createdAt: Date(timeIntervalSince1970: row.double(9)),
            updatedAt: Date(timeIntervalSince1970: row.double(10))
        )
    }
}

// MARK: - 全局策略库

@MainActor
final class AISecurityPolicyStore: ObservableObject {

    static let shared: AISecurityPolicyStore = {
        let store = AISecurityPolicyStore()
        if let db = try? AppDatabase.shared() {
            store.configure(repository: AISecurityPolicyRepository(database: db))
        } else {
            store.loadFailure = "策略数据库不可用"
        }
        return store
    }()

    @Published private(set) var policies: [AISecurityPolicy] = []
    @Published private(set) var loadFailure: String?

    private var repository: AISecurityPolicyRepository?
    private var didAttemptResolve = false
    /// 测试可注入审计接收器；nil 时写入全局安全审计
    var auditSink: ((AISecurityAuditEvent) -> Void)?

    init() {}

    func configure(repository: AISecurityPolicyRepository?) {
        self.repository = repository
        didAttemptResolve = true
        reload()
    }

    func reload() {
        guard let repository = resolveRepository() else {
            loadFailure = "策略数据库不可用"
            return
        }
        do {
            policies = try repository.loadAll()
            loadFailure = nil
        } catch {
            loadFailure = "读取安全策略失败"
            policies = []
        }
    }

    /// 当前策略快照（执行网关直接读取）
    var snapshot: [AISecurityPolicy] { policies }

    // MARK: 编辑（每次变更写审计；危险降级由 UI 二次确认）

    @discardableResult
    func add(_ policy: AISecurityPolicy) -> Bool {
        guard policy.isConfigurationValid, let repository = resolveRepository() else { return false }
        do {
            try repository.insert(policy)
        } catch {
            loadFailure = "保存安全策略失败"
            return false
        }
        policies.append(policy)
        let audited = recordAudit(type: .policyCreated,
                                  operationCategory: policy.category.rawValue,
                                  policyDecision: policy.action.rawValue,
                                  result: "created",
                                  metadata: "policy=\(policy.id.uuidString); scope=\(policy.scope.rawValue); \(policy.summary)")
        if !audited {
            // 关键审计不可写：回滚策略，避免出现「已生效但无审计」的配置
            try? repository.delete(id: policy.id)
            policies.removeAll { $0.id == policy.id }
            loadFailure = "安全审计不可用，策略未保存"
            return false
        }
        return true
    }

    @discardableResult
    func update(_ policy: AISecurityPolicy) -> Bool {
        guard policy.isConfigurationValid,
              let repository = resolveRepository(),
              let index = policies.firstIndex(where: { $0.id == policy.id }) else { return false }
        let before = policies[index]
        var updated = policy
        updated.updatedAt = Date()
        do {
            try repository.update(updated)
        } catch {
            loadFailure = "保存安全策略失败"
            return false
        }
        policies[index] = updated
        let audited = recordAudit(type: .policyUpdated,
                                  operationCategory: updated.category.rawValue,
                                  policyDecision: updated.action.rawValue,
                                  result: "updated",
                                  metadata: "policy=\(updated.id.uuidString); before=\(before.summary); after=\(updated.summary)")
        if !audited {
            try? repository.update(before)
            policies[index] = before
            loadFailure = "安全审计不可用，策略修改未保存"
            return false
        }
        return true
    }

    @discardableResult
    func setEnabled(_ enabled: Bool, id: UUID) -> Bool {
        guard let index = policies.firstIndex(where: { $0.id == id }) else { return false }
        let before = policies[index]
        var policy = policies[index]
        guard policy.enabled != enabled else { return true }
        policy.enabled = enabled
        policy.updatedAt = Date()
        guard let repository = resolveRepository() else { return false }
        do {
            try repository.update(policy)
        } catch {
            loadFailure = "保存安全策略失败"
            return false
        }
        policies[index] = policy
        let audited = recordAudit(type: enabled ? .policyEnabled : .policyDisabled,
                                  operationCategory: policy.category.rawValue,
                                  policyDecision: policy.action.rawValue,
                                  result: enabled ? "enabled" : "disabled",
                                  metadata: "policy=\(policy.id.uuidString); scope=\(policy.scope.rawValue)")
        if !audited {
            try? repository.update(before)
            policies[index] = before
            loadFailure = "安全审计不可用，策略状态未修改"
            return false
        }
        return true
    }

    @discardableResult
    func remove(id: UUID) -> Bool {
        guard let index = policies.firstIndex(where: { $0.id == id }) else { return false }
        let policy = policies[index]
        guard let repository = resolveRepository() else { return false }
        do {
            try repository.delete(id: id)
        } catch {
            loadFailure = "删除安全策略失败"
            return false
        }
        policies.remove(at: index)
        let audited = recordAudit(type: .policyDeleted,
                                  operationCategory: policy.category.rawValue,
                                  policyDecision: policy.action.rawValue,
                                  result: "deleted",
                                  metadata: "policy=\(policy.id.uuidString); \(policy.summary)")
        if !audited {
            // 关键审计不可写：恢复策略，避免出现「已删除但无审计」的配置变化
            try? repository.insert(policy)
            policies.insert(policy, at: min(index, policies.count))
            loadFailure = "安全审计不可用，策略未删除"
            return false
        }
        return true
    }

    /// 执行网关使用：对一次操作求值（无匹配时返回 .none）
    func evaluate(_ context: AISecurityPolicyContext) -> AISecurityPolicyEvaluation {
        AISecurityPolicyEvaluator.evaluate(context: context, policies: policies)
    }

    /// 测试用：直接替换内存策略，不写数据库
    func replacePoliciesForTesting(_ list: [AISecurityPolicy]) {
        didAttemptResolve = true
        repository = nil
        policies = list
        loadFailure = nil
    }

    private func resolveRepository() -> AISecurityPolicyRepository? {
        if let repository { return repository }
        guard !didAttemptResolve else { return nil }
        didAttemptResolve = true
        guard let db = try? AppDatabase.shared() else { return nil }
        let repo = AISecurityPolicyRepository(database: db)
        repository = repo
        return repo
    }

    /// 返回审计是否已可靠落库；关键策略变更失败时调用方必须回滚。
    @discardableResult
    private func recordAudit(type: AISecurityAuditEventType,
                             operationCategory: String,
                             policyDecision: String,
                             result: String,
                             metadata: String) -> Bool {
        let event = AISecurityAuditEvent(type: type,
                                         operationCategory: operationCategory,
                                         policyDecision: policyDecision,
                                         result: result,
                                         metadata: metadata)
        if let auditSink {
            auditSink(event)
            return true
        }
        return AISecurityAuditLog.shared.recordCritical(event)
    }
}
