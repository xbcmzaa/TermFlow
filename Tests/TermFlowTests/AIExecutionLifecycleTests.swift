import Foundation
import Testing
@testable import TermFlow

// MARK: - 7.1 远端进程超时 / 取消生命周期

@MainActor
private final class TextCollector {
    var value = ""
}

@MainActor
@Suite("远端执行状态生命周期")
struct AIExecutionLifecycleTests {

    @Test("包装脚本中和输出中的标记前缀，防止命令读取 $0 伪造退出码")
    func wrapperSanitizesMarkers() {
        let script = AIExecScript.wrap(command: "cat \"$0\"",
                                       stdoutLimit: 1024,
                                       stderrLimit: 1024,
                                       token: "abc")
        #expect(script.contains("s/___XT_/___XT_REDACTED_/g"))
        #expect(script.contains("LC_ALL=C sed"))
    }

    @Test("缺少 SIZE 标记或尾流不完整时不视为 confirmedExited")
    func partialMarkersAreIncomplete() {
        let token = "abc"
        let text = """
        ___XT_abc_OUT_BEGIN___
        hi
        ___XT_abc_OUT_END___
        ___XT_abc_ERR_BEGIN___
        ___XT_abc_ERR_END___
        ___XT_abc_EXIT:0___
        """
        let parsed = AIExecScript.parse(text, token: token,
                                        stdoutLimit: 16, stderrLimit: 16)
        #expect(parsed.sawExitMarker)
        #expect(!parsed.sawSizeMarker)
        #expect(!parsed.markersComplete)
    }

    @Test("错误分类：只有发送前的错误可以确定远端未执行")
    func errorClassification() {
        #expect(AIExecutionError.commandTimeout.remoteMayStillRun)
        #expect(AIExecutionError.cancelled.remoteMayStillRun)
        #expect(AIExecutionError.channelInterrupted.remoteMayStillRun)
        #expect(AIExecutionError.outputIncomplete.remoteMayStillRun)
        #expect(!AIExecutionError.authenticationFailed.remoteMayStillRun)
        #expect(!AIExecutionError.connectionFailed.remoteMayStillRun)
        #expect(!AIExecutionError.invalidConfiguration.remoteMayStillRun)
    }

    @Test("网关：超时标记远端未知，不标记为成功执行")
    func gatewayTimeoutReportsUnknown() async {
        let transport = MockExecutionTransport(result: .failure(.commandTimeout))
        let gateway = AIExecutionGateway(transport: transport,
                                         approvals: AIApprovalManager(waitTimeout: 1))
        let validator = MockBindingValidator()
        gateway.bindingValidator = validator

        let target = TestFixtures.target()
        let conversationID = UUID()
        let operation = AIOperation(kind: .serviceChange, risk: .medium,
                                    summary: "重启服务", isPrivileged: false)
        let (task, step) = TestFixtures.taskAndStep(conversationID: conversationID,
                                                    mode: .manual,
                                                    operation: operation,
                                                    target: target)
        let plan = TestFixtures.plan(operation: operation)
        let outcome = await gateway.execute(plan: plan,
                                            task: task,
                                            step: step,
                                            mode: .fullAccess,
                                            target: target,
                                            binding: TestFixtures.binding(
                                                conversationID: conversationID,
                                                target: target))
        #expect(outcome.remoteState == .unknown)
        #expect(outcome.result == nil)
        #expect(outcome.errorText?.contains("状态未知") == true)
        #expect(transport.requests.count == 1)
    }

