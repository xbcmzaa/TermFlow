import Foundation

// MARK: - Provider 工具调用（Phase 7F）
//
// 只有明确实现工具调用的 Adapter 才进入工具循环；其余 Provider 继续聊天、分析与生成脚本。
// 第一版实现 OpenAI / OpenAI 兼容（Chat Completions tools 协议）。Anthropic / Gemini /
// Ollama 的适配器仍未实现工具调用，能力声明为 false，绝不伪造工具结果。

struct AIToolDefinition: Sendable, Equatable {
    let name: String
    let description: String
    /// JSON Schema 字符串
    let parametersJSON: String

    var schemaValue: AIJSONValue {
        guard let data = parametersJSON.data(using: .utf8),
              let value = try? JSONDecoder().decode(AIJSONValue.self, from: data) else {
            return .object(["type": .string("object"), "properties": .object([:])])
        }
        return value
    }
}

enum AIToolMessageRole: String, Sendable {
    case system
    case user
    case assistant
    case tool
}

struct AIToolCall: Equatable, Sendable {
    let id: String
    let name: String
    let argumentsJSON: String
}

struct AIToolChatMessage: Sendable, Equatable {
    let role: AIToolMessageRole
    let content: String?
    var toolCalls: [AIToolCall] = []
    var toolCallID: String?
    var toolName: String?

    static func system(_ content: String) -> AIToolChatMessage {
        AIToolChatMessage(role: .system, content: content)
    }

    static func user(_ content: String) -> AIToolChatMessage {
        AIToolChatMessage(role: .user, content: content)
    }

    static func assistant(_ content: String?, toolCalls: [AIToolCall] = []) -> AIToolChatMessage {
        AIToolChatMessage(role: .assistant, content: content, toolCalls: toolCalls)
    }

    static func tool(callID: String, name: String, content: String) -> AIToolChatMessage {
        AIToolChatMessage(role: .tool, content: content,
                          toolCallID: callID, toolName: name)
    }
}

struct AIToolTurn: Equatable, Sendable {
    let text: String?
    let toolCalls: [AIToolCall]
    let finishReason: String?
}

struct AIToolCallRequest: Sendable {
    let provider: AIProviderConfig
    let model: AIModelConfig
    let messages: [AIToolChatMessage]
    let tools: [AIToolDefinition]
    let temperature: Double?
}

protocol AIToolCallingProvider: Sendable {
    func toolTurn(_ request: AIToolCallRequest, apiKey: String?) async throws -> AIToolTurn
}

/// 协调器依赖的最小工具轮次接口（生产为 AIProviderService，测试可注入假实现）。
@MainActor
protocol AIToolTurnProviding {
    func toolTurn(provider: AIProviderConfig,
                  model: AIModelConfig,
                  messages: [AIToolChatMessage],
                  tools: [AIToolDefinition]) async throws -> AIToolTurn
}

extension AIProviderKind {
    /// Phase 8：四种协议均实现工具调用（各协议独立 Adapter 与线格式）。
    var supportsToolCalling: Bool {
        switch self {
        case .openAI, .openAICompatible, .anthropic, .gemini, .ollama: return true
        }
    }

    var toolCallingNote: String {
        switch self {
        case .openAI, .openAICompatible: return "支持工具调用（Chat Completions tools）"
        case .anthropic: return "支持工具调用（Messages tool_use / tool_result）"
        case .gemini: return "支持工具调用（functionCall / functionResponse）"
        case .ollama: return "支持工具调用（/api/chat tool_calls）"
        }
    }
}

// MARK: - OpenAI 兼容实现

extension OpenAICompatibleAdapter: AIToolCallingProvider {

