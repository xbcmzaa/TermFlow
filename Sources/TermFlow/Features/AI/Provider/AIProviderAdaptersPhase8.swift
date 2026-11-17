import Foundation

// MARK: - Phase 8 Provider 适配（Anthropic / Gemini / Ollama）
//
// 每个 Provider 使用独立 Adapter 与独立线格式：
// - Anthropic Messages API：x-api-key + anthropic-version，system 顶层，content block 数组；
// - Gemini generateContent：contents/parts + functionCall/functionResponse；
// - Ollama /api/chat：messages + tool_calls，本地默认无鉴权。
// 工具调用参数与结果都做显式映射。没有真实密钥/服务环境的 Provider 只完成契约测试，
// 真实联调状态记录在 PHASE_8_PROVIDER_COMPATIBILITY.md。

enum ProviderHTTP {

    static func post(session: URLSession,
                     url: URL,
                     headers: [String: String],
                     body: Data,
                     timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = max(5, timeout)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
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
            switch http.statusCode {
            case 401, 403: throw AIProviderError.unauthorized
            case 429:
                let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                throw AIProviderError.rateLimited(retryAfter: retry)
            default:
                let message = String(data: data.prefix(400), encoding: .utf8)
                throw AIProviderError.httpStatus(http.statusCode, message)
            }
        }
        return data
    }

    static func chatMessages(from messages: [AIChatMessage]) -> [AIToolChatMessage] {
        messages.map { message in
            switch message.role {
            case .system: return .system(message.content)
            case .user: return .user(message.content)
            case .assistant: return .assistant(message.content)
            }
        }
    }
}

// MARK: - Anthropic

struct AnthropicAdapter: AIProviderAdapter, AIToolCallingProvider {
    let kind: AIProviderKind = .anthropic
    let session: URLSession

    var supportsToolCalling: Bool { true }

    init(session: URLSession = .shared) {
        self.session = session
    }

    func chat(_ request: AIChatRequest, apiKey: String?) async throws -> AIChatResponse {
        let turn = try await toolTurn(AIToolCallRequest(
            provider: request.provider,
            model: request.model,
            messages: ProviderHTTP.chatMessages(from: request.messages),
            tools: [],
            temperature: request.temperature
        ), apiKey: apiKey)
        guard let text = turn.text, !text.isEmpty else {
            throw AIProviderError.invalidResponse("Anthropic 响应没有文本内容")
        }
        return AIChatResponse(text: text, modelID: request.model.modelID,
                              usage: nil, requestID: nil)
    }

    // MARK: 工具轮次

    func toolTurn(_ request: AIToolCallRequest, apiKey: String?) async throws -> AIToolTurn {
        let base = request.provider.normalizedBaseURL
        guard !base.isEmpty, let url = URL(string: base + "/messages") else {
            throw AIProviderError.invalidBaseURL(request.provider.baseURL)
        }
        var systemParts: [String] = []
        var messages: [Body.Message] = []
        var pendingToolResults: [Body.Block] = []

        func flushToolResults() {
            guard !pendingToolResults.isEmpty else { return }
            messages.append(.init(role: "user", content: pendingToolResults))
            pendingToolResults = []
        }

        for message in request.messages {
            switch message.role {
            case .system:
                if let content = message.content, !content.isEmpty { systemParts.append(content) }
            case .user:
                flushToolResults()
                messages.append(.init(role: "user", content: [.text(message.content ?? "")]))
            case .assistant:
                flushToolResults()
                var blocks: [Body.Block] = []
                if let content = message.content, !content.isEmpty {
                    blocks.append(.text(content))
                }
                for call in message.toolCalls {
                    blocks.append(.toolUse(id: call.id, name: call.name,
                                           input: decodeArguments(call.argumentsJSON)))
                }
                if !blocks.isEmpty {
                    messages.append(.init(role: "assistant", content: blocks))
                }
            case .tool:
                pendingToolResults.append(.toolResult(toolUseID: message.toolCallID ?? "",
                                                      content: message.content ?? ""))
            }
        }
        flushToolResults()

        let body = Body(
            model: request.model.modelID,
            max_tokens: max(64, 1_024),
            system: systemParts.isEmpty ? nil : systemParts.joined(separator: "\n\n"),
            messages: messages,
            tools: request.tools.isEmpty ? nil : request.tools.map {
                .init(name: $0.name, description: $0.description,
                      input_schema: $0.schemaValue)
            },
            temperature: request.temperature,
            top_p: request.model.topP,
            top_k: request.model.topK
        )
        let data = try await ProviderHTTP.post(
            session: session,
            url: url,
            headers: ["x-api-key": apiKey ?? "", "anthropic-version": "2023-06-01"],
            body: try JSONEncoder().encode(body),
            timeout: request.provider.timeout
        )
        let decoded: Response
        do {
            decoded = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw AIProviderError.decoding(error.localizedDescription)
        }
        var text = ""
        var calls: [AIToolCall] = []
        for block in decoded.content ?? [] {
            switch block.type {
            case "text":
                text += block.text ?? ""
            case "tool_use":
                calls.append(AIToolCall(id: block.id ?? UUID().uuidString,
                                        name: block.name ?? "",
                                        argumentsJSON: encodeArguments(block.input)))
            default:
                break
            }
        }
        return AIToolTurn(text: text.isEmpty ? nil : text,
                          toolCalls: calls,
                          finishReason: decoded.stop_reason)
    }