    @Test("协调器：有副作用步骤超时 → 任务中断且不自动重试")
    func coordinatorStopsAfterUnknownSideEffect() async throws {
        let transport = MockExecutionTransport(result: .failure(.commandTimeout))
        let approvals = AIApprovalManager(waitTimeout: 5)
        let providerMock = MockToolTurnProvider(turns: [
            AIToolTurn(text: nil,
                       toolCalls: [AIToolCall(id: "c1", name: "install_package",
                                              argumentsJSON: #"{"name":"nginx"}"#)],
                       finishReason: "tool_calls"),
            AIToolTurn(text: nil,
                       toolCalls: [AIToolCall(id: "c2", name: "install_package",
                                              argumentsJSON: #"{"name":"nginx"}"#)],
                       finishReason: "tool_calls"),
            AIToolTurn(text: "已尝试安装。", toolCalls: [], finishReason: "stop")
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
        let collector = TextCollector()
        let consumer = Task { @MainActor in
            for try await event in stream {
                if case .delta(let delta) = event { collector.value += delta }
            }
        }
        var request: AIApprovalRequest?
        for _ in 0..<100 {
            request = coordinator.pendingApprovals(conversationID: conversationID).first
            if request != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        coordinator.approve(requestID: try #require(request).id)
        try await consumer.value

        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        #expect(task.state == .interrupted)
        #expect(task.steps.count == 1, "状态未知后不得继续执行后续步骤")
        #expect(task.steps[0].state == .unknown)
        #expect(task.steps[0].errorMessage.contains("状态未知"))
        #expect(task.steps[0].approvalNote == "remote_state_unknown")
        #expect(transport.requests.count == 1, "不得自动重复有副作用的调用")
        #expect(collector.value.contains("远端状态未知"))
        #expect(collector.value.contains("人工核对"))
    }

    @Test("协调器：取消审批后执行阶段报取消，也记录远端未知")
    func cancelledExecutionIsUnknown() async throws {
        let transport = MockExecutionTransport(result: .failure(.cancelled))
        let approvals = AIApprovalManager(waitTimeout: 5)
        let providerMock = MockToolTurnProvider(turns: [
            AIToolTurn(text: nil,
                       toolCalls: [AIToolCall(id: "c1", name: "install_package",
                                              argumentsJSON: #"{"name":"nginx"}"#)],
                       finishReason: "tool_calls"),
            AIToolTurn(text: "已取消。", toolCalls: [], finishReason: "stop")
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
                                     userText: "重启 nginx",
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
        coordinator.approve(requestID: try #require(request).id)
        // 执行阶段被取消时流会以 .cancelled 结束，这里只关心任务记录
        do { try await consumer.value } catch { }

        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        #expect(task.steps.first?.state == .unknown)
        #expect(task.state == .cancelled)
        #expect(task.cancelReason.contains("远端状态未知"))
    }

    @Test("协调器：命令已下发后取消，步骤必须标记为远端未知")
    func cancelAfterExecutionStartedMarksUnknown() async throws {
        let transport = MockExecutionTransport()
        transport.delay = .seconds(30)
        let approvals = AIApprovalManager(waitTimeout: 5)
        let providerMock = MockToolTurnProvider(turns: [
            AIToolTurn(text: nil,
                       toolCalls: [AIToolCall(id: "c1", name: "install_package",
                                              argumentsJSON: #"{"name":"nginx"}"#)],
                       finishReason: "tool_calls"),
            AIToolTurn(text: "结束", toolCalls: [], finishReason: "stop")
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
        coordinator.approve(requestID: try #require(request).id)
        // 等待命令真正下发（步骤进入 running）
        for _ in 0..<100 {
            if coordinator.activeTask(conversationID: conversationID)?.steps.first?.state == .running {
                break
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(coordinator.activeTask(conversationID: conversationID)?.steps.first?.state == .running)

        coordinator.cancelForContextChange(conversationID: conversationID, reason: "测试中断")
        do { try await consumer.value } catch { }

        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        #expect(task.state == .cancelled)
        #expect(task.steps.first?.state == .unknown)
        #expect(task.steps.first?.errorMessage.contains("远端进程状态未知") == true)
        #expect(transport.requests.count == 1, "不得自动重复有副作用的调用")
    }

    @Test("存在未核对的远端未知变更：阻止一切新变更，只读检查仍可执行")
    func unresolvedUnknownBlocksAllMutations() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("phase11-unknown-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = AITaskRepository(
            database: try AppDatabase.openDatabase(at: directory.appendingPathComponent("t.sqlite").path)
        )
        let conversationID = UUID()
        let targetID = UUID()
        var old = AITask(conversationID: conversationID,
                         targets: [AITaskTarget(configID: targetID, name: "server", host: "10.0.0.9",
                                                username: "root", port: 22)],
                         providerID: UUID(), providerName: "p",
                         modelID: "m", modelName: "m",
                         approvalMode: .manual,
                         userRequest: "旧任务")
        old.transition(to: .cancelled, reason: "连接中断")
        try repository.insert(old)
        var step = AITaskStep(taskID: old.id,
                              sortKey: 0,
                              toolName: "execute_shell_command",
                              title: "执行 Shell 命令",
                              operationKind: .unknown,
                              risk: .high,
                              commandText: "sleep 120",
                              state: .unknown,
                              approvalState: .approved,
                              connectionInstanceID: nil,
                              targetConfigID: targetID)
        step.approvalNote = "remote_state_unknown"
        try repository.insertStep(step)

        let transport = MockExecutionTransport()
        let coordinator = AIOpsCoordinator(repository: repository,
                                           transport: transport,
                                           approvals: AIApprovalManager(waitTimeout: 5),
                                           providerService: MockToolTurnProvider(turns: [
                                            AIToolTurn(text: nil,
                                                       toolCalls: [AIToolCall(id: "c1", name: "execute_shell_command",
                                                                              argumentsJSON: #"{"command":"sleep 120"}"#)],
                                                       finishReason: "tool_calls"),
                                            AIToolTurn(text: "已停止变更。", toolCalls: [], finishReason: "stop")
                                           ]))
        let target = TestFixtures.target(configID: targetID)
        let binding = TestFixtures.binding(conversationID: conversationID, target: target)
        coordinator.prepareExecution = { _ in
            .ready(targets: [AIExecutionResolution(target: target,
                                                    binding: binding,
                                                    identityConfidence: .strong)],
                   contextPayload: nil,
                   multiServer: false)
        }
        let provider = AIProviderConfig(kind: .openAI, baseURL: "https://example.invalid",
                                        requiresAPIKey: false)
        let model = AIModelConfig(providerID: provider.id, modelID: "mock")
        let stream = coordinator.run(conversationID: conversationID,
                                     provider: provider,
                                     model: model,
                                     userText: "再次写入",
                                     history: [],
                                     mode: .manual,
                                     contextPayload: nil)
        for try await _ in stream {}

        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        let blocked = try #require(task.steps.first)
        #expect(blocked.state == .rejected)
        #expect(blocked.errorMessage.contains("远端状态未知"))
        #expect(transport.requests.isEmpty, "不得在未核对前执行新的变更")
        #expect(coordinator.pendingApprovals(conversationID: conversationID).isEmpty,
                "被阻止的变更不应进入审批")
    }

    @Test("跨重启：历史未知任务可被列出并一次性人工核对")
    func acknowledgeHistoricalUnknownAfterRestart() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("phase11-ack-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = AITaskRepository(
            database: try AppDatabase.openDatabase(at: directory.appendingPathComponent("t.sqlite").path)
        )
        let conversationID = UUID()
        var old = AITask(conversationID: conversationID,
                         targets: [AITaskTarget(configID: UUID(), name: "server",
                                                host: "10.0.0.9", username: "root", port: 22)],
                         providerID: UUID(), providerName: "p",
                         modelID: "m", modelName: "m",
                         approvalMode: .manual,
                         userRequest: "旧任务")
        old.transition(to: .cancelled, reason: "连接中断")
        try repository.insert(old)
        var step = AITaskStep(taskID: old.id, sortKey: 0,
                              toolName: "execute_shell_command",
                              title: "执行 Shell 命令",
                              operationKind: .unknown, risk: .high,
                              commandText: "sleep 120", state: .unknown,
                              approvalState: .approved,
                              connectionInstanceID: nil, targetConfigID: nil)
        step.approvalNote = "remote_state_unknown"
        try repository.insertStep(step)

        let coordinator = AIOpsCoordinator(repository: repository,
                                           transport: MockExecutionTransport(),
                                           approvals: AIApprovalManager(waitTimeout: 1),
                                           providerService: MockToolTurnProvider(turns: []))
        #expect(coordinator.tasksWithUnresolvedUnknown(conversationID: conversationID).count == 1)

        coordinator.acknowledgeAllUnknown(conversationID: conversationID)

        #expect(coordinator.tasksWithUnresolvedUnknown(conversationID: conversationID).isEmpty)
        let reloaded = try #require(try repository.loadTasks(conversationID: conversationID, limit: 5).first)
        #expect(reloaded.steps.first?.approvalNote == "manually_verified")
        #expect(reloaded.steps.first?.state == .unknown, "核对只解除限制，不改写未知状态")
    }

    @Test("未知状态按服务器隔离：A 的未知变更不阻断 B 的变更")
    func unknownStateIsIsolatedPerServer() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("phase12-isolation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let repository = AITaskRepository(
            database: try AppDatabase.openDatabase(at: directory.appendingPathComponent("t.sqlite").path)
        )
        let conversationID = UUID()
        let serverA = UUID()
        let serverB = UUID()
        var old = AITask(conversationID: conversationID,
                         targets: [AITaskTarget(configID: serverA, name: "web-01",
                                                host: "10.0.0.8", username: "root", port: 22)],
                         providerID: UUID(), providerName: "p",
                         modelID: "m", modelName: "m",
                         approvalMode: .fullAccess,
                         userRequest: "A 上的旧任务")
        old.transition(to: .cancelled, reason: "连接中断")
        try repository.insert(old)
        var step = AITaskStep(taskID: old.id, sortKey: 0,
                              toolName: "execute_shell_command",
                              title: "执行 Shell 命令",
                              operationKind: .unknown, risk: .high,
                              commandText: "sleep 120", state: .unknown,
                              approvalState: .approved,
                              connectionInstanceID: nil, targetConfigID: serverA)
        step.approvalNote = "remote_state_unknown"
        try repository.insertStep(step)

        // 未知状态只归属 A 服务器
        let probe = AIOpsCoordinator(repository: repository,
                                     transport: MockExecutionTransport(),
                                     approvals: AIApprovalManager(waitTimeout: 1),
                                     providerService: MockToolTurnProvider(turns: []))
        let blocks = probe.unknownServerBlocks(conversationID: conversationID)
        #expect(blocks.count == 1)
        #expect(blocks.first?.configID == serverA)

        // 目标是 B：不应被 A 的未知状态阻断
        let transport = MockExecutionTransport()
        let coordinator = AIOpsCoordinator(repository: repository,
                                           transport: transport,
                                           approvals: AIApprovalManager(waitTimeout: 5),
                                           providerService: MockToolTurnProvider(turns: [
                                            AIToolTurn(text: nil,
                                                       toolCalls: [AIToolCall(id: "c1", name: "execute_shell_command",
                                                                              argumentsJSON: #"{"command":"echo ok"}"#)],
                                                       finishReason: "tool_calls"),
                                            AIToolTurn(text: "已在 B 上执行。", toolCalls: [], finishReason: "stop")
                                           ]))
        let targetB = TestFixtures.target(configID: serverB)
        let binding = TestFixtures.binding(conversationID: conversationID, target: targetB)
        coordinator.prepareExecution = { _ in
            .ready(targets: [AIExecutionResolution(target: targetB,
                                                   binding: binding,
                                                   identityConfidence: .strong)],
                   contextPayload: nil,
                   multiServer: false)
        }
        let provider = AIProviderConfig(kind: .openAI, baseURL: "https://example.invalid",
                                        requiresAPIKey: false)
        let model = AIModelConfig(providerID: provider.id, modelID: "mock")
        let stream = coordinator.run(conversationID: conversationID,
                                     provider: provider,
                                     model: model,
                                     userText: "在 B 上写入",
                                     history: [],
                                     mode: .fullAccess,
                                     contextPayload: nil)
        for try await _ in stream {}

        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        let firstStep = try #require(task.steps.first)
        #expect(firstStep.state != .rejected, "B 服务器不应被 A 的未知状态阻断")
        #expect(transport.requests.count == 1, "B 服务器应正常执行变更")

        // 核对 A：只解除 A 的限制，未知状态本身不被改写
        coordinator.acknowledgeAllUnknown(conversationID: conversationID, configID: serverA)
        #expect(coordinator.unknownServerBlocks(conversationID: conversationID).isEmpty)
        let reloaded = try repository.loadTasks(conversationID: conversationID, limit: 10)
        let oldStep = try #require(reloaded.first { $0.id == old.id }?.steps.first)
        #expect(oldStep.state == .unknown, "核对不得把未知改写成成功")
        #expect(oldStep.approvalNote == "manually_verified")
    }
}