    func toolTurn(_ request: AIToolCallRequest, apiKey: String?) async throws -> AIToolTurn {
        try Task.checkCancellation()
        let urlRequest = try Self.makeToolURLRequest(request, apiKey: apiKey)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: urlRequest)
        } catch is CancellationError {
            throw AIProviderError.cancelled
        } catch let error as URLError {
            if error.code == .cancelled { throw AIProviderError.cancelled }
            if error.code == .timedOut { throw AIProviderError.timeout }
            throw AIProviderError.transport(error.localizedDescription)
        } catch {
            throw AIProviderError.transport(error.localizedDescription)
        }
        try Task.checkCancellation()

        guard let http = response as? HTTPURLResponse else {
            throw AIProviderError.invalidResponse("缺少 HTTP 状态")
        }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw AIProviderError.unauthorized
            }
            if http.statusCode == 429 {
                throw AIProviderError.rateLimited(retryAfter: nil)
            }
            let body = String(data: data.prefix(512), encoding: .utf8)
            throw AIProviderError.httpStatus(http.statusCode, body)
        }

        let decoded: ToolResponse
        do {
            decoded = try JSONDecoder().decode(ToolResponse.self, from: data)
        } catch {
            throw AIProviderError.decoding(error.localizedDescription)
        }
        guard let choice = decoded.choices?.first else {
            throw AIProviderError.invalidResponse("缺少 choices")
        }
        let calls = (choice.message.tool_calls ?? []).map {
            AIToolCall(id: $0.id, name: $0.function.name,
                       argumentsJSON: $0.function.arguments)
        }
        return AIToolTurn(text: choice.message.content,
                          toolCalls: calls,
                          finishReason: choice.finish_reason)
    }

    // MARK: 请求编码

    private struct ToolBody: Encodable {
        struct Tool: Encodable {
            struct Function: Encodable {
                let name: String
                let description: String
                let parameters: AIJSONValue
            }
            let type = "function"
            let function: Function
        }
        struct Message: Encodable {
            struct Call: Encodable {
                struct Function: Encodable {
                    let name: String
                    let arguments: String
                }
                let id: String
                let type = "function"
                let function: Function
            }
            let role: String
            let content: String?
            let tool_calls: [Call]?
            let tool_call_id: String?
        }
        let model: String
        let messages: [Message]
        let tools: [Tool]
        let tool_choice = "auto"
        let temperature: Double?
        let stream = false

        enum CodingKeys: String, CodingKey {
            case model, messages, tools, tool_choice, temperature, stream
        }
    }

    private struct ToolResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                struct Call: Decodable {
                    struct Function: Decodable {
                        let name: String
                        let arguments: String
                    }
                    let id: String
                    let type: String?
                    let function: Function
                }
                let content: String?
                let tool_calls: [Call]?
            }
            let message: Message
            let finish_reason: String?
        }
        let choices: [Choice]?
    }

    private static func makeToolURLRequest(_ request: AIToolCallRequest,
                                           apiKey: String?) throws -> URLRequest {
        let base = request.provider.normalizedBaseURL
        guard !base.isEmpty,
              let url = URL(string: base + "/chat/completions") else {
            throw AIProviderError.invalidBaseURL(request.provider.baseURL)
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = max(5, request.provider.timeout)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let apiKey, !apiKey.isEmpty {
            urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }

        let messages: [ToolBody.Message] = request.messages.map { message in
            ToolBody.Message(
                role: message.role.rawValue,
                content: message.content,
                tool_calls: message.toolCalls.isEmpty ? nil : message.toolCalls.map {
                    ToolBody.Message.Call(id: $0.id,
                                          function: .init(name: $0.name,
                                                          arguments: $0.argumentsJSON))
                },
                tool_call_id: message.toolCallID
            )
        }
        let tools: [ToolBody.Tool] = request.tools.map {
            ToolBody.Tool(function: .init(name: $0.name,
                                          description: $0.description,
                                          parameters: $0.schemaValue))
        }
        let body = ToolBody(model: request.model.modelID,
                            messages: messages,
                            tools: tools,
                            temperature: request.temperature)
        do {
            urlRequest.httpBody = try JSONEncoder().encode(body)
        } catch {
            throw AIProviderError.decoding("工具请求体编码失败")
        }
        return urlRequest
    }
}

// MARK: - 服务层

extension AIProviderService: AIToolTurnProviding {}

extension AIProviderService {

    func supportsToolCalling(provider: AIProviderConfig) -> Bool {
        provider.kind.supportsToolCalling
    }

    func toolTurn(provider: AIProviderConfig,
                  model: AIModelConfig,
                  messages: [AIToolChatMessage],
                  tools: [AIToolDefinition]) async throws -> AIToolTurn {
        let apiKey = try await resolveAPIKey(for: provider)
        let adapter = AIProviderRegistry.makeAdapter(for: provider.kind, session: session)
        guard let toolProvider = adapter as? AIToolCallingProvider,
              adapter.supportsToolCalling else {
            throw AIProviderError.unsupportedCapability(
                "\(provider.kind.displayName) 工具调用未实现"
            )
        }
        return try await toolProvider.toolTurn(
            AIToolCallRequest(provider: provider,
                              model: model,
                              messages: messages,
                              tools: tools,
                              temperature: nil),
            apiKey: apiKey
        )
    }
}
