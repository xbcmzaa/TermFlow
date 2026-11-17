import Foundation
import Testing
@testable import TermFlow

// MARK: - 执行网关：权限、审批、绑定失效（Phase 7）

@MainActor
@Suite("执行网关")
struct AIExecutionGatewayTests {

    @Test("只读模式：变更操作不执行、不下发命令")
    func readOnlyDeniesWithoutExecution() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        let validator = MockBindingValidator()
        gateway.bindingValidator = validator

        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .readOnly, target: target)
        let outcome = await gateway.execute(
            plan: TestFixtures.plan(),
            task: task,
            step: step,
            mode: .readOnly,
            target: target,
            binding: TestFixtures.binding(conversationID: task.conversationID, target: target)
        )
        #expect(outcome.result == nil)
        #expect(outcome.errorText?.contains("只读") == true)
        #expect(transport.requests.isEmpty)
        #expect(approvals.pendingRequests.isEmpty)
    }

    @Test("手动批准：批准后才执行，且授权单次有效")
    func manualModeRequiresApproval() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        let validator = MockBindingValidator()
        gateway.bindingValidator = validator

        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .manual, target: target)
        let waiter = Task { @MainActor in
            await gateway.execute(
                plan: TestFixtures.plan(),
                task: task,
                step: step,
                mode: .manual,
                target: target,
                binding: TestFixtures.binding(conversationID: task.conversationID, target: target)
            )
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(approvals.pendingRequests.count == 1)
        let request = try #require(approvals.pendingRequests.first)
        #expect(request.digest.count == 64)
        approvals.decide(requestID: request.id, approved: true)

        let outcome = await waiter.value
        #expect(outcome.result?.exitCode == 0)
        #expect(transport.requests.count == 1)
        #expect(outcome.approvalState == .approved)
    }

    @Test("手动批准：拒绝则不执行")
    func manualModeRejectionSkipsExecution() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        let validator = MockBindingValidator()
        gateway.bindingValidator = validator

        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .manual, target: target)
        let waiter = Task { @MainActor in
            await gateway.execute(
                plan: TestFixtures.plan(),
                task: task,
                step: step,
                mode: .manual,
                target: target,
                binding: TestFixtures.binding(conversationID: task.conversationID, target: target)
            )
        }
        try await Task.sleep(for: .milliseconds(40))
        let request = try #require(approvals.pendingRequests.first)
        approvals.decide(requestID: request.id, approved: false)

        let outcome = await waiter.value
        #expect(outcome.result == nil)
        #expect(outcome.approvalState == .rejected)
        #expect(transport.requests.isEmpty)
    }

    @Test("绑定失效时在审批前阻止执行")
    func invalidBindingBlocksBeforeApproval() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        let validator = MockBindingValidator()
        validator.ready = false
        gateway.bindingValidator = validator

        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .manual, target: target)
        let outcome = await gateway.execute(
            plan: TestFixtures.plan(),
            task: task,
            step: step,
            mode: .manual,
            target: target,
            binding: TestFixtures.binding(conversationID: task.conversationID, target: target)
        )
        #expect(outcome.result == nil)
        #expect(outcome.errorText?.contains("失效") == true)
        #expect(transport.requests.isEmpty)
        #expect(approvals.pendingRequests.isEmpty)
    }

    @Test("绑定在审批期间失效：批准后仍拒绝执行")
    func bindingLostDuringApproval() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        let validator = MockBindingValidator()
        gateway.bindingValidator = validator

        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .manual, target: target)
        let waiter = Task { @MainActor in
            await gateway.execute(
                plan: TestFixtures.plan(),
                task: task,
                step: step,
                mode: .manual,
                target: target,
                binding: TestFixtures.binding(conversationID: task.conversationID, target: target)
            )
        }
        try await Task.sleep(for: .milliseconds(40))
        let request = try #require(approvals.pendingRequests.first)
        validator.ready = false
        approvals.decide(requestID: request.id, approved: true)

        let outcome = await waiter.value
        #expect(outcome.result == nil)
        #expect(outcome.errorText?.contains("审批期间") == true)
        #expect(transport.requests.isEmpty)
    }

    @Test("完全访问：普通变更无需审批直接执行")
    func fullAccessExecutesWithoutApproval() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        let validator = MockBindingValidator()
        gateway.bindingValidator = validator

        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .fullAccess, target: target)
        let outcome = await gateway.execute(
            plan: TestFixtures.plan(),
            task: task,
            step: step,
            mode: .fullAccess,
            target: target,
            binding: TestFixtures.binding(conversationID: task.conversationID, target: target)
        )
        #expect(outcome.result?.exitCode == 0)
        #expect(transport.requests.count == 1)
        #expect(approvals.pendingRequests.isEmpty)
    }

    @Test("完全访问：高风险仍需审批")
    func fullAccessHighRiskRequiresApproval() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        let validator = MockBindingValidator()
        gateway.bindingValidator = validator

        let target = TestFixtures.target()
        let operation = AIOperation(kind: .destructive, risk: .critical,
                                    summary: "删除目录", isPrivileged: false)
        let (task, step) = TestFixtures.taskAndStep(mode: .fullAccess,
                                                    operation: operation,
                                                    target: target)
        let waiter = Task { @MainActor in
            await gateway.execute(
                plan: TestFixtures.plan(command: "rm -rf /opt/app", operation: operation),
                task: task,
                step: step,
                mode: .fullAccess,
                target: target,
                binding: TestFixtures.binding(conversationID: task.conversationID, target: target)
            )
        }
        try await Task.sleep(for: .milliseconds(40))
        #expect(approvals.pendingRequests.count == 1)
        let request = try #require(approvals.pendingRequests.first)
        #expect(request.level == .highRisk)
        approvals.decide(requestID: request.id, approved: true)
        _ = await waiter.value
        #expect(transport.requests.count == 1)
    }

    @Test("执行超时标记远端状态未知，不伪造成功也不断言已终止")
    func timeoutIsReported() async throws {
        let transport = MockExecutionTransport(result: .failure(.commandTimeout))
        let approvals = AIApprovalManager(waitTimeout: 5)
        let gateway = AIExecutionGateway(transport: transport, approvals: approvals)
        let validator = MockBindingValidator()
        gateway.bindingValidator = validator

        let target = TestFixtures.target()
        let (task, step) = TestFixtures.taskAndStep(mode: .fullAccess, target: target)
        let outcome = await gateway.execute(
            plan: TestFixtures.plan(),
            task: task,
            step: step,
            mode: .fullAccess,
            target: target,
            binding: TestFixtures.binding(conversationID: task.conversationID, target: target)
        )
        #expect(outcome.result == nil)
        #expect(outcome.errorText?.contains("状态未知") == true)
        #expect(outcome.remoteState == .unknown)
    }
}
