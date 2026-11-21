import Foundation

// MARK: - Provider Adapter 协议（Phase 2）
// 非流式请求为阶段 2 的必需能力；流式契约提前定义，阶段 4 实现。
// 取消通过 Swift Task 取消传播到 URLSession（adapter 内部映射为 .cancelled）。

protocol AIProviderAdapter: Sendable {
    var kind: AIProviderKind { get }

    /// 是否实现完整工具调用（Tool Calling）。默认 false，绝不伪造能力。
    var supportsToolCalling: Bool { get }

    func chat(_ request: AIChatRequest, apiKey: String?) async throws -> AIChatResponse

    func streamChat(_ request: AIChatRequest,
                    apiKey: String?) -> AsyncThrowingStream<AIStreamEvent, Error>
}

extension AIProviderAdapter {
    var supportsToolCalling: Bool { false }
}

extension AIProviderAdapter {
    /// 默认不支持流式：由各 Adapter 在阶段 4 覆盖
    func streamChat(_ request: AIChatRequest,
                    apiKey: String?) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            continuation.finish(throwing: AIProviderError.notImplemented("\(kind.displayName) 流式响应"))
        }
    }
}

// MARK: - OpenAI / OpenAI 兼容 Adapter
// 两者共享 Chat Completions 线格式，仅 Base URL 与可选鉴权不同。
// 该实现只做非流式；stream 字段固定 false。

final class OpenAICompatibleAdapter: AIProviderAdapter, @unchecked Sendable {
    let kind: AIProviderKind
    let session: URLSession

    var supportsToolCalling: Bool { true }

    init(kind: AIProviderKind = .openAI, session: URLSession = .shared) {
        self.kind = kind
        self.session = session
    }

