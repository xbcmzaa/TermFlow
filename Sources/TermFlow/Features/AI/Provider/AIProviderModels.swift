import Foundation

// MARK: - Provider 基础模型（Phase 2）
// 本文件只定义协议无关的数据结构与能力声明，不做网络请求。
// 不同厂商的请求/响应格式由各自 Adapter 负责，不能假定完全兼容。

enum AIProviderKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case openAI
    case openAICompatible
    case anthropic
    case gemini
    case ollama

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .openAI: return "OpenAI"
        case .openAICompatible: return "OpenAI 兼容"
        case .anthropic: return "Anthropic"
        case .gemini: return "Google Gemini"
        case .ollama: return "Ollama"
        }
    }

    /// 默认 Base URL；OpenAI 兼容必须由用户提供
    var defaultBaseURL: String {
        switch self {
        case .openAI: return "https://api.openai.com/v1"
        case .openAICompatible: return ""
        case .anthropic: return "https://api.anthropic.com/v1"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta"
        case .ollama: return "http://127.0.0.1:11434"
        }
    }

    /// 协议线格式（显式区分，避免把一家格式套到另一家）
    var wireFormat: AIWireFormat {
        switch self {
        case .openAI, .openAICompatible: return .openAIChatCompletions
        case .anthropic: return .anthropicMessages
        case .gemini: return .geminiGenerateContent
        case .ollama: return .ollamaChat
        }
    }

    var requiresAPIKeyByDefault: Bool {
        switch self {
        case .openAI, .anthropic, .gemini: return true
        case .openAICompatible: return true   // 可被 ProviderConfig.requiresAPIKey 覆盖
        case .ollama: return false
        }
    }

    /// 是否已有可用的网络适配器。未实现前 UI 明确标注「即将支持」，
    /// 不允许把占位实现展示为可用能力。
    var isImplemented: Bool {
        switch self {
        case .openAI, .openAICompatible, .anthropic, .gemini, .ollama: return true
        }
    }

}

enum AIWireFormat: String, Codable, Sendable {
    case openAIChatCompletions
    case anthropicMessages
    case geminiGenerateContent
    case ollamaChat
}

struct AIModelCapabilities: Codable, Equatable, Sendable {
    var streaming: Bool
    var toolCalls: Bool
    var structuredOutput: Bool
    var vision: Bool

    static let none = AIModelCapabilities(streaming: false, toolCalls: false,
                                          structuredOutput: false, vision: false)
    static let openAIChat = AIModelCapabilities(streaming: true, toolCalls: true,
                                                structuredOutput: true, vision: false)
    static let ollamaChat = AIModelCapabilities(streaming: true, toolCalls: false,
                                                structuredOutput: false, vision: false)
}

struct AIProviderConfig: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var kind: AIProviderKind
    var name: String
    var baseURL: String
    var defaultModelID: String
    var requiresAPIKey: Bool
    var timeout: TimeInterval
    var isEnabled: Bool
    /// 自定义模型：Base URL 已是完整请求地址（不再自动追加 /chat/completions）
    var isFullURL: Bool

    init(id: UUID = UUID(),
         kind: AIProviderKind,
         name: String? = nil,
         baseURL: String? = nil,
         defaultModelID: String = "",
         requiresAPIKey: Bool? = nil,
         timeout: TimeInterval = 30,
         isEnabled: Bool = true,
         isFullURL: Bool = false) {
        self.id = id
        self.kind = kind
        self.name = name ?? kind.displayName
        self.baseURL = baseURL ?? kind.defaultBaseURL
        self.defaultModelID = defaultModelID
        self.requiresAPIKey = requiresAPIKey ?? kind.requiresAPIKeyByDefault
        self.timeout = timeout
        self.isEnabled = isEnabled
        self.isFullURL = isFullURL
    }

    private enum CodingKeys: String, CodingKey {
        case id, kind, name, baseURL, defaultModelID
        case requiresAPIKey, timeout, isEnabled, isFullURL
    }

    /// 兼容旧存档：isFullURL 缺失时按 false 解码
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        kind = try c.decode(AIProviderKind.self, forKey: .kind)
        name = try c.decode(String.self, forKey: .name)
        baseURL = try c.decode(String.self, forKey: .baseURL)
        defaultModelID = try c.decodeIfPresent(String.self, forKey: .defaultModelID) ?? ""
        requiresAPIKey = try c.decodeIfPresent(Bool.self, forKey: .requiresAPIKey)
            ?? kind.requiresAPIKeyByDefault
        timeout = try c.decodeIfPresent(TimeInterval.self, forKey: .timeout) ?? 30
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        isFullURL = try c.decodeIfPresent(Bool.self, forKey: .isFullURL) ?? false
    }

    /// 凭据库账号（不含密钥本身；配置可安全持久化）
    var apiKeyAccount: String { SecretStore.aiProviderAccount(id) }

    /// 统一去掉尾部斜杠，Adapter 自行拼接路径
    var normalizedBaseURL: String {
        var value = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }
}

