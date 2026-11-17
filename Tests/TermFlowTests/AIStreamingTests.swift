import XCTest
@testable import TermFlow

/// 可控的假流：测试可精确控制增量、协议终止、完成与错误
final class ControlledStreamer: AIChatStreaming, @unchecked Sendable {
    struct Start {
        let provider: AIProviderConfig
        let model: AIModelConfig
        let yield: (AIStreamEvent) -> Void
        let finish: (Error?) -> Void
    }

    private let lock = NSLock()
    private var startsStorage: [Start] = []

    var allStarts: [Start] {
        lock.lock()
        defer { lock.unlock() }
        return startsStorage
    }

    var latestStart: Start? { allStarts.last }

    func stream(provider: AIProviderConfig,
                model: AIModelConfig,
                messages: [AIChatMessage]) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let start = Start(
                provider: provider,
                model: model,
                yield: { continuation.yield($0) },
                finish: { error in
                    if let error { continuation.finish(throwing: error) }
                    else { continuation.finish() }
                }
            )
            lock.lock()
            startsStorage.append(start)
            lock.unlock()
        }
    }
}

@MainActor
final class AIStreamingTests: XCTestCase {

    private var provider: AIProviderConfig!
    private var model: AIModelConfig!

    override func setUp() async throws {
        provider = AIProviderConfig(kind: .ollama, name: "Local", requiresAPIKey: false)
        model = AIModelConfig(providerID: provider.id, modelID: "test-model")
    }

