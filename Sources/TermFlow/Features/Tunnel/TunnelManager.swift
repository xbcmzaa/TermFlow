import Foundation
import Combine

/// 端口转发规则与运行实例的协调器（TF-OPS-01 Phase 4）。
///
/// 规则（`OpsForwardRule`）持久化在 SQLite；运行状态（`TunnelSession`）按主机会话聚合，
/// 一条 SSH 连接可同时承载多条 -L / -R / -D 规则。
@MainActor
final class TunnelManager: ObservableObject {

    private let repository: WorkbenchRepository

    /// 全部持久化规则（按创建时间）。
    @Published private(set) var rules: [OpsForwardRule] = []
    /// sessionID → 该主机的隧道运行实例。
    @Published private(set) var sessions: [UUID: TunnelSession] = [:]
    /// 最近一次操作错误（UI 横幅）。
    @Published var lastError: String?

    /// 由 AppState 注入：解析凭据/跳板/代理并创建运行实例。
    var makeSession: ((SessionConfig, [OpsForwardRule]) async -> TunnelSession?)?
    /// 规则所属会话配置。
    var configProvider: ((UUID) -> SessionConfig?)?
    /// TF-OPS-WORKBENCH-02 §7.4：按凭据 ID 从 SecretStore 读取 `-D` SOCKS5 密码（只在内存中流转）。
    var socksSecretProvider: ((UUID) -> String?)?

    private var cancellables: [UUID: AnyCancellable] = [:]
    /// 正在创建的运行实例：防止自动启动与用户点击并发时同一会话创建两条 SSH 连接。
    private var creating: [UUID: Task<TunnelSession?, Never>] = [:]

    init(repository: WorkbenchRepository) {
        self.repository = repository
        reload()
    }

    func reload() {
        do {
            rules = try repository.allForwardRules()
        } catch {
            lastError = "加载端口转发规则失败：\(error.localizedDescription)"
        }
    }

    // MARK: - 查询

    func rules(for sessionID: UUID) -> [OpsForwardRule] {
        rules.filter { $0.sessionID == sessionID }
    }

    func state(for rule: OpsForwardRule) -> TunnelSession.ForwardState? {
        sessions[rule.sessionID]?.forwardStates[rule.id]
    }

    func phase(for sessionID: UUID) -> TunnelSession.Phase? {
        sessions[sessionID]?.phase
    }

    func isRunning(_ rule: OpsForwardRule) -> Bool {
        state(for: rule)?.listening == true
    }

    // MARK: - 规则 CRUD

    @discardableResult
    func save(_ rule: OpsForwardRule) throws -> OpsForwardRule {
        var value = rule
        value.updatedAt = Date()
        try repository.upsert(value)
        reload()
        // 运行中的会话同步规则内容（不自动启动，避免编辑即触发连接）
        if let session = sessions[value.sessionID] {
            session.addForward(value)
            applySocksSecrets(to: session, rules: rules(for: value.sessionID))
        }
        return value
    }

    func delete(_ rule: OpsForwardRule) throws {
        sessions[rule.sessionID]?.removeForward(ruleID: rule.id)
        try repository.deleteForwardRule(id: rule.id)
        reload()
    }

    // MARK: - 生命周期

    func start(_ rule: OpsForwardRule) async {
        guard rule.enabled else {
            lastError = "规则已禁用"
            return
        }
        guard let config = configProvider?(rule.sessionID) else {
            lastError = "规则所属会话不存在（可能已被删除）"
            return
        }
        guard let session = await session(for: config) else {
            lastError = "无法创建隧道会话"
            return
        }
        applySocksSecrets(to: session, rules: [rule])
        session.addForward(rule)
        session.startRule(rule.id)
    }

    func stop(_ rule: OpsForwardRule) {
        sessions[rule.sessionID]?.stopRule(rule.id)
    }

    func stopSession(_ sessionID: UUID) {
        sessions[sessionID]?.stop()
        cancellables[sessionID] = nil
        sessions[sessionID] = nil
    }

    /// 应用退出时统一回收：取消连接、监听与自动恢复任务。
    func stopAllSessions() {
        for (sessionID, session) in sessions {
            session.stop()
            cancellables[sessionID] = nil
        }
        sessions.removeAll()
    }

    /// App 启动时自动启动标记 autoStart 的规则（无凭据/不可达时静默进入失败态）。
    func autoStartRules() async {
        for rule in rules where rule.enabled && rule.autoStart {
            await start(rule)
        }
    }

    // MARK: - 运行实例

    private func session(for config: SessionConfig) async -> TunnelSession? {
        if let existing = sessions[config.id] { return existing }
        // 同一会话的并发启动共用一次创建任务，避免产生两条 SSH 连接与重复监听。
        if let inFlight = creating[config.id] {
            return await inFlight.value
        }
        let enabledRules = rules(for: config.id).filter { $0.enabled }
        let makeSession = self.makeSession
        let task = Task { await makeSession?(config, enabledRules) }
        creating[config.id] = task
        let created = await task.value
        creating[config.id] = nil
        guard let created else { return nil }
        // 等待期间可能已有其他路径创建成功：保留先到者，关闭本次多余实例。
        if let existing = sessions[config.id] {
            created.stop()
            return existing
        }
        sessions[config.id] = created
        cancellables[config.id] = created.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        applySocksSecrets(to: created, rules: enabledRules)
        return created
    }

    /// 只解析启用 SOCKS5 认证的 `-D` 规则；其余规则不触碰 SecretStore。
    private func applySocksSecrets(to session: TunnelSession, rules: [OpsForwardRule]) {
        guard let provider = socksSecretProvider else { return }
        var secrets: [UUID: String] = [:]
        for rule in rules where rule.kind == .dynamic && rule.socksAuthEnabled {
            guard let credentialID = rule.socksCredentialID,
                  let value = provider(credentialID) else { continue }
            secrets[rule.id] = value
        }
        session.setSocksSecrets(secrets)
    }
}
