import XCTest
@testable import TermFlow

/// Phase 8 Provider 契约测试：只验证线格式映射，不发起真实网络请求。
/// 真实服务联调未完成（无密钥/无 Ollama 本地服务）的部分记录在交付文档。
@MainActor
final class AIProviderPhase8Tests: XCTestCase {

    private var stubSession: URLSession!

    override func setUp() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        stubSession = URLSession(configuration: config)
    }

    override func tearDown() async throws {
        StubURLProtocol.handler = nil
    }

    private func provider(_ kind: AIProviderKind, baseURL: String) -> AIProviderConfig {
        AIProviderConfig(kind: kind, name: kind.displayName, baseURL: baseURL)
    }

    private func model(_ provider: AIProviderConfig) -> AIModelConfig {
        AIModelConfig(providerID: provider.id, modelID: "test-model")
    }

    private let tools = [
        AIToolDefinition(name: "get_disk_usage",
                         description: "读取磁盘使用率",
                         parametersJSON: #"{"type":"object","properties":{}}"#)
    ]

    // MARK: Anthropic

    func testAnthropicToolCallingContract() async throws {
        let provider = provider(.anthropic, baseURL: "https://anthropic.test/v1")
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.absoluteString, "https://anthropic.test/v1/messages")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "sk-ant")
            XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2023-06-01")
            let body = try JSONSerialization.jsonObject(with: StubURLProtocol.bodyData(request)) as? [String: Any]
            XCTAssertEqual(body?["model"] as? String, "test-model")
            XCTAssertNotNil(body?["max_tokens"])
            XCTAssertEqual(body?["system"] as? String, "你是运维助手")
            let tools = body?["tools"] as? [[String: Any]]
            XCTAssertEqual(tools?.first?["name"] as? String, "get_disk_usage")
            XCTAssertNotNil(tools?.first?["input_schema"])
            let messages = body?["messages"] as? [[String: Any]]
            XCTAssertEqual(messages?.first?["role"] as? String, "user")
            let payload: [String: Any] = [
                "content": [
                    ["type": "text", "text": "先检查磁盘"],
                    ["type": "tool_use", "id": "toolu_1", "name": "get_disk_usage",
                     "input": ["mount": "/"]]
                ],
                "stop_reason": "tool_use"
            ]
            return (200, ["Content-Type": "application/json"],
                    try JSONSerialization.data(withJSONObject: payload))
        }

        let adapter = AnthropicAdapter(session: stubSession)
        let turn = try await adapter.toolTurn(
            AIToolCallRequest(provider: provider, model: model(provider),
                              messages: [.system("你是运维助手"), .user("磁盘怎么样")],
                              tools: tools, temperature: 0.2),
            apiKey: "sk-ant"
        )
        XCTAssertEqual(turn.text, "先检查磁盘")
        XCTAssertEqual(turn.toolCalls.first?.id, "toolu_1")
        XCTAssertEqual(turn.toolCalls.first?.name, "get_disk_usage")
        XCTAssertTrue(turn.toolCalls.first?.argumentsJSON.contains("mount") == true)
        XCTAssertEqual(turn.finishReason, "tool_use")
    }

    func testAnthropicEncodesToolResultBlocks() async throws {
        let provider = provider(.anthropic, baseURL: "https://anthropic.test/v1")
        StubURLProtocol.handler = { request in
            let body = try JSONSerialization.jsonObject(with: StubURLProtocol.bodyData(request)) as? [String: Any]
            let messages = body?["messages"] as? [[String: Any]]
            let last = messages?.last
            XCTAssertEqual(last?["role"] as? String, "user")
            let content = last?["content"] as? [[String: Any]]
            XCTAssertEqual(content?.first?["type"] as? String, "tool_result")
            XCTAssertEqual(content?.first?["tool_use_id"] as? String, "toolu_1")
            let payload: [String: Any] = [
                "content": [["type": "text", "text": "磁盘 82%"]],
                "stop_reason": "end_turn"
            ]
            return (200, [:], try JSONSerialization.data(withJSONObject: payload))
        }

        let adapter = AnthropicAdapter(session: stubSession)
        let turn = try await adapter.toolTurn(
            AIToolCallRequest(
                provider: provider, model: model(provider),
                messages: [
                    .user("检查"),
                    .assistant(nil, toolCalls: [AIToolCall(id: "toolu_1", name: "get_disk_usage",
                                                           argumentsJSON: "{}")]),
                    .tool(callID: "toolu_1", name: "get_disk_usage", content: "82%")
                ],
                tools: tools, temperature: nil),
            apiKey: "sk-ant"
        )
        XCTAssertEqual(turn.text, "磁盘 82%")
        XCTAssertTrue(turn.toolCalls.isEmpty)
    }

    // MARK: Gemini

    func testGeminiToolCallingContract() async throws {
        let provider = provider(.gemini, baseURL: "https://gemini.test/v1beta")
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.absoluteString,
                           "https://gemini.test/v1beta/models/test-model:generateContent")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-goog-api-key"), "gm-key")
            let body = try JSONSerialization.jsonObject(with: StubURLProtocol.bodyData(request)) as? [String: Any]
            let contents = body?["contents"] as? [[String: Any]]
            XCTAssertEqual(contents?.first?["role"] as? String, "user")
            let system = body?["systemInstruction"] as? [String: Any]
            XCTAssertNotNil(system?["parts"])
            let tools = body?["tools"] as? [[String: Any]]
            let declarations = tools?.first?["functionDeclarations"] as? [[String: Any]]
            XCTAssertEqual(declarations?.first?["name"] as? String, "get_disk_usage")
            let payload: [String: Any] = [
                "candidates": [[
                    "content": ["parts": [
                        ["text": "查看磁盘"],
                        ["functionCall": ["name": "get_disk_usage", "args": ["mount": "/"]]]
                    ]],
                    "finishReason": "STOP"
                ]]
            ]
            return (200, [:], try JSONSerialization.data(withJSONObject: payload))
        }

        let adapter = GeminiAdapter(session: stubSession)
        let turn = try await adapter.toolTurn(
            AIToolCallRequest(provider: provider, model: model(provider),
                              messages: [.system("系统提示"), .user("磁盘")],
                              tools: tools, temperature: nil),
            apiKey: "gm-key"
        )
        XCTAssertEqual(turn.text, "查看磁盘")
        XCTAssertEqual(turn.toolCalls.first?.name, "get_disk_usage")
        XCTAssertTrue(turn.toolCalls.first?.argumentsJSON.contains("mount") == true)
        XCTAssertEqual(turn.finishReason, "STOP")
    }

    func testGeminiEncodesFunctionResponse() async throws {
        let provider = provider(.gemini, baseURL: "https://gemini.test/v1beta")
        StubURLProtocol.handler = { request in
            let body = try JSONSerialization.jsonObject(with: StubURLProtocol.bodyData(request)) as? [String: Any]
            let contents = body?["contents"] as? [[String: Any]]
            let last = contents?.last
            let parts = last?["parts"] as? [[String: Any]]
            XCTAssertNotNil(parts?.first?["functionResponse"])
            let payload: [String: Any] = [
                "candidates": [["content": ["parts": [["text": "完成"]]]]]
            ]
            return (200, [:], try JSONSerialization.data(withJSONObject: payload))
        }
        let adapter = GeminiAdapter(session: stubSession)
        let turn = try await adapter.toolTurn(
            AIToolCallRequest(
                provider: provider, model: model(provider),
                messages: [
                    .user("检查"),
                    .assistant(nil, toolCalls: [AIToolCall(id: "g1", name: "get_disk_usage",
                                                           argumentsJSON: "{}")]),
                    .tool(callID: "g1", name: "get_disk_usage", content: "82%")
                ],
                tools: tools, temperature: nil),
            apiKey: "gm-key"
        )
        XCTAssertEqual(turn.text, "完成")
    }

    // MARK: Ollama

    func testOllamaToolCallingContract() async throws {
        let provider = provider(.ollama, baseURL: "http://127.0.0.1:11434")
        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:11434/api/chat")
            let body = try JSONSerialization.jsonObject(with: StubURLProtocol.bodyData(request)) as? [String: Any]
            XCTAssertEqual(body?["stream"] as? Bool, false)
            let tools = body?["tools"] as? [[String: Any]]
            XCTAssertEqual(tools?.first?["type"] as? String, "function")
            let payload: [String: Any] = [
                "message": [
                    "role": "assistant",
                    "content": "检查中",
                    "tool_calls": [["function": ["name": "get_disk_usage",
                                                 "arguments": ["mount": "/"]]]]
                ],
                "done_reason": "stop"
            ]
            return (200, [:], try JSONSerialization.data(withJSONObject: payload))
        }
        let adapter = OllamaAdapter(session: stubSession)
        let turn = try await adapter.toolTurn(
            AIToolCallRequest(provider: provider, model: model(provider),
                              messages: [.user("磁盘")], tools: tools, temperature: nil),
            apiKey: nil
        )
        XCTAssertEqual(turn.text, "检查中")
        XCTAssertEqual(turn.toolCalls.first?.name, "get_disk_usage")
        XCTAssertTrue(turn.toolCalls.first?.argumentsJSON.contains("mount") == true)
        XCTAssertEqual(turn.finishReason, "stop")
    }

    func testProviderCapabilityMatrix() {
        for kind in AIProviderKind.allCases {
            XCTAssertTrue(kind.isImplemented, "\(kind.displayName) 应标记为已实现")
            XCTAssertTrue(kind.supportsToolCalling, "\(kind.displayName) 应声明工具调用能力")
        }
    }

    func testAnthropicUnauthorizedMapping() async throws {
        let provider = provider(.anthropic, baseURL: "https://anthropic.test/v1")
        StubURLProtocol.handler = { _ in (401, [:], Data()) }
        let adapter = AnthropicAdapter(session: stubSession)
        do {
            _ = try await adapter.chat(
                AIChatRequest(provider: provider, model: model(provider),
                              messages: [.init(role: .user, content: "hi")]),
                apiKey: "bad"
            )
            XCTFail("应抛出未授权错误")
        } catch let error as AIProviderError {
            XCTAssertEqual(error, .unauthorized)
        }
    }
}
