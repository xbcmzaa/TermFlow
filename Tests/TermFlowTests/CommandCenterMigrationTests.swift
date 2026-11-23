import XCTest
import Testing
@testable import TermFlow

// MARK: - 命令中心测试 1：数据库迁移 / 预置状态存储 / 旧命令行为（任务书测试 1–4、17）

/// v20 → v21 迁移：snippet 增量列 + command_preset_state 表；旧数据完整保留；
/// 预置状态独立持久化；升级不恢复已停用项。
@MainActor
final class CommandCenterMigrationTests: XCTestCase {

    private var directory: URL!
    private var databasePath: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("command-center-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("termflow.sqlite").path
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func openDatabase() throws -> SQLiteDatabase {
        try AppDatabase.openDatabase(at: databasePath)
    }

    /// 把最新库降回 v20 形态（删新列与状态表、降版本），模拟升级前旧库
    private func downgradeToV20(_ db: SQLiteDatabase) throws {
        try db.exec("ALTER TABLE snippet DROP COLUMN protocols")
        try db.exec("ALTER TABLE snippet DROP COLUMN environments")
        try db.exec("ALTER TABLE snippet DROP COLUMN vendors")
        try db.exec("ALTER TABLE snippet DROP COLUMN risk")
        try db.exec("ALTER TABLE snippet DROP COLUMN outputSensitivity")
        try db.exec("DROP TABLE command_preset_state")
        try db.run("PRAGMA user_version = 20")
    }

    private func insertLegacySnippet(_ db: SQLiteDatabase) throws {
        try db.run(
            """
            INSERT INTO snippet (id, name, content, note, sortKey, category, showInQuickBar)
            VALUES ('legacy-1', '查看负载', 'uptime', '旧命令备注', 3, '监控', 1)
            """
        )
    }

    // 测试 1：v20 → v21 迁移成功，新列与状态表齐备
    func testV20UpgradeToV21AddsColumnsAndPresetStateTable() throws {
        let db = try openDatabase()
        try downgradeToV20(db)
        try insertLegacySnippet(db)
        XCTAssertEqual(try db.scalarInt("PRAGMA user_version"), 20)

        let migrated = try openDatabase()
        XCTAssertEqual(try migrated.scalarInt("PRAGMA user_version"), 25)

        let columns = try migrated.query("SELECT name FROM pragma_table_info('snippet')",
                                          map: { $0.text(0) })
        for column in ["protocols", "environments", "vendors", "risk", "outputSensitivity"] {
            XCTAssertTrue(columns.contains(column), "v21 应包含 snippet.\(column) 列")
        }
        let tables = try migrated.query(
            "SELECT name FROM sqlite_master WHERE type = 'table'", map: { $0.text(0) })
        XCTAssertTrue(tables.contains("command_preset_state"), "v21 应包含预置状态表")
    }

    // 测试 2：原有用户命令完整保留（名称/内容/分类/快捷栏开关原样，新列为空）
    func testLegacySnippetDataPreservedAfterMigration() throws {
        let db = try openDatabase()
        try downgradeToV20(db)
        try insertLegacySnippet(db)

        let migrated = try openDatabase()
        let store = SnippetStore(database: migrated)
        XCTAssertEqual(store.snippets.count, 1)
        let snippet = try XCTUnwrap(store.snippets.first)
        XCTAssertEqual(snippet.name, "查看负载")
        XCTAssertEqual(snippet.content, "uptime")
        XCTAssertEqual(snippet.note, "旧命令备注")
        XCTAssertEqual(snippet.category, "监控")
        XCTAssertTrue(snippet.showInQuickBar)
        XCTAssertNil(snippet.protocolsRaw, "旧命令的 protocols 列应为空（旧命令语义）")
        XCTAssertTrue(snippet.isLegacyCommand, "升级前创建的命令应识别为旧命令")
    }

    // 测试 3：迁移不插入预置数据；多次启动幂等（状态表初始为空）
    func testMigrationInsertsNoPresetRowsAndIsIdempotent() throws {
        let db = try openDatabase()
        try downgradeToV20(db)

        _ = try openDatabase()
        _ = try openDatabase()   // 二次启动（幂等）

        let count = try db.scalarInt("SELECT COUNT(*) FROM command_preset_state").self
        XCTAssertEqual(count, 0, "预置内容只在代码中，迁移不得向状态表插入数据")

        let migrated = try openDatabase()
        XCTAssertEqual(try migrated.scalarInt("PRAGMA user_version"), 25)
        let columns = try migrated.query("SELECT name FROM pragma_table_info('snippet')",
                                          map: { $0.text(0) })
        XCTAssertEqual(columns.filter { ["protocols", "environments", "vendors", "risk", "outputSensitivity"].contains($0) }.count,
                       5, "重复迁移不得重复加列")
    }

    // v21 库的 snippet 新列默认为空字符串（load 时 nil 化），读取兼容
    func testFreshV21SnippetReadsNilScopeColumnsAsLegacy() throws {
        let db = try openDatabase()
        try insertLegacySnippet(db)
        let store = SnippetStore(database: db)
        XCTAssertEqual(store.snippets.count, 1)
        XCTAssertTrue(try XCTUnwrap(store.snippets.first).isLegacyCommand)
    }
}

// MARK: - 预置启停状态持久化（任务书测试 4：启停持久化、升级不恢复）

@MainActor
final class CommandPresetStateStoreTests: XCTestCase {

