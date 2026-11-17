import Foundation

// MARK: - AI 执行网关（Phase 7A/7B）
//
// 所有服务器操作必须经过这里：
// 1. 校验目标服务器绑定仍有效（身份绑定 + 连接实例 + epoch）；
// 2. 由权限策略引擎判定允许/需审批/拒绝（模型无法绕过）；
// 3. 需要审批时等待用户对「具体内容」的批准，并单次消费授权；
// 4. 执行前再次校验绑定（防止组装/审批期间目标变化）；
// 5. 通过独立 SSH exec 通道执行，限制超时与输出。

struct AIExecutionBindingSnapshot: Equatable, Sendable {
    let conversationID: UUID
    let targetConfigID: UUID
    let runtimeSessionID: UUID
    let connectionInstanceID: UUID
    let serverName: String
    let host: String
}

@MainActor
protocol AIExecutionBindingValidating: AnyObject {
    /// 目标绑定是否仍可执行（首次预览已确认、连接实例未变化、无身份冲突）。
    func isExecutionReady(_ binding: AIExecutionBindingSnapshot) -> Bool
    /// 绑定失效时取消该对话的任务与生成
    func executionBindingLost(conversationID: UUID)
}

struct AIExecutionOutcome: Sendable, Equatable {
    enum Status: Sendable, Equatable {
        case executed(AIExecResult)
        case notExecuted(reason: String, denied: Bool, cancelled: Bool)
    }

    let status: Status
    let operation: AIOperation
    let approvalState: AIApprovalState
    let approvalDigest: String?
    let approvalAt: Date?
    let approvalNote: String
    /// 远端进程状态；只有确认收到完整退出标记才可能为 confirmedExited。
    /// 未进入执行（拒绝/审批失败/绑定失效）时保持 nil。
    var remoteState: AIRemoteProcessState? = nil

    var result: AIExecResult? {
        if case .executed(let value) = status { return value }
        return nil
    }

    var errorText: String? {
        if case .notExecuted(let reason, _, _) = status { return reason }
        return nil
    }
}

@MainActor
final class AIExecutionGateway {

    private let transport: any AIExecutionTransport
    private let approvals: AIApprovalManager
    weak var bindingValidator: (any AIExecutionBindingValidating)?
    /// 测试可注入策略求值器；nil 时读取全局策略库
    var securityPolicyEvaluator: ((AISecurityPolicyContext) -> AISecurityPolicyEvaluation)?
    /// 命令即将下发到远端时通知协调器：
    /// 用于中断/取消时把步骤标记为「远端状态未知」，避免误报为未执行或成功。
    var onWillExecute: ((_ conversationID: UUID, _ stepID: UUID) -> Void)?

    init(transport: any AIExecutionTransport = SSHExecTransport(),
         approvals: AIApprovalManager = AIApprovalManager()) {
        self.transport = transport
        self.approvals = approvals
    }

    var approvalManager: AIApprovalManager { approvals }

