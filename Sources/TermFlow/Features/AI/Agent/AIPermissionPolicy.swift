import Foundation

// MARK: - 权限策略引擎（Phase 7A）
//
// 唯一的权限判定入口：执行网关在真正下发命令前必须调用 `AIPermissionPolicy.decide`。
// 判定只依赖「当前对话的访问模式」与「操作分类结果」，不接受模型提供的任何权限声明。
// 模型无法通过更换工具名、重试或切换 Provider 绕过这里的检查。

enum AIApprovalLevel: String, Codable, Equatable, Sendable {
    /// 无需批准（只读或完全访问下的普通变更）
    case none
    /// 逐个变更操作批准（手动批准模式）
    case standard
    /// 高风险/不可逆操作单独确认
    case highRisk
    /// 权限提升（sudo/root）单独授权
    case sudo

    var label: String {
        switch self {
        case .none: return "无需批准"
        case .standard: return "逐条批准"
        case .highRisk: return "高风险确认"
        case .sudo: return "权限提升授权"
        }
    }
}

struct AIPolicyDenial: Equatable, Sendable {
    /// 稳定的机器码，便于测试与审计（不进入模型可见文案）
    let code: String
    let message: String
}

enum AIPolicyDecision: Equatable, Sendable {
    case allow
    case requiresApproval(AIApprovalLevel)
    case deny(AIPolicyDenial)

    var isAllowed: Bool {
        if case .allow = self { return true }
        return false
    }

    var approvalLevel: AIApprovalLevel? {
        if case .requiresApproval(let level) = self { return level }
        return nil
    }
}

enum AIPermissionPolicy {

    /// 依据访问模式与操作分类给出判定。
    /// - 只读：任何变更（含未知、sudo、破坏性）一律拒绝；
    /// - 普通批准：变更逐条批准；高风险单独确认；sudo 单独授权；
    /// - 完全访问：普通变更自主执行；高风险、破坏性、未知、sudo 仍需确认。
    ///
    /// `securityPolicy` 是用户自定义策略的求值结果（Phase 9C）：
    /// 只能收紧权限（拒绝/要求审批），不能放宽模式判定与系统强制边界。
    static func decide(mode: AIApprovalMode,
                       operation: AIOperation,
                       securityPolicy: AISecurityPolicyEvaluation = .none) -> AIPolicyDecision {
        let base = decideBase(mode: mode, operation: operation)
        // 系统强制拒绝优先，用户允许规则无法覆盖
        if case .deny = base { return base }
        switch securityPolicy.action {
        case .deny:
            let names = securityPolicy.matchedNames.prefix(3).joined(separator: "、")
            return .deny(AIPolicyDenial(
                code: "user_policy_deny",
                message: names.isEmpty
                    ? "该操作被本地安全策略拒绝"
                    : "该操作被本地安全策略拒绝（策略：\(names)）"
            ))
        case .approval:
            if case .allow = base {
                return .requiresApproval(.standard)
            }
            return base
        case .allow, .none:
            // allow 只表示「不额外收紧」，不产生自主执行授权
            return base
        }
    }

    private static func decideBase(mode: AIApprovalMode, operation: AIOperation) -> AIPolicyDecision {
        switch operation.kind {
        case .readOnly:
            return .allow

        case .privilegeEscalation:
            guard mode.allowsMutatingOperations else {
                return .deny(AIPolicyDenial(
                    code: "read_only_privilege_escalation",
                    message: "只读模式不允许权限提升操作"
                ))
            }
            if !operation.isPrivileged {
                // 分类为权限提升但未检测到 sudo 命令：保守要求高风险确认
                return .requiresApproval(.highRisk)
            }
            return .requiresApproval(.sudo)

        case .destructive:
            guard mode.allowsMutatingOperations else {
                return .deny(AIPolicyDenial(
                    code: "read_only_destructive",
                    message: "只读模式不允许删除、磁盘、账户或网络策略等破坏性操作"
                ))
            }
            return .requiresApproval(.highRisk)

        case .unknown:
            guard mode.allowsMutatingOperations else {
                return .deny(AIPolicyDenial(
                    code: "read_only_unknown",
                    message: "只读模式只允许可确认的只读命令；该操作无法静态确认"
                ))
            }
            return .requiresApproval(.highRisk)

        case .fileWrite, .packageChange, .serviceChange, .deployment:
            guard mode.allowsMutatingOperations else {
                return .deny(AIPolicyDenial(
                    code: "read_only_mutation",
                    message: "只读模式仅允许分析与只读查询，禁止修改服务器"
                ))
            }
            if operation.risk >= .high {
                // 高风险（含高风险部署）在任何模式下都必须单独确认：
                // 完全访问只放宽「普通风险」的自主执行，不放宽高风险操作。
                return .requiresApproval(.highRisk)
            }
            if mode.allowsAutonomousMutatingOperations {
                return .allow
            }
            return .requiresApproval(.standard)
        }
    }

    /// 工具声明的固定风险（非命令类工具，如写文件/装包/服务操作）。
    /// 网关用它与命令分析结果取更高风险，避免工具声明被低估。
    static func combinedOperation(declared: AIOperation,
                                  commandAnalysis: AIOperation?) -> AIOperation {
        guard let commandAnalysis else { return declared }
        if commandAnalysis.kind == .readOnly { return declared }
        let risk = max(declared.risk, commandAnalysis.risk)
        let kind = commandAnalysis.kind == .unknown ? declared.kind : commandAnalysis.kind
        return AIOperation(
            kind: kind,
            risk: risk,
            summary: commandAnalysis.summary.isEmpty ? declared.summary : commandAnalysis.summary,
            isPrivileged: declared.isPrivileged || commandAnalysis.isPrivileged
        )
    }
}
