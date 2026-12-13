import Foundation
import Combine

// MARK: - 单连接监控条目

/// 一条 SSH 连接的监控条目：由 MonitorManager 持有，View 只读。
/// 绑定键为 `SessionConfig.id`（同一配置同一时刻只允许一个 Provider）；
/// 运行时终端会话 id 仅用于跟踪「当前是哪一次连接」，重连时更新。
@MainActor
final class MonitorEntry: ObservableObject, Identifiable {

    /// 连接异常时的过期信息（阶段 2 只保留最后成功数据与断开时间，完整 stale UI 在阶段 3）
    struct StaleInfo: Equatable {
        let reason: String
        let since: Date
        let lastUpdated: Date?
    }

    nonisolated let configID: UUID
    nonisolated var id: UUID { configID }

    /// 当前绑定的运行时终端会话 id（重连后由 Manager 更新）
    private(set) var runtimeSessionID: UUID
    /// 独立的 SSH 监控连接（与用户终端连接完全分离）
    let session: MonitorSession

    @Published private(set) var isUserPaused = false
    @Published private(set) var stale: StaleInfo?

    init(configID: UUID, runtimeSessionID: UUID, session: MonitorSession) {
        self.configID = configID
        self.runtimeSessionID = runtimeSessionID
        self.session = session
    }

    func setPaused(_ paused: Bool) {
        isUserPaused = paused
    }

    func setRuntimeSessionID(_ id: UUID) {
        runtimeSessionID = id
    }

    func markStale(reason: String) {
        guard stale == nil else { return }
        stale = StaleInfo(reason: reason, since: Date(), lastUpdated: session.lastUpdated)
    }

    /// 只读分档新鲜度：不触发采集，不改变监控状态。
    func freshness() -> MonitorFreshnessSnapshot {
        let tiers = session.sessionFreshness()
        return MonitorFreshnessSnapshot(
            fast: tiers.fast,
            slow: tiers.slow,
            capacity: tiers.capacity,
            phaseConnected: session.phase == .connected,
            isUserPaused: isUserPaused,
            staleReason: stale?.reason
        )
    }
}

// MARK: - 应用级监控生命周期

/// 监控生命周期管理器（V2.0 阶段 2）
///
/// 职责：
/// - 归属：监控属于「具体 SSH 连接」，键 = `SessionConfig.id`；与面板布局、标签选中无关。
/// - 去重：同一配置同一时刻只允许一个 Provider（多窗口共享本管理器，天然去重）。
/// - 隔离：只管理独立 SSH 监控连接，不触碰 TerminalSession / RDP / VNC / Telnet / Serial。
/// - 状态：暂停、断开（Stale）、重建（重连后重置差分基线）。
///
/// 生命周期不依赖任何 SwiftUI View：面板折叠、标签切换、窗口关闭都不会停止采集；
/// 只有「关闭 SSH 标签」「SSH 断开」「应用退出」才会停止。
@MainActor
final class MonitorManager: ObservableObject {

    static let defaultInterval: TimeInterval = 5
    private static let intervalDefaultsKey = "termflow.monitor.interval.v1"

    /// 当前活跃的监控条目（key = SessionConfig.id）
    @Published private(set) var entries: [UUID: MonitorEntry] = [:]
    /// 采集间隔（持久化；默认 5 秒）
    @Published private(set) var interval: TimeInterval

    /// 构造监控会话（由 AppState 注入，异步解析凭据；测试可替换）
    var makeSession: (@MainActor (SessionConfig, TerminalSession.Credentials) async -> MonitorSession?)?
    /// 构造监控会话（无线程凭据时自行解析；自定义监控面板的主机使用）。
    var makeSessionForConfig: (@MainActor (SessionConfig) async -> MonitorSession?)?
    /// 启动采集（测试可替换为不发起真实 SSH）
    var startSession: @MainActor (MonitorSession) -> Void = { $0.start() }
    /// 主机规格回写（CPU 核数 / 内存 / OS 名 → 会话库缓存）
    var onHostSpecCaptured: (@MainActor (UUID, Int, UInt64, String?, String?, String?) -> Void)?

