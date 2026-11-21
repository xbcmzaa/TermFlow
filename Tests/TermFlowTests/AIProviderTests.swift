import XCTest
@testable import TermFlow

// MARK: - URLProtocol 桩（不发真实网络请求）

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (Int, [String: String], Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.unknown))
            return
        }
        do {
            let (status, headers, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    static func bodyData(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: bufferSize)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return data
    }
}

@MainActor
final class AIProviderTests: XCTestCase {

    private var stubSession: URLSession!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var keyFileURL: URL!

    override func setUp() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        stubSession = URLSession(configuration: config)

        suiteName = "AIProviderTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        keyFileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ai-provider-tests-\(UUID().uuidString)/master.key")
    }

    override func tearDown() async throws {
        StubURLProtocol.handler = nil
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: keyFileURL.deletingLastPathComponent())
    }

    private func makeVault() -> SecretVault {
        SecretVault(defaults: defaults, keychainService: "test.ai", masterKeyFileURL: keyFileURL)
    }

    private func makeProvider(requiresAPIKey: Bool = true) -> AIProviderConfig {
        AIProviderConfig(kind: .openAI, name: "OpenAI",
                         baseURL: "https://api.openai.com/v1",
                         defaultModelID: "gpt-4o-mini",
                         requiresAPIKey: requiresAPIKey)
    }

    private func makeModel(providerID: UUID) -> AIModelConfig {
        AIModelConfig(providerID: providerID, modelID: "gpt-4o-mini", displayName: "GPT-4o mini")
    }

    // MARK: 请求构造与响应解析

    func testOpenAIRequestShapeAndResponseParsing() async throws {
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        var capturedAuth: String?
        var capturedModel: String?
        var capturedStream: Bool?

        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/chat/completions")
            capturedAuth = request.value(forHTTPHeaderField: "Authorization")
            let body = try JSONSerialization.jsonObject(with: StubURLProtocol.bodyData(request)) as? [String: Any]
            capturedModel = body?["model"] as? String
            capturedStream = body?["stream"] as? Bool
            let messages = body?["messages"] as? [[String: Any]]
            XCTAssertEqual(messages?.count, 2)

            let json = """
            {"id":"chatcmpl-1","model":"gpt-4o-mini",
             "choices":[{"message":{"content":"pong"}}],
             "usage":{"prompt_tokens":3,"completion_tokens":2,"total_tokens":5}}
            """
            return (200, ["Content-Type": "application/json"], Data(json.utf8))
        }

        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider, model: model, messages: [
            AIChatMessage(role: .system, content: "be brief"),
            AIChatMessage(role: .user, content: "ping"),
        ])
        let response = try await adapter.chat(request, apiKey: "sk-test")

        XCTAssertEqual(response.text, "pong")
        XCTAssertEqual(response.modelID, "gpt-4o-mini")
        XCTAssertEqual(response.usage?.totalTokens, 5)
        XCTAssertEqual(capturedAuth, "Bearer sk-test")
        XCTAssertEqual(capturedModel, "gpt-4o-mini")
        XCTAssertEqual(capturedStream, false)
    }

    func testHTTP401MapsToUnauthorized() async throws {
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        StubURLProtocol.handler = { _ in
            (401, [:], Data(#"{"error":{"message":"bad key"}}"#.utf8))
        }
        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: [AIChatMessage(role: .user, content: "hi")])
        do {
            _ = try await adapter.chat(request, apiKey: "sk-bad")
            XCTFail("应抛出鉴权错误")
        } catch let error as AIProviderError {
            XCTAssertEqual(error, .unauthorized)
        }
    }

    func testHTTP429MapsToRateLimited() async throws {
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        StubURLProtocol.handler = { _ in
            (429, ["Retry-After": "12"], Data())
        }
        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: [AIChatMessage(role: .user, content: "hi")])
        do {
            _ = try await adapter.chat(request, apiKey: "sk-test")
            XCTFail("应抛出限流错误")
        } catch let error as AIProviderError {
            XCTAssertEqual(error, .rateLimited(retryAfter: 12))
        }
    }

    func testMalformedResponseMapsToDecodingError() async throws {
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        StubURLProtocol.handler = { _ in
            (200, [:], Data("not-json".utf8))
        }
        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: [AIChatMessage(role: .user, content: "hi")])
        do {
            _ = try await adapter.chat(request, apiKey: "sk-test")
            XCTFail("应抛出解析错误")
        } catch let error as AIProviderError {
            if case .decoding = error { } else {
                XCTFail("期望 decoding，实际 \(error)")
            }
        }
    }

    // MARK: SecretVault 集成

    func testProviderStoreSavesKeyInVaultAndConfigHasNoSecret() async throws {
        let vault = makeVault()
        let store = AIProviderStore(vault: vault, defaults: defaults)
        let provider = makeProvider()

        try await store.addProvider(provider, apiKey: "sk-very-secret")
        XCTAssertTrue(store.hasAPIKey(for: provider.id))

        let stored = await vault.readSecretAsync(account: SecretStore.aiProviderAccount(provider.id))
        XCTAssertEqual(stored, "sk-very-secret")

        // 配置可编码且不含密钥
        let encoded = try JSONEncoder().encode(provider)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(text.contains("sk-very-secret"))
        XCTAssertFalse(text.contains("Authorization"))

        store.removeProvider(provider.id)
        XCTAssertFalse(store.hasAPIKey(for: provider.id))
    }

    func testServiceReadsVaultKeyAndSendsAuthorization() async throws {
        let vault = makeVault()
        let provider = makeProvider()
        try await vault.saveAsync("sk-from-vault", account: provider.apiKeyAccount)

        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-from-vault")
            return (200, [:], Data(#"{"choices":[{"message":{"content":"ok"}}]}"#.utf8))
        }

        let service = AIProviderService(vault: vault, session: stubSession)
        let response = try await service.chat(provider: provider,
                                              model: makeModel(providerID: provider.id),
                                              messages: [AIChatMessage(role: .user, content: "hi")])
        XCTAssertEqual(response.text, "ok")
    }

    func testServiceWithoutKeyThrowsMissingAPIKey() async throws {
        let service = AIProviderService(vault: makeVault(), session: stubSession)
        let provider = makeProvider()

        do {
            _ = try await service.chat(provider: provider,
                                       model: makeModel(providerID: provider.id),
                                       messages: [AIChatMessage(role: .user, content: "hi")])
            XCTFail("应抛出缺少密钥")
        } catch let error as AIProviderError {
            XCTAssertEqual(error, .missingAPIKey(provider: "OpenAI"))
        }
    }

    // MARK: 配置与注册表

    func testBaseURLNormalizationAndRegistry() {
        var provider = makeProvider()
        provider.baseURL = "https://example.com/v1///"
        XCTAssertEqual(provider.normalizedBaseURL, "https://example.com/v1")

        XCTAssertTrue(AIProviderRegistry.makeAdapter(for: .openAI) is OpenAICompatibleAdapter)
        XCTAssertTrue(AIProviderRegistry.makeAdapter(for: .openAICompatible) is OpenAICompatibleAdapter)
        XCTAssertTrue(AIProviderRegistry.makeAdapter(for: .anthropic) is AnthropicAdapter)
        XCTAssertEqual(AIProviderKind.anthropic.wireFormat, .anthropicMessages)
        XCTAssertEqual(AIProviderKind.ollama.wireFormat, .ollamaChat)
        XCTAssertFalse(AIProviderKind.ollama.requiresAPIKeyByDefault)
    }

    func testPlannedProviderThrowsNotImplemented() async throws {
        // Phase 8：Anthropic 已实现；这里验证能力声明与实际 Adapter 一致，
        // 且不再是「未实现」占位。真实网络请求由 Phase 8 契约测试覆盖。
        XCTAssertTrue(AIProviderKind.anthropic.isImplemented)
        let adapter = AIProviderRegistry.makeAdapter(for: .anthropic)
        XCTAssertTrue(adapter.supportsToolCalling)
        XCTAssertTrue(adapter is AnthropicAdapter)
    }

    // MARK: 持久化与密钥生命周期

    func testProviderConfigSurvivesRestart() async throws {
        let vault = makeVault()
        let first = AIProviderStore(vault: vault, defaults: defaults)
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        try await first.addProvider(provider, apiKey: nil)
        first.addModel(model)
        first.selectModel(model.id)

        // 模拟应用重启：同一 defaults + 同一 vault 重新构造
        let second = AIProviderStore(vault: vault, defaults: defaults)
        XCTAssertEqual(second.providers.count, 1)
        XCTAssertEqual(second.providers.first?.id, provider.id)
        XCTAssertEqual(second.providers.first?.baseURL, provider.baseURL)
        XCTAssertEqual(second.models.first?.id, model.id)
        XCTAssertEqual(second.activeModelID, model.id)
        XCTAssertEqual(second.activeProviderID, provider.id)
    }

    func testAPIKeyUpdateAndDelete() async throws {
        let vault = makeVault()
        let store = AIProviderStore(vault: vault, defaults: defaults)
        var provider = makeProvider()
        try await store.addProvider(provider, apiKey: "sk-first")
        let firstStored = await vault.readSecretAsync(account: provider.apiKeyAccount)
        XCTAssertEqual(firstStored, "sk-first")

        provider.name = "OpenAI 2"
        try await store.updateProvider(provider, apiKey: "sk-second")
        let secondStored = await vault.readSecretAsync(account: provider.apiKeyAccount)
        XCTAssertEqual(secondStored, "sk-second")

        // 空字符串 = 删除密钥
        try await store.updateProvider(provider, apiKey: "")
        XCTAssertFalse(store.hasAPIKey(for: provider.id))
        let deleted = await vault.readSecretAsync(account: provider.apiKeyAccount)
        XCTAssertNil(deleted)
    }

    func testConnectionTesterWithoutKeyDoesNotHitNetwork() async {
        var networkCalled = false
        StubURLProtocol.handler = { _ in
            networkCalled = true
            return (200, [:], Data())
        }
        let tester = AIConnectionTester(vault: makeVault(), session: stubSession)
        let provider = makeProvider()
        let result = await tester.test(provider: provider,
                                       model: makeModel(providerID: provider.id))
        XCTAssertEqual(result, .notConfigured("未配置 API Key，仅完成本地配置校验（未发起网络请求）"))
        XCTAssertFalse(networkCalled)
    }

    func testConnectionTesterSuccess() async throws {
        let vault = makeVault()
        let provider = makeProvider()
        try await vault.saveAsync("sk-test", account: provider.apiKeyAccount)

        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.absoluteString, "https://api.openai.com/v1/models")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer sk-test")
            return (200, [:], Data("{}".utf8))
        }
        let tester = AIConnectionTester(vault: vault, session: stubSession)
        let result = await tester.test(provider: provider,
                                       model: makeModel(providerID: provider.id))
        XCTAssertEqual(result, .success(statusCode: 200,
                                        detail: "网络可达，鉴权通过，模型列表可用"))
    }

    func testConnectionTesterUnauthorized() async throws {
        let vault = makeVault()
        let provider = makeProvider()
        try await vault.saveAsync("sk-bad", account: provider.apiKeyAccount)
        StubURLProtocol.handler = { _ in (401, [:], Data()) }
        let tester = AIConnectionTester(vault: vault, session: stubSession)
        let result = await tester.test(provider: provider,
                                       model: makeModel(providerID: provider.id))
        XCTAssertEqual(result, .authenticationFailed("网络可达，鉴权失败（HTTP 401）"))
    }

    func testConnectionTesterUnsupportedProviderDoesNotHitNetwork() async {
        var networkCalled = false
        StubURLProtocol.handler = { _ in
            networkCalled = true
            return (200, [:], Data())
        }
        let provider = AIProviderConfig(kind: .anthropic, name: "Anthropic")
        let model = AIModelConfig(providerID: provider.id, modelID: "claude-3-5-sonnet")
        let tester = AIConnectionTester(vault: makeVault(), session: stubSession)
        let result = await tester.test(provider: provider, model: model)
        if case .unsupported = result { } else {
            XCTFail("期望 unsupported，实际 \(result)")
        }
        XCTAssertFalse(networkCalled)
    }

    func testModelsUnsupportedFallsBackToMinimalModelRequest() async throws {
        let vault = makeVault()
        let provider = makeProvider()
        try await vault.saveAsync("sk-test", account: provider.apiKeyAccount)
        var modelRequested = false
        StubURLProtocol.handler = { request in
            if request.url?.path.hasSuffix("/models") == true {
                return (404, [:], Data())
            }
            modelRequested = true
            let body = try JSONSerialization.jsonObject(with: StubURLProtocol.bodyData(request)) as? [String: Any]
            XCTAssertEqual(body?["max_tokens"] as? Int, 1)
            return (200, [:], Data(#"{"choices":[{"message":{"content":"pong"}}]}"#.utf8))
        }
        let tester = AIConnectionTester(vault: vault, session: stubSession)
        let result = await tester.test(provider: provider,
                                       model: makeModel(providerID: provider.id))
        XCTAssertTrue(modelRequested, "应回退到模型最小请求")
        XCTAssertEqual(result, .success(statusCode: 200,
                                        detail: "网络可达，鉴权通过；/models 不支持，指定模型最小请求成功"))
    }

    func testModelsUnsupportedFallback401IsAuthenticationFailure() async throws {
        let vault = makeVault()
        let provider = makeProvider()
        try await vault.saveAsync("sk-bad", account: provider.apiKeyAccount)
        StubURLProtocol.handler = { request in
            if request.url?.path.hasSuffix("/models") == true { return (404, [:], Data()) }
            return (401, [:], Data())
        }
        let tester = AIConnectionTester(vault: vault, session: stubSession)
        let result = await tester.test(provider: provider,
                                       model: makeModel(providerID: provider.id))
        XCTAssertEqual(result, .authenticationFailed("网络可达，/models 不支持；鉴权失败（HTTP 401/403）"))
    }

    /// /models 不支持，且最小模型请求返回 500：能力未验证，不等于连接失败
    func testModelsUnsupportedAndModelFailureIsUnverified() async throws {
        let vault = makeVault()
        let provider = makeProvider()
        try await vault.saveAsync("sk-test", account: provider.apiKeyAccount)
        StubURLProtocol.handler = { request in
            if request.url?.path.hasSuffix("/models") == true { return (404, [:], Data()) }
            return (500, [:], Data(#"{"error":{"message":"internal"}}"#.utf8))
        }
        let tester = AIConnectionTester(vault: vault, session: stubSession)
        let result = await tester.test(provider: provider,
                                       model: makeModel(providerID: provider.id))
        guard case .unverified(let reason) = result else {
            XCTFail("期望 unverified，实际 \(result)")
            return
        }
        XCTAssertTrue(reason.contains("网络可达"))
        XCTAssertTrue(reason.contains("/models 不支持"))
    }

    /// 网络不可达与能力未验证必须区分
    func testNetworkFailureIsNotUnverified() async throws {
        let vault = makeVault()
        let provider = makeProvider()
        try await vault.saveAsync("sk-test", account: provider.apiKeyAccount)
        StubURLProtocol.handler = { _ in throw URLError(.cannotConnectToHost) }
        let tester = AIConnectionTester(vault: vault, session: stubSession)
        let result = await tester.test(provider: provider,
                                       model: makeModel(providerID: provider.id))
        guard case .networkFailure(let reason) = result else {
            XCTFail("期望 networkFailure，实际 \(result)")
            return
        }
        XCTAssertTrue(reason.contains("网络不可达"))
    }

    func testOpenAIStreamingParsesSSE() async throws {
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        StubURLProtocol.handler = { request in
            let body = try JSONSerialization.jsonObject(with: StubURLProtocol.bodyData(request)) as? [String: Any]
            XCTAssertEqual(body?["stream"] as? Bool, true)
            let sse = """
            data: {"choices":[{"delta":{"content":"你"}}]}

            data: {"choices":[{"delta":{"content":"好"}}]}

            data: [DONE]

            """
            return (200, ["Content-Type": "text/event-stream"], Data(sse.utf8))
        }
        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: [AIChatMessage(role: .user, content: "hi")])
        var text = ""
        var reasoningText = ""
        var completed: AIChatResponse?
        var endReason: AIStreamEndReason?
        for try await event in adapter.streamChat(request, apiKey: "sk-test") {
            switch event {
            case .delta(let delta): text += delta
            case .reasoningDelta(let reasoning): reasoningText += reasoning
            case .completed(let response, let reason):
                completed = response
                endReason = reason
            }
        }
        XCTAssertEqual(text, "你好")
        XCTAssertEqual(completed?.text, "你好")
        XCTAssertEqual(endReason, .doneMarker)
    }

    /// OpenAI 协议：finish_reason 非空 = 正常结束，不依赖 [DONE]
    func testStreamingFinishReasonWithoutDONEIsCompleted() async throws {
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        StubURLProtocol.handler = { _ in
            let sse = """
            data: {"choices":[{"delta":{"content":"完成"}}]}

            data: {"choices":[{"delta":{},"finish_reason":"stop"}]}

            """
            return (200, ["Content-Type": "text/event-stream"], Data(sse.utf8))
        }
        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: [AIChatMessage(role: .user, content: "hi")])
        var text = ""
        var reasoningText = ""
        var completed: AIChatResponse?
        var endReason: AIStreamEndReason?
        for try await event in adapter.streamChat(request, apiKey: "sk-test") {
            switch event {
            case .delta(let delta): text += delta
            case .reasoningDelta(let reasoning): reasoningText += reasoning
            case .completed(let response, let reason):
                completed = response
                endReason = reason
            }
        }
        XCTAssertEqual(text, "完成")
        XCTAssertEqual(completed?.text, "完成")
        XCTAssertEqual(endReason, .finishReason)
    }

    /// DeepSeek 兼容：reasoning_content 增量走独立事件，不混入正文
    func testStreamingReasoningContentIsSeparateEvent() async throws {
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        StubURLProtocol.handler = { _ in
            let sse = """
            data: {"choices":[{"delta":{"reasoning_content":"先看端口"}}]}

            data: {"choices":[{"delta":{"reasoning_content":"再查进程"}}]}

            data: {"choices":[{"delta":{"content":"结论如下"}}]}

            data: [DONE]

            """
            return (200, ["Content-Type": "text/event-stream"], Data(sse.utf8))
        }
        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: [AIChatMessage(role: .user, content: "hi")])
        var text = ""
        var reasoningText = ""
        var completed: AIChatResponse?
        for try await event in adapter.streamChat(request, apiKey: "sk-test") {
            switch event {
            case .delta(let delta): text += delta
            case .reasoningDelta(let reasoning): reasoningText += reasoning
            case .completed(let response, _): completed = response
            }
        }
        XCTAssertEqual(reasoningText, "先看端口再查进程")
        XCTAssertEqual(text, "结论如下")
        XCTAssertEqual(completed?.text, "结论如下")
    }

    /// 未收到 [DONE]/finish_reason 即断流：抛出 streamInterrupted，已发增量仍可用
    func testStreamingEndWithoutTerminalSignalThrowsInterrupted() async throws {
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        StubURLProtocol.handler = { _ in
            let sse = """
            data: {"choices":[{"delta":{"content":"部分"}}]}

            """
            return (200, ["Content-Type": "text/event-stream"], Data(sse.utf8))
        }
        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: [AIChatMessage(role: .user, content: "hi")])
        var text = ""
        do {
            for try await event in adapter.streamChat(request, apiKey: "sk-test") {
                if case .delta(let delta) = event { text += delta }
            }
            XCTFail("应抛出 streamInterrupted")
        } catch let error as AIProviderError {
            XCTAssertEqual(error, .streamInterrupted)
        }
        XCTAssertEqual(text, "部分")
    }

    func testStreamingHTTP500MapsToHTTPStatus() async throws {
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        StubURLProtocol.handler = { _ in
            (500, [:], Data(#"{"error":{"message":"internal"}}"#.utf8))
        }
        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: [AIChatMessage(role: .user, content: "hi")])
        do {
            for try await _ in adapter.streamChat(request, apiKey: "sk-test") {}
            XCTFail("应抛出 HTTP 错误")
        } catch let error as AIProviderError {
            XCTAssertEqual(error, .httpStatus(500, "internal"))
        }
    }

    func testStreamingHTTP429MapsToRateLimited() async throws {
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        StubURLProtocol.handler = { _ in (429, ["Retry-After": "3"], Data()) }
        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: [AIChatMessage(role: .user, content: "hi")])
        do {
            for try await _ in adapter.streamChat(request, apiKey: "sk-test") {}
            XCTFail("应抛出限流错误")
        } catch let error as AIProviderError {
            XCTAssertEqual(error, .rateLimited(retryAfter: 3))
        }
    }

    func testStreamingTimeoutMapsToTimeout() async throws {
        let provider = makeProvider()
        let model = makeModel(providerID: provider.id)
        StubURLProtocol.handler = { _ in throw URLError(.timedOut) }
        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: [AIChatMessage(role: .user, content: "hi")])
        do {
            for try await _ in adapter.streamChat(request, apiKey: "sk-test") {}
            XCTFail("应抛出超时")
        } catch let error as AIProviderError {
            XCTAssertEqual(error, .timeout)
        }
    }

    func testCorruptedCredentialStatusPreventsNetworkTest() async throws {        let vault = makeVault()
        let provider = makeProvider()
        try await vault.saveAsync("sk-test", account: provider.apiKeyAccount)
        vault.corruptSealedDataForTesting()

        var networkCalled = false
        StubURLProtocol.handler = { _ in
            networkCalled = true
            return (200, [:], Data())
        }
        let tester = AIConnectionTester(vault: vault, session: stubSession)
        let result = await tester.test(provider: provider,
                                       model: makeModel(providerID: provider.id))
        if case .credentialUnavailable = result { } else {
            XCTFail("期望 credentialUnavailable，实际 \(result)")
        }
        XCTAssertFalse(networkCalled)
    }

    /// 日志/错误脱敏：错误信息不得包含 API Key
    func testErrorMessagesNeverContainAPIKey() async throws {        let vault = makeVault()
        let provider = makeProvider()
        try await vault.saveAsync("sk-super-secret-value", account: provider.apiKeyAccount)
        StubURLProtocol.handler = { _ in
            (500, [:], Data(#"{"error":{"message":"internal"}}"#.utf8))
        }
        let tester = AIConnectionTester(vault: vault, session: stubSession)
        let result = await tester.test(provider: provider,
                                       model: makeModel(providerID: provider.id))
        if case .failure(let reason) = result {
            XCTAssertFalse(reason.contains("sk-super-secret-value"))
        } else {
            XCTFail("期望 failure，实际 \(result)")
        }

        let adapter = OpenAICompatibleAdapter(kind: .openAI, session: stubSession)
        let request = AIChatRequest(provider: provider,
                                    model: makeModel(providerID: provider.id),
                                    messages: [AIChatMessage(role: .user, content: "hi")])
        do {
            _ = try await adapter.chat(request, apiKey: "sk-super-secret-value")
            XCTFail("应抛出错误")
        } catch let error as AIProviderError {
            XCTAssertFalse(error.localizedDescription.contains("sk-super-secret-value"))
        }
    }
}
