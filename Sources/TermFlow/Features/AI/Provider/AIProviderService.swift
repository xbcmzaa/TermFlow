import Foundation

// MARK: - Provider 请求服务（Phase 2）
// 唯一负责：从 SecretVault 取密钥 → 选择 Adapter → 发起请求。
// 密钥只在内存中短暂存在，不写入请求日志、不进入对话消息。

struct AIProviderService: Sendable {
    let vault: SecretVault
    let session: URLSession

    init(vault: SecretVault = SecretStore.shared, session: URLSession = .shared) {
        self.vault = vault
        self.session = session
    }

    func chat(provider: AIProviderConfig,
              model: AIModelConfig,
              messages: [AIChatMessage],
              temperature: Double? = nil,
              maxTokens: Int? = nil) async throws -> AIChatResponse {
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: messages,
                                    temperature: temperature, maxTokens: maxTokens)
        return try await chat(request)
    }

    func chat(_ request: AIChatRequest) async throws -> AIChatResponse {
        let startedAt = Date()
        DiagnosticLog.info(.ai, event: "ai_request_started",
                           message: "AI request started",
                           fields: [.publicValue("provider", request.provider.kind.rawValue)])
        do {
            let apiKey = try await resolveAPIKey(for: request.provider)
            let adapter = AIProviderRegistry.makeAdapter(for: request.provider.kind,
                                                         session: session)
            let response = try await adapter.chat(request, apiKey: apiKey)
            DiagnosticLog.info(.ai, event: "ai_request_completed",
                               message: "AI request completed",
                               fields: [.publicValue("provider", request.provider.kind.rawValue),
                                        .duration("duration",
                                                  milliseconds: Int(Date().timeIntervalSince(startedAt) * 1000))])
            return response
        } catch {
            DiagnosticLog.error(.ai, event: "ai_request_failed",
                                message: "AI request failed",
                                errorCode: Self.diagnosticErrorCode(for: error),
                                fields: [.publicValue("provider", request.provider.kind.rawValue),
                                         .duration("duration",
                                                   milliseconds: Int(Date().timeIntervalSince(startedAt) * 1000))])
            throw error
        }
    }

    /// 稳定的失败类型标识：只记录分类，不记录错误原文（可能包含请求体片段）。
    static func diagnosticErrorCode(for error: Error) -> String {
        if error is CancellationError { return "cancelled" }
        guard let providerError = error as? AIProviderError else {
            if error is URLError { return "network_error" }
            return "request_failed"
        }
        switch providerError {
        case .missingAPIKey: return "missing_api_key"
        case .invalidBaseURL: return "invalid_base_url"
        case .unauthorized: return "unauthorized"
        case .rateLimited: return "rate_limited"
        case .httpStatus: return "http_status"
        case .invalidResponse: return "invalid_response"
        case .decoding: return "decoding_failed"
        case .transport: return "network_error"
        case .timeout: return "timeout"
        case .cancelled: return "cancelled"
        case .streamInterrupted: return "stream_interrupted"
        case .unsupportedProvider: return "unsupported_provider"
        case .unsupportedCapability: return "unsupported_capability"
        case .notImplemented: return "not_implemented"
        }
    }

    /// 只有显式需要密钥的 Provider 才读取；读取结果不缓存到配置/日志
    func resolveAPIKey(for provider: AIProviderConfig) async throws -> String? {
        guard provider.requiresAPIKey else { return nil }
        switch vault.secretStatus(account: provider.apiKeyAccount) {
        case .available:
            break
        case .notConfigured:
            throw AIProviderError.missingAPIKey(provider: provider.name)
        case .masterKeyMissing:
            throw AIProviderError.missingAPIKey(provider: "\(provider.name)（主密钥缺失）")
        case .corruptedCiphertext:
            throw AIProviderError.missingAPIKey(provider: "\(provider.name)（凭据密文损坏）")
        case .decryptionFailed:
            throw AIProviderError.missingAPIKey(provider: "\(provider.name)（凭据解密失败）")
        }
        let secret = await vault.readSecretAsync(account: provider.apiKeyAccount)
        guard let secret, !secret.isEmpty else {
            throw AIProviderError.missingAPIKey(provider: provider.name)
        }
        return secret
    }
}

// MARK: - 流式能力抽象（便于 UI 状态机单测注入）

protocol AIChatStreaming: Sendable {
    func stream(provider: AIProviderConfig,
                model: AIModelConfig,
                messages: [AIChatMessage]) -> AsyncThrowingStream<AIStreamEvent, Error>
}

extension AIProviderService: AIChatStreaming {
    func stream(provider: AIProviderConfig,
                model: AIModelConfig,
                messages: [AIChatMessage]) -> AsyncThrowingStream<AIStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let startedAt = Date()
                DiagnosticLog.info(.ai, event: "ai_stream_started",
                                   message: "AI streaming request started",
                                   fields: [.publicValue("provider", provider.kind.rawValue)])
                do {
                    let key = try await resolveAPIKey(for: provider)
                    let adapter = AIProviderRegistry.makeAdapter(for: provider.kind,
                                                                 session: session)
                    let request = AIChatRequest(provider: provider, model: model,
                                                messages: messages)
                    for try await event in adapter.streamChat(request, apiKey: key) {
                        continuation.yield(event)
                    }
                    continuation.finish()
                    DiagnosticLog.info(.ai, event: "ai_stream_completed",
                                       message: "AI streaming request completed",
                                       fields: [.publicValue("provider", provider.kind.rawValue),
                                                .duration("duration",
                                                          milliseconds: Int(Date().timeIntervalSince(startedAt) * 1000))])
                } catch {
                    DiagnosticLog.error(.ai, event: "ai_stream_failed",
                                        message: "AI streaming request failed",
                                        errorCode: AIProviderService.diagnosticErrorCode(for: error),
                                        fields: [.publicValue("provider", provider.kind.rawValue),
                                                 .duration("duration",
                                                           milliseconds: Int(Date().timeIntervalSince(startedAt) * 1000))])
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
