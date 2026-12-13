import Foundation
import Testing
@testable import TermFlow

// MARK: - 自定义监控面板 / 多主机采集生命周期（TF-OPS-WORKBENCH-02 §6）

@MainActor
struct MonitorPanelRepositoryTests {

    private struct Fixture {
        let dir: URL
        let dbPath: String
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-panel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return Fixture(dir: dir, dbPath: dir.appendingPathComponent("test.sqlite").path)
    }

    private func teardown(_ f: Fixture) {
        try? FileManager.default.removeItem(at: f.dir)
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: f.dbPath + suffix)
        }
    }

    @Test("面板持久化、主机关联顺序与删除级联")
    func panelPersistsWithOrderedHosts() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let db = try AppDatabase.openDatabase(at: f.dbPath)
        let repo = WorkbenchRepository(db: db)

        var panel = OpsMonitorPanel()
        panel.name = "生产集群"
        panel.layout = .compare
        panel.refreshInterval = 10
        panel.metrics = ["cpu", "memory", "network"]
        try repo.upsert(panel)
        let a = UUID(), b = UUID()
        try repo.setPanelHosts(panelID: panel.id, sessionIDs: [b, a])

        // 重新打开数据库，模拟重启
        let reopened = try AppDatabase.openDatabase(at: f.dbPath)
        let reloadedRepo = WorkbenchRepository(db: reopened)
        let loaded = try #require(try reloadedRepo.monitorPanels().first { $0.id == panel.id })
        #expect(loaded.name == "生产集群")
        #expect(loaded.layout == .compare)
        #expect(loaded.refreshInterval == 10)
        #expect(loaded.metrics == ["cpu", "memory", "network"])

        let hosts = try reloadedRepo.panelHosts(panelID: panel.id)
        #expect(hosts.map(\.sessionID) == [b, a], "主机关联顺序必须原样保留")
        #expect(hosts.map(\.sortOrder) == [0, 1])

        try reloadedRepo.deleteMonitorPanel(id: panel.id)
        #expect(try reloadedRepo.monitorPanels().isEmpty)
        #expect(try reloadedRepo.panelHosts(panelID: panel.id).isEmpty, "删除面板必须清理主机关联")
    }

    @Test("空指标列表回退默认集，未知指标被忽略")
    func metricsFallbackToDefault() {
        #expect(MonitorMetric.resolve([]) == MonitorMetric.defaultSet)
        #expect(MonitorMetric.resolve(["unknown", "cpu"]) == [.cpu])
    }

    @Test("指标取值来自真实采集结构，无值返回 nil")
    func metricValuesReflectRealMetrics() {
        var metrics = MonitorSession.Metrics()
        #expect(MonitorMetric.cpu.numericValue(metrics) == nil)
        #expect(MonitorMetric.cpu.displayText(metrics) == "—")

        metrics.cpuPercent = 42.5
        metrics.memUsedBytes = 512
        metrics.memTotalBytes = 1024
        metrics.load1 = 1.5
        metrics.load5 = 1.0
        metrics.load15 = 0.5
        metrics.processCount = 88
        metrics.uptimeSeconds = 3_661

        #expect(MonitorMetric.cpu.displayText(metrics) == "42.5%")
        #expect(MonitorMetric.memory.numericValue(metrics) == 50)
        #expect(MonitorMetric.load.displayText(metrics) == "1.50 / 1.00 / 0.50")
        #expect(MonitorMetric.processes.displayText(metrics) == "88")
        #expect(MonitorMetric.uptime.displayText(metrics).contains("1"))
    }

    @Test("删除主机会清理笔记关联与监控面板关联，但不删除笔记")
    func deletingHostKeepsNotes() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let db = try AppDatabase.openDatabase(at: f.dbPath)
        let repo = WorkbenchRepository(db: db)

        let hostID = UUID()
        var note = OpsNote()
        note.title = "主机维护记录"
        try repo.upsert(note)
        try repo.setNoteHosts(noteID: note.id, sessionIDs: [hostID])
        #expect(try repo.noteIDs(forHostID: hostID) == [note.id])

        var panel = OpsMonitorPanel()
        panel.name = "面板"
        try repo.upsert(panel)
        try repo.setPanelHosts(panelID: panel.id, sessionIDs: [hostID])

        try repo.removeHostLinks(sessionID: hostID)

        #expect(try repo.noteIDs(forHostID: hostID).isEmpty)
        #expect(try repo.panelHosts(panelID: panel.id).isEmpty)
        let remainingNotes = try repo.notes()
        #expect(remainingNotes.contains { $0.id == note.id }, "主机删除不得误删用户笔记")
        let remainingPanels = try repo.monitorPanels()
        #expect(remainingPanels.count == 1, "面板本身保留，只清理关联")
    }
}

