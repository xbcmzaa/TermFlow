import Foundation

// MARK: - AI 运维任务模型（Phase 7）
//
// 一个任务 = 一次用户请求触发的完整执行过程；任务包含多个步骤（每个工具调用一步）。
// 任务/步骤均可持久化，应用重启后可恢复展示；但内存中的身份绑定与审批绝不复用。

enum AITaskState: String, Codable, Equatable, Sendable {
    case pending
    case planning
    case awaitingApproval = "awaiting_approval"
    case approved
    case running
    case verifying
    case completed
    case partiallyCompleted = "partially_completed"
    case failed
    case cancelled
    case interrupted
    case rejected

    var isTerminal: Bool {
        switch self {
        case .completed, .partiallyCompleted, .failed, .cancelled, .interrupted, .rejected:
            return true
        default:
            return false
        }
    }

    var label: String {
        switch self {
        case .pending: return "等待开始"
        case .planning: return "正在规划"
        case .awaitingApproval: return "等待批准"
        case .approved: return "已批准"
        case .running: return "正在执行"
        case .verifying: return "正在验证"
        case .completed: return "执行成功"
        case .partiallyCompleted: return "部分成功"
        case .failed: return "执行失败"
        case .cancelled: return "已取消"
        case .interrupted: return "已中断"
        case .rejected: return "已拒绝"
        }
    }

    /// 状态机允许的迁移；非法迁移一律拒绝，避免“进程退出即成功”之类的误标。
    func canTransition(to next: AITaskState) -> Bool {
        if self == next { return true }
        switch self {
        case .pending:
            return [.planning, .running, .cancelled, .failed].contains(next)
        case .planning:
            return [.awaitingApproval, .running, .cancelled, .failed, .interrupted].contains(next)
        case .awaitingApproval:
            return [.approved, .rejected, .running, .cancelled, .interrupted, .failed].contains(next)
        case .approved:
            return [.running, .cancelled, .interrupted, .failed].contains(next)
        case .running:
            return [.verifying, .awaitingApproval, .completed, .partiallyCompleted,
                    .failed, .cancelled, .interrupted].contains(next)
        case .verifying:
            return [.completed, .partiallyCompleted, .rejected,
                    .failed, .cancelled, .interrupted].contains(next)
        case .completed, .partiallyCompleted, .failed, .cancelled, .interrupted, .rejected:
            return false
        }
    }
}

enum AITaskStepState: String, Codable, Equatable, Sendable {
    case pending
    case awaitingApproval = "awaiting_approval"
    case running
    case succeeded
    case failed
    case rejected
    case cancelled
    case skipped
    /// 本地超时 / 取消 / SSH 通道中断：无法确认远端进程是否已退出。
    /// 不得当作失败，也不得当作已终止；有副作用的步骤禁止自动重试。
    case unknown

    var isFailure: Bool {
        switch self {
        case .failed, .rejected, .cancelled: return true
        default: return false
        }
    }

    var isUnknown: Bool { self == .unknown }
}

enum AIApprovalState: String, Codable, Equatable, Sendable {
    case notRequired = "not_required"
    case pending
    case approved
    case rejected
    case expired
}

/// 任务目标（模型层支持多目标；当前 UI 仍保持单目标选择）。
struct AITaskTarget: Codable, Equatable, Sendable, Identifiable {
    let configID: UUID
    var name: String
    var host: String
    var username: String
    var port: Int
    /// 发起任务时的运行时连接实例；执行前必须与当前绑定一致
    var runtimeSessionID: UUID?
    var connectionInstanceID: UUID?

    var id: UUID { configID }
}

struct AITaskStep: Identifiable, Equatable, Sendable {
    let id: UUID
    let taskID: UUID
    var sortKey: Int
    var toolName: String
    var title: String
    var operationKind: AIOperationKind
    var risk: AIRiskLevel
    var commandText: String
    var state: AITaskStepState
    var approvalState: AIApprovalState
    var approvalDigest: String?
    var approvalAt: Date?
    var approvalNote: String
    var exitCode: Int?
    var stdout: String
    var stderr: String
    var stdoutTruncated: Bool
    var stderrTruncated: Bool
    var startedAt: Date?
    var finishedAt: Date?
    var errorMessage: String
    var connectionInstanceID: UUID?
    var targetConfigID: UUID?

    init(id: UUID = UUID(),
         taskID: UUID,
         sortKey: Int,
         toolName: String,
         title: String,
         operationKind: AIOperationKind,
         risk: AIRiskLevel,
         commandText: String,
         state: AITaskStepState = .pending,
         approvalState: AIApprovalState = .notRequired,
         connectionInstanceID: UUID? = nil,
         targetConfigID: UUID? = nil) {
        self.id = id
        self.taskID = taskID
        self.sortKey = sortKey
        self.toolName = toolName
        self.title = title
        self.operationKind = operationKind
        self.risk = risk
        self.commandText = commandText
        self.state = state
        self.approvalState = approvalState
        self.approvalDigest = nil
        self.approvalAt = nil
        self.approvalNote = ""
        self.exitCode = nil
        self.stdout = ""
        self.stderr = ""
        self.stdoutTruncated = false
        self.stderrTruncated = false
        self.startedAt = nil
        self.finishedAt = nil
        self.errorMessage = ""
        self.connectionInstanceID = connectionInstanceID
        self.targetConfigID = targetConfigID
    }

