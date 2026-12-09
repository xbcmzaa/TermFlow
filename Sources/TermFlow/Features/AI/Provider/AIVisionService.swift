import Foundation

// MARK: - 视觉请求（RDP 截图问 AI）
//
// 与普通聊天分开：只做「一张截图 + 文本」的非流式请求，不进入工具调用循环。
// 这样截图只存在于本次请求与面板内存中，不会写进聊天数据库，也不会触发本地终端工具。

struct AIVisionTurn: Sendable {
    enum Role: String, Sendable {
        case user
        case assistant
    }

    var role: Role
    var text: String
    /// 仅用户轮次可能携带；远程桌面截图统一 PNG。
    var imagePNG: Data?
}

struct AIVisionService: Sendable {
    let providerService: AIProviderService

    init(providerService: AIProviderService = AIProviderService()) {
        self.providerService = providerService
    }

    func ask(provider: AIProviderConfig,
             model: AIModelConfig,
             history: [AIVisionTurn]) async throws -> String {
        guard !history.isEmpty else {
            throw AIProviderError.invalidResponse("没有可发送的视觉消息")
        }
        let apiKey = try await providerService.resolveAPIKey(for: provider)
        switch provider.kind.wireFormat {
        case .openAIChatCompletions:
            return try await askOpenAI(provider: provider, model: model,
                                       history: history, apiKey: apiKey)
        case .anthropicMessages:
            return try await askAnthropic(provider: provider, model: model,
                                          history: history, apiKey: apiKey)
        case .geminiGenerateContent:
            return try await askGemini(provider: provider, model: model,
                                       history: history, apiKey: apiKey)
        case .ollamaChat:
            return try await askOllama(provider: provider, model: model, history: history)
        }
    }

    // MARK: - OpenAI / OpenAI 兼容

    private struct OpenAIPart: Encodable {
        let type: String
        var text: String?
        var image_url: OpenAIImageURL?

        struct OpenAIImageURL: Encodable {
            let url: String
        }
    }