    private var directory: URL!
    private var databasePath: String!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("preset-state-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        databasePath = directory.appendingPathComponent("termflow.sqlite").path
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func openDatabase() throws -> SQLiteDatabase {
        try AppDatabase.openDatabase(at: databasePath)
    }

    func testDefaultEnabledWithoutRecord() throws {
        let store = CommandPresetStateStore(database: try openDatabase())
        XCTAssertTrue(store.isEnabled("linux.posix.uptime"), "无记录的预置 ID 默认启用")
        // 状态表不校验 ID 是否在预置库中：无记录即默认启用（预置库升级新增 ID 自然生效）
        XCTAssertTrue(store.isEnabled("某个新版本新增的预置 ID"))
    }

    func testDisablePersistsAcrossReopenAndUpgradeDoesNotReset() throws {
        let db = try openDatabase()
        let store = CommandPresetStateStore(database: db)
        store.setEnabled("cisco.ios.show-version", false)
        XCTAssertFalse(store.isEnabled("cisco.ios.show-version"))

        // 模拟应用重启：同一数据库新开一个 store，停用状态保持（预置库升级不恢复）
        let reopened = CommandPresetStateStore(database: try openDatabase())
        XCTAssertFalse(reopened.isEnabled("cisco.ios.show-version"),
                       "用户停用状态须跨启动持久化，预置内容升级不覆盖")
        XCTAssertTrue(reopened.isEnabled("linux.posix.uptime"))
    }

    func testReenableAndSortKeyPersistence() throws {
        let db = try openDatabase()
        let store = CommandPresetStateStore(database: db)
        store.setEnabled("huawei.vrp.display-version", false)
        store.setSortKey("huawei.vrp.display-version", 42)
        store.setEnabled("huawei.vrp.display-version", true)

        let reopened = CommandPresetStateStore(database: try openDatabase())
        XCTAssertTrue(reopened.isEnabled("huawei.vrp.display-version"))
        XCTAssertEqual(reopened.sortKey("huawei.vrp.display-version"), 42,
                       "重新启用不得清空已有排序")
    }

    /// 预置命令内容只在代码中：升级（换预置库版本）不影响状态表
    func testPresetContentUpdateDoesNotTouchStateRows() throws {
        let db = try openDatabase()
        let store = CommandPresetStateStore(database: db)
        store.setEnabled("h3c.comware.display-version", false)
        // 「预置内容升级」= 代码变化，不执行任何数据库写；只重开数据库验证
        let reopened = CommandPresetStateStore(database: try openDatabase())
        XCTAssertFalse(reopened.isEnabled("h3c.comware.display-version"))
    }
}

// MARK: - 旧自定义命令行为不变（任务书测试 17）

@MainActor
final class LegacySnippetBehaviorTests: XCTestCase {

    private func sshContext(connected: Bool = true) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh, environment: .linuxPosix,
                              vendor: .linux, sessionID: UUID(),
                              isConnected: connected, detectionSource: .automatic)
    }

    private func telnetContext(connected: Bool = true) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .telnet, environment: .linuxPosix,
                              vendor: .linux, sessionID: UUID(),
                              isConnected: connected, detectionSource: .automatic)
    }

    func testLegacySnippetOnlyVisibleInSSh() {
        var legacy = Snippet()
        legacy.name = "旧命令"
        legacy.content = "uptime"
        legacy.showInQuickBar = true
        // 旧命令三列全空
        XCTAssertNil(legacy.protocolsRaw)
        XCTAssertTrue(legacy.isLegacyCommand)

        XCTAssertTrue(legacy.isVisible(in: sshContext()), "旧命令保持 v0.28.x 行为：SSH 快捷栏显示")
        XCTAssertFalse(legacy.isVisible(in: telnetContext()), "旧命令不得扩散到 Telnet 快捷栏")
    }

    func testScopedSnippetVisibleAcrossDeclaredProtocols() {
        var scoped = Snippet()
        scoped.name = "查路由"
        scoped.content = "ip route"
        scoped.showInQuickBar = true
        scoped.protocolsRaw = "ssh,telnet"
        XCTAssertFalse(scoped.isLegacyCommand)
        XCTAssertTrue(scoped.isVisible(in: sshContext()))
        XCTAssertTrue(scoped.isVisible(in: telnetContext()))

        var serialOnly = scoped
        serialOnly.protocolsRaw = "serial"
        XCTAssertFalse(serialOnly.isVisible(in: sshContext()), "声明仅串口的命令不在 SSH 显示")
    }

    func testScopedSnippetEnvironmentFilterRespected() {
        var scoped = Snippet()
        scoped.name = "厂商命令"
        scoped.content = "display version"
        scoped.showInQuickBar = true
        scoped.protocolsRaw = "ssh,telnet,serial"
        scoped.environmentsRaw = "network.huawei-vrp"
        scoped.vendorsRaw = "huawei"

        let huawei = CommandCenterContext(sessionProtocol: .serial,
                                          environment: .huaweiVRP, vendor: .huawei,
                                          sessionID: UUID(), isConnected: true,
                                          detectionSource: .manual)
        let cisco = CommandCenterContext(sessionProtocol: .serial,
                                         environment: .ciscoIOS, vendor: .cisco,
                                         sessionID: UUID(), isConnected: true,
                                         detectionSource: .manual)
        XCTAssertTrue(scoped.isVisible(in: huawei))
        XCTAssertFalse(scoped.isVisible(in: cisco), "环境过滤不得把 Huawei 命令显示到 Cisco 设备")
    }
}