    var duration: TimeInterval? {
        guard let startedAt, let finishedAt else { return nil }
        return finishedAt.timeIntervalSince(startedAt)
    }
}

/// 任务 ↔ 助手消息关联（纯函数，便于测试）。
///
/// 新任务按 `assistantMessageID` 精确归属；旧任务（无 ID）只有兼容降级：
/// 取创建时间最近的助手消息，绝不静默挂到「最后一条」。
enum AITaskAssociation {
    static func group(tasks: [AITask],
                      messages: [AIConversationMessage]) -> [UUID: [AITask]] {
        let assistantMessages = messages.filter { $0.role == .assistant }
        guard !assistantMessages.isEmpty else { return [:] }
        let knownIDs = Set(assistantMessages.map(\.id))
        var result: [UUID: [AITask]] = [:]
        for task in tasks.sorted(by: { $0.createdAt < $1.createdAt }) {
            if let messageID = task.assistantMessageID, knownIDs.contains(messageID) {
                result[messageID, default: []].append(task)
                continue
            }
            let nearest = assistantMessages.min {
                abs($0.createdAt.timeIntervalSince(task.createdAt))
                    < abs($1.createdAt.timeIntervalSince(task.createdAt))
            }
            if let nearest {
                result[nearest.id, default: []].append(task)
            }
        }
        return result
    }
}

struct AITask: Identifiable, Equatable, Sendable {
    let id: UUID
    let conversationID: UUID
    /// 归属的助手消息（创建任务时确定，稳定不变）。
    /// 旧数据为 nil：视图层才回退到「创建时间之后的第一条助手消息」。
    var assistantMessageID: UUID?
    /// 创建任务时的生成批次（同一轮用户请求的多次任务共享）。
    var generationID: UUID?
    var targets: [AITaskTarget]
    var providerID: UUID?
    var providerName: String
    var modelID: String?
    var modelName: String
    var approvalMode: AIApprovalMode
    var userRequest: String
    var planSummary: String
    var state: AITaskState
    let createdAt: Date
    var startedAt: Date?
    var finishedAt: Date?
    var cancelReason: String
    var steps: [AITaskStep]

    init(id: UUID = UUID(),
         conversationID: UUID,
         targets: [AITaskTarget],
         providerID: UUID?,
         providerName: String,
         modelID: String?,
         modelName: String,
         approvalMode: AIApprovalMode,
         userRequest: String,
         planSummary: String = "",
         state: AITaskState = .pending,
         createdAt: Date = Date(),
         assistantMessageID: UUID? = nil,
         generationID: UUID? = nil) {
        self.id = id
        self.conversationID = conversationID
        self.assistantMessageID = assistantMessageID
        self.generationID = generationID
        self.targets = targets
        self.providerID = providerID
        self.providerName = providerName
        self.modelID = modelID
        self.modelName = modelName
        self.approvalMode = approvalMode
        self.userRequest = userRequest
        self.planSummary = planSummary
        self.state = state
        self.createdAt = createdAt
        self.startedAt = nil
        self.finishedAt = nil
        self.cancelReason = ""
        self.steps = []
    }

    var primaryTarget: AITaskTarget? { targets.first }

    var succeededSteps: Int { steps.filter { $0.state == .succeeded }.count }
    var failedSteps: Int { steps.filter { $0.state.isFailure }.count }
    var mutatingSteps: Int { steps.filter { $0.operationKind.isMutating }.count }

    /// 依据步骤结果给出终态，绝不把部分成功当作整体成功。
    var derivedOutcome: AITaskState {
        guard !steps.isEmpty else { return .completed }
        // 远端状态未知优先于成败判断：不能把「没收到结果」当成失败或成功
        if steps.contains(where: { $0.state.isUnknown }) {
            return .interrupted
        }
        if failedSteps == 0 {
            return .completed
        }
        if succeededSteps > 0 {
            return .partiallyCompleted
        }
        if steps.allSatisfy({ $0.state == .rejected }) {
            return .rejected
        }
        if steps.allSatisfy({ $0.state == .cancelled }) {
            return .cancelled
        }
        return .failed
    }

    @discardableResult
    mutating func transition(to next: AITaskState, reason: String = "") -> Bool {
        guard state.canTransition(to: next) else { return false }
        state = next
        if !reason.isEmpty { cancelReason = reason }
        switch next {
        case .planning, .running:
            if startedAt == nil { startedAt = Date() }
        case .completed, .partiallyCompleted, .failed, .cancelled, .interrupted, .rejected:
            finishedAt = Date()
        default:
            break
        }
        return true
    }

    mutating func append(step: AITaskStep) {
        steps.append(step)
    }

    mutating func update(stepID: UUID, _ body: (inout AITaskStep) -> Void) {
        guard let index = steps.firstIndex(where: { $0.id == stepID }) else { return }
        body(&steps[index])
    }
}

enum AITaskOutputLimits {
    /// 单步 stdout/stderr 落库与回传模型的上限（UTF-8 安全截断）
    static let maxBytes = 32 * 1_024
    /// 回传模型时进一步收紧，避免上下文膨胀
    static let maxModelBytes = 12 * 1_024
    static let maxStepsPerTask = 40
    static let maxToolRounds = 8
    /// 整个任务的硬超时（秒）
    static let maxTaskDuration: TimeInterval = 15 * 60
    /// 单次自动修复尝试上限（故障修复闭环，防止无限循环）
    static let maxRepairAttempts = 2
}