    func execute(plan: AIToolCommandPlan,
                 task: AITask,
                 step: AITaskStep,
                 mode: AIApprovalMode,
                 target: AIExecutionTarget,
                 binding: AIExecutionBindingSnapshot) async -> AIExecutionOutcome {
        let operation = plan.declaredOperation

        // 1. 执行前绑定校验（身份/连接实例）
        guard bindingValidator?.isExecutionReady(binding) == true else {
            AISecurityAuditLog.shared.record(
                type: .serverIdentityCheckFailed,
                conversationID: task.conversationID,
                taskID: task.id,
                taskStepID: step.id,
                targetConfigID: target.configID,
                runtimeSessionID: binding.runtimeSessionID,
                connectionInstanceID: target.connectionInstanceID,
                approvalMode: mode,
                operationCategory: operation.kind.rawValue,
                riskLevel: operation.risk.rawValue,
                policyDecision: "deny",
                result: "blocked",
                reason: "binding_invalid_before_execution"
            )
            return AIExecutionOutcome(
                status: .notExecuted(reason: "服务器上下文已失效（身份或连接实例变化），已阻止执行",
                                     denied: true, cancelled: false),
                operation: operation,
                approvalState: .notRequired,
                approvalDigest: nil,
                approvalAt: nil,
                approvalNote: ""
            )
        }

        // 2. 用户安全策略 + 权限策略（所有执行入口共用同一判定）
        let normalizedPath = plan.targetPath.map(AISecurePath.normalize)
        let baseContext = AISecurityPolicyContext(
            toolName: plan.toolName,
            commandText: plan.command,
            targetConfigID: target.configID,
            targetGroupID: target.config.groupID,
            targetGroupName: target.config.group,
            path: normalizedPath?.canonical,
            resolvedPath: nil,
            pathUncertain: normalizedPath.map { !$0.isLexicallyCertain } ?? false,
            kind: operation.kind,
            risk: operation.risk,
            isPrivileged: operation.isPrivileged
        )
        // 存在适用的路径前缀策略时，在执行/审批前通过同一目标连接做一次只读真实路径解析。
        // 解析失败或输出异常 → 标记不确定，路径拒绝/审批规则保守命中。
        var resolvedPath: String?
        var pathUncertain = baseContext.pathUncertain
        let activePolicies = securityPolicyEvaluator == nil
            ? AISecurityPolicyStore.shared.snapshot : []
        if let rawPath = plan.targetPath,
           !activePolicies.isEmpty,
           AISecurityPolicyEvaluator.hasApplicablePathPolicy(context: baseContext,
                                                             policies: activePolicies) {
            resolvedPath = await resolveRemotePath(rawPath, target: target)
            pathUncertain = resolvedPath == nil
        }
        let policyContext = AISecurityPolicyContext(
            toolName: plan.toolName,
            commandText: plan.command,
            targetConfigID: target.configID,
            targetGroupID: target.config.groupID,
            targetGroupName: target.config.group,
            path: normalizedPath?.canonical,
            resolvedPath: resolvedPath,
            pathUncertain: pathUncertain,
            kind: operation.kind,
            risk: operation.risk,
            isPrivileged: operation.isPrivileged
        )
        let policyEvaluation: AISecurityPolicyEvaluation
        if let evaluator = securityPolicyEvaluator {
            policyEvaluation = evaluator(policyContext)
        } else {
            let store = AISecurityPolicyStore.shared
            if let failure = store.loadFailure {
                // 策略存储不可用：明确阻止执行，不静默放行也不静默拒绝
                AISecurityAuditLog.shared.record(
                    type: .policyDenied,
                    conversationID: task.conversationID,
                    taskID: task.id,
                    taskStepID: step.id,
                    targetConfigID: target.configID,
                    approvalMode: mode,
                    operationCategory: operation.kind.rawValue,
                    riskLevel: operation.risk.rawValue,
                    policyDecision: "deny",
                    result: "blocked",
                    reason: "policy_store_unavailable"
                )
                return AIExecutionOutcome(
                    status: .notExecuted(reason: "安全策略存储不可用（\(failure)），已阻止执行",
                                         denied: true, cancelled: false),
                    operation: operation,
                    approvalState: .notRequired,
                    approvalDigest: nil,
                    approvalAt: nil,
                    approvalNote: "policy_store_unavailable"
                )
            }
            policyEvaluation = store.evaluate(policyContext)
        }
        let decision = AIPermissionPolicy.decide(mode: mode,
                                                 operation: operation,
                                                 securityPolicy: policyEvaluation)
        if plan.hiddenSecretCount > 0 {
            // 只记录「识别到并遮蔽了多少个参数」，不记录命令内容
            AISecurityAuditLog.shared.record(
                type: .commandSecretMasked,
                conversationID: task.conversationID,
                taskID: task.id,
                taskStepID: step.id,
                targetConfigID: target.configID,
                approvalMode: mode,
                operationCategory: operation.kind.rawValue,
                result: "masked",
                reason: "command_secret_redacted",
                metadata: "count=\(plan.hiddenSecretCount); tool=\(plan.toolName)"
            )
        }

        // 2.1 命令级权限统一由「安全策略」表达（全局/分组/服务器 + 命令正则），
        //     不再维护独立的本地命令规则引擎，避免两套规则语义不一致。
        switch decision {
        case .deny(let denial):
            AISecurityAuditLog.shared.record(
                type: .policyDenied,
                conversationID: task.conversationID,
                taskID: task.id,
                taskStepID: step.id,
                targetConfigID: target.configID,
                connectionInstanceID: target.connectionInstanceID,
                approvalMode: mode,
                operationCategory: operation.kind.rawValue,
                riskLevel: operation.risk.rawValue,
                policyDecision: "deny",
                result: "blocked",
                reason: denial.code,
                metadata: policyAuditMetadata(policyEvaluation)
            )
            return AIExecutionOutcome(
                status: .notExecuted(reason: denial.message, denied: true, cancelled: false),
                operation: operation,
                approvalState: .notRequired,
                approvalDigest: nil,
                approvalAt: nil,
                approvalNote: denial.code
            )

        case .requiresApproval(let level):
            // 审批摘要需要本地 HMAC 密钥；不可用时拒绝执行，不静默降级为普通摘要
            guard AIApprovalDigest.isKeyAvailable() else {
                AISecurityAuditLog.shared.record(
                    type: .approvalKeyUnavailable,
                    conversationID: task.conversationID,
                    taskID: task.id,
                    taskStepID: step.id,
                    targetConfigID: target.configID,
                    approvalMode: mode,
                    operationCategory: operation.kind.rawValue,
                    riskLevel: operation.risk.rawValue,
                    policyDecision: "deny",
                    result: "blocked",
                    reason: "approval_key_unavailable"
                )
                return AIExecutionOutcome(
                    status: .notExecuted(
                        reason: "审批完整性密钥不可用，已阻止执行；请检查本地凭据库后重试",
                        denied: true,
                        cancelled: false
                    ),
                    operation: operation,
                    approvalState: .notRequired,
                    approvalDigest: nil,
                    approvalAt: nil,
                    approvalNote: "approval_key_unavailable"
                )
            }
            if level == .sudo {
                AISecurityAuditLog.shared.record(
                    type: .sudoRequested,
                    conversationID: task.conversationID,
                    taskID: task.id,
                    taskStepID: step.id,
                    targetConfigID: target.configID,
                    connectionInstanceID: target.connectionInstanceID,
                    approvalMode: mode,
                    operationCategory: operation.kind.rawValue,
                    riskLevel: operation.risk.rawValue,
                    policyDecision: "requires_sudo_grant"
                )
            }
            if policyEvaluation.action == .approval {
                AISecurityAuditLog.shared.record(
                    type: .policyHit,
                    conversationID: task.conversationID,
                    taskID: task.id,
                    taskStepID: step.id,
                    targetConfigID: target.configID,
                    connectionInstanceID: target.connectionInstanceID,
                    approvalMode: mode,
                    operationCategory: operation.kind.rawValue,
                    riskLevel: operation.risk.rawValue,
                    policyDecision: "requires_approval",
                    result: "approval_required",
                    reason: "user_policy_approval",
                    metadata: policyAuditMetadata(policyEvaluation)
                )
            }
            let digest = AIApprovalDigest.make(
                toolName: plan.toolName,
                commandText: plan.command,
                targetConfigID: target.configID,
                connectionInstanceID: target.connectionInstanceID,
                taskID: task.id,
                stepID: step.id,
                contextFingerprint: policyEvaluation.fingerprint
            )
            let request = AIApprovalRequest(
                conversationID: task.conversationID,
                taskID: task.id,
                stepID: step.id,
                targetConfigID: target.configID,
                connectionInstanceID: target.connectionInstanceID,
                targetName: target.displayName,
                targetHost: target.config.host,
                toolName: plan.toolName,
                title: plan.title,
                commandText: plan.displayText,
                hiddenSecretCount: plan.hiddenSecretCount,
                purpose: plan.purpose,
                impact: plan.impact,
                operationKind: operation.kind,
                risk: operation.risk,
                level: level,
                digest: digest
            )
            let approvalDecision = await approvals.request(request)
            guard approvalDecision.isApproved else {
                return AIExecutionOutcome(
                    status: .notExecuted(
                        reason: approvalFailureText(approvalDecision),
                        denied: approvalDecision == .rejected
                            || approvalDecision == .auditUnavailable,
                        cancelled: approvalDecision == .cancelled
                            || approvalDecision == .expired
                    ),
                    operation: operation,
                    approvalState: approvalDecision == .rejected ? .rejected : .expired,
                    approvalDigest: digest,
                    approvalAt: nil,
                    approvalNote: approvalDecision.rawValue
                )
            }
            // 审批期间安全策略可能变化：重新求值，指纹不一致则旧审批失效
            let currentEvaluation: AISecurityPolicyEvaluation
            if let evaluator = securityPolicyEvaluator {
                currentEvaluation = evaluator(policyContext)
            } else {
                let store = AISecurityPolicyStore.shared
                if let failure = store.loadFailure {
                    approvals.revokeGrant(requestID: request.id, reason: "policy_store_unavailable")
                    AISecurityAuditLog.shared.record(
                        type: .policyDenied,
                        conversationID: task.conversationID,
                        taskID: task.id,
                        taskStepID: step.id,
                        targetConfigID: target.configID,
                        connectionInstanceID: target.connectionInstanceID,
                        approvalMode: mode,
                        operationCategory: operation.kind.rawValue,
                        riskLevel: operation.risk.rawValue,
                        policyDecision: "deny",
                        result: "blocked",
                        reason: "policy_store_unavailable"
                    )
                    return AIExecutionOutcome(
                        status: .notExecuted(reason: "安全策略存储不可用（\(failure)），已阻止执行",
                                             denied: true, cancelled: false),
                        operation: operation,
                        approvalState: .expired,
                        approvalDigest: digest,
                        approvalAt: nil,
                        approvalNote: "policy_store_unavailable"
                    )
                }
                currentEvaluation = store.evaluate(policyContext)
            }
            guard currentEvaluation.fingerprint == policyEvaluation.fingerprint else {
                approvals.revokeGrant(requestID: request.id, reason: "policy_changed_after_approval")
                AISecurityAuditLog.shared.record(
                    type: .policyDenied,
                    conversationID: task.conversationID,
                    taskID: task.id,
                    taskStepID: step.id,
                    targetConfigID: target.configID,
                    connectionInstanceID: target.connectionInstanceID,
                    approvalMode: mode,
                    operationCategory: operation.kind.rawValue,
                    riskLevel: operation.risk.rawValue,
                    policyDecision: "deny",
                    result: "blocked",
                    reason: "policy_changed_after_approval"
                )
                return AIExecutionOutcome(
                    status: .notExecuted(reason: "审批期间安全策略已变更，原批准已失效，请重新确认",
                                         denied: true, cancelled: false),
                    operation: operation,
                    approvalState: .expired,
                    approvalDigest: digest,
                    approvalAt: nil,
                    approvalNote: "policy_changed_after_approval"
                )
            }
            // 单次消费：校验任务/步骤/目标/连接实例/内容摘要完全一致
            guard approvals.consumeGrant(
                requestID: request.id,
                taskID: task.id,
                stepID: step.id,
                targetConfigID: target.configID,
                connectionInstanceID: target.connectionInstanceID,
                toolName: plan.toolName,
                digest: digest
            ) else {
                return AIExecutionOutcome(
                    status: .notExecuted(reason: "审批授权校验失败，已阻止执行",
                                         denied: true, cancelled: false),
                    operation: operation,
                    approvalState: .expired,
                    approvalDigest: digest,
                    approvalAt: nil,
                    approvalNote: "grant_mismatch"
                )
            }
            // 审批后再次校验绑定（目标可能在等待期间切换/断线）
            guard bindingValidator?.isExecutionReady(binding) == true else {
                AISecurityAuditLog.shared.record(
                    type: .connectionInstanceInvalidated,
                    conversationID: task.conversationID,
                    taskID: task.id,
                    taskStepID: step.id,
                    targetConfigID: target.configID,
                    runtimeSessionID: binding.runtimeSessionID,
                    connectionInstanceID: target.connectionInstanceID,
                    approvalMode: mode,
                    operationCategory: operation.kind.rawValue,
                    riskLevel: operation.risk.rawValue,
                    policyDecision: "deny",
                    result: "blocked",
                    reason: "binding_lost_after_approval"
                )
                return AIExecutionOutcome(
                    status: .notExecuted(reason: "审批期间服务器上下文已失效，已阻止执行",
                                         denied: true, cancelled: true),
                    operation: operation,
                    approvalState: .approved,
                    approvalDigest: digest,
                    approvalAt: Date(),
                    approvalNote: "binding_lost_after_approval"
                )
            }
            if let blocked = auditGate(task: task, step: step, target: target,
                                       operation: operation, mode: mode) {
                return blocked
            }
            return await run(plan: plan,
                             task: task,
                             step: step,
                             operation: operation,
                             target: target,
                             approvalState: .approved,
                             digest: digest,
                             approvalNote: "approved")

        case .allow:
            if operation.kind != .readOnly {
                AISecurityAuditLog.shared.record(
                    type: .policyHit,
                    conversationID: task.conversationID,
                    taskID: task.id,
                    taskStepID: step.id,
                    targetConfigID: target.configID,
                    connectionInstanceID: target.connectionInstanceID,
                    approvalMode: mode,
                    operationCategory: operation.kind.rawValue,
                    riskLevel: operation.risk.rawValue,
                    policyDecision: "allow",
                    result: "allowed",
                    reason: mode == .fullAccess ? "full_access_autonomous" : "policy_allow"
                )
            }
            if let blocked = auditGate(task: task, step: step, target: target,
                                       operation: operation, mode: mode) {
                return blocked
            }
            return await run(plan: plan,
                             task: task,
                             step: step,
                             operation: operation,
                             target: target,
                             approvalState: .notRequired,
                             digest: nil,
                             approvalNote: "")
        }
    }

