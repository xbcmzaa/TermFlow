import Testing
import Foundation
@testable import TermFlow

/// V2.0 阶段 2：监控生命周期单元测试
/// 只验证 MonitorManager 的归属 / 去重 / 断开 / 释放语义，不发起真实 SSH 连接。
@MainActor
struct MonitorManagerTests {

    private let credentials: TerminalSession.Credentials = .password("test-password")

    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "termflow.monitor.tests.\(UUID().uuidString)")!
    }

    private func makeManager(defaults: UserDefaults) -> MonitorManager {
        let manager = MonitorManager(defaults: defaults)
        // 测试不建立真实 SSH 连接：只构造对象，不启动采集循环
        manager.startSession = { _ in }
        manager.makeSession = { config, credentials in
            MonitorSession(config: config, credentials: credentials,
                           hostKeyDecider: { _ in true })
        }
        return manager
    }

    private func makeConfig(_ name: String) -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = "192.0.2.10"
        return config
    }

    @Test("同一配置重复 attach 只创建一个 Provider")
    func attachDeduplicatesSameConnection() async {
        let manager = makeManager(defaults: makeDefaults())
        let config = makeConfig("a")
        let runtimeID = UUID()

        await manager.attach(config: config, credentials: credentials, runtimeSessionID: runtimeID)
        await manager.attach(config: config, credentials: credentials, runtimeSessionID: runtimeID)

        #expect(manager.entries.count == 1)
        #expect(manager.entries[config.id]?.runtimeSessionID == runtimeID)
    }

    @Test("不同配置各自独立，互不复用")
    func attachKeepsConnectionsSeparate() async {
        let manager = makeManager(defaults: makeDefaults())
        let a = makeConfig("a")
        let b = makeConfig("b")

        await manager.attach(config: a, credentials: credentials, runtimeSessionID: UUID())
        await manager.attach(config: b, credentials: credentials, runtimeSessionID: UUID())

        #expect(manager.entries.count == 2)
        #expect(manager.entries[a.id] != nil)
        #expect(manager.entries[b.id] != nil)
        #expect(manager.entries[a.id]?.session !== manager.entries[b.id]?.session)
    }

    @Test("SSH 断开：停止采集并标记 Stale，保留最后数据条目")
    func connectionLostMarksStale() async {
        let manager = makeManager(defaults: makeDefaults())
        let config = makeConfig("a")
        await manager.attach(config: config, credentials: credentials, runtimeSessionID: UUID())
        let entry = manager.entries[config.id]!

        manager.connectionLost(configID: config.id, reason: "网络中断")

        #expect(entry.stale?.reason == "网络中断")
        #expect(entry.session.phase == .closed)
        #expect(manager.entries.count == 1)
    }

    @Test("重连后重建 Provider 并清除 Stale")
    func reattachAfterLossRebuildsSession() async {
        let manager = makeManager(defaults: makeDefaults())
        let config = makeConfig("a")
        let runtimeID = UUID()
        await manager.attach(config: config, credentials: credentials, runtimeSessionID: runtimeID)
        let oldSession = manager.entries[config.id]!.session
        manager.connectionLost(configID: config.id, reason: "网络中断")

        await manager.attach(config: config, credentials: credentials, runtimeSessionID: runtimeID)

        let entry = manager.entries[config.id]!
        #expect(entry.session !== oldSession)
        #expect(entry.stale == nil)
        #expect(entry.session.phase != .closed)
    }

    @Test("关闭 SSH 标签：释放 Provider 与连接")
    func detachReleasesProvider() async {
        let manager = makeManager(defaults: makeDefaults())
        let config = makeConfig("a")
        await manager.attach(config: config, credentials: credentials, runtimeSessionID: UUID())
        let entry = manager.entries[config.id]!

        manager.detach(configID: config.id)

        #expect(manager.entries.isEmpty)
        #expect(entry.session.phase == .closed)
    }

    @Test("应用退出：释放全部 Provider")
    func shutdownReleasesAll() async {
        let manager = makeManager(defaults: makeDefaults())
        await manager.attach(config: makeConfig("a"), credentials: credentials, runtimeSessionID: UUID())
        await manager.attach(config: makeConfig("b"), credentials: credentials, runtimeSessionID: UUID())
        let sessions = manager.entries.values.map(\.session)

        manager.shutdown()

        #expect(manager.entries.isEmpty)
        #expect(sessions.allSatisfy { $0.phase == .closed })
    }

    @Test("采集间隔默认 5 秒并持久化")
    func intervalDefaultsAndPersists() {
        let defaults = makeDefaults()
        let manager = makeManager(defaults: defaults)
        #expect(manager.interval == MonitorManager.defaultInterval)

        manager.setInterval(10)

        let reloaded = MonitorManager(defaults: defaults)
        #expect(reloaded.interval == 10)
    }

    @Test("修改采集间隔立即同步到已绑定会话")
    func intervalPropagatesToAttachedSession() async {
        let manager = makeManager(defaults: makeDefaults())
        let a = makeConfig("a")
        await manager.attach(config: a, credentials: credentials, runtimeSessionID: UUID())
        #expect(manager.entry(for: a.id)?.session.interval == MonitorManager.defaultInterval)

        manager.setInterval(10)
        #expect(manager.entry(for: a.id)?.session.interval == 10,
                "运行中的会话应收到新间隔（循环每轮读取，下一轮生效）")

        // 之后新建的连接沿用当前间隔
        let b = makeConfig("b")
        await manager.attach(config: b, credentials: credentials, runtimeSessionID: UUID())
        #expect(manager.entry(for: b.id)?.session.interval == 10)
    }

    @Test("用户暂停期间重连不会自动恢复采集")
    func pausedEntryStaysPausedAfterRebuild() async {
        let manager = makeManager(defaults: makeDefaults())
        var startCount = 0
        manager.startSession = { _ in startCount += 1 }
        let config = makeConfig("a")
        let runtimeID = UUID()
        await manager.attach(config: config, credentials: credentials, runtimeSessionID: runtimeID)
        #expect(startCount == 1)

        manager.entries[config.id]!.setPaused(true)
        manager.connectionLost(configID: config.id, reason: "网络中断")
        await manager.attach(config: config, credentials: credentials, runtimeSessionID: runtimeID)

        #expect(manager.entries[config.id]?.isUserPaused == true)
        #expect(startCount == 1)
    }

    @Test("未注入会话工厂时不创建 Provider")
    func attachWithoutFactoryDoesNothing() async {
        let manager = MonitorManager(defaults: makeDefaults())
        await manager.attach(config: makeConfig("a"), credentials: credentials, runtimeSessionID: UUID())
        #expect(manager.entries.isEmpty)
    }
}
