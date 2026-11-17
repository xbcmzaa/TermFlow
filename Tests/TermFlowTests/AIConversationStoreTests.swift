import XCTest
@testable import TermFlow

/// Phase 5 第 3 步：AIAssistantStore 持久化接入
@MainActor
final class AIConversationStoreTests: XCTestCase {

    private var directory: URL!
    private var databasePath: String!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var db: SQLiteDatabase!
    private var repository: AIConversationRepository!

    private var provider: AIProviderConfig!
    private var model: AIModelConfig!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-store-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("termflow.sqlite").path
        suiteName = "termflow.ai.store.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        db = try AppDatabase.openDatabase(at: databasePath)
        repository = AIConversationRepository(database: db)

        provider = AIProviderConfig(kind: .openAI, name: "OpenAI", requiresAPIKey: true)
        model = AIModelConfig(providerID: provider.id, modelID: "gpt-4o-mini",
                              displayName: "GPT-4o mini")
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeStore(streamer: any AIChatStreaming = AIProviderService())
        -> AIAssistantStore {
        AIAssistantStore(streamer: streamer, repository: repository, defaults: defaults)
    }

    private func completed(_ text: String) -> AIChatResponse {
        AIChatResponse(text: text, modelID: model.modelID, usage: nil, requestID: nil)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func seedConversation(title: String,
                                  updatedAt: Date,
                                  messages: [AIConversationMessage])
        throws -> AIConversation {
        let conversation = AIConversation(title: title, messages: [],
                                          createdAt: updatedAt, updatedAt: updatedAt)
        try repository.insertConversation(conversation, messages: messages)
        return conversation
    }

    // MARK: 发送与终态

    func testSendPersistsMessagesTerminalStateAndSnapshot() async throws {
        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)
        let conversationID = store.activeConversationID

        store.draft = "检查磁盘"
        store.send(provider: provider, model: model)
        let start = streamer.latestStart!
        start.yield(.delta("磁盘"))
        start.yield(.delta("充足"))
        start.yield(.completed(completed("磁盘充足"), endReason: .doneMarker))
        start.finish(nil)
        await waitUntil { !store.isGenerating(in: conversationID) }

        let rows = repository.loadMessages(conversationID: conversationID)
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].role, .user)
        XCTAssertEqual(rows[0].content, "检查磁盘")
        XCTAssertEqual(rows[1].role, .assistant)
        XCTAssertEqual(rows[1].content, "磁盘充足")
        XCTAssertEqual(rows[1].state, .complete)
        XCTAssertEqual(rows[1].endReason, .doneMarker)
        XCTAssertEqual(rows[1].providerID, provider.id)
        XCTAssertEqual(rows[1].providerName, "OpenAI")
        XCTAssertEqual(rows[1].modelID, model.modelID)
        XCTAssertEqual(rows[1].modelName, "GPT-4o mini")

        // 模拟重启：历史、Provider 快照与终态均从数据库恢复
        let restarted = makeStore()
        let restored = restarted.conversations.first { $0.id == conversationID }
        XCTAssertEqual(restored?.title, "检查磁盘")
        XCTAssertEqual(restored?.messages.count, 2)
        XCTAssertEqual(restored?.messages.last?.content, "磁盘充足")
        XCTAssertEqual(restored?.messages.last?.state, .complete)
        XCTAssertEqual(restored?.messages.last?.providerName, "OpenAI")
        XCTAssertEqual(restored?.messages.last?.modelName, "GPT-4o mini")
    }

    func testStreamingFlushKeepsMemoryAndDatabaseConsistent() async throws {
        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)
        let conversationID = store.activeConversationID

        store.draft = "流式一致"
        store.send(provider: provider, model: model)
        let start = streamer.latestStart!
        start.yield(.delta("部分内容"))
        await waitUntil {
            store.activeConversation?.messages.last?.content == "部分内容"
        }
        store.flushPendingWrites()

        let streamingRows = repository.loadMessages(conversationID: conversationID)
        XCTAssertEqual(streamingRows.last?.content, "部分内容")
        XCTAssertEqual(streamingRows.last?.state, .streaming)

        start.finish(AIProviderError.transport("connection lost"))
        await waitUntil { !store.isGenerating(in: conversationID) }

        let finalRows = repository.loadMessages(conversationID: conversationID)
        XCTAssertEqual(finalRows.last?.content, "部分内容", "终态不得丢失节流期间内容")
        XCTAssertEqual(finalRows.last?.state, .interrupted)
    }

    func testFailurePersistsInterruptedPartialForRestart() async throws {
        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)
        let conversationID = store.activeConversationID

        store.draft = "会中断"
        store.send(provider: provider, model: model)
        streamer.latestStart!.yield(.delta("半截"))
        streamer.latestStart!.finish(AIProviderError.streamInterrupted)
        await waitUntil { !store.isGenerating(in: conversationID) }

        let restarted = makeStore()
        let message = restarted.conversations.first { $0.id == conversationID }?
            .messages.last { $0.role == .assistant }
        XCTAssertEqual(message?.content, "半截")
        XCTAssertEqual(message?.state, .interrupted)
    }

    // MARK: 对话切换与隔离

    func testSwitchingConversationDoesNotCancelOrCrossWriteGeneration() async throws {
        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)
        let firstID = store.activeConversationID

        store.draft = "第一条"
        store.send(provider: provider, model: model)
        let firstStart = streamer.latestStart!
        firstStart.yield(.delta("A1"))
        await waitUntil {
            store.conversations.first { $0.id == firstID }?
                .messages.last?.content == "A1"
        }

        // 切换对话：后台生成必须继续，且新对话不应出现任何流式内容
        store.newConversation()
        let secondID = store.activeConversationID
        XCTAssertNotEqual(secondID, firstID)
        XCTAssertFalse(store.isGenerating, "新对话自身没有生成任务")
        XCTAssertTrue(store.isGenerating(in: firstID), "原对话生成任务应继续")

        firstStart.yield(.delta("A2"))
        firstStart.yield(.completed(completed("A1A2"), endReason: .doneMarker))
        firstStart.finish(nil)
        await waitUntil { !store.isGenerating(in: firstID) }

        let firstConversation = store.conversations.first { $0.id == firstID }
        XCTAssertEqual(firstConversation?.messages.last?.content, "A1A2")
        XCTAssertEqual(firstConversation?.messages.last?.state, .complete)

        let secondConversation = store.conversations.first { $0.id == secondID }
        XCTAssertTrue(secondConversation?.messages.isEmpty == true, "不得串写到当前对话")
        XCTAssertEqual(repository.loadConversations().count, 1, "空对话不落库")
    }

    // MARK: 删除与活动对话

    func testDeletingActiveConversationSelectsRemaining() throws {
        let older = try seedConversation(
            title: "旧", updatedAt: Date(timeIntervalSince1970: 100),
            messages: [AIConversationMessage(role: .user, content: "旧消息")]
        )
        let newer = try seedConversation(
            title: "新", updatedAt: Date(timeIntervalSince1970: 200),
            messages: [AIConversationMessage(role: .user, content: "新消息")]
        )
        defaults.set(newer.id.uuidString, forKey: "termflow.ai.activeConversation.v1")
        let store = makeStore()
        XCTAssertEqual(store.activeConversationID, newer.id)

        store.deleteConversation(newer.id)

        XCTAssertEqual(store.conversations.map(\.id), [older.id])
        XCTAssertEqual(store.activeConversationID, older.id)
        XCTAssertEqual(repository.loadConversations().count, 1)
        XCTAssertEqual(repository.messageCount(conversationID: newer.id), 0)
    }

    func testDeletingGeneratingConversationCancelsOnlyItsTask() async throws {
        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)
        let firstID = store.activeConversationID
        store.newConversation()
        let secondID = store.activeConversationID
        store.selectConversation(firstID)

        store.draft = "生成中"
        store.send(provider: provider, model: model)
        let start = streamer.latestStart!
        start.yield(.delta("部分"))
        await waitUntil {
            store.conversations.first { $0.id == firstID }?
                .messages.last?.content == "部分"
        }

        store.deleteConversation(firstID)

        XCTAssertFalse(store.conversations.contains { $0.id == firstID })
        XCTAssertFalse(store.isGenerating(in: firstID))
        XCTAssertEqual(store.activeConversationID, secondID)
        XCTAssertEqual(repository.messageCount(conversationID: firstID), 0)

        // 迟到增量不得重新写入或影响剩余对话
        start.yield(.delta("迟到"))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(store.conversations.first { $0.id == secondID }?.messages.isEmpty == true)
    }

    func testClearActiveConversationRemovesPersistedMessages() async throws {
        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)
        let conversationID = store.activeConversationID
        store.draft = "清空我"
        store.send(provider: provider, model: model)
        streamer.latestStart!.yield(.delta("回答"))
        streamer.latestStart!.yield(.completed(completed("回答"), endReason: .doneMarker))
        streamer.latestStart!.finish(nil)
        await waitUntil { !store.isGenerating(in: conversationID) }

        store.clearActiveConversation()

        XCTAssertTrue(store.activeConversation?.messages.isEmpty == true)
        XCTAssertEqual(store.activeConversation?.title, "新对话")
        XCTAssertEqual(repository.messageCount(conversationID: conversationID), 0)
        XCTAssertEqual(repository.loadConversations().first?.title, "新对话")
    }

    // MARK: 重启恢复

    func testRestartRepairsStreamingAndKeepsPartialResponse() throws {
        let conversation = try seedConversation(
            title: "重启恢复", updatedAt: Date(),
            messages: [
                AIConversationMessage(role: .user, content: "问题"),
                AIConversationMessage(role: .assistant, content: "部分响应",
                                      state: .streaming,
                                      providerID: provider.id, providerName: "OpenAI",
                                      modelID: model.modelID, modelName: "GPT-4o mini"),
            ]
        )

        let store = makeStore()
        let restored = store.conversations.first { $0.id == conversation.id }
        XCTAssertEqual(restored?.messages.last?.content, "部分响应")
        XCTAssertEqual(restored?.messages.last?.state, .interrupted)
        XCTAssertEqual(restored?.messages.last?.providerName, "OpenAI")
        XCTAssertEqual(restored?.messages.last?.modelID, model.modelID)

        // 修复已回写数据库，下一次加载仍是 interrupted
        let repaired = repository.loadMessages(conversationID: conversation.id)
        XCTAssertEqual(repaired.last?.state, .interrupted)
    }

    func testActiveConversationRestoredFromDefaults() throws {
        let older = try seedConversation(
            title: "旧", updatedAt: Date(timeIntervalSince1970: 100),
            messages: [AIConversationMessage(role: .user, content: "旧消息")]
        )
        let newer = try seedConversation(
            title: "新", updatedAt: Date(timeIntervalSince1970: 200),
            messages: [AIConversationMessage(role: .user, content: "新消息")]
        )
        defaults.set(older.id.uuidString, forKey: "termflow.ai.activeConversation.v1")

        let store = makeStore()
        XCTAssertEqual(store.activeConversationID, older.id)
        XCTAssertNotEqual(store.activeConversationID, newer.id)

        // 记录失效时回退最近活动对话
        defaults.set(UUID().uuidString, forKey: "termflow.ai.activeConversation.v1")
        let fallback = makeStore()
        XCTAssertEqual(fallback.activeConversationID, newer.id)
    }

    func testMissingProviderPersistsLocalNoticeWithoutGeneration() {
        let store = makeStore()
        let conversationID = store.activeConversationID
        store.draft = "没有模型"
        store.send(provider: nil, model: nil)

        XCTAssertFalse(store.isGenerating)
        let messages = repository.loadMessages(conversationID: conversationID)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages[0].role, .user)
        XCTAssertTrue(messages[1].role == .system && messages[1].content.contains("尚未配置"))
    }

    // MARK: 历史列表数据源

    func testHistoryOrderUpdatesAfterBackgroundGeneration() async throws {
        let older = try seedConversation(
            title: "旧", updatedAt: Date(timeIntervalSince1970: 100),
            messages: [AIConversationMessage(role: .user, content: "旧消息")]
        )
        let newer = try seedConversation(
            title: "新", updatedAt: Date(timeIntervalSince1970: 200),
            messages: [AIConversationMessage(role: .user, content: "新消息")]
        )
        defaults.set(newer.id.uuidString, forKey: "termflow.ai.activeConversation.v1")
        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)
        XCTAssertEqual(store.historyConversations.map(\.id), [newer.id, older.id])

        // 切到旧对话生成，完成后旧对话应回到历史首位
        store.selectConversation(older.id)
        store.draft = "更新旧对话"
        store.send(provider: provider, model: model)
        streamer.latestStart!.yield(.delta("完成"))
        streamer.latestStart!.yield(.completed(completed("完成"), endReason: .doneMarker))
        streamer.latestStart!.finish(nil)
        await waitUntil { !store.isGenerating(in: older.id) }

        XCTAssertEqual(store.historyConversations.first?.id, older.id)
    }

    func testHistoryExcludesEmptyConversations() {
        let store = makeStore()
        XCTAssertTrue(store.historyConversations.isEmpty)
        store.newConversation()
        XCTAssertTrue(store.historyConversations.isEmpty, "空对话不进入历史列表")

        store.draft = "有内容"
        store.send(provider: nil, model: nil)
        XCTAssertEqual(store.historyConversations.count, 1)
    }

    // MARK: 删除全部历史

    func testDeleteAllCancelsRunningGenerationAndClearsEverything() async throws {
        let first = try seedConversation(
            title: "一", updatedAt: Date(timeIntervalSince1970: 100),
            messages: [AIConversationMessage(role: .user, content: "一")]
        )
        let second = try seedConversation(
            title: "二", updatedAt: Date(timeIntervalSince1970: 200),
            messages: [AIConversationMessage(role: .user, content: "二")]
        )
        defaults.set(second.id.uuidString, forKey: "termflow.ai.activeConversation.v1")

        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)
        store.selectConversation(second.id)
        store.draft = "生成中"
        store.send(provider: provider, model: model)
        let start = streamer.latestStart!
        start.yield(.delta("部分"))
        await waitUntil {
            store.conversations.first { $0.id == second.id }?
                .messages.last?.content == "部分"
        }

        store.deleteAllConversations()

        XCTAssertEqual(store.conversations.count, 1)
        XCTAssertTrue(store.conversations[0].messages.isEmpty)
        XCTAssertEqual(store.conversations[0].title, "新对话")
        XCTAssertEqual(store.activeConversationID, store.conversations[0].id)
        XCTAssertFalse(store.isGenerating(in: first.id))
        XCTAssertFalse(store.isGenerating(in: second.id))
        XCTAssertTrue(store.historyConversations.isEmpty)
        XCTAssertTrue(repository.loadConversations().isEmpty)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM ai_message"), 0)

        // 迟到增量不得重建记录
        start.yield(.delta("迟到"))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(store.historyConversations.isEmpty)
        XCTAssertEqual(try db.scalarInt("SELECT COUNT(*) FROM ai_conversation"), 0)
    }

    func testDeletingLastConversationLeavesBlankNewState() throws {
        let conversation = try seedConversation(
            title: "唯一", updatedAt: Date(),
            messages: [AIConversationMessage(role: .user, content: "唯一消息")]
        )
        defaults.set(conversation.id.uuidString, forKey: "termflow.ai.activeConversation.v1")
        let store = makeStore()

        store.deleteConversation(conversation.id)

        XCTAssertEqual(store.conversations.count, 1)
        XCTAssertEqual(store.conversations[0].id, conversation.id)
        XCTAssertTrue(store.conversations[0].messages.isEmpty)
        XCTAssertEqual(store.conversations[0].title, "新对话")
        XCTAssertTrue(store.historyConversations.isEmpty)
        XCTAssertEqual(repository.messageCount(conversationID: conversation.id), 0)
    }

    // MARK: 并行生成

    func testParallelGenerationsInTwoConversationsStayIsolated() async throws {
        let first = try seedConversation(
            title: "一", updatedAt: Date(timeIntervalSince1970: 100),
            messages: [AIConversationMessage(role: .user, content: "一")]
        )
        let second = try seedConversation(
            title: "二", updatedAt: Date(timeIntervalSince1970: 200),
            messages: [AIConversationMessage(role: .user, content: "二")]
        )
        defaults.set(second.id.uuidString, forKey: "termflow.ai.activeConversation.v1")

        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)

        store.selectConversation(first.id)
        store.draft = "问题一"
        store.send(provider: provider, model: model)
        let firstStart = streamer.allStarts.last!

        store.selectConversation(second.id)
        store.draft = "问题二"
        store.send(provider: provider, model: model)
        let secondStart = streamer.allStarts.last!
        XCTAssertEqual(streamer.allStarts.count, 2, "两个对话应各自拥有独立生成任务")

        // 交错增量：各写各的对话
        secondStart.yield(.delta("B1"))
        firstStart.yield(.delta("A1"))
        secondStart.yield(.delta("B2"))
        firstStart.yield(.delta("A2"))
        firstStart.yield(.completed(completed("A1A2"), endReason: .doneMarker))
        secondStart.yield(.completed(completed("B1B2"), endReason: .doneMarker))
        firstStart.finish(nil)
        secondStart.finish(nil)
        await waitUntil {
            !store.isGenerating(in: first.id) && !store.isGenerating(in: second.id)
        }

        let firstAssistant = store.conversations.first { $0.id == first.id }?
            .messages.last { $0.role == .assistant }
        let secondAssistant = store.conversations.first { $0.id == second.id }?
            .messages.last { $0.role == .assistant }
        XCTAssertEqual(firstAssistant?.content, "A1A2")
        XCTAssertEqual(secondAssistant?.content, "B1B2")

        let firstDB = repository.loadMessages(conversationID: first.id)
        let secondDB = repository.loadMessages(conversationID: second.id)
        XCTAssertEqual(firstDB.last?.content, "A1A2")
        XCTAssertEqual(secondDB.last?.content, "B1B2")
        XCTAssertFalse(firstDB.contains { $0.content.contains("B1") || $0.content.contains("B2") })
        XCTAssertFalse(secondDB.contains { $0.content.contains("A1") || $0.content.contains("A2") })
    }

    // MARK: 删除全部历史

    func testDeleteAllFailureKeepsHistoryAndRunningGeneration() async throws {
        let first = try seedConversation(
            title: "一", updatedAt: Date(timeIntervalSince1970: 100),
            messages: [AIConversationMessage(role: .user, content: "一")]
        )
        let second = try seedConversation(
            title: "二", updatedAt: Date(timeIntervalSince1970: 200),
            messages: [AIConversationMessage(role: .user, content: "二")]
        )
        defaults.set(second.id.uuidString, forKey: "termflow.ai.activeConversation.v1")

        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)
        store.draft = "生成中"
        store.send(provider: provider, model: model)
        let start = streamer.latestStart!
        start.yield(.delta("部分"))
        await waitUntil {
            store.conversations.first { $0.id == second.id }?
                .messages.last?.content == "部分"
        }

        try db.exec("""
            CREATE TRIGGER fail_ai_delete_all BEFORE DELETE ON ai_conversation
            BEGIN SELECT RAISE(ABORT, 'forced'); END;
            """)

        store.deleteAllConversations()

        XCTAssertNotNil(store.persistenceFailureMessage, "删除全部失败必须提示")
        XCTAssertEqual(Set(store.conversations.map(\.id)), Set([first.id, second.id]))
        XCTAssertTrue(store.isGenerating(in: second.id), "失败时原生成任务应保留")
        XCTAssertEqual(repository.loadConversations().count, 2)

        // 原任务继续写入原对话，未被删除全部操作打断
        start.yield(.delta("继续"))
        start.yield(.completed(completed("部分继续"), endReason: .doneMarker))
        start.finish(nil)
        await waitUntil { !store.isGenerating(in: second.id) }

        let messages = repository.loadMessages(conversationID: second.id)
        XCTAssertEqual(messages.last?.content, "部分继续")
        XCTAssertEqual(messages.last?.state, .complete)
    }


    func testDeleteFailureKeepsMemoryAndShowsBanner() throws {
        let first = try seedConversation(
            title: "一", updatedAt: Date(timeIntervalSince1970: 100),
            messages: [AIConversationMessage(role: .user, content: "一")]
        )
        let second = try seedConversation(
            title: "二", updatedAt: Date(timeIntervalSince1970: 200),
            messages: [AIConversationMessage(role: .user, content: "二")]
        )
        defaults.set(second.id.uuidString, forKey: "termflow.ai.activeConversation.v1")
        let store = makeStore()
        try db.exec("""
            CREATE TRIGGER fail_ai_delete BEFORE DELETE ON ai_conversation
            BEGIN SELECT RAISE(ABORT, 'forced'); END;
            """)

        store.deleteConversation(second.id)

        XCTAssertNotNil(store.persistenceFailureMessage)
        XCTAssertEqual(Set(store.conversations.map(\.id)), Set([first.id, second.id]))
        XCTAssertEqual(store.activeConversationID, second.id)

        store.dismissPersistenceFailure()
        XCTAssertNil(store.persistenceFailureMessage)
    }

    func testWriteFailureShowsBannerButKeepsStreamingText() async throws {
        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)
        let conversationID = store.activeConversationID
        try db.exec("""
            CREATE TRIGGER fail_ai_update BEFORE UPDATE ON ai_message
            BEGIN SELECT RAISE(ABORT, 'forced'); END;
            """)

        store.draft = "写入失败"
        store.send(provider: provider, model: model)
        let start = streamer.latestStart!
        start.yield(.delta("部分内容"))
        await waitUntil {
            store.activeConversation?.messages.last?.content == "部分内容"
        }
        store.flushPendingWrites()

        XCTAssertNotNil(store.persistenceFailureMessage, "写入失败必须提示，不能静默")
        XCTAssertEqual(store.activeConversation?.messages.last?.content, "部分内容")

        start.finish(nil)
        await waitUntil { !store.isGenerating(in: conversationID) }
    }

    // MARK: 目标服务器选择（第四阶段 A）

    func testTargetServerSelectionIsPerConversation() async throws {
        let seeded = try seedConversation(
            title: "已持久化对话",
            updatedAt: Date(),
            messages: [AIConversationMessage(role: .user, content: "你好")]
        )
        let store = makeStore()
        store.selectConversation(seeded.id)
        let targetA = UUID()
        store.setTargetServer(targetA)
        XCTAssertEqual(store.activeTargetConfigID, targetA)

        store.newConversation()
        XCTAssertNil(store.activeTargetConfigID, "新对话不继承其他对话的目标服务器")
        let targetB = UUID()
        store.setTargetServer(targetB)
        XCTAssertEqual(store.activeTargetConfigID, targetB)

        store.selectConversation(seeded.id)
        XCTAssertEqual(store.activeTargetConfigID, targetA, "每个对话独立保存目标服务器")

        // 重启恢复：选择随对话持久化，但不含任何身份绑定
        let reloaded = makeStore()
        XCTAssertEqual(reloaded.activeTargetConfigID, targetA)
        XCTAssertEqual(reloaded.activeConversation?.messages.isEmpty, false, "消息照常恢复")
    }

    func testClearingConversationClearsTargetSelection() throws {
        let seeded = try seedConversation(
            title: "待清空",
            updatedAt: Date(),
            messages: [AIConversationMessage(role: .user, content: "你好")]
        )
        let store = makeStore()
        store.selectConversation(seeded.id)
        store.setTargetServer(UUID())

        store.clearActiveConversation()

        XCTAssertNil(store.activeTargetConfigID)
        XCTAssertNil(repository.loadConversations().first { $0.id == seeded.id }?.targetConfigID,
                     "清空对话必须同步清空持久化的目标服务器选择")
    }

    func testTargetSelectionPersistsWithFirstMessage() async throws {
        let streamer = ControlledStreamer()
        let store = makeStore(streamer: streamer)
        let conversationID = store.activeConversationID
        let target = UUID()
        store.setTargetServer(target)
        store.draft = "首次发送"

        store.send(provider: provider, model: model)
        let start = streamer.latestStart!
        start.yield(.completed(completed("好"), endReason: .doneMarker))
        start.finish(nil)
        await waitUntil { !store.isGenerating(in: conversationID) }

        let reloaded = makeStore()
        XCTAssertEqual(reloaded.activeConversation?.targetConfigID, target,
                       "首次落库的对话应一并保存目标服务器选择")
    }

    // MARK: schema 16 会话模型选择

    func testModelSelectionIsPerConversationAndSurvivesReload() throws {
        let older = try seedConversation(title: "会话 A",
                                         updatedAt: Date(timeIntervalSince1970: 1_000),
                                         messages: [])
        let newer = try seedConversation(title: "会话 B",
                                         updatedAt: Date(timeIntervalSince1970: 2_000),
                                         messages: [])
        let store = makeStore()

        store.selectConversation(older.id)
        XCTAssertNil(store.activeProviderID, "未选择时应跟随全局默认")
        store.setModelSelection(providerID: provider.id, modelID: model.modelID)
        XCTAssertEqual(store.activeProviderID, provider.id)
        XCTAssertEqual(store.activeModelID, model.modelID)

        store.selectConversation(newer.id)
        XCTAssertNil(store.activeProviderID, "其他会话不应继承模型选择")
        XCTAssertNil(store.activeModelID)

        store.selectConversation(older.id)
        XCTAssertEqual(store.activeModelID, model.modelID)

        let reloaded = makeStore()
        XCTAssertEqual(reloaded.activeProviderID, provider.id,
                       "重启后应恢复会话模型选择")
        XCTAssertEqual(reloaded.activeModelID, model.modelID)
    }

    func testModelSelectionNormalizesIncompletePairAndClears() throws {
        let conversation = try seedConversation(title: "模型清空",
                                                updatedAt: Date(),
                                                messages: [])
        let store = makeStore()
        XCTAssertEqual(store.activeConversationID, conversation.id)

        // 只给服务提供方、模型为空 → 成对视为未选择
        store.setModelSelection(providerID: provider.id, modelID: "  ")
        XCTAssertNil(store.activeProviderID)
        XCTAssertNil(store.activeModelID)
        XCTAssertNil(repository.loadConversations().first?.providerID)

        // 正常选择后清空
        store.setModelSelection(providerID: provider.id, modelID: model.modelID)
        XCTAssertEqual(store.activeModelID, model.modelID)
        store.setModelSelection(providerID: nil, modelID: nil)
        XCTAssertNil(store.activeProviderID)
        XCTAssertNil(store.activeModelID)
        XCTAssertNil(repository.loadConversations().first?.modelID)
    }
}