struct AIModelConfig: Identifiable, Codable, Equatable, Sendable {
    /// 全局唯一：providerID + modelID
    var id: String
    var providerID: UUID
    var modelID: String
    var displayName: String
    var capabilities: AIModelCapabilities

    // MARK: 高级配置（v0.28.109）
    // 全部可选：旧存档缺少这些键时按默认值解码（见 init(from:)）。

    /// 上下文窗口：输入上限（Token）
    var contextInputTokens: Int?
    /// 上下文窗口：输出上限（Token），留空时由服务端默认
    var contextOutputTokens: Int?
    /// 工具调用轮数上限（默认 500）
    var toolRoundLimit: Int?
    /// 模型系列：针对特定系列优化 Prompt 与超参
    var modelFamily: String?
    /// 思考强度参数路径，例如 reasoning_effort / reasoning.effort
    var reasoningParameter: String?
    /// 思考强度可选值，例如 low / medium / high
    var reasoningValues: [String]
    /// 采样参数：温度（0 ~ 2）
    var temperature: Double?
    /// 采样参数：Top P（0 ~ 1）
    var topP: Double?
    /// 采样参数：Top K（1 ~ 100）
    var topK: Int?

    /// 默认工具调用轮数（截图默认值 500）
    static let defaultToolRoundLimit = 500

    init(providerID: UUID, modelID: String, displayName: String? = nil,
         capabilities: AIModelCapabilities = .openAIChat,
         contextInputTokens: Int? = nil,
         contextOutputTokens: Int? = nil,
         toolRoundLimit: Int? = nil,
         modelFamily: String? = nil,
         reasoningParameter: String? = nil,
         reasoningValues: [String] = [],
         temperature: Double? = nil,
         topP: Double? = nil,
         topK: Int? = nil) {
        self.id = "\(providerID.uuidString):\(modelID)"
        self.providerID = providerID
        self.modelID = modelID
        self.displayName = displayName ?? modelID
        self.capabilities = capabilities
        self.contextInputTokens = contextInputTokens
        self.contextOutputTokens = contextOutputTokens
        self.toolRoundLimit = toolRoundLimit
        self.modelFamily = modelFamily
        self.reasoningParameter = reasoningParameter
        self.reasoningValues = reasoningValues
        self.temperature = temperature
        self.topP = topP
        self.topK = topK
    }

    private enum CodingKeys: String, CodingKey {
        case id, providerID, modelID, displayName, capabilities
        case contextInputTokens, contextOutputTokens, toolRoundLimit, modelFamily
        case reasoningParameter, reasoningValues, temperature, topP, topK
    }

    /// 兼容旧存档：新增字段一律 decodeIfPresent + 默认值
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        providerID = try c.decode(UUID.self, forKey: .providerID)
        modelID = try c.decode(String.self, forKey: .modelID)
        displayName = try c.decode(String.self, forKey: .displayName)
        capabilities = try c.decodeIfPresent(AIModelCapabilities.self, forKey: .capabilities)
            ?? .openAIChat
        contextInputTokens = try c.decodeIfPresent(Int.self, forKey: .contextInputTokens)
        contextOutputTokens = try c.decodeIfPresent(Int.self, forKey: .contextOutputTokens)
        toolRoundLimit = try c.decodeIfPresent(Int.self, forKey: .toolRoundLimit)
        modelFamily = try c.decodeIfPresent(String.self, forKey: .modelFamily)
        reasoningParameter = try c.decodeIfPresent(String.self, forKey: .reasoningParameter)
        reasoningValues = try c.decodeIfPresent([String].self, forKey: .reasoningValues) ?? []
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature)
        topP = try c.decodeIfPresent(Double.self, forKey: .topP)
        topK = try c.decodeIfPresent(Int.self, forKey: .topK)
    }

    /// 列表展示名：未设置展示名时回退 Model ID
    var title: String {
        displayName.trimmingCharacters(in: .whitespaces).isEmpty ? modelID : displayName
    }

    /// 请求使用的温度：显式请求值优先，其次模型默认配置
    func resolvedTemperature(_ explicit: Double?) -> Double? {
        explicit ?? temperature
    }
}

