import Foundation
import Combine

// MARK: - 运维执行运行时（Phase 8）
//
// 调度器、部署、多服务器巡检都不直接执行 SSH：
// 所有命令在这里组装成 Phase 7 的 AIToolCommandPlan，交给 AIExecutionGateway。
// 本类只负责：解析目标、冻结身份、构造绑定、把网关结果翻译成运维结果。

struct OpsCommandResult: Equatable, Sendable {
    var executed: Bool
    var exitCode: Int?
    var stdout: String
    var stderr: String
    var errorText: String
    var remoteState: AIRemoteProcessState?
    var duration: TimeInterval
    var truncated: Bool
    var approvalNote: String

    var isSuccess: Bool {
        executed && exitCode == 0 && remoteState == .confirmedExited && !truncated
    }

    var combinedOutput: String {
        [stdout, stderr, errorText].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    static func failure(_ message: String) -> OpsCommandResult {
        OpsCommandResult(executed: false, exitCode: nil, stdout: "", stderr: "",
                         errorText: message, remoteState: nil, duration: 0,
                         truncated: false, approvalNote: "")
    }
}

@MainActor
final class OpsRuntimeService: ObservableObject, AIExecutionBindingValidating {

    /// 自动化与部署的审批队列（与聊天审批完全隔离，UI 在运维中心展示）
    let approvals = AIApprovalManager()

    private let gateway: AIExecutionGateway
    private var activeBindings: [UUID: ActiveBinding] = [:]
    private var running: [UUID: Task<OpsCommandResult, Never>] = [:]
    private var approvalObservation: AnyCancellable?

    /// 由 AppState 注入：按配置解析（不建立终端标签）
    var resolveConfig: ((UUID) -> SessionConfig?)?
    /// 由 AppState 注入：构造独立执行目标（凭据、Host Key 决策、跳板计划）
    var makeTarget: ((SessionConfig) async -> AIExecutionTarget?)?
    /// 由 AppState 注入：当前已知 Host Key 指纹
    var expectedFingerprint: ((UUID) -> String?)?

    @Published private(set) var runningRunIDs: Set<UUID> = []

    private struct ActiveBinding {
        let snapshot: AIExecutionBindingSnapshot
        let host: String
        let port: Int
        let username: String
        let fingerprint: String?
    }

    init(approvals: AIApprovalManager? = nil,
         transport: any AIExecutionTransport = SSHExecTransport(),
         securityPolicyEvaluator: ((AISecurityPolicyContext) -> AISecurityPolicyEvaluation)? = nil) {
        let manager = approvals ?? AIApprovalManager()
        self.gateway = AIExecutionGateway(transport: transport, approvals: manager)
        self.gateway.bindingValidator = self
        self.gateway.securityPolicyEvaluator = securityPolicyEvaluator
        if approvals != nil {
            // 外部共享队列时同步引用（当前默认独立实例）
        }
    }

    /// 当前运行中的审批请求（供运维中心展示）
    var pendingApprovals: [AIApprovalRequest] { approvals.pendingRequests }

    func approve(requestID: UUID) { approvals.decide(requestID: requestID, approved: true) }
    func reject(requestID: UUID) { approvals.decide(requestID: requestID, approved: false) }

    func cancel(runID: UUID) {
        running[runID]?.cancel()
        running[runID] = nil
    }