    private struct OpenAIContent: Encodable {
        var text: String?
        var parts: [OpenAIPart]?

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            if let parts {
                try container.encode(parts)
            } else {
                try container.encode(text ?? "")
            }
        }
    }

    private struct OpenAIMessage: Encodable {
        let role: String
        let content: OpenAIContent
    }

    private struct OpenAIRequestBody: Encodable {
        let model: String
        let messages: [OpenAIMessage]
    }

    private struct OpenAIResponseBody: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable {
                let content: String?
            }
            let message: Message?
        }
        let choices: [Choice]?
    }

    private func askOpenAI(provider: AIProviderConfig,
                           model: AIModelConfig,
                           history: [AIVisionTurn],
                           apiKey: String?) async throws -> String {
        let base = provider.normalizedBaseURL
        let endpoint = provider.isFullURL ? base : base + "/chat/completions"
        guard !base.isEmpty, let url = URL(string: endpoint) else {
            throw AIProviderError.invalidBaseURL(provider.baseURL)
        }

        var messages: [OpenAIMessage] = [
            OpenAIMessage(role: "system",
                          content: OpenAIContent(text: Self.systemPrompt, parts: nil)),
        ]
        for turn in history {
            let role = turn.role.rawValue
            if let image = turn.imagePNG {
                let parts = [
                    OpenAIPart(type: "text", text: turn.text, image_url: nil),
                    OpenAIPart(type: "image_url",
                               text: nil,
                               image_url: .init(url: "data:image/png;base64,\(image.base64EncodedString())")),
                ]
                messages.append(OpenAIMessage(role: role,
                                              content: OpenAIContent(text: nil, parts: parts)))
            } else {
                messages.append(OpenAIMessage(role: role,
                                              content: OpenAIContent(text: turn.text, parts: nil)))
            }
        }

        var headers: [String: String] = [:]
        if let apiKey, !apiKey.isEmpty {
            headers["Authorization"] = "Bearer \(apiKey)"
        }
        let body = try encode(OpenAIRequestBody(model: model.modelID, messages: messages))
        let data = try await ProviderHTTP.post(session: .shared, url: url, headers: headers,
                                               body: body, timeout: provider.timeout)
        guard let parsed = try? JSONDecoder().decode(OpenAIResponseBody.self, from: data),
              let text = parsed.choices?.first?.message?.content,
              !text.isEmpty else {
            throw AIProviderError.decoding("视觉响应没有文本内容")
        }
        return text
    }

    // MARK: - Anthropic

    private struct AnthropicBlock: Encodable {
        let type: String
        var text: String?
        var source: AnthropicImageSource?

        struct AnthropicImageSource: Encodable {
            let type: String
            let media_type: String
            let data: String
        }
    }

    private struct AnthropicMessage: Encodable {
        let role: String
        let content: [AnthropicBlock]
    }

    private struct AnthropicRequestBody: Encodable {
        let model: String
        let max_tokens: Int
        let system: String
        let messages: [AnthropicMessage]
    }

    private struct AnthropicResponseBody: Decodable {
        struct Block: Decodable {
            let type: String?
            let text: String?
        }
        let content: [Block]?
    }

    private func askAnthropic(provider: AIProviderConfig,
                              model: AIModelConfig,
                              history: [AIVisionTurn],
                              apiKey: String?) async throws -> String {
        let base = provider.normalizedBaseURL
        let endpoint = provider.isFullURL ? base : base + "/messages"
        guard !base.isEmpty, let url = URL(string: endpoint) else {
            throw AIProviderError.invalidBaseURL(provider.baseURL)
        }

        let messages = history.map { turn -> AnthropicMessage in
            var blocks: [AnthropicBlock] = []
            if !turn.text.isEmpty {
                blocks.append(AnthropicBlock(type: "text", text: turn.text, source: nil))
            }
            if let image = turn.imagePNG {
                blocks.append(AnthropicBlock(
                    type: "image",
                    text: nil,
                    source: .init(type: "base64", media_type: "image/png",
                                  data: image.base64EncodedString())))
            }
            return AnthropicMessage(role: turn.role.rawValue, content: blocks)
        }

        var headers: [String: String] = ["anthropic-version": "2023-06-01"]
        if let apiKey, !apiKey.isEmpty {
            headers["x-api-key"] = apiKey
        }
        let body = try encode(AnthropicRequestBody(model: model.modelID, max_tokens: 2048,
                                                   system: Self.systemPrompt, messages: messages))
        let data = try await ProviderHTTP.post(session: .shared, url: url, headers: headers,
                                               body: body, timeout: provider.timeout)
        guard let parsed = try? JSONDecoder().decode(AnthropicResponseBody.self, from: data),
              let text = parsed.content?.compactMap(\.text).joined(),
              !text.isEmpty else {
            throw AIProviderError.decoding("视觉响应没有文本内容")
        }
        return text
    }

    // MARK: - Gemini

    private struct GeminiInlineData: Encodable {
        let mime_type: String
        let data: String
    }

    private struct GeminiPart: Encodable {
        var text: String?
        var inline_data: GeminiInlineData?
    }

    private struct GeminiContent: Encodable {
        let role: String
        let parts: [GeminiPart]
    }

    private struct GeminiRequestBody: Encodable {
        struct SystemInstruction: Encodable {
            let parts: [GeminiPart]
        }
        let system_instruction: SystemInstruction
        let contents: [GeminiContent]
    }

    private struct GeminiResponseBody: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable {
                    let text: String?
                }
                let parts: [Part]?
            }
            let content: Content?
        }
        let candidates: [Candidate]?
    }

    private func askGemini(provider: AIProviderConfig,
                           model: AIModelConfig,
                           history: [AIVisionTurn],
                           apiKey: String?) async throws -> String {
        let base = provider.normalizedBaseURL
        let modelPath = model.modelID.hasPrefix("models/") ? model.modelID : "models/\(model.modelID)"
        let rawEndpoint = provider.isFullURL ? base : base + "/\(modelPath):generateContent"
        guard !base.isEmpty, var url = URL(string: rawEndpoint) else {
            throw AIProviderError.invalidBaseURL(provider.baseURL)
        }
        if let apiKey, !apiKey.isEmpty {
            let separator = (url.query == nil) ? "?" : "&"
            if let withKey = URL(string: rawEndpoint + separator + "key=" + apiKey) {
                url = withKey
            }
        }

        let contents = history.map { turn -> GeminiContent in
            var parts: [GeminiPart] = []
            if !turn.text.isEmpty {
                parts.append(GeminiPart(text: turn.text, inline_data: nil))
            }
            if let image = turn.imagePNG {
                parts.append(GeminiPart(
                    text: nil,
                    inline_data: .init(mime_type: "image/png",
                                       data: image.base64EncodedString())))
            }
            return GeminiContent(role: turn.role == .assistant ? "model" : "user", parts: parts)
        }
        let body = try encode(GeminiRequestBody(
            system_instruction: .init(parts: [GeminiPart(text: Self.systemPrompt, inline_data: nil)]),
            contents: contents))
        let data = try await ProviderHTTP.post(session: .shared, url: url, headers: [:],
                                               body: body, timeout: provider.timeout)
        guard let parsed = try? JSONDecoder().decode(GeminiResponseBody.self, from: data),
              let text = parsed.candidates?.first?.content?.parts?.compactMap(\.text).joined(),
              !text.isEmpty else {
            throw AIProviderError.decoding("视觉响应没有文本内容")
        }
        return text
    }

    // MARK: - Ollama

    private struct OllamaMessage: Encodable {
        let role: String
        let content: String
        var images: [String]?
    }

    private struct OllamaRequestBody: Encodable {
        let model: String
        let messages: [OllamaMessage]
        let stream: Bool
    }

    private struct OllamaResponseBody: Decodable {
        struct Message: Decodable {
            let content: String?
        }
        let message: Message?
    }

    private func askOllama(provider: AIProviderConfig,
                           model: AIModelConfig,
                           history: [AIVisionTurn]) async throws -> String {
        let base = provider.normalizedBaseURL
        let endpoint = provider.isFullURL ? base : base + "/api/chat"
        guard !base.isEmpty, let url = URL(string: endpoint) else {
            throw AIProviderError.invalidBaseURL(provider.baseURL)
        }
        var messages: [OllamaMessage] = []
        for turn in history {
            messages.append(OllamaMessage(
                role: turn.role.rawValue,
                content: turn.text,
                images: turn.imagePNG.map { [$0.base64EncodedString()] }))
        }
        let body = try encode(OllamaRequestBody(model: model.modelID, messages: messages, stream: false))
        let data = try await ProviderHTTP.post(session: .shared, url: url, headers: [:],
                                               body: body, timeout: provider.timeout)
        guard let parsed = try? JSONDecoder().decode(OllamaResponseBody.self, from: data),
              let text = parsed.message?.content,
              !text.isEmpty else {
            throw AIProviderError.decoding("视觉响应没有文本内容")
        }
        return text
    }

    // MARK: - Helpers

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try JSONEncoder().encode(value)
        } catch {
            throw AIProviderError.decoding("视觉请求编码失败")
        }
    }

    static let systemPrompt = """
    你是 TermFlow 的远程桌面运维助手。用户会发送一张远程桌面（RDP）截图和问题。
    请先观察截图中的界面、窗口、报错与状态，再给出针对性的判断和下一步操作建议。
    不要编造截图中不存在的文字或按钮；如果信息不足，明确指出还需要查看哪里。
    回答使用简体中文，简明、可执行，必要时用 1-2-3 步骤列出。
    """
}