// MARK: - MonitorManager 多使用者引用计数

@MainActor
struct MonitorPanelLifecycleTests {

    private let credentials: TerminalSession.Credentials = .password("pw")

    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: "tf.monitor.panel.\(UUID().uuidString)")!
    }

    private func makeConfig(_ name: String) -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = "192.0.2.20"
        return config
    }

    /// 记录独立采集连接的构造次数
    private final class Counter {
        var panelSessions = 0
        var terminalSessions = 0
    }

    private func makeManager(defaults: UserDefaults) -> (MonitorManager, Counter) {
        let counter = Counter()
        let manager = MonitorManager(defaults: defaults)
        manager.startSession = { _ in }
        manager.makeSessionForConfig = { config in
            counter.panelSessions += 1
            return MonitorSession(config: config, credentials: .password("pw"),
                                  hostKeyDecider: { _ in true })
        }
        manager.makeSession = { config, credentials in
            counter.terminalSessions += 1
            return MonitorSession(config: config, credentials: credentials,
                                  hostKeyDecider: { _ in true })
        }
        return (manager, counter)
    }

    @Test("面板引用建立独立采集连接（无终端）")
    func pinCreatesStandaloneSession() async {
        let (manager, counter) = makeManager(defaults: makeDefaults())
        let config = makeConfig("a")

        await manager.pinHost(config: config)

        #expect(manager.entry(for: config.id) != nil)
        #expect(manager.isHeldByPanel(config.id))
        #expect(counter.panelSessions == 1)
        #expect(counter.terminalSessions == 0)
    }

    @Test("重复引用同一主机不重复创建连接")
    func pinDeduplicates() async {
        let (manager, counter) = makeManager(defaults: makeDefaults())
        let config = makeConfig("a")

        await manager.pinHost(config: config)
        await manager.pinHost(config: config)

        #expect(counter.panelSessions == 1)
        #expect(manager.entries.count == 1)
    }

    @Test("终端关闭不影响仍被面板引用的采集")
    func detachKeepsPanelOwnedSession() async {
        let (manager, _) = makeManager(defaults: makeDefaults())
        let config = makeConfig("a")
        await manager.attach(config: config, credentials: credentials, runtimeSessionID: UUID())
        await manager.pinHost(config: config)

        manager.detach(configID: config.id)

        #expect(manager.entry(for: config.id) != nil, "仍被面板引用时不得停止采集")
        #expect(manager.isHeldByPanel(config.id))

        manager.unpinHost(configID: config.id)
        #expect(manager.entry(for: config.id) == nil, "最后一个使用者退出后停止")
    }

    @Test("终端接入复用面板已建立的连接，不重建 SSH 采集")
    func attachReusesPanelSession() async {
        let (manager, counter) = makeManager(defaults: makeDefaults())
        let config = makeConfig("a")
        await manager.pinHost(config: config)

        let runtimeID = UUID()
        await manager.attach(config: config, credentials: credentials, runtimeSessionID: runtimeID)

        #expect(counter.terminalSessions == 0)
        #expect(manager.entry(for: config.id)?.runtimeSessionID == runtimeID)

        manager.unpinHost(configID: config.id)
        #expect(manager.entry(for: config.id) != nil, "终端仍在使用时不得停止")

        manager.detach(configID: config.id)
        #expect(manager.entry(for: config.id) == nil)
    }

    @Test("面板周期只作用于被引用的主机")
    func panelIntervalAppliesOnlyWhenHeld() async {
        let (manager, _) = makeManager(defaults: makeDefaults())
        let config = makeConfig("a")

        manager.applyPanelInterval(10, configID: config.id)
        await manager.pinHost(config: config)
        manager.applyPanelInterval(10, configID: config.id)
        #expect(manager.entry(for: config.id)?.session.interval == 10)

        manager.unpinHost(configID: config.id)
        #expect(manager.entry(for: config.id) == nil)
        #expect(!manager.isHeldByPanel(config.id))
    }

    @Test("删除会话强制释放采集（即使仍被面板引用）")
    func purgeReleasesEvenWhenPinned() async {
        let (manager, _) = makeManager(defaults: makeDefaults())
        let config = makeConfig("a")
        await manager.pinHost(config: config)
        manager.purge(configID: config.id)
        #expect(manager.entry(for: config.id) == nil)
        #expect(!manager.isHeldByPanel(config.id))
    }
}