    // MARK: 线格式

    private struct Body: Encodable {
        struct Message: Encodable {
            let role: String
            let content: [Block]
        }
        enum Block: Encodable {
            case text(String)
            case toolUse(id: String, name: String, input: AIJSONValue)
            case toolResult(toolUseID: String, content: String)

            enum CodingKeys: String, CodingKey {
                case type, text, id, name, input, tool_use_id, content
            }

            func encode(to encoder: Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                switch self {
                case .text(let text):
                    try container.encode("text", forKey: .type)
                    try container.encode(text, forKey: .text)
                case .toolUse(let id, let name, let input):
                    try container.encode("tool_use", forKey: .type)
                    try container.encode(id, forKey: .id)
                    try container.encode(name, forKey: .name)
                    try container.encode(input, forKey: .input)
                case .toolResult(let toolUseID, let content):
                    try container.encode("tool_result", forKey: .type)
                    try container.encode(toolUseID, forKey: .tool_use_id)
                    try container.encode(content, forKey: .content)
                }
            }
        }
        struct Tool: Encodable {
            let name: String
            let description: String
            let input_schema: AIJSONValue
        }
        let model: String
        let max_tokens: Int
        let system: String?
        let messages: [Message]
        let tools: [Tool]?
        let temperature: Double?
        let top_p: Double?
        let top_k: Int?
    }

    private struct Response: Decodable {
        struct Block: Decodable {
            let type: String
            let text: String?
            let id: String?
            let name: String?
            let input: AIJSONValue?
        }
        let content: [Block]?
        let stop_reason: String?
    }
}

// MARK: - Gemini

struct GeminiAdapter: AIProviderAdapter, AIToolCallingProvider {
    let kind: AIProviderKind = .gemini
    let session: URLSession

    var supportsToolCalling: Bool { true }

    init(session: URLSession = .shared) {
        self.session = session
    }

    func chat(_ request: AIChatRequest, apiKey: String?) async throws -> AIChatResponse {
        let turn = try await toolTurn(AIToolCallRequest(
            provider: request.provider,
            model: request.model,
            messages: ProviderHTTP.chatMessages(from: request.messages),
            tools: [],
            temperature: request.temperature
        ), apiKey: apiKey)
        guard let text = turn.text, !text.isEmpty else {
            throw AIProviderError.invalidResponse("Gemini 响应没有文本内容")
        }
        return AIChatResponse(text: text, modelID: request.model.modelID,
                              usage: nil, requestID: nil)
    }