    // MARK: 内部

    /// 变更类操作执行前的关键审计门禁：
    /// 写入失败则不下发命令，确保不存在「执行成功但没有任何审计记录」的情况。
    private func auditGate(task: AITask,
                           step: AITaskStep,
                           target: AIExecutionTarget,
                           operation: AIOperation,
                           mode: AIApprovalMode) -> AIExecutionOutcome? {
        guard operation.kind != .readOnly else { return nil }
        let event = AISecurityAuditEvent(
            type: .executionStarted,
            conversationID: task.conversationID,
            taskID: task.id,
            taskStepID: step.id,
            targetConfigID: target.configID,
            connectionInstanceID: target.connectionInstanceID,
            approvalMode: mode,
            operationCategory: operation.kind.rawValue,
            riskLevel: operation.risk.rawValue,
            policyDecision: "allow",
            result: "starting"
        )
        guard AISecurityAuditLog.shared.recordCritical(event) else {
            return AIExecutionOutcome(
                status: .notExecuted(reason: "安全审计不可用，已阻止执行（未下发命令）",
                                     denied: true, cancelled: false),
                operation: operation,
                approvalState: .notRequired,
                approvalDigest: nil,
                approvalAt: nil,
                approvalNote: "audit_unavailable"
            )
        }
        return nil
    }

