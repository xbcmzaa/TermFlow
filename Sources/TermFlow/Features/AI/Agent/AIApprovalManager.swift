import Foundation
import CryptoKit
import Combine

// MARK: - 审批请求与授权（Phase 7A）
//
// 审批绑定到「任务 + 步骤 + 目标服务器 + 连接实例 + 具体执行内容摘要」。
// - 内容有任何变化（重新生成命令/脚本）→ 摘要变化 → 旧批准不可用；
// - 单次消费，不能复用于其他步骤/其他服务器；
// - 目标连接实例变化或上下文失效 → 授权不可用。

enum AIApprovalDecision: String, Equatable, Sendable {
    case approved
    case rejected
    case cancelled
    case expired
    /// 关键审计不可写：批准不能生效，但也不是用户拒绝
    case auditUnavailable

    var isApproved: Bool { self == .approved }
}

struct AIApprovalRequest: Identifiable, Equatable, Sendable {
    let id: UUID
    let conversationID: UUID
    let taskID: UUID
    let stepID: UUID
    let targetConfigID: UUID
    let connectionInstanceID: UUID?
    let targetName: String
    let targetHost: String
    let toolName: String
    let title: String
    /// 将实际执行的命令或脚本（已遮蔽识别到的凭据，供用户审阅）
    let commandText: String
    /// 识别并遮蔽的敏感参数数量（0 = 未识别到，不代表绝对没有）
    let hiddenSecretCount: Int
    let purpose: String
    let impact: String
    let operationKind: AIOperationKind
    let risk: AIRiskLevel
    let level: AIApprovalLevel
    let digest: String
    let createdAt: Date

    init(id: UUID = UUID(),
         conversationID: UUID,
         taskID: UUID,
         stepID: UUID,
         targetConfigID: UUID,
         connectionInstanceID: UUID?,
         targetName: String,
         targetHost: String,
         toolName: String,
         title: String,
         commandText: String,
         hiddenSecretCount: Int = 0,
         purpose: String,
         impact: String,
         operationKind: AIOperationKind,
         risk: AIRiskLevel,
         level: AIApprovalLevel,
         digest: String,
         createdAt: Date = Date()) {
        self.id = id
        self.conversationID = conversationID
        self.taskID = taskID
        self.stepID = stepID
        self.targetConfigID = targetConfigID
        self.connectionInstanceID = connectionInstanceID
        self.targetName = targetName
        self.targetHost = targetHost
        self.toolName = toolName
        self.title = title
        self.commandText = commandText
        self.hiddenSecretCount = hiddenSecretCount
        self.purpose = purpose
        self.impact = impact
        self.operationKind = operationKind
        self.risk = risk
        self.level = level
        self.digest = digest
        self.createdAt = createdAt
    }
}

struct AIApprovalGrant: Equatable, Sendable {
    let requestID: UUID
    let conversationID: UUID
    let taskID: UUID
    let stepID: UUID
    let targetConfigID: UUID
    let connectionInstanceID: UUID?
    let toolName: String
    let digest: String
    let level: AIApprovalLevel
    let grantedAt: Date
}

@MainActor
final class AIApprovalManager: ObservableObject {

    /// 当前所有待批准请求（按对话隔离，UI 只展示当前对话的请求）
    @Published private(set) var pendingRequests: [AIApprovalRequest] = []

    private struct Pending {
        let request: AIApprovalRequest
        let continuation: CheckedContinuation<AIApprovalDecision, Never>
    }

    private var pending: [UUID: Pending] = [:]
    private var grants: [UUID: AIApprovalGrant] = [:]
    private let waitTimeout: TimeInterval

    init(waitTimeout: TimeInterval = 10 * 60) {
        self.waitTimeout = waitTimeout
    }

    func pendingRequests(for conversationID: UUID) -> [AIApprovalRequest] {
        pendingRequests.filter { $0.conversationID == conversationID }
    }