    /// 执行一条命令。`operation` 由调用方声明固定语义（例如只读巡检脚本）；
    /// 网关仍会用命令分析结果复核，不会因声明为只读而放宽实际分析出的高风险操作。
    func run(runID: UUID,
             configID: UUID,
             toolName: String,
             title: String,
             command: String,
             purpose: String,
             impact: String,
             declaredOperation: AIOperation,
             mode: AIApprovalMode,
             timeout: TimeInterval = AIExecLimits.defaultTimeout) async -> OpsCommandResult {
        guard let config = resolveConfig?(configID), config.proto == .ssh else {
            return .failure("目标服务器不存在或不是 SSH 会话")
        }
        let analysis = AICommandAnalyzer.analyze(command, isScript: command.contains("\n") || command.contains(";"))
        let operation = AIPermissionPolicy.combinedOperation(declared: declaredOperation,
                                                             commandAnalysis: analysis)
        guard let target = await makeTarget?(config) else {
            return .failure("无法建立 SSH 执行通道（凭据缺失或跳板配置无效）")
        }
        let fingerprint = expectedFingerprint?(configID)
        let binding = AIExecutionBindingSnapshot(
            conversationID: runID,
            targetConfigID: configID,
            runtimeSessionID: target.runtimeSessionID,
            connectionInstanceID: target.connectionInstanceID,
            serverName: config.displayName,
            host: config.host
        )
        activeBindings[runID] = ActiveBinding(snapshot: binding,
                                              host: config.host,
                                              port: config.port,
                                              username: config.username,
                                              fingerprint: fingerprint)

        // 安全表示层：执行用原文，审批展示与任务记录用脱敏文本
        let masked = AICommandSecretMasker.mask(command)
        let plan = AIToolCommandPlan(
            toolName: toolName,
            title: title,
            command: command,
            displayText: masked.text,
            hiddenSecretCount: masked.hiddenCount,
            purpose: purpose,
            impact: impact,
            declaredOperation: operation,
            timeout: min(max(timeout, 5), AIExecLimits.maxTimeout)
        )
        var task = AITask(
            conversationID: runID,
            targets: [AITaskTarget(configID: configID,
                                   name: config.displayName,
                                   host: config.host,
                                   username: config.username,
                                   port: config.port,
                                   runtimeSessionID: target.runtimeSessionID,
                                   connectionInstanceID: target.connectionInstanceID)],
            providerID: nil,
            providerName: "TermFlow 运维调度器",
            modelID: nil,
            modelName: "",
            approvalMode: mode,
            userRequest: title
        )
        let step = AITaskStep(taskID: task.id,
                              sortKey: 0,
                              toolName: toolName,
                              title: title,
                              operationKind: operation.kind,
                              risk: operation.risk,
                              commandText: masked.text,
                              state: .running,
                              connectionInstanceID: target.connectionInstanceID,
                              targetConfigID: configID)
        task.steps = [step]

        runningRunIDs.insert(runID)
        let work = Task { [gateway] () -> OpsCommandResult in
            let outcome = await gateway.execute(plan: plan, task: task, step: step,
                                                mode: mode, target: target, binding: binding)
            return Self.translate(outcome)
        }
        running[runID] = work
        let result = await work.value
        running[runID] = nil
        runningRunIDs.remove(runID)
        activeBindings[runID] = nil
        return result
    }

    private static func translate(_ outcome: AIExecutionOutcome) -> OpsCommandResult {
        if let result = outcome.result {
            // 敏感信息处理：运维结果会写入自动化/部署记录并进入报告与 UI，先脱敏
            return OpsCommandResult(
                executed: true,
                exitCode: result.exitCode,
                stdout: AISensitiveInfoMasker.persisted(result.stdout, truncated: result.stdoutTruncated),
                stderr: AISensitiveInfoMasker.persisted(result.stderr, truncated: result.stderrTruncated),
                errorText: "",
                remoteState: outcome.remoteState,
                duration: result.duration,
                truncated: result.stdoutTruncated || result.stderrTruncated || !result.markersComplete,
                approvalNote: outcome.approvalNote
            )
        }
        return OpsCommandResult(
            executed: false,
            exitCode: nil,
            stdout: "",
            stderr: "",
            errorText: outcome.errorText ?? "执行未完成",
            remoteState: outcome.remoteState,
            duration: 0,
            truncated: false,
            approvalNote: outcome.approvalNote
        )
    }

    // MARK: - AIExecutionBindingValidating

    func isExecutionReady(_ binding: AIExecutionBindingSnapshot) -> Bool {
        guard let active = activeBindings[binding.conversationID],
              active.snapshot == binding,
              let config = resolveConfig?(binding.targetConfigID),
              config.proto == .ssh,
              config.host == active.host,
              config.port == active.port,
              config.username == active.username else {
            return false
        }
        // 身份冻结：运行开始时已知的 Host Key 必须在执行前保持一致
        if let expected = active.fingerprint {
            guard expectedFingerprint?(binding.targetConfigID) == expected else { return false }
        }
        return true
    }

    func executionBindingLost(conversationID: UUID) {
        activeBindings[conversationID] = nil
    }
}
