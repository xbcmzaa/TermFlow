import Foundation

// MARK: - Provider 配置存储（Phase 2）
// 配置本身不含密钥，可安全序列化；API Key 只存 SecretVault，UI 仅能查询“是否存在”。
// 生命周期挂在 AppState 上，与服务器连接配置完全分离。

@MainActor
final class AIProviderStore: ObservableObject {

    /// 应用级共享实例：主窗口 AI 页与设置窗口读写同一份配置
    static let shared = AIProviderStore()

    private enum Key {
        static let providers = "termflow.ai.providers.v1"
        static let models = "termflow.ai.models.v1"
        static let activeProvider = "termflow.ai.activeProvider.v1"
        static let activeModel = "termflow.ai.activeModel.v1"
    }

    private let vault: SecretVault
    private let defaults: UserDefaults

    @Published private(set) var providers: [AIProviderConfig] = []
    @Published private(set) var models: [AIModelConfig] = []
    @Published private(set) var activeProviderID: UUID?
    @Published private(set) var activeModelID: String?

    init(vault: SecretVault = SecretStore.shared,
         defaults: UserDefaults = .standard) {
        self.vault = vault
        self.defaults = defaults
        loadPersisted()
#if DEBUG
        seedDemoIfRequested()
#endif
    }

    var activeProvider: AIProviderConfig? {
        providers.first { $0.id == activeProviderID }
    }

    var activeModel: AIModelConfig? {
        models.first { $0.id == activeModelID }
    }

    var providerLabel: String { activeProvider?.name ?? "未配置" }
    var modelLabel: String { activeModel?.displayName ?? "未选择模型" }

    /// 只暴露存在性，绝不返回或展示密钥；密文损坏/主密钥缺失时不再误报“已保存”
    func hasAPIKey(for providerID: UUID) -> Bool {
        apiKeyStatus(for: providerID) == .available
    }

    func apiKeyStatus(for providerID: UUID) -> SecretVault.SecretStatus {
        vault.secretStatus(account: SecretStore.aiProviderAccount(providerID))
    }

    // MARK: 配置增删改

    func addProvider(_ config: AIProviderConfig, apiKey: String?) async throws {
        providers.append(config)
        if let apiKey, !apiKey.isEmpty {
            try await vault.saveAsync(apiKey, account: config.apiKeyAccount)
        }
        if activeProviderID == nil {
            activeProviderID = config.id
            activeModelID = models.first(where: { $0.providerID == config.id })?.id
        }
        persist()
    }

    /// apiKey 为 nil 表示不修改已存密钥；空字符串表示删除密钥
    func updateProvider(_ config: AIProviderConfig, apiKey: String?) async throws {
        guard let index = providers.firstIndex(where: { $0.id == config.id }) else { return }
        providers[index] = config
        if let apiKey {
            if apiKey.isEmpty {
                vault.delete(account: config.apiKeyAccount)
            } else {
                try await vault.saveAsync(apiKey, account: config.apiKeyAccount)
            }
        }
        persist()
    }

    func removeProvider(_ id: UUID) {
        providers.removeAll { $0.id == id }
        models.removeAll { $0.providerID == id }
        vault.delete(account: SecretStore.aiProviderAccount(id))
        if activeProviderID == id {
            activeProviderID = providers.first?.id
            activeModelID = models.first(where: { $0.providerID == activeProviderID })?.id
        }
        if let model = activeModel, model.providerID != activeProviderID {
            activeModelID = nil
        }
        persist()
    }

    func addModel(_ model: AIModelConfig) {
        guard !models.contains(where: { $0.id == model.id }) else { return }
        models.append(model)
        if activeProviderID == model.providerID, activeModelID == nil {
            activeModelID = model.id
        }
        persist()
    }

    func updateModel(_ model: AIModelConfig) {
        guard let index = models.firstIndex(where: { $0.id == model.id }) else { return }
        models[index] = model
        persist()
    }

    func removeModel(_ id: String) {
        models.removeAll { $0.id == id }
        if activeModelID == id {
            activeModelID = models.first(where: { $0.providerID == activeProviderID })?.id
        }
        persist()
    }

    func selectProvider(_ id: UUID) {
        guard providers.contains(where: { $0.id == id }) else { return }
        activeProviderID = id
        activeModelID = models.first(where: { $0.providerID == id })?.id
        persist()
    }

    func selectModel(_ id: String) {
        guard let model = models.first(where: { $0.id == id }) else { return }
        activeProviderID = model.providerID
        activeModelID = model.id
        persist()
    }

    // MARK: 持久化（仅配置，不含密钥）

    private func loadPersisted() {
        let decoder = JSONDecoder()
        if let data = defaults.data(forKey: Key.providers),
           let decoded = try? decoder.decode([AIProviderConfig].self, from: data) {
            providers = decoded
        }
        if let data = defaults.data(forKey: Key.models),
           let decoded = try? decoder.decode([AIModelConfig].self, from: data) {
            models = decoded
        }
        if let raw = defaults.string(forKey: Key.activeProvider),
           let id = UUID(uuidString: raw) {
            activeProviderID = id
        }
        activeModelID = defaults.string(forKey: Key.activeModel)
        if let active = activeProviderID, !providers.contains(where: { $0.id == active }) {
            activeProviderID = providers.first?.id
        }
        if let model = activeModel, !models.contains(where: { $0.id == model.id }) {
            activeModelID = nil
        }
    }

    private func persist() {
        let encoder = JSONEncoder()
        if let data = try? encoder.encode(providers) {
            defaults.set(data, forKey: Key.providers)
        }
        if let data = try? encoder.encode(models) {
            defaults.set(data, forKey: Key.models)
        }
        defaults.set(activeProviderID?.uuidString, forKey: Key.activeProvider)
        defaults.set(activeModelID, forKey: Key.activeModel)
    }

#if DEBUG
    /// 截图/联调：注入一个无密钥的 OpenAI 配置，仅用于展示 Provider/Model 标签
    private func seedDemoIfRequested() {
        guard ProcessInfo.processInfo.environment["TERMFLOW_AI_PROVIDER_DEMO"] == "1",
              providers.isEmpty else { return }
        let providerID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
        let config = AIProviderConfig(id: providerID, kind: .openAI,
                                      name: "OpenAI",
                                      baseURL: AIProviderKind.openAI.defaultBaseURL,
                                      defaultModelID: "gpt-4o-mini")
        let model = AIModelConfig(providerID: providerID, modelID: "gpt-4o-mini",
                                  displayName: "GPT-4o mini")
        providers = [config]
        models = [model]
        activeProviderID = providerID
        activeModelID = model.id
    }
#endif
}
