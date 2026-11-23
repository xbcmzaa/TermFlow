import Foundation
import Testing
import XCTest
@testable import TermFlow

// MARK: - 任务记录与工具循环（Phase 7）

@MainActor
@Suite("任务记录与工具循环")
struct AIOpsTaskTests {

    @Test("读取工具在手动批准模式下无需审批即可执行")
    func readOnlyToolRunsWithoutApproval() async throws {
        let transport = MockExecutionTransport(result: .success(AIExecResult(
            exitCode: 0, stdout: "Linux host 6.1", stderr: "",
            stdoutTruncated: false, stderrTruncated: false,
            duration: 0.02, markersComplete: true)))
        let approvals = AIApprovalManager(waitTimeout: 5)
        let providerMock = MockToolTurnProvider(turns: [
            AIToolTurn(text: nil,
                       toolCalls: [AIToolCall(id: "c1", name: "get_system_info",
                                              argumentsJSON: "{}")],
                       finishReason: "tool_calls"),
            AIToolTurn(text: "系统运行正常。", toolCalls: [], finishReason: "stop")
        ])
        let coordinator = AIOpsCoordinator(transport: transport,
                                           approvals: approvals,
                                           providerService: providerMock)
        let target = TestFixtures.target()
        let conversationID = UUID()
        let binding = TestFixtures.binding(conversationID: conversationID, target: target)
        coordinator.prepareExecution = { id in
            id == conversationID
                ? .ready(targets: [AIExecutionResolution(target: target,
                                                          binding: binding,
                                                          identityConfidence: .strong)],
                         contextPayload: nil,
                         multiServer: false)
                : .blocked(reason: "无目标")
        }

        let provider = AIProviderConfig(kind: .openAI, baseURL: "https://example.invalid",
                                        requiresAPIKey: false)
        let model = AIModelConfig(providerID: provider.id, modelID: "mock")
        let stream = coordinator.run(conversationID: conversationID,
                                     provider: provider,
                                     model: model,
                                     userText: "看看系统状态",
                                     history: [],
                                     mode: .manual,
                                     contextPayload: nil)

        var text = ""
        for try await event in stream {
            if case .delta(let delta) = event { text += delta }
        }
        #expect(text == "系统运行正常。")
        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        #expect(task.state == .completed)
        #expect(task.steps.count == 1)
        #expect(task.steps[0].state == .succeeded)
        #expect(task.steps[0].stdout.contains("Linux host"))
        #expect(approvals.pendingRequests.isEmpty)
        #expect(transport.requests.count == 1)
        #expect(providerMock.messagesSeen.last?.contains { $0.role == .tool } == true,
                "工具结果必须回传给模型")
        #expect(providerMock.messagesSeen.last?.first { $0.role == .tool }?.content?.contains("不可信数据") == true)
    }

    @Test("手动批准：安装软件包需批准后才执行")
    func mutatingToolRequiresApproval() async throws {
        let transport = MockExecutionTransport(result: .success(AIExecResult(
            exitCode: 0, stdout: "nginx installed", stderr: "",
            stdoutTruncated: false, stderrTruncated: false,
            duration: 0.02, markersComplete: true)))
        let approvals = AIApprovalManager(waitTimeout: 10)
        let providerMock = MockToolTurnProvider(turns: [
            AIToolTurn(text: nil,
                       toolCalls: [AIToolCall(id: "c1", name: "install_package",
                                              argumentsJSON: #"{"name":"nginx"}"#)],
                       finishReason: "tool_calls"),
            AIToolTurn(text: "已安装 nginx。", toolCalls: [], finishReason: "stop")
        ])
        let coordinator = AIOpsCoordinator(transport: transport,
                                           approvals: approvals,
                                           providerService: providerMock)
        let target = TestFixtures.target()
        let conversationID = UUID()
        let binding = TestFixtures.binding(conversationID: conversationID, target: target)
        coordinator.prepareExecution = { id in
            id == conversationID
                ? .ready(targets: [AIExecutionResolution(target: target,
                                                          binding: binding,
                                                          identityConfidence: .strong)],
                         contextPayload: nil,
                         multiServer: false)
                : .blocked(reason: "无目标")
        }

        let provider = AIProviderConfig(kind: .openAI, baseURL: "https://example.invalid",
                                        requiresAPIKey: false)
        let model = AIModelConfig(providerID: provider.id, modelID: "mock")
        let stream = coordinator.run(conversationID: conversationID,
                                     provider: provider,
                                     model: model,
                                     userText: "安装 nginx",
                                     history: [],
                                     mode: .manual,
                                     contextPayload: nil)
        let consumer = Task { @MainActor in
            for try await _ in stream {}
        }

        var request: AIApprovalRequest?
        for _ in 0..<100 {
            request = coordinator.pendingApprovals(conversationID: conversationID).first
            if request != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let approval = try #require(request)
        #expect(approval.toolName == "install_package")
        #expect(approval.level == .standard)
        #expect(approval.commandText.contains("nginx"))
        // 批准前不得执行
        #expect(transport.requests.isEmpty)

        coordinator.approve(requestID: approval.id)
        try await consumer.value

        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        #expect(task.state == .completed)
        #expect(task.steps.first?.approvalState == .approved)
        #expect(task.steps.first?.exitCode == 0)
        #expect(transport.requests.count == 1)
    }

    @Test("拒绝变更后任务标记为已拒绝，不执行命令")
    func rejectedToolIsNotExecuted() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 10)
        let providerMock = MockToolTurnProvider(turns: [
            AIToolTurn(text: nil,
                       toolCalls: [AIToolCall(id: "c1", name: "install_package",
                                              argumentsJSON: #"{"name":"nginx"}"#)],
                       finishReason: "tool_calls"),
            AIToolTurn(text: "用户拒绝了安装操作。", toolCalls: [], finishReason: "stop")
        ])
        let coordinator = AIOpsCoordinator(transport: transport,
                                           approvals: approvals,
                                           providerService: providerMock)
        let target = TestFixtures.target()
        let conversationID = UUID()
        let binding = TestFixtures.binding(conversationID: conversationID, target: target)
        coordinator.prepareExecution = { id in
            id == conversationID
                ? .ready(targets: [AIExecutionResolution(target: target,
                                                          binding: binding,
                                                          identityConfidence: .strong)],
                         contextPayload: nil,
                         multiServer: false)
                : .blocked(reason: "无目标")
        }
        let provider = AIProviderConfig(kind: .openAI, baseURL: "https://example.invalid",
                                        requiresAPIKey: false)
        let model = AIModelConfig(providerID: provider.id, modelID: "mock")
        let stream = coordinator.run(conversationID: conversationID,
                                     provider: provider,
                                     model: model,
                                     userText: "安装 nginx",
                                     history: [],
                                     mode: .manual,
                                     contextPayload: nil)
        let consumer = Task { @MainActor in
            for try await _ in stream {}
        }
        var request: AIApprovalRequest?
        for _ in 0..<100 {
            request = coordinator.pendingApprovals(conversationID: conversationID).first
            if request != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let approval = try #require(request)
        coordinator.reject(requestID: approval.id)
        try await consumer.value

        #expect(transport.requests.isEmpty)
        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        #expect(task.steps.first?.state == .rejected)
        #expect(task.state == .rejected)
    }

    @Test("只读模式：只读工具可执行，变更工具被网关拒绝")
    func readOnlyModeExecutesOnlyReadOnlyTools() async throws {
        let transport = MockExecutionTransport(result: .success(AIExecResult(
            exitCode: 0, stdout: "ok", stderr: "",
            stdoutTruncated: false, stderrTruncated: false,
            duration: 0.01, markersComplete: true)))
        let approvals = AIApprovalManager(waitTimeout: 5)
        let providerMock = MockToolTurnProvider(turns: [
            AIToolTurn(text: nil,
                       toolCalls: [AIToolCall(id: "c1", name: "get_disk_usage",
                                              argumentsJSON: "{}"),
                                   AIToolCall(id: "c2", name: "restart_service",
                                              argumentsJSON: #"{"unit":"nginx"}"#)],
                       finishReason: "tool_calls"),
            AIToolTurn(text: "只读模式已拒绝重启服务。", toolCalls: [], finishReason: "stop")
        ])
        let coordinator = AIOpsCoordinator(transport: transport,
                                           approvals: approvals,
                                           providerService: providerMock)
        let target = TestFixtures.target()
        let conversationID = UUID()
        let binding = TestFixtures.binding(conversationID: conversationID, target: target)
        coordinator.prepareExecution = { id in
            id == conversationID
                ? .ready(targets: [AIExecutionResolution(target: target,
                                                          binding: binding,
                                                          identityConfidence: .strong)],
                         contextPayload: nil,
                         multiServer: false)
                : .blocked(reason: "无目标")
        }
        let provider = AIProviderConfig(kind: .openAI, baseURL: "https://example.invalid",
                                        requiresAPIKey: false)
        let model = AIModelConfig(providerID: provider.id, modelID: "mock")
        let stream = coordinator.run(conversationID: conversationID,
                                     provider: provider,
                                     model: model,
                                     userText: "检查磁盘并重启 nginx",
                                     history: [],
                                     mode: .readOnly,
                                     contextPayload: nil)
        for try await _ in stream {}

        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        #expect(task.steps.count == 2)
        #expect(task.steps[0].state == .succeeded)
        #expect(task.steps[1].state == .rejected)
        #expect(task.steps[1].errorMessage.contains("只读"))
        #expect(transport.requests.count == 1, "只读查询执行了一次，变更命令未下发")
        #expect(task.state == .partiallyCompleted)
    }

    @Test("审批等待期间取消任务：任务与步骤标记取消，不下发命令")
    func cancellationDuringApproval() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 10)
        let providerMock = MockToolTurnProvider(turns: [
            AIToolTurn(text: nil,
                       toolCalls: [AIToolCall(id: "c1", name: "install_package",
                                              argumentsJSON: #"{"name":"nginx"}"#)],
                       finishReason: "tool_calls")
        ])
        let coordinator = AIOpsCoordinator(transport: transport,
                                           approvals: approvals,
                                           providerService: providerMock)
        let target = TestFixtures.target()
        let conversationID = UUID()
        let binding = TestFixtures.binding(conversationID: conversationID, target: target)
        coordinator.prepareExecution = { id in
            id == conversationID
                ? .ready(targets: [AIExecutionResolution(target: target,
                                                          binding: binding,
                                                          identityConfidence: .strong)],
                         contextPayload: nil,
                         multiServer: false)
                : .blocked(reason: "无目标")
        }
        let provider = AIProviderConfig(kind: .openAI, baseURL: "https://example.invalid",
                                        requiresAPIKey: false)
        let model = AIModelConfig(providerID: provider.id, modelID: "mock")
        let stream = coordinator.run(conversationID: conversationID,
                                     provider: provider,
                                     model: model,
                                     userText: "安装 nginx",
                                     history: [],
                                     mode: .manual,
                                     contextPayload: nil)
        let consumer = Task { @MainActor in
            for try await _ in stream {}
        }
        for _ in 0..<100 where coordinator.pendingApprovals(conversationID: conversationID).isEmpty {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.pendingApprovals(conversationID: conversationID).count == 1)
        consumer.cancel()
        _ = try? await consumer.value
        try await Task.sleep(for: .milliseconds(50))

        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        #expect(task.state == .cancelled)
        #expect(task.steps.first?.state == .cancelled)
        #expect(transport.requests.isEmpty)
        #expect(coordinator.pendingApprovals(conversationID: conversationID).isEmpty)
    }

    @Test("没有可解析的目标时不进入工具执行")
    func noBindingMeansNoTools() async throws {
        let coordinator = AIOpsCoordinator(transport: MockExecutionTransport(),
                                           approvals: AIApprovalManager(),
                                           providerService: MockToolTurnProvider(turns: []))
        coordinator.targetBlockingReason = { _ in "未检测到已连接的 SSH 服务器" }
        let provider = AIProviderConfig(kind: .openAI, requiresAPIKey: false)
        let model = AIModelConfig(providerID: provider.id, modelID: "mock")
        #expect(!coordinator.canHandleTools(conversationID: UUID(),
                                            provider: provider,
                                            model: model,
                                            mode: .manual))
        #expect(!coordinator.canHandleTools(conversationID: UUID(),
                                            provider: provider,
                                            model: model,
                                            mode: .readOnly))
    }
}

// MARK: - 任务仓储

@MainActor
final class AITaskRepositoryTests: XCTestCase {

    private var directory: URL!
    private var path: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-task-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appendingPathComponent("termflow.sqlite").path
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeRepository() throws -> AITaskRepository {
        let db = try AppDatabase.openDatabase(at: path)
        return AITaskRepository(database: db)
    }

    private func makeTask(conversationID: UUID = UUID(),
                          state: AITaskState = .running,
                          targetID: UUID = UUID()) -> AITask {
        var task = AITask(
            conversationID: conversationID,
            targets: [AITaskTarget(configID: targetID, name: "服务器 A", host: "10.0.0.1",
                                   username: "root", port: 22,
                                   runtimeSessionID: UUID(), connectionInstanceID: UUID())],
            providerID: UUID(),
            providerName: "OpenAI",
            modelID: "gpt-test",
            modelName: "GPT Test",
            approvalMode: .manual,
            userRequest: "重启 nginx",
            state: state
        )
        task.startedAt = Date()
        task.append(step: AITaskStep(taskID: task.id, sortKey: 0,
                                     toolName: "restart_service", title: "重启服务",
                                     operationKind: .serviceChange, risk: .medium,
                                     commandText: "systemctl restart nginx",
                                     state: .succeeded,
                                     connectionInstanceID: UUID(),
                                     targetConfigID: targetID))
        return task
    }

    func testInsertLoadAndIsolation() throws {
        let repository = try makeRepository()
        let conversationA = UUID()
        let conversationB = UUID()
        let taskA = makeTask(conversationID: conversationA)
        let taskB = makeTask(conversationID: conversationB)
        try repository.insert(taskA)
        try repository.insert(taskB)

        let loadedA = try repository.loadTasks(conversationID: conversationA)
        XCTAssertEqual(loadedA.count, 1)
        XCTAssertEqual(loadedA.first?.id, taskA.id)
        XCTAssertEqual(loadedA.first?.steps.count, 1)
        XCTAssertEqual(loadedA.first?.steps.first?.stdout, "")

        let loadedB = try repository.loadTasks(conversationID: conversationB)
        XCTAssertEqual(loadedB.count, 1)
        XCTAssertEqual(loadedB.first?.id, taskB.id)
        XCTAssertNotEqual(loadedA.first?.targets.first?.configID,
                          loadedB.first?.targets.first?.configID)
    }

    func testUpdateTaskAndStepPersistsOutput() throws {
        let repository = try makeRepository()
        var task = makeTask()
        try repository.insert(task)

        task.transition(to: .verifying)
        task.transition(to: .completed)
        var step = task.steps[0]
        step.stdout = "nginx restarted"
        step.stderr = ""
        step.exitCode = 0
        step.finishedAt = Date()
        try repository.updateTask(task)
        try repository.updateStep(step)

        let loaded = try repository.loadTasks(conversationID: task.conversationID)
        XCTAssertEqual(loaded.first?.state, .completed)
        XCTAssertEqual(loaded.first?.steps.first?.exitCode, 0)
        XCTAssertEqual(loaded.first?.steps.first?.stdout, "nginx restarted")
    }

    func testRepairUnfinishedTasksMarksInterrupted() throws {
        let repository = try makeRepository()
        var task = makeTask(state: .running)
        task.steps[0].state = .running
        try repository.insert(task)

        let repaired = try repository.repairUnfinishedTasks()
        XCTAssertEqual(repaired, 1)
        let loaded = try repository.loadTasks(conversationID: task.conversationID)
        XCTAssertEqual(loaded.first?.state, .interrupted)
        XCTAssertEqual(loaded.first?.steps.first?.state, .cancelled)
        XCTAssertTrue(loaded.first?.cancelReason.isEmpty == false)
    }

    func testDeleteTasksIsScopedToConversation() throws {
        let repository = try makeRepository()
        let conversationA = UUID()
        let conversationB = UUID()
        try repository.insert(makeTask(conversationID: conversationA))
        try repository.insert(makeTask(conversationID: conversationB))

        try repository.deleteTasks(conversationID: conversationA)
        XCTAssertTrue(try repository.loadTasks(conversationID: conversationA).isEmpty)
        XCTAssertEqual(try repository.loadTasks(conversationID: conversationB).count, 1)

        try repository.deleteAllTasks()
        XCTAssertTrue(try repository.loadRecentTasks().isEmpty)
    }

    private func makeAssociationTask(conversationID: UUID,
                                     createdAt: TimeInterval,
                                     messageID: UUID?,
                                     generationID: UUID? = nil) -> AITask {
        AITask(conversationID: conversationID,
               targets: [],
               providerID: nil, providerName: "", modelID: nil, modelName: "",
               approvalMode: .readOnly,
               userRequest: "",
               createdAt: Date(timeIntervalSince1970: createdAt),
               assistantMessageID: messageID,
               generationID: generationID)
    }

    func testTaskAssociationUsesStableMessageIDAndSupportsMultipleTasks() {
        let conversationID = UUID()
        let m1 = AIConversationMessage(role: .assistant, content: "第一轮",
                                       createdAt: Date(timeIntervalSince1970: 100))
        let m2 = AIConversationMessage(role: .assistant, content: "第二轮",
                                       createdAt: Date(timeIntervalSince1970: 200))
        // 任务创建时间晚于 m1（按旧逻辑会被错误挂到 m2），但显式 ID 指向 m1
        let t1 = makeAssociationTask(conversationID: conversationID, createdAt: 150,
                                     messageID: m1.id, generationID: UUID())
        let t2 = makeAssociationTask(conversationID: conversationID, createdAt: 160,
                                     messageID: m1.id, generationID: UUID())

        let grouped = AITaskAssociation.group(tasks: [t2, t1], messages: [m1, m2])

        XCTAssertEqual(grouped[m1.id]?.map(\.id), [t1.id, t2.id], "同一条消息可承载多个任务")
        XCTAssertNil(grouped[m2.id], "不得因时间更近而串到下一轮")
    }

    func testLegacyTaskFallsBackToNearestMessageInsteadOfLast() {
        let conversationID = UUID()
        let m1 = AIConversationMessage(role: .assistant, content: "早",
                                       createdAt: Date(timeIntervalSince1970: 0))
        let m2 = AIConversationMessage(role: .assistant, content: "晚",
                                       createdAt: Date(timeIntervalSince1970: 1000))
        let legacy = makeAssociationTask(conversationID: conversationID, createdAt: 10,
                                         messageID: nil)

        let grouped = AITaskAssociation.group(tasks: [legacy], messages: [m1, m2])

        XCTAssertEqual(grouped[m1.id]?.map(\.id), [legacy.id])
        XCTAssertNil(grouped[m2.id], "旧任务不得静默挂到最后一条助手消息")
    }
}