    /// 绑定令牌：detach / 重新绑定会让在途的异步构造结果失效
    private var bindTokens: [UUID: UUID] = [:]
    /// 正在异步构造中的配置（防并发重复创建）
    private var inFlight: Set<UUID> = []
    /// 终端会话占用（configID → 最近一次运行时会话 id）。
    private var terminalAttachments: [UUID: UUID] = [:]
    /// 自定义监控面板的占用计数（同一主机可被多个面板引用）。
    private var panelHolds: [UUID: Int] = [:]
    private let defaults: UserDefaults

    /// 当前进程内共享实例（设置页调整采集间隔时立即作用于运行中的监控）
    static private(set) weak var shared: MonitorManager?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.double(forKey: Self.intervalDefaultsKey)
        self.interval = stored > 0 ? stored : Self.defaultInterval
        Self.shared = self
    }

    func entry(for configID: UUID) -> MonitorEntry? {
        entries[configID]
    }

    // MARK: - 绑定

    /// SSH 终端进入 connected 时调用；幂等（重复调用不会新建第二个连接）。
    func attach(config: SessionConfig, credentials: TerminalSession.Credentials,
                runtimeSessionID: UUID) async {
        let key = config.id
        terminalAttachments[key] = runtimeSessionID
        if let existing = entries[key] {
            let ended: Bool
            switch existing.session.phase {
            case .closed, .failed: ended = true
            case .idle, .connecting, .connected: ended = false
            }
            // 已有可用采集连接（可能由自定义面板先建立）时复用，只更新运行时会话 id。
            if !ended && !existing.isUserPaused {
                existing.setRuntimeSessionID(runtimeSessionID)
                return
            }
        }
        await rebuild(config: config, credentials: credentials, runtimeSessionID: runtimeSessionID)
    }

    /// SSH 连接中断 / 失败：停止采集并标记 Stale，保留最后一次成功数据供短暂展示。
    /// 若该主机仍被自定义监控面板占用，则采集连接独立于终端，不随终端断开停止。
    func connectionLost(configID: UUID, reason: String) {
        guard let entry = entries[configID] else { return }
        guard panelHolds[configID] == nil else { return }
        entry.markStale(reason: reason)
        entry.session.stop()
    }

    /// SSH 标签关闭：释放该连接的终端占用；仍被面板引用时保留采集。
    func detach(configID: UUID) {
        terminalAttachments[configID] = nil
        guard panelHolds[configID] == nil else { return }
        bindTokens[configID] = nil
        if let entry = entries.removeValue(forKey: configID) {
            entry.session.stop()
        }
    }

    /// 配置被删除：无论是否有面板引用都强制释放（避免孤儿采集连接）。
    func purge(configID: UUID) {
        terminalAttachments[configID] = nil
        panelHolds[configID] = nil
        bindTokens[configID] = nil
        if let entry = entries.removeValue(forKey: configID) {
            entry.session.stop()
        }
    }

    // MARK: - 自定义监控面板

    func isHeldByPanel(_ configID: UUID) -> Bool {
        panelHolds[configID] != nil
    }

    /// 面板引用一台主机：第一次引用时建立独立 SSH 监控连接（与终端共享同一 Provider，天然去重）。
    func pinHost(config: SessionConfig) async {
        let key = config.id
        panelHolds[key, default: 0] += 1
        guard panelHolds[key] == 1, entries[key] == nil else { return }
        guard let makeSessionForConfig, !inFlight.contains(key) else { return }

        inFlight.insert(key)
        defer { inFlight.remove(key) }
        let token = UUID()
        bindTokens[key] = token

        let session = await makeSessionForConfig(config)
        guard panelHolds[key] != nil, bindTokens[key] == token, entries[key] == nil else {
            session?.stop()
            return
        }
        guard let session else { return }
        configure(session, configID: key)
        let entry = MonitorEntry(configID: key,
                                 runtimeSessionID: terminalAttachments[key] ?? UUID(),
                                 session: session)
        entries[key] = entry
        startSession(session)
    }

    /// 面板释放一台主机：只有在没有终端占用、也没有其他面板引用时才停止采集。
    func unpinHost(configID: UUID) {
        guard let count = panelHolds[configID] else { return }
        if count > 1 {
            panelHolds[configID] = count - 1
            return
        }
        panelHolds[configID] = nil
        guard terminalAttachments[configID] == nil else {
            // 终端仍在监控：恢复全局采集周期
            entries[configID]?.session.interval = interval
            return
        }
        bindTokens[configID] = nil
        if let entry = entries.removeValue(forKey: configID) {
            entry.session.stop()
        }
    }

    // MARK: - 用户操作

    func setPaused(_ paused: Bool, configID: UUID, terminal: TerminalSession) async {
        guard let entry = entries[configID] else { return }
        if paused {
            entry.setPaused(true)
            entry.session.stop()
        } else {
            entry.setPaused(false)
            await rebuild(config: terminal.config, credentials: terminal.credentials,
                          runtimeSessionID: terminal.id)
        }
    }

    /// 手动重试 / 暂停后恢复：重建独立监控连接（差分基线随之重置）。
    func retry(using terminal: TerminalSession) async {
        await rebuild(config: terminal.config, credentials: terminal.credentials,
                      runtimeSessionID: terminal.id)
    }

    func setInterval(_ value: TimeInterval) {
        interval = value
        defaults.set(value, forKey: Self.intervalDefaultsKey)
        // 运行中的采集循环每轮读取新间隔，下一轮即生效（无需重建连接）
        for entry in entries.values {
            entry.session.interval = value
        }
    }

    /// 自定义面板的刷新周期：只作用于仍被面板引用的主机。
    func applyPanelInterval(_ value: TimeInterval, configID: UUID) {
        guard panelHolds[configID] != nil else { return }
        entries[configID]?.session.interval = max(1, value)
    }

    /// 应用退出：停止并释放全部监控连接。
    func shutdown() {
        for entry in entries.values {
            entry.session.stop()
        }
        entries.removeAll()
        bindTokens.removeAll()
        inFlight.removeAll()
        terminalAttachments.removeAll()
        panelHolds.removeAll()
    }

    // MARK: - 内部

    /// 统一注入采集间隔与主机规格回调（终端与面板两条路径共用）。
    private func configure(_ session: MonitorSession, configID: UUID) {
        session.interval = interval
        session.onHostSpecCaptured = { [weak self] cores, mem, osName, initSystem, loginShell in
            self?.onHostSpecCaptured?(configID, cores, mem, osName, initSystem, loginShell)
        }
    }

    private func rebuild(config: SessionConfig, credentials: TerminalSession.Credentials,
                         runtimeSessionID: UUID) async {
        let key = config.id
        guard !inFlight.contains(key) else { return }
        inFlight.insert(key)
        defer { inFlight.remove(key) }

        let token = UUID()
        bindTokens[key] = token

        let wasPaused = entries[key]?.isUserPaused ?? false
        if let old = entries.removeValue(forKey: key) {
            old.session.stop()
        }
        guard let makeSession, let session = await makeSession(config, credentials) else { return }
        // 等待凭据/跳板解析期间被 detach 或再次重建 → 丢弃本次结果
        guard bindTokens[key] == token else {
            session.stop()
            return
        }
        configure(session, configID: key)
        let entry = MonitorEntry(configID: key, runtimeSessionID: runtimeSessionID, session: session)
        entry.setPaused(wasPaused)
        entries[key] = entry
        // 用户主动暂停期间只重建连接，不自动恢复采集
        if !wasPaused { startSession(session) }
    }
}