    /// 只读路径解析：不经过审批/策略（固定命令、无参数注入），但使用同一目标连接配置。
    /// 输出必须是单行绝对路径；否则返回 nil（调用方按不确定处理）。
    private func resolveRemotePath(_ path: String,
                                   target: AIExecutionTarget) async -> String? {
        guard !path.contains("\n"), !path.contains("\r"), !path.contains("\u{0}") else {
            return nil
        }
        let request = AIExecRequest(
            target: target,
            command: AISecurePath.resolutionCommand(for: path),
            timeout: 8,
            stdoutLimit: 4_096,
            stderrLimit: 1_024
        )
        guard let result = try? await transport.execute(request),
              result.exitCode == 0,
              result.markersComplete else { return nil }
        return AISecurePath.parseResolvedOutput(result.stdout)
    }

    private func policyAuditMetadata(_ evaluation: AISecurityPolicyEvaluation) -> String {
        guard !evaluation.matchedPolicyIDs.isEmpty else { return "" }
        let ids = evaluation.matchedPolicyIDs.map(\.uuidString).joined(separator: ",")
        let names = evaluation.matchedNames.joined(separator: "|")
        return "policies=\(ids); names=\(names)"
    }

    private func run(plan: AIToolCommandPlan,
                     task: AITask,
                     step: AITaskStep,
                     operation: AIOperation,
                     target: AIExecutionTarget,
                     approvalState: AIApprovalState,
                     digest: String?,
                     approvalNote: String) async -> AIExecutionOutcome {
        if Task.isCancelled {
            return AIExecutionOutcome(
                status: .notExecuted(reason: "执行已取消", denied: false, cancelled: true),
                operation: operation,
                approvalState: approvalState,
                approvalDigest: digest,
                approvalAt: Date(),
                approvalNote: "cancelled"
            )
        }
        // 即将真正下发命令：先通知上层把步骤标记为运行中，
        // 这样取消/断连时能被准确判定为「远端状态未知」而不是未执行。
        onWillExecute?(task.conversationID, step.id)
        do {
            let result = try await transport.execute(AIExecRequest(
                target: target,
                command: plan.command,
                timeout: plan.timeout,
                stdoutLimit: AITaskOutputLimits.maxBytes,
                stderrLimit: AITaskOutputLimits.maxBytes
            ))
            return AIExecutionOutcome(
                status: .executed(result),
                operation: operation,
                approvalState: approvalState,
                approvalDigest: digest,
                approvalAt: Date(),
                approvalNote: approvalNote,
                remoteState: .confirmedExited
            )
        } catch let error as AIExecutionError {
            let cancelled = error == .cancelled
            return AIExecutionOutcome(
                status: .notExecuted(reason: error.message, denied: false, cancelled: cancelled),
                operation: operation,
                approvalState: approvalState,
                approvalDigest: digest,
                approvalAt: Date(),
                approvalNote: cancelled ? "cancelled_remote_unknown" : "exec_error:\(error)",
                remoteState: error.remoteMayStillRun ? .unknown : nil
            )
        } catch {
            // 进入 transport 之后的任何异常都不能断言远端未执行：
            // 可能是 Task 取消、通道关闭或未归类的 NIO 错误。
            let cancelled = error is CancellationError
            let detail = AISensitiveInfoMasker.masked(error.localizedDescription)
            return AIExecutionOutcome(
                status: .notExecuted(reason: cancelled
                                     ? "执行已取消，远端进程状态未知"
                                     : "执行失败：\(detail)；远端状态未知",
                                     denied: false, cancelled: cancelled),
                operation: operation,
                approvalState: approvalState,
                approvalDigest: digest,
                approvalAt: Date(),
                approvalNote: cancelled ? "cancelled_remote_unknown" : "exec_error_remote_unknown",
                remoteState: .unknown
            )
        }
    }

    private func approvalFailureText(_ decision: AIApprovalDecision) -> String {
        switch decision {
        case .approved: return ""
        case .rejected: return "用户拒绝执行该操作"
        case .cancelled: return "审批已取消（任务取消或上下文失效）"
        case .expired: return "审批等待超时，已拒绝执行"
        case .auditUnavailable: return "安全审计不可用，本次批准未生效，已拒绝执行"
        }
    }
}
