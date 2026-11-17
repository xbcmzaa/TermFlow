import Foundation
import Testing
@testable import TermFlow

// MARK: - 审批授权绑定（Phase 7A）

@MainActor
@Suite("审批授权绑定")
struct AIApprovalManagerTests {

    private func makeRequest(taskID: UUID = UUID(),
                             stepID: UUID = UUID(),
                             conversationID: UUID = UUID(),
                             targetConfigID: UUID = UUID(),
                             instanceID: UUID? = UUID(),
                             tool: String = "execute_shell_command",
                             command: String = "systemctl restart nginx",
                             level: AIApprovalLevel = .standard) -> AIApprovalRequest {
        let digest = AIApprovalDigest.make(
            toolName: tool,
            commandText: command,
            targetConfigID: targetConfigID,
            connectionInstanceID: instanceID,
            taskID: taskID,
            stepID: stepID
        )
        return AIApprovalRequest(
            conversationID: conversationID,
            taskID: taskID,
            stepID: stepID,
            targetConfigID: targetConfigID,
            connectionInstanceID: instanceID,
            targetName: "测试服务器",
            targetHost: "10.0.0.1",
            toolName: tool,
            title: "执行命令",
            commandText: command,
            purpose: "测试",
            impact: "测试",
            operationKind: .serviceChange,
            risk: .medium,
            level: level,
            digest: digest
        )
    }

    @Test("批准后授权单次有效，绑定完全一致才能消费")
    func grantIsSingleUseAndBound() async throws {
        let manager = AIApprovalManager(waitTimeout: 5)
        let taskID = UUID()
        let stepID = UUID()
        let targetID = UUID()
        let instanceID = UUID()
        let request = makeRequest(taskID: taskID, stepID: stepID,
                                  targetConfigID: targetID, instanceID: instanceID)

        let waiter = Task { @MainActor in
            await manager.request(request)
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(manager.pendingRequests.count == 1)

        manager.decide(requestID: request.id, approved: true)
        let decision = await waiter.value
        #expect(decision == .approved)

        // 第一处不一致：步骤不同
        #expect(!manager.consumeGrant(requestID: request.id, taskID: taskID,
                                      stepID: UUID(), targetConfigID: targetID,
                                      connectionInstanceID: instanceID,
                                      toolName: request.toolName, digest: request.digest))
        // 摘要不一致
        #expect(!manager.consumeGrant(requestID: request.id, taskID: taskID,
                                      stepID: stepID, targetConfigID: targetID,
                                      connectionInstanceID: instanceID,
                                      toolName: request.toolName, digest: "tampered"))
        // 连接实例不一致（重连后）
        #expect(!manager.consumeGrant(requestID: request.id, taskID: taskID,
                                      stepID: stepID, targetConfigID: targetID,
                                      connectionInstanceID: UUID(),
                                      toolName: request.toolName, digest: request.digest))
        // 完全一致：成功且只能消费一次
        #expect(manager.consumeGrant(requestID: request.id, taskID: taskID,
                                     stepID: stepID, targetConfigID: targetID,
                                     connectionInstanceID: instanceID,
                                     toolName: request.toolName, digest: request.digest))
        #expect(!manager.consumeGrant(requestID: request.id, taskID: taskID,
                                      stepID: stepID, targetConfigID: targetID,
                                      connectionInstanceID: instanceID,
                                      toolName: request.toolName, digest: request.digest))
    }

    @Test("拒绝不产生授权")
    func rejectionProducesNoGrant() async throws {
        let manager = AIApprovalManager(waitTimeout: 5)
        let request = makeRequest()
        let waiter = Task { @MainActor in await manager.request(request) }
        try await Task.sleep(for: .milliseconds(30))
        manager.decide(requestID: request.id, approved: false)
        let rejection = await waiter.value
        #expect(rejection == .rejected)
        #expect(!manager.hasGrant(requestID: request.id))
    }

    @Test("取消某对话会结束待批准并撤销未消费授权")
    func cancelByConversation() async throws {
        let manager = AIApprovalManager(waitTimeout: 5)
        let conversationID = UUID()
        let first = makeRequest(conversationID: conversationID)
        let second = makeRequest(conversationID: UUID())

        let waiter = Task { @MainActor in await manager.request(first) }
        try await Task.sleep(for: .milliseconds(30))
        manager.cancelAll(conversationID: conversationID, decision: .cancelled)
        let cancelled = await waiter.value
        #expect(cancelled == .cancelled)
        #expect(manager.pendingRequests.isEmpty)
        #expect(!manager.hasGrant(requestID: first.id))

        // 其他对话的请求不受影响（此处只验证不会误建授权）
        let other = Task { @MainActor in await manager.request(second) }
        try await Task.sleep(for: .milliseconds(30))
        manager.cancelAll(decision: .expired)
        let expired = await other.value
        #expect(expired == .expired)
    }

    @Test("摘要随内容或目标变化而变化")
    func digestChangesWithContent() {
        let taskID = UUID()
        let stepID = UUID()
        let targetID = UUID()
        let base = AIApprovalDigest.make(toolName: "execute_shell_command",
                                         commandText: "systemctl restart nginx",
                                         targetConfigID: targetID,
                                         connectionInstanceID: nil,
                                         taskID: taskID, stepID: stepID)
        let changed = AIApprovalDigest.make(toolName: "execute_shell_command",
                                            commandText: "systemctl restart mysql",
                                            targetConfigID: targetID,
                                            connectionInstanceID: nil,
                                            taskID: taskID, stepID: stepID)
        let otherTarget = AIApprovalDigest.make(toolName: "execute_shell_command",
                                                commandText: "systemctl restart nginx",
                                                targetConfigID: UUID(),
                                                connectionInstanceID: nil,
                                                taskID: taskID, stepID: stepID)
        #expect(base != changed)
        #expect(base != otherTarget)
    }
}