// MARK: - 对话请求 / 响应

enum AIChatRole: String, Codable, Sendable {
    case system
    case user
    case assistant
}

struct AIChatMessage: Codable, Equatable, Sendable {
    let role: AIChatRole
    let content: String
}

struct AIChatRequest: Equatable, Sendable {
    var provider: AIProviderConfig
    var model: AIModelConfig
    var messages: [AIChatMessage]
    var temperature: Double?
    var maxTokens: Int?

    init(provider: AIProviderConfig, model: AIModelConfig,
         messages: [AIChatMessage], temperature: Double? = nil, maxTokens: Int? = nil) {
        self.provider = provider
        self.model = model
        self.messages = messages
        // 显式参数优先；未指定时使用模型高级配置里的采样温度与输出上限
        self.temperature = model.resolvedTemperature(temperature)
        self.maxTokens = maxTokens ?? model.contextOutputTokens
    }
}

struct AIUsage: Equatable, Sendable {
    var promptTokens: Int?
    var completionTokens: Int?
    var totalTokens: Int?
}

struct AIChatResponse: Equatable, Sendable {
    var text: String
    var modelID: String
    var usage: AIUsage?
    var requestID: String?
    /// 非流式响应的思考过程（reasoning_content）；空 = 该服务未返回
    var reasoning: String = ""
}

/// 流式正常结束的来源（诊断用；不同 Provider 协议自行判定）
enum AIStreamEndReason: String, Equatable, Sendable {
    /// OpenAI SSE 显式结束标记 `[DONE]`
    case doneMarker = "done_marker"
    /// OpenAI SSE 的 finish_reason 非空（兼容未发送 [DONE] 的服务）
    case finishReason = "finish_reason"
    /// 该 Provider 协议约定 EOF 即正常结束（OpenAI 不使用；留给独立 Adapter）
    case normalEOF = "normal_eof"
}

/// 流式事件（阶段 4）
enum AIStreamEvent: Equatable, Sendable {
    case delta(String)
    /// 模型思考过程增量（reasoning_content；DeepSeek / 兼容服务返回）
    case reasoningDelta(String)
    case completed(AIChatResponse, endReason: AIStreamEndReason)
}

// MARK: - 统一错误

enum AIProviderError: LocalizedError, Equatable {
    case missingAPIKey(provider: String)
    case invalidBaseURL(String)
    case unauthorized
    case rateLimited(retryAfter: TimeInterval?)
    case httpStatus(Int, String?)
    case invalidResponse(String)
    case decoding(String)
    case transport(String)
    case timeout
    case cancelled
    /// 流式连接结束但未收到该 Provider 协议的终止标志（非用户取消）
    case streamInterrupted
    case unsupportedProvider(AIProviderKind)
    case unsupportedCapability(String)
    case notImplemented(String)

    var errorDescription: String? {
        switch self {
        case .missingAPIKey(let provider):
            return "\(provider) 尚未配置 API Key"
        case .invalidBaseURL(let value):
            return "Base URL 无效：\(value)"
        case .unauthorized:
            return "鉴权失败（401/403），请检查 API Key"
        case .rateLimited:
            return "请求过于频繁或额度不足（429）"
        case .httpStatus(let code, let message):
            return "服务返回 HTTP \(code)\(message.map { "：\($0)" } ?? "")"
        case .invalidResponse(let reason):
            return "响应格式不符合预期：\(reason)"
        case .decoding(let reason):
            return "响应解析失败：\(reason)"
        case .transport(let reason):
            return "网络请求失败：\(reason)"
        case .timeout:
            return "请求超时"
        case .cancelled:
            return "请求已取消"
        case .streamInterrupted:
            return "流式响应异常中断（未收到协议结束标志）"
        case .unsupportedProvider(let kind):
            return "\(kind.displayName) 适配器尚未实现"
        case .unsupportedCapability(let capability):
            return "当前模型不支持：\(capability)"
        case .notImplemented(let feature):
            return "尚未实现：\(feature)"
        }
    }
}
