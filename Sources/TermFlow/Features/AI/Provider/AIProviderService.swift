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
        let apiKey = try await resolveAPIKey(for: request.provider)
        let adapter = AIProviderRegistry.makeAdapter(for: request.provider.kind,
                                                     session: session)
        return try await adapter.chat(request, apiKey: apiKey)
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
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