    func toolTurn(_ request: AIToolCallRequest, apiKey: String?) async throws -> AIToolTurn {
        let base = request.provider.normalizedBaseURL
        let modelID = request.model.modelID
        guard !base.isEmpty,
              let url = URL(string: base + "/models/\(modelID):generateContent") else {
            throw AIProviderError.invalidBaseURL(request.provider.baseURL)
        }

        var systemText: [String] = []
        var contents: [Content] = []
        var pendingResponses: [Part] = []

        func flushToolResponses() {
            guard !pendingResponses.isEmpty else { return }
            contents.append(Content(role: "user", parts: pendingResponses))
            pendingResponses = []
        }

        for message in request.messages {
            switch message.role {
            case .system:
                if let content = message.content, !content.isEmpty { systemText.append(content) }
            case .user:
                flushToolResponses()
                contents.append(Content(role: "user", parts: [.text(message.content ?? "")]))
            case .assistant:
                flushToolResponses()
                var parts: [Part] = []
                if let content = message.content, !content.isEmpty { parts.append(.text(content)) }
                for call in message.toolCalls {
                    parts.append(.functionCall(name: call.name,
                                               args: decodeArguments(call.argumentsJSON)))
                }
                if !parts.isEmpty {
                    contents.append(Content(role: "model", parts: parts))
                }
            case .tool:
                pendingResponses.append(.functionResponse(
                    name: message.toolName ?? message.toolCallID ?? "tool",
                    response: .object(["result": .string(message.content ?? "")])
                ))
            }
        }
        flushToolResponses()

        let body = Body(
            systemInstruction: systemText.isEmpty ? nil : Content(role: nil,
                                                                  parts: [.text(systemText.joined(separator: "\n\n"))]),
            contents: contents,
            tools: request.tools.isEmpty ? nil : [Tools(functionDeclarations: request.tools.map {
                .init(name: $0.name, description: $0.description, parameters: $0.schemaValue)
            })],
            generationConfig: GenerationConfig(temperature: request.temperature,
                                               maxOutputTokens: nil,
                                               topP: request.model.topP,
                                               topK: request.model.topK)
        )
        let data = try await ProviderHTTP.post(
            session: session,
            url: url,
            headers: ["x-goog-api-key": apiKey ?? ""],
            body: try JSONEncoder().encode(body),
            timeout: request.provider.timeout
        )
        let decoded: Response
        do {
            decoded = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw AIProviderError.decoding(error.localizedDescription)
        }
        guard let candidate = decoded.candidates?.first else {
            throw AIProviderError.invalidResponse("Gemini 缺少 candidates")
        }
        var text = ""
        var calls: [AIToolCall] = []
        for (index, part) in (candidate.content?.parts ?? []).enumerated() {
            if let value = part.text, !value.isEmpty { text += value }
            if let call = part.functionCall {
                calls.append(AIToolCall(
                    id: "gemini-\(index)-\(call.name)",
                    name: call.name,
                    argumentsJSON: encodeArguments(call.args)
                ))
            }
        }
        return AIToolTurn(text: text.isEmpty ? nil : text,
                          toolCalls: calls,
                          finishReason: candidate.finishReason)
    }

    private struct Body: Encodable {
        let systemInstruction: Content?
        let contents: [Content]
        let tools: [Tools]?
        let generationConfig: GenerationConfig?
    }

    private struct Content: Codable {
        let role: String?
        let parts: [Part]
    }

    private enum Part: Codable {
        case text(String)
        case functionCall(name: String, args: AIJSONValue)
        case functionResponse(name: String, response: AIJSONValue)

        enum CodingKeys: String, CodingKey {
            case text, functionCall, functionResponse
        }
        enum FunctionKeys: String, CodingKey { case name, args, response }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if let text = try container.decodeIfPresent(String.self, forKey: .text) {
                self = .text(text)
                return
            }
            if let call = try container.decodeIfPresent(FunctionCall.self, forKey: .functionCall) {
                self = .functionCall(name: call.name, args: call.args ?? .object([:]))
                return
            }
            if let response = try container.decodeIfPresent(FunctionResponse.self, forKey: .functionResponse) {
                self = .functionResponse(name: response.name, response: response.response ?? .object([:]))
                return
            }
            self = .text("")
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .text(let text):
                try container.encode(text, forKey: .text)
            case .functionCall(let name, let args):
                try container.encode(FunctionCall(name: name, args: args), forKey: .functionCall)
            case .functionResponse(let name, let response):
                try container.encode(FunctionResponse(name: name, response: response),
                                     forKey: .functionResponse)
            }
        }

        struct FunctionCall: Codable {
            let name: String
            let args: AIJSONValue?
        }
        struct FunctionResponse: Codable {
            let name: String
            let response: AIJSONValue?
        }
    }

    private struct Tools: Encodable {
        struct Declaration: Encodable {
            let name: String
            let description: String
            let parameters: AIJSONValue
        }
        let functionDeclarations: [Declaration]
    }

    private struct GenerationConfig: Encodable {
        let temperature: Double?
        let maxOutputTokens: Int?
        let topP: Double?
        let topK: Int?
    }

    private struct Response: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                let parts: [ResponsePart]?
            }
            let content: Content?
            let finishReason: String?
        }
        struct ResponsePart: Decodable {
            struct FunctionCall: Decodable {
                let name: String
                let args: AIJSONValue?
            }
            let text: String?
            let functionCall: FunctionCall?
        }
        let candidates: [Candidate]?
    }
}

// MARK: - Ollama

struct OllamaAdapter: AIProviderAdapter, AIToolCallingProvider {
    let kind: AIProviderKind = .ollama
    let session: URLSession

    var supportsToolCalling: Bool { true }

