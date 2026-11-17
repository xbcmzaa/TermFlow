import Foundation
import Testing
import XCTest
@testable import TermFlow

// MARK: - AI 面板新能力（多服务器选择 / 计划模式）

@MainActor
@Suite("AI 面板新能力")
struct AIPanelCapabilitiesTests {

    @Test("对话存储：多服务器选择与计划模式可往返")
    func conversationMultiTargetRoundtrip() throws {
        let path = NSTemporaryDirectory() + "ai-panel-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        let db = try AppDatabase.openDatabase(at: path)
        let repository = AIConversationRepository(database: db)

        let first = UUID()
        let second = UUID()
        var conversation = AIConversation(targetConfigIDs: [first, second],
                                           approvalMode: .manual,
                                           planningMode: true)
        try repository.insertConversation(conversation)
        conversation.targetConfigIDs = [second]
        try repository.updateConversationTargets(id: conversation.id, targetConfigIDs: [second])
        try repository.updateConversationPlanningMode(id: conversation.id, enabled: false)

        let loaded = try #require(try repository.loadConversationsOrThrow().first {
            $0.id == conversation.id
        })
        #expect(loaded.targetConfigIDs == [second])
        #expect(loaded.targetConfigID == second)
        #expect(loaded.planningMode == false)
        #expect(loaded.approvalMode == .manual)
    }

    @Test("计划模式：变更工具被阻断，不发往执行通道")
    func planningModeBlocksMutations() async throws {
        let transport = MockExecutionTransport()
        let approvals = AIApprovalManager(waitTimeout: 5)
        let providerMock = MockToolTurnProvider(turns: [
            AIToolTurn(text: nil,
                       toolCalls: [AIToolCall(id: "c1", name: "install_package",
                                              argumentsJSON: #"{"name":"nginx"}"#)],
                       finishReason: "tool_calls"),
            AIToolTurn(text: "计划已给出。", toolCalls: [], finishReason: "stop")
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
        coordinator.isPlanningMode = { _ in true }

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
        var text = ""
        for try await event in stream {
            if case .delta(let delta) = event { text += delta }
        }

        #expect(text.contains("计划已给出"))
        #expect(transport.requests.isEmpty, "计划模式不得执行任何变更命令")
        #expect(approvals.pendingRequests.isEmpty)
        let task = try #require(coordinator.activeTask(conversationID: conversationID))
        #expect(task.steps.first?.state == .rejected)
        #expect(task.steps.first?.errorMessage.contains("计划模式") == true)
    }
}