    func chat(_ request: AIChatRequest, apiKey: String?) async throws -> AIChatResponse {
        try Task.checkCancellation()

        let urlRequest = try Self.makeURLRequest(request, apiKey: apiKey, stream: false)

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
            throw Self.mapHTTPError(status: http.statusCode, data: data,
                                    response: http, provider: request.provider)
        }
        return try Self.parseSuccess(data: data, fallbackModel: request.model.modelID)
    }

    // MARK: 流式（SSE）

    func streamChat(_ request: AIChatRequest,
                    apiKey: String?) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var accumulated = ""
                do {
                    let urlRequest = try Self.makeURLRequest(request, apiKey: apiKey, stream: true)
                    let (bytes, response) = try await session.bytes(for: urlRequest)
                    guard let http = response as? HTTPURLResponse else {
                        throw AIProviderError.invalidResponse("缺少 HTTP 状态")
                    }
                    guard (200...299).contains(http.statusCode) else {
                        var body = Data()
                        for try await byte in bytes {
                            body.append(byte)
                            if body.count >= 2048 { break }
                        }
                        throw Self.mapHTTPError(status: http.statusCode, data: body,
                                                response: http, provider: request.provider)
                    }

                    var sawTerminal = false
                    var endReason: AIStreamEndReason?
                    for try await line in bytes.lines {
                        try Task.checkCancellation()
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5)
                            .trimmingCharacters(in: .whitespaces)
                        if payload == "[DONE]" {
                            sawTerminal = true
                            endReason = .doneMarker
                            break
                        }
                        guard let data = payload.data(using: .utf8) else { continue }
                        let chunk = Self.parseStreamChunk(data)
                        if let delta = chunk.delta, !delta.isEmpty {
                            accumulated += delta
                            continuation.yield(.delta(delta))
                        }
                        // 思考过程增量：单独事件，不混入正文
                        if let reasoning = chunk.reasoning, !reasoning.isEmpty {
                            continuation.yield(.reasoningDelta(reasoning))
                        }
                        // OpenAI SSE 的另一种正常终止信号：finish_reason 非空
                        if chunk.finishReason != nil {
                            sawTerminal = true
                            if endReason == nil { endReason = .finishReason }
                        }
                    }
                    try Task.checkCancellation()
                    // 未收到协议终止标志就结束 = 异常中断，不得标记 completed
                    guard sawTerminal, let endReason else {
                        throw AIProviderError.streamInterrupted
                    }
                    continuation.yield(.completed(AIChatResponse(
                        text: accumulated,
                        modelID: request.model.modelID,
                        usage: nil,
                        requestID: nil
                    ), endReason: endReason))
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: AIProviderError.cancelled)
                } catch let error as AIProviderError {
                    continuation.finish(throwing: error)
                } catch let error as URLError {
                    if error.code == .cancelled {
                        continuation.finish(throwing: AIProviderError.cancelled)
                    } else if error.code == .timedOut {
                        continuation.finish(throwing: AIProviderError.timeout)
                    } else {
                        continuation.finish(throwing: AIProviderError.transport(error.localizedDescription))
                    }
                } catch {
                    continuation.finish(throwing: AIProviderError.transport(error.localizedDescription))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: 请求构造

    private struct Body: Encodable {
        struct Message: Encodable {
            let role: String
            let content: String
        }
        struct StreamOptions: Encodable {
            let include_usage: Bool
        }
        let model: String
        let messages: [Message]
        let temperature: Double?
        let top_p: Double?
        let max_tokens: Int?
        let stream: Bool
        let stream_options: StreamOptions?
    }

    private static func makeURLRequest(_ request: AIChatRequest,
                                       apiKey: String?,
                                       stream: Bool) throws -> URLRequest {
        let base = request.provider.normalizedBaseURL
        let endpoint = request.provider.isFullURL ? base : base + "/chat/completions"
        guard !base.isEmpty,
              let url = URL(string: endpoint) else {
            throw AIProviderError.invalidBaseURL(request.provider.baseURL)
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = max(5, request.provider.timeout)
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if stream {
            urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        }
        if let apiKey, !apiKey.isEmpty {
            urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        let body = Body(
            model: request.model.modelID,
            messages: request.messages.map { .init(role: $0.role.rawValue, content: $0.content) },
            temperature: request.temperature,
            top_p: request.model.topP,
            max_tokens: request.maxTokens,
            stream: stream,
            stream_options: stream ? .init(include_usage: true) : nil
        )
        do {
            urlRequest.httpBody = try JSONEncoder().encode(body)
        } catch {
            throw AIProviderError.decoding("请求体编码失败")
        }
        return urlRequest
    }

    private struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                let content: String?
                /// DeepSeek 等兼容服务的思考过程增量
                let reasoning_content: String?
            }
            let delta: Delta?
            /// OpenAI 协议：finish_reason 非空表示本轮生成正常结束
            let finish_reason: String?
        }
        let choices: [Choice]?
    }

    /// 解析一个 SSE data 行：增量文本 + 思考增量 + 是否出现协议终止信号
    private static func parseStreamChunk(_ data: Data) -> (delta: String?,
                                                            reasoning: String?,
                                                            finishReason: String?) {
        guard let chunk = try? JSONDecoder().decode(StreamChunk.self, from: data),
              let choice = chunk.choices?.first else { return (nil, nil, nil) }
        let text = choice.delta?.content
        let reasoning = choice.delta?.reasoning_content
        return (text?.isEmpty == false ? text : nil,
                reasoning?.isEmpty == false ? reasoning : nil,
                choice.finish_reason)
    }

    // MARK: 响应解析

    private struct ResponseBody: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
                /// 非流式响应的思考过程（DeepSeek 等）
                let reasoning_content: String?
            }
            let message: Message?
        }
        struct Usage: Decodable {
            let prompt_tokens: Int?
            let completion_tokens: Int?
            let total_tokens: Int?
        }
        let id: String?
        let model: String?
        let choices: [Choice]?
        let usage: Usage?
    }

    private static func parseSuccess(data: Data, fallbackModel: String) throws -> AIChatResponse {
        let decoded: ResponseBody
        do {
            decoded = try JSONDecoder().decode(ResponseBody.self, from: data)
        } catch {
            throw AIProviderError.decoding(error.localizedDescription)
        }
        guard let text = decoded.choices?.first?.message?.content, !text.isEmpty else {
            throw AIProviderError.invalidResponse("choices[0].message.content 为空")
        }
        let usage = decoded.usage.map {
            AIUsage(promptTokens: $0.prompt_tokens,
                    completionTokens: $0.completion_tokens,
                    totalTokens: $0.total_tokens)
        }
        return AIChatResponse(text: text,
                              modelID: decoded.model ?? fallbackModel,
                              usage: usage,
                              requestID: decoded.id,
                              reasoning: decoded.choices?.first?.message?.reasoning_content ?? "")
    }

    // MARK: HTTP 错误映射（响应体截断，绝不回显请求头/密钥）

    private static func mapHTTPError(status: Int, data: Data,
                                     response: HTTPURLResponse,
                                     provider: AIProviderConfig) -> AIProviderError {
        switch status {
        case 401, 403:
            return .unauthorized
        case 429:
            let retry = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            return .rateLimited(retryAfter: retry)
        default:
            let message = Self.serverMessage(from: data)
            return .httpStatus(status, message)
        }
    }

    private static func serverMessage(from data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let error = object["error"] as? [String: Any],
           let message = error["message"] as? String {
            return String(message.prefix(300))
        }
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        return String(text.prefix(300))
    }
}

// MARK: - 其他厂商 Adapter
// 实现位于 AIProviderAdaptersPhase8.swift（Anthropic / Gemini / Ollama）。
// 各协议差异独立处理，不复用 OpenAI 的 messages/choices 结构。

// MARK: - Registry

enum AIProviderRegistry {
    static func makeAdapter(for kind: AIProviderKind,
                            session: URLSession = .shared) -> any AIProviderAdapter {
        switch kind {
        case .openAI:
            return OpenAICompatibleAdapter(kind: .openAI, session: session)
        case .openAICompatible:
            return OpenAICompatibleAdapter(kind: .openAICompatible, session: session)
        case .anthropic:
            return AnthropicAdapter(session: session)
        case .gemini:
            return GeminiAdapter(session: session)
        case .ollama:
            return OllamaAdapter(session: session)
        }
    }
}