    init(session: URLSession = .shared) {
        self.session = session
    }

    func chat(_ request: AIChatRequest, apiKey: String?) async throws -> AIChatResponse {
        let turn = try await toolTurn(AIToolCallRequest(
            provider: request.provider,
            model: request.model,
            messages: ProviderHTTP.chatMessages(from: request.messages),
            tools: [],
            temperature: request.temperature
        ), apiKey: apiKey)
        guard let text = turn.text, !text.isEmpty else {
            throw AIProviderError.invalidResponse("Ollama 响应没有文本内容")
        }
        return AIChatResponse(text: text, modelID: request.model.modelID,
                              usage: nil, requestID: nil)
    }

    func toolTurn(_ request: AIToolCallRequest, apiKey: String?) async throws -> AIToolTurn {
        let base = request.provider.normalizedBaseURL
        guard !base.isEmpty, let url = URL(string: base + "/api/chat") else {
            throw AIProviderError.invalidBaseURL(request.provider.baseURL)
        }
        var messages: [Body.Message] = []
        for message in request.messages {
            switch message.role {
            case .system, .user, .assistant:
                messages.append(.init(role: message.role.rawValue,
                                      content: message.content,
                                      tool_name: nil,
                                      tool_calls: message.toolCalls.isEmpty ? nil : message.toolCalls.map {
                                          .init(function: .init(name: $0.name,
                                                                arguments: decodeArguments($0.argumentsJSON)))
                                      }))
            case .tool:
                messages.append(.init(role: "tool",
                                      content: message.content,
                                      tool_name: message.toolName,
                                      tool_calls: nil))
            }
        }
        let body = Body(
            model: request.model.modelID,
            messages: messages,
            tools: request.tools.isEmpty ? nil : request.tools.map {
                .init(function: .init(name: $0.name, description: $0.description,
                                      parameters: $0.schemaValue))
            },
            stream: false,
            options: .init(temperature: request.temperature,
                           num_predict: nil,
                           top_p: request.model.topP,
                           top_k: request.model.topK)
        )
        var headers: [String: String] = [:]
        if let apiKey, !apiKey.isEmpty {
            headers["Authorization"] = "Bearer \(apiKey)"
        }
        let data = try await ProviderHTTP.post(
            session: session, url: url, headers: headers,
            body: try JSONEncoder().encode(body),
            timeout: request.provider.timeout
        )
        let decoded: Response
        do {
            decoded = try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw AIProviderError.decoding(error.localizedDescription)
        }
        let calls = (decoded.message?.tool_calls ?? []).enumerated().map { index, call in
            AIToolCall(id: "ollama-\(index)-\(call.function.name)",
                       name: call.function.name,
                       argumentsJSON: encodeArguments(call.function.arguments))
        }
        return AIToolTurn(text: decoded.message?.content.flatMap { $0.isEmpty ? nil : $0 },
                          toolCalls: calls,
                          finishReason: decoded.done_reason)
    }

    private struct Body: Encodable {
        struct Message: Encodable {
            struct Call: Encodable {
                struct Function: Encodable {
                    let name: String
                    let arguments: AIJSONValue
                }
                let function: Function
            }
            let role: String
            let content: String?
            let tool_name: String?
            let tool_calls: [Call]?
        }
        struct Tool: Encodable {
            struct Function: Encodable {
                let name: String
                let description: String
                let parameters: AIJSONValue
            }
            let type = "function"
            let function: Function
        }
        struct Options: Encodable {
            let temperature: Double?
            let num_predict: Int?
            let top_p: Double?
            let top_k: Int?
        }
        let model: String
        let messages: [Message]
        let tools: [Tool]?
        let stream: Bool
        let options: Options
    }

    private struct Response: Decodable {
        struct Message: Decodable {
            struct Call: Decodable {
                struct Function: Decodable {
                    let name: String
                    let arguments: AIJSONValue
                }
                let function: Function
            }
            let role: String?
            let content: String?
            let tool_calls: [Call]?
        }
        let message: Message?
        let done_reason: String?
    }
}

// MARK: - 参数 JSON 转换

private func decodeArguments(_ json: String) -> AIJSONValue {
    guard let data = json.data(using: .utf8),
          let value = try? JSONDecoder().decode(AIJSONValue.self, from: data) else {
        return .object([:])
    }
    return value
}

private func encodeArguments(_ value: AIJSONValue?) -> String {
    guard let value,
          let data = try? JSONEncoder().encode(value),
          let text = String(data: data, encoding: .utf8) else {
        return "{}"
    }
    return text
}