    private func makeStore() -> (AIAssistantStore, ControlledStreamer) {
        let streamer = ControlledStreamer()
        return (AIAssistantStore(streamer: streamer), streamer)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<80 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func completedResponse(_ text: String) -> AIChatResponse {
        AIChatResponse(text: text, modelID: model.modelID, usage: nil, requestID: nil)
    }

    // 1. 正常收到协议终止事件
    func testStreamingAccumulatesAndCompletes() async {
        let (store, streamer) = makeStore()
        store.draft = "你好"
        store.send(provider: provider, model: model)
        XCTAssertTrue(store.isGenerating)

        let start = streamer.latestStart!
        start.yield(.delta("你"))
        start.yield(.delta("好"))
        start.yield(.completed(completedResponse("你好"), endReason: .doneMarker))
        start.finish(nil)

        await waitUntil { !store.isGenerating }
        let last = store.activeConversation?.messages.last
        XCTAssertEqual(last?.role, .assistant)
        XCTAssertEqual(last?.content, "你好")
        XCTAssertEqual(last?.state, .complete)
        XCTAssertEqual(last?.endReason, .doneMarker)
    }

    // 3. 收到部分文本后网络断开 → interrupted，文本保留
    func testPartialThenNetworkDropMarksInterruptedAndKeepsText() async {
        let (store, streamer) = makeStore()
        store.draft = "断开"
        store.send(provider: provider, model: model)

        let start = streamer.latestStart!
        start.yield(.delta("部分内容"))
        await Task.yield()
        start.finish(AIProviderError.transport("connection lost"))
        await waitUntil { !store.isGenerating }

        let assistant = store.activeConversation?.messages.last
        XCTAssertEqual(assistant?.content, "部分内容")
        XCTAssertEqual(assistant?.state, .interrupted)
        XCTAssertFalse(store.activeConversation?.messages.contains {
            $0.role == .system && $0.content.contains("生成失败")
        } == true)
    }

    // 4. 尚未收到文本时网络断开 → failed（没有可用响应）
    func testNetworkDropWithoutTextMarksFailed() async {
        let (store, streamer) = makeStore()
        store.draft = "无响应"
        store.send(provider: provider, model: model)

        streamer.latestStart!.finish(AIProviderError.transport("connection lost"))
        await waitUntil { !store.isGenerating }

        let messages = store.activeConversation?.messages ?? []
        let assistant = messages.last { $0.role == .assistant }
        XCTAssertEqual(assistant?.content, "")
        XCTAssertEqual(assistant?.state, .failed)
        XCTAssertTrue(messages.contains { $0.role == .system && $0.content.contains("生成失败") })
    }

    // 5. 用户主动停止 → cancelled，与网络中断区分
    func testStopKeepsReceivedTextAndMarksCancelled() async {
        let (store, streamer) = makeStore()
        store.draft = "生成一半"
        store.send(provider: provider, model: model)

        let start = streamer.latestStart!
        start.yield(.delta("部分内容"))
        await waitUntil { store.activeConversation?.messages.last?.content == "部分内容" }
        store.stopGenerating()

        let stopped = store.activeConversation?.messages.last
        XCTAssertEqual(stopped?.content, "部分内容")
        XCTAssertEqual(stopped?.state, .cancelled)
        XCTAssertFalse(store.isGenerating)

        // 停止后迟到的增量不得写入
        start.yield(.delta("迟到"))
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(store.activeConversation?.messages.last?.content, "部分内容")
        XCTAssertEqual(store.activeConversation?.messages.last?.state, .cancelled)
    }

    // 6. 请求超时：有部分文本 → interrupted，保留文本并显示超时原因
    func testTimeoutWithPartialTextMarksInterruptedAndKeepsText() async {
        let (store, streamer) = makeStore()
        store.draft = "超时"
        store.send(provider: provider, model: model)

        let start = streamer.latestStart!
        start.yield(.delta("部分"))
        await Task.yield()
        start.finish(AIProviderError.timeout)
        await waitUntil { !store.isGenerating }

        let messages = store.activeConversation?.messages ?? []
        let assistant = messages.last { $0.role == .assistant }
        XCTAssertEqual(assistant?.content, "部分")
        XCTAssertEqual(assistant?.state, .interrupted)
        XCTAssertTrue(messages.contains { $0.role == .system && $0.content.contains("生成超时") })
        XCTAssertTrue(messages.contains { $0.role == .system && $0.content.contains("请求超时") })
    }

    // 6b. 请求超时：无文本 → failed，并显示超时原因
    func testTimeoutWithoutTextMarksFailed() async {
        let (store, streamer) = makeStore()
        store.draft = "超时无内容"
        store.send(provider: provider, model: model)

        streamer.latestStart!.finish(AIProviderError.timeout)
        await waitUntil { !store.isGenerating }

        let messages = store.activeConversation?.messages ?? []
        let assistant = messages.last { $0.role == .assistant }
        XCTAssertEqual(assistant?.content, "")
        XCTAssertEqual(assistant?.state, .failed)
        XCTAssertTrue(messages.contains { $0.role == .system && $0.content.contains("请求超时") })
    }

    // 7. HTTP 401 / 429 / 500 → failed
    func testHTTPFailuresMarkFailed() async {
        let failures: [AIProviderError] = [
            .unauthorized,
            .rateLimited(retryAfter: 5),
            .httpStatus(500, "internal"),
        ]
        for error in failures {
            let (store, streamer) = makeStore()
            store.draft = "失败"
            store.send(provider: provider, model: model)
            streamer.latestStart!.finish(error)
            await waitUntil { !store.isGenerating }
            let assistant = store.activeConversation?.messages.last { $0.role == .assistant }
            XCTAssertEqual(assistant?.state, .failed,
                           "期望 failed，实际错误：\(error)")
        }
    }

    // 8. 连续发送两条消息时不会串流
    func testRapidSendIsIgnoredWhileGenerating() async {
        let (store, streamer) = makeStore()
        store.draft = "第一条"
        store.send(provider: provider, model: model)

        store.draft = "第二条"
        store.send(provider: provider, model: model)

        let userMessages = store.activeConversation?.messages.filter { $0.role == .user } ?? []
        XCTAssertEqual(userMessages.count, 1)
        XCTAssertEqual(streamer.allStarts.count, 1)
        XCTAssertTrue(store.isGenerating)
        streamer.latestStart!.finish(nil)
    }

    // 9. 生成过程中切换 Provider：当前流仍用原 Provider，下一条使用新 Provider
    func testProviderSwitchAffectsOnlyNextMessage() async {
        let (store, streamer) = makeStore()
        store.draft = "第一条"
        store.send(provider: provider, model: model)
        let first = streamer.latestStart!
        XCTAssertEqual(first.provider.id, provider.id)

        // 模拟 UI 在生成中切换 Provider
        let other = AIProviderConfig(kind: .ollama, name: "Other", requiresAPIKey: false)
        let otherModel = AIModelConfig(providerID: other.id, modelID: "other-model")

        // 当前生成继续使用原 Provider
        first.yield(.delta("旧"))
        first.yield(.completed(completedResponse("旧"), endReason: .finishReason))
        first.finish(nil)
        await waitUntil { !store.isGenerating }

        store.draft = "第二条"
        store.send(provider: other, model: otherModel)
        let second = streamer.latestStart!
        XCTAssertEqual(second.provider.id, other.id)
        XCTAssertEqual(second.model.modelID, "other-model")

        second.yield(.delta("新"))
        second.yield(.completed(completedResponse("新"), endReason: .doneMarker))
        second.finish(nil)
        await waitUntil { !store.isGenerating }

        let assistants = store.activeConversation?.messages.filter { $0.role == .assistant } ?? []
        XCTAssertEqual(assistants.count, 2)
        XCTAssertEqual(assistants[0].content, "旧")
        XCTAssertEqual(assistants[0].state, .complete)
        XCTAssertEqual(assistants[1].content, "新")
        XCTAssertEqual(assistants[1].state, .complete)
    }

    // 10. 异常中断后重试：旧的部分响应仍保留
    func testRetryAfterInterruptionKeepsOldPartialResponse() async {
        let (store, streamer) = makeStore()
        store.draft = "第一次"
        store.send(provider: provider, model: model)
        let first = streamer.latestStart!
        first.yield(.delta("半截回答"))
        await Task.yield()
        first.finish(AIProviderError.streamInterrupted)
        await waitUntil { !store.isGenerating }

        let interrupted = store.activeConversation?.messages.last
        XCTAssertEqual(interrupted?.content, "半截回答")
        XCTAssertEqual(interrupted?.state, .interrupted)

        // 重试（再次发送）
        store.draft = "重试"
        store.send(provider: provider, model: model)
        let second = streamer.latestStart!
        XCTAssertEqual(streamer.allStarts.count, 2)
        second.yield(.delta("完整回答"))
        second.yield(.completed(completedResponse("完整回答"), endReason: .doneMarker))
        second.finish(nil)
        await waitUntil { !store.isGenerating }

        let assistants = store.activeConversation?.messages.filter { $0.role == .assistant } ?? []
        XCTAssertEqual(assistants.count, 2)
        XCTAssertEqual(assistants[0].content, "半截回答")
        XCTAssertEqual(assistants[0].state, .interrupted)
        XCTAssertEqual(assistants[1].content, "完整回答")
        XCTAssertEqual(assistants[1].state, .complete)
    }

    // 流结束但没有任何协议终止事件 → interrupted，不升级为 completed
    func testStreamEndWithoutCompletionMarksInterrupted() async {
        let (store, streamer) = makeStore()
        store.draft = "无终止事件"
        store.send(provider: provider, model: model)
        streamer.latestStart!.yield(.delta("部分"))
        streamer.latestStart!.finish(nil)
        await waitUntil { !store.isGenerating }

        let assistant = store.activeConversation?.messages.last
        XCTAssertEqual(assistant?.content, "部分")
        XCTAssertEqual(assistant?.state, .interrupted)
    }

    // 未配置 Provider/模型时只做本地记录，不伪造模型输出
    func testMissingProviderRecordsLocalNoticeWithoutGenerating() async {
        let (store, streamer) = makeStore()
        store.draft = "没有模型"
        store.send(provider: nil, model: nil)

        XCTAssertFalse(store.isGenerating)
        XCTAssertEqual(streamer.allStarts.count, 0)
        XCTAssertTrue(store.activeConversation?.messages.contains {
            $0.role == .system && $0.content.contains("尚未配置")
        } == true)
    }
}
