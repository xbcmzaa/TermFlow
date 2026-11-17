import Foundation
@testable import TermFlow

// MARK: - Phase 7 测试替身（不访问真实 SSH / 网络 / Provider）

final class MockExecutionTransport: AIExecutionTransport, @unchecked Sendable {
    nonisolated(unsafe) private(set) var requests: [AIExecRequest] = []
    nonisolated(unsafe) private var storedResult: Result<AIExecResult, AIExecutionError>
    /// 模拟远端命令长时间未返回（取消/断连测试）
    nonisolated(unsafe) var delay: Duration = .zero

    init(result: Result<AIExecResult, AIExecutionError> = .success(AIExecResult(
        exitCode: 0,
        stdout: "ok",
        stderr: "",
        stdoutTruncated: false,
        stderrTruncated: false,
        duration: 0.01,
        markersComplete: true
    ))) {
        self.storedResult = result
    }

    func setResult(_ result: Result<AIExecResult, AIExecutionError>) {
        storedResult = result
    }

    func execute(_ request: AIExecRequest) async throws -> AIExecResult {
        requests.append(request)
        try Task.checkCancellation()
        if delay != .zero {
            try await Task.sleep(for: delay)
        }
        return try storedResult.get()
    }
}

@MainActor
final class MockBindingValidator: AIExecutionBindingValidating {
    var ready = true
    var lostConversations: [UUID] = []

    func isExecutionReady(_ binding: AIExecutionBindingSnapshot) -> Bool {
        ready
    }

    func executionBindingLost(conversationID: UUID) {
        lostConversations.append(conversationID)
    }
}

@MainActor
final class MockToolTurnProvider: AIToolTurnProviding {
    private(set) var messagesSeen: [[AIToolChatMessage]] = []
    private(set) var toolsSeen: [[AIToolDefinition]] = []
    var turns: [AIToolTurn]
    var error: AIProviderError?

    init(turns: [AIToolTurn]) {
        self.turns = turns
    }

    func toolTurn(provider: AIProviderConfig,
                  model: AIModelConfig,
                  messages: [AIToolChatMessage],
                  tools: [AIToolDefinition]) async throws -> AIToolTurn {
        messagesSeen.append(messages)
        toolsSeen.append(tools)
        if let error { throw error }
        guard !turns.isEmpty else {
            return AIToolTurn(text: "结束", toolCalls: [], finishReason: "stop")
        }
        return turns.removeFirst()
    }
}

enum TestFixtures {

    @MainActor
    static func target(displayName: String = "测试服务器 B",
                       configID: UUID = UUID(),
                       instanceID: UUID = UUID(),
                       runtimeID: UUID = UUID()) -> AIExecutionTarget {
        var config = SessionConfig()
        config.id = configID
        config.name = displayName
        config.host = "10.0.0.2"
        config.port = 22
        config.username = "root"
        return AIExecutionTarget(
            configID: configID,
            runtimeSessionID: runtimeID,
            connectionInstanceID: instanceID,
            displayName: displayName,
            config: config,
            credentials: .password("test-password"),
            hostKeyDecider: { _ in true },
            jumpPlan: .direct
        )
    }

    @MainActor
    static func binding(conversationID: UUID = UUID(),
                        target: AIExecutionTarget) -> AIExecutionBindingSnapshot {
        AIExecutionBindingSnapshot(
            conversationID: conversationID,
            targetConfigID: target.configID,
            runtimeSessionID: target.runtimeSessionID,
            connectionInstanceID: target.connectionInstanceID,
            serverName: target.displayName,
            host: target.config.host
        )
    }

    @MainActor
    static func taskAndStep(conversationID: UUID = UUID(),
                            mode: AIApprovalMode = .manual,
                            tool: String = "execute_shell_command",
                            operation: AIOperation = AIOperation(kind: .serviceChange,
                                                                 risk: .medium,
                                                                 summary: "修改服务状态",
                                                                 isPrivileged: false),
                            target: AIExecutionTarget) -> (AITask, AITaskStep) {
        var task = AITask(
            conversationID: conversationID,
            targets: [AITaskTarget(configID: target.configID,
                                   name: target.displayName,
                                   host: target.config.host,
                                   username: target.config.username,
                                   port: target.config.port,
                                   runtimeSessionID: target.runtimeSessionID,
                                   connectionInstanceID: target.connectionInstanceID)],
            providerID: UUID(),
            providerName: "Mock Provider",
            modelID: "mock-model",
            modelName: "Mock Model",
            approvalMode: mode,
            userRequest: "重启 nginx",
            state: .running
        )
        let step = AITaskStep(taskID: task.id,
                              sortKey: 0,
                              toolName: tool,
                              title: "执行命令",
                              operationKind: operation.kind,
                              risk: operation.risk,
                              commandText: "systemctl restart nginx",
                              state: .running,
                              connectionInstanceID: target.connectionInstanceID,
                              targetConfigID: target.configID)
        task.append(step: step)
        return (task, step)
    }

    static func plan(tool: String = "execute_shell_command",
                     command: String = "systemctl restart nginx",
                     operation: AIOperation = AIOperation(kind: .serviceChange,
                                                          risk: .medium,
                                                          summary: "修改服务状态",
                                                          isPrivileged: false)) -> AIToolCommandPlan {
        AIToolCommandPlan(toolName: tool,
                          title: "执行命令",
                          command: command,
                          displayText: command,
                          purpose: "应用配置",
                          impact: "服务短暂中断",
                          declaredOperation: operation,
                          timeout: 30)
    }
}