    /// 发起审批并等待用户决定；任务取消/超时/上下文失效都会得到非 approved 结果。
    func request(_ request: AIApprovalRequest) async -> AIApprovalDecision {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                    return
                }
                pending[request.id] = Pending(request: request, continuation: continuation)
                pendingRequests.append(request)
                // 审计：审批请求创建（不记录命令内容与敏感值）
                AISecurityAuditLog.shared.record(
                    type: .approvalRequested,
                    conversationID: request.conversationID,
                    taskID: request.taskID,
                    taskStepID: request.stepID,
                    targetConfigID: request.targetConfigID,
                    connectionInstanceID: request.connectionInstanceID,
                    operationCategory: request.operationKind.rawValue,
                    riskLevel: request.risk.rawValue,
                    approvalStatus: "pending",
                    metadata: "level=\(request.level.rawValue); tool=\(request.toolName)"
                )
                if waitTimeout > 0 {
                    let timeout = waitTimeout
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(timeout))
                        self?.resolveAndConsume(requestID: request.id, decision: .expired)
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resolveAndConsume(requestID: request.id, decision: .cancelled)
            }
        }
    }

    /// 用户批准/拒绝（由 UI 调用）。批准时记录一次性授权。
    @discardableResult
    func decide(requestID: UUID, approved: Bool) -> Bool {
        resolveAndConsume(requestID: requestID, decision: approved ? .approved : .rejected)
    }

    /// 取消某对话下所有待批准请求（切换目标、解除上下文、删除对话、应用退出）。
    func cancelAll(conversationID: UUID, decision: AIApprovalDecision = .cancelled) {
        let ids = pendingRequests.filter { $0.conversationID == conversationID }.map(\.id)
        for id in ids {
            resolveAndConsume(requestID: id, decision: decision)
        }
        let revoked = grants.values.filter { $0.conversationID == conversationID }.count
        grants = grants.filter { $0.value.conversationID != conversationID }
        if revoked > 0 {
            AISecurityAuditLog.shared.record(
                type: .grantRevoked,
                conversationID: conversationID,
                approvalStatus: "revoked",
                reason: "conversation_cancelled",
                metadata: "count=\(revoked)"
            )
        }
    }

    func cancelAll(decision: AIApprovalDecision = .cancelled) {
        for id in Array(pending.keys) {
            resolveAndConsume(requestID: id, decision: decision)
        }
        let revoked = grants.count
        grants.removeAll()
        if revoked > 0 {
            AISecurityAuditLog.shared.record(
                type: .grantRevoked,
                approvalStatus: "revoked",
                reason: "all_cancelled",
                metadata: "count=\(revoked)"
            )
        }
    }

    /// 执行网关在真正执行前消费授权：校验绑定信息与摘要，单次有效。
    func consumeGrant(requestID: UUID,
                      taskID: UUID,
                      stepID: UUID,
                      targetConfigID: UUID,
                      connectionInstanceID: UUID?,
                      toolName: String,
                      digest: String) -> Bool {
        guard let grant = grants[requestID] else { return false }
        let matches = grant.taskID == taskID
            && grant.stepID == stepID
            && grant.targetConfigID == targetConfigID
            && grant.connectionInstanceID == connectionInstanceID
            && grant.toolName == toolName
            && grant.digest == digest
        if matches {
            grants.removeValue(forKey: requestID)
        }
        return matches
    }

    func hasGrant(requestID: UUID) -> Bool {
        grants[requestID] != nil
    }

    /// 撤销单个未消费授权（安全策略在审批期间变化时使用）
    func revokeGrant(requestID: UUID, reason: String) {
        guard grants.removeValue(forKey: requestID) != nil else { return }
        AISecurityAuditLog.shared.record(
            type: .grantRevoked,
            approvalStatus: "revoked",
            reason: reason,
            metadata: "request=\(requestID.uuidString)"
        )
    }

    /// 撤销某任务的全部未消费授权（目标切换/身份冲突/断线时调用）。
    func revokeGrants(taskID: UUID) {
        let revoked = grants.values.filter { $0.taskID == taskID }.count
        grants = grants.filter { $0.value.taskID != taskID }
        if revoked > 0 {
            AISecurityAuditLog.shared.record(
                type: .grantRevoked,
                taskID: taskID,
                approvalStatus: "revoked",
                reason: "task_grants_revoked",
                metadata: "count=\(revoked)"
            )
        }
    }

    // MARK: 内部

    @discardableResult
    private func resolveAndConsume(requestID: UUID, decision: AIApprovalDecision) -> Bool {
        guard let item = pending.removeValue(forKey: requestID) else { return false }
        pendingRequests.removeAll { $0.id == requestID }
        // 审计：审批结果（批准/拒绝/超时/取消），不含命令内容。
        // 批准/高风险确认/sudo 结果属于安全关键事件：写入失败则本次批准不生效。
        let eventType: AISecurityAuditEventType
        switch decision {
        case .approved: eventType = .approvalApproved
        case .rejected: eventType = .approvalRejected
        case .expired, .cancelled: eventType = .approvalExpired
        case .auditUnavailable: eventType = .approvalExpired
        }
        var auditOK = true
        if decision == .approved, item.request.level == .highRisk {
            auditOK = AISecurityAuditLog.shared.recordCritical(AISecurityAuditEvent(
                type: .highRiskConfirmed,
                conversationID: item.request.conversationID,
                taskID: item.request.taskID,
                taskStepID: item.request.stepID,
                targetConfigID: item.request.targetConfigID,
                connectionInstanceID: item.request.connectionInstanceID,
                operationCategory: item.request.operationKind.rawValue,
                riskLevel: item.request.risk.rawValue,
                approvalStatus: "approved",
                metadata: "tool=\(item.request.toolName)"
            )) && auditOK
        }
        if item.request.level == .sudo {
            auditOK = AISecurityAuditLog.shared.recordCritical(AISecurityAuditEvent(
                type: .sudoResolved,
                conversationID: item.request.conversationID,
                taskID: item.request.taskID,
                taskStepID: item.request.stepID,
                targetConfigID: item.request.targetConfigID,
                operationCategory: item.request.operationKind.rawValue,
                approvalStatus: decision.rawValue,
                result: decision == .approved ? "granted" : "not_granted"
            )) && auditOK
        }
        let resultEvent = AISecurityAuditEvent(
            type: eventType,
            conversationID: item.request.conversationID,
            taskID: item.request.taskID,
            taskStepID: item.request.stepID,
            targetConfigID: item.request.targetConfigID,
            connectionInstanceID: item.request.connectionInstanceID,
            operationCategory: item.request.operationKind.rawValue,
            riskLevel: item.request.risk.rawValue,
            approvalStatus: decision.rawValue,
            metadata: "level=\(item.request.level.rawValue); tool=\(item.request.toolName)"
        )
        auditOK = AISecurityAuditLog.shared.recordCritical(resultEvent) && auditOK

        if decision == .approved, !auditOK {
            item.continuation.resume(returning: .auditUnavailable)
            return true
        }
        if decision == .approved {
            grants[requestID] = AIApprovalGrant(
                requestID: requestID,
                conversationID: item.request.conversationID,
                taskID: item.request.taskID,
                stepID: item.request.stepID,
                targetConfigID: item.request.targetConfigID,
                connectionInstanceID: item.request.connectionInstanceID,
                toolName: item.request.toolName,
                digest: item.request.digest,
                level: item.request.level,
                grantedAt: Date()
            )
        }
        item.continuation.resume(returning: decision)
        return true
    }
}
