import Foundation

// MARK: - 连接测试（Phase 3 修正 / Phase 4）
// 严格区分：
//  1. 本地配置校验（不联网）
//  2. 凭据不可用（未配置 / 密文损坏 / 主密钥缺失 / 解密失败）→ 不联网
//  3. 未实现的 Provider → 不联网
//  4. 网络失败 / 鉴权失败 / 限流 / 其他 HTTP
//  5. /models 可用（2xx）
//  6. /models 不支持（404/405/501）→ 回退到指定模型的最小请求
//  7. 服务可达但模型请求也无法验证 → unverified（能力未验证，不等于连接失败）
// 只有真实 HTTP 2xx 才显示连接成功；Mock 测试结果不会进入产品状态。

enum AIConnectionTestResult: Equatable {
    case localValidationFailed(String)
    case notConfigured(String)
    case credentialUnavailable(String)
    case unsupported(String)
    case networkFailure(String)
    case authenticationFailed(String)
    /// 服务可达，但无法确认真实请求能力（例如 /models 缺失且最小请求未通过）
    case unverified(String)
    case success(statusCode: Int, detail: String)
    case failure(String)

    var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}

struct AIConnectionTester: Sendable {
    let vault: SecretVault
    let session: URLSession

    init(vault: SecretVault = SecretStore.shared, session: URLSession = .shared) {
        self.vault = vault
        self.session = session
    }

    /// 纯本地校验：Base URL 与模型标识
    static func validate(provider: AIProviderConfig, model: AIModelConfig?) -> String? {
        let base = provider.normalizedBaseURL
        guard let url = URL(string: base),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host?.isEmpty == false else {
            return "Base URL 无效"
        }
        guard let model, !model.modelID.trimmingCharacters(in: .whitespaces).isEmpty else {
            return "尚未配置模型"
        }
        return nil
    }

    func test(provider: AIProviderConfig,
              model: AIModelConfig?,
              apiKeyOverride: String? = nil) async -> AIConnectionTestResult {
        if let error = Self.validate(provider: provider, model: model) {
            return .localValidationFailed(error)
        }
        guard let model else { return .localValidationFailed("尚未配置模型") }
        switch provider.kind {
        case .openAI, .openAICompatible:
            break
        case .anthropic, .gemini, .ollama:
            return .unsupported("\(provider.kind.displayName) 适配器尚未实现，暂不可测试")
        }

        let key: String?
        if let apiKeyOverride, !apiKeyOverride.isEmpty {
            key = apiKeyOverride
        } else if provider.requiresAPIKey {
            switch vault.secretStatus(account: provider.apiKeyAccount) {
            case .notConfigured:
                return .notConfigured("未配置 API Key，仅完成本地配置校验（未发起网络请求）")
            case .masterKeyMissing:
                return .credentialUnavailable("主密钥缺失，已保存的 API Key 无法解密")
            case .corruptedCiphertext:
                return .credentialUnavailable("凭据密文损坏，已保存的 API Key 无法使用")
            case .decryptionFailed:
                return .credentialUnavailable("凭据解密失败（主密钥可能已变更）")
            case .available:
                key = await vault.readSecretAsync(account: provider.apiKeyAccount)
            }
        } else {
            key = nil
        }
        if provider.requiresAPIKey, (key ?? "").isEmpty {
            return .credentialUnavailable("API Key 读取失败，无法发起请求")
        }

        guard let url = URL(string: provider.normalizedBaseURL + "/models") else {
            return .localValidationFailed("Base URL 无效")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = max(5, provider.timeout)
        if let key, !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .networkFailure("未收到 HTTP 响应")
            }
            switch http.statusCode {
            case 200...299:
                return .success(statusCode: http.statusCode,
                                detail: "网络可达，鉴权通过，模型列表可用")
            case 401, 403:
                return .authenticationFailed("网络可达，鉴权失败（HTTP \(http.statusCode)）")
            case 404, 405, 501:
                // 服务可达但不提供 /models：用指定模型做最小请求，不判定 Key 无效
                return await verifyModelRequest(provider: provider, model: model, key: key)
            case 429:
                return .failure("网络可达，/models 请求被限流（HTTP 429）")
            default:
                return .failure("网络可达，/models 返回 HTTP \(http.statusCode)")
            }
        } catch let error as URLError {
            if error.code == .timedOut { return .networkFailure("网络不可达：请求超时") }
            if error.code == .cancelled { return .networkFailure("网络不可达：测试已取消") }
            return .networkFailure("网络不可达：\(error.localizedDescription)")
        } catch {
            return .networkFailure("网络不可达：\(error.localizedDescription)")
        }
    }

    /// /models 不可用时的回退：最小化 chat 请求（max_tokens=1）
    private func verifyModelRequest(provider: AIProviderConfig,
                                    model: AIModelConfig,
                                    key: String?) async -> AIConnectionTestResult {
        let adapter = OpenAICompatibleAdapter(kind: provider.kind, session: session)
        let request = AIChatRequest(provider: provider, model: model,
                                    messages: [AIChatMessage(role: .user, content: "ping")],
                                    temperature: 0, maxTokens: 1)
        do {
            _ = try await adapter.chat(request, apiKey: key)
            return .success(statusCode: 200,
                            detail: "网络可达，鉴权通过；/models 不支持，指定模型最小请求成功")
        } catch let error as AIProviderError {
            switch error {
            case .unauthorized:
                return .authenticationFailed("网络可达，/models 不支持；鉴权失败（HTTP 401/403）")
            case .timeout:
                return .networkFailure("网络不可达：指定模型请求超时")
            case .cancelled:
                return .networkFailure("指定模型请求已取消")
            case .invalidResponse(let reason):
                // HTTP 2xx 但内容为空：鉴权与模型均可用
                return .success(statusCode: 200,
                                detail: "网络可达，鉴权通过；/models 不支持，指定模型请求成功（响应无文本：\(reason)）")
            case .transport(let reason):
                return .networkFailure("网络不可达：指定模型请求失败（\(reason)）")
            default:
                // 服务可达但能力无法确证：不判定 Provider 不可用
                return .unverified("网络可达，/models 不支持；指定模型请求未通过：\(error.localizedDescription)。请手动确认模型 ID 或稍后重试")
            }
        } catch {
            return .networkFailure("网络不可达：指定模型请求失败（\(error.localizedDescription)）")
        }
    }
}
