import Testing
import Foundation
@testable import TermFlow

/// 会话库（SQLite session 表）
@MainActor
struct SessionStoreTests {

    private struct Fixture {
        let dir: URL
        let dbPath: String
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-sessionstore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return Fixture(dir: dir, dbPath: dir.appendingPathComponent("test.sqlite").path)
    }

    private func teardown(_ f: Fixture) {
        try? FileManager.default.removeItem(at: f.dir)
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: f.dbPath + suffix)
        }
    }

    private func makeStore(_ f: Fixture) throws -> SessionStore {
        SessionStore(database: try AppDatabase.openDatabase(at: f.dbPath))
    }

    @Test func 新建会话持久化并可重载() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        var config = SessionConfig()
        config.host = "10.0.0.1"
        config.port = 2222
        config.username = "ops"
        config.name = "测试机"
        config.group = "生产"
        store.upsert(config)

        // 重新加载（新连接同库）
        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.count == 1)
        let loaded = reloaded.sessions.first
        #expect(loaded?.host == "10.0.0.1")
        #expect(loaded?.port == 2222)
        #expect(loaded?.username == "ops")
        #expect(loaded?.name == "测试机")
        #expect(loaded?.group == "生产")
    }

    @Test func 未使用会话不显示1970年的最近时间() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        var config = SessionConfig()
        config.host = "10.0.0.4"
        config.proto = .rdp
        config.name = "RDP 机器"
        #expect(config.lastUsed == nil)
        store.upsert(config)

        // lastUsed 落库为 NULL：重载后必须仍为 nil（不能变成 1970 → 界面「56 年前」）
        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.first?.lastUsed == nil)

        // 真正连接一次后才有最近使用时间
        reloaded.touch(config.id)
        #expect(reloaded.sessions.first?.lastUsed != nil)
        let again = try makeStore(f)
        #expect(again.sessions.first?.lastUsed != nil)
    }

    @Test func 扩展字段持久化并可重载() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        var config = SessionConfig()
        config.host = "10.0.0.9"
        config.username = "ops"
        config.name = "扩展字段机"
        config.themeID = "xt-dark"
        config.jumpSessionID = UUID()
        config.forwards = [ForwardRule(localPort: 8080, remoteHost: "127.0.0.1", remotePort: 80)]
        config.note = "负责：运维组；变更窗口周二"
        config.loginCommand = "cd /opt/app\nls"
        config.connectTimeoutSeconds = 45
        store.upsert(config)

        // 重新打开同库：此前这些字段只存在内存，重启即丢
        let reloaded = try makeStore(f)
        let loaded = try #require(reloaded.sessions.first)
        #expect(loaded.themeID == "xt-dark")
        #expect(loaded.jumpSessionID == config.jumpSessionID)
        #expect(loaded.forwards == config.forwards)
        #expect(loaded.note == "负责：运维组；变更窗口周二")
        #expect(loaded.loginCommand == "cd /opt/app\nls")
        #expect(loaded.connectTimeoutSeconds == 45)
    }

    @Test func 编辑会话原地更新且保持顺序() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        var a = SessionConfig(host: "a.example.com")
        var b = SessionConfig(host: "b.example.com")
        store.upsert(a)
        store.upsert(b)

        a.host = "new.example.com"
        a.name = "改名了"
        store.upsert(a)

        #expect(store.sessions.count == 2)
        // 原地更新：顺序不变
        #expect(store.sessions.first?.host == "new.example.com")
        #expect(store.sessions.last?.host == "b.example.com")

        // 重载验证持久化
        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.map(\.host) == ["new.example.com", "b.example.com"])
    }

    @Test func 拖动排序持久化并支持跨分组() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        var a = SessionConfig(host: "a")
        var b = SessionConfig(host: "b")
        var c = SessionConfig(host: "c")
        a.group = "生产"
        b.group = "生产"
        c.group = "测试"
        store.upsert(a)
        store.upsert(b)
        store.upsert(c)

        // 同组内：把 b 拖到 a 前
        #expect(store.move(id: b.id, before: a.id))
        #expect(store.sessions.filter { $0.group == "生产" }.map(\.host) == ["b", "a"])

        // 跨组：把 c 拖到 b 前 → 归入「生产」
        #expect(store.move(id: c.id, before: b.id))
        #expect(store.sessions.filter { $0.group == "生产" }.map(\.host) == ["c", "b", "a"])
        #expect(store.sessions.first { $0.id == c.id }?.group == "生产")

        // 重载后顺序与分组保持（sortKey 已落库）
        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.map(\.host) == ["c", "b", "a"])
        #expect(reloaded.sessions.allSatisfy { $0.group == "生产" })
    }

    @Test func 删除会话() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        let a = SessionConfig(host: "a")
        let b = SessionConfig(host: "b")
        store.upsert(a)
        store.upsert(b)
        store.delete(id: a.id)

        #expect(store.sessions.count == 1)
        #expect(store.sessions.first?.host == "b")

        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.count == 1)
    }

    @Test func 复制会话生成新ID并追加() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        var src = SessionConfig()
        src.name = "生产库"
        src.host = "db.prod"
        store.upsert(src)

        let copy = store.duplicate(src.id)
        #expect(copy?.id != src.id)
        #expect(store.sessions.count == 2)
        #expect(store.sessions.last?.host == "db.prod")
        #expect(store.sessions.last?.name == "生产库 副本")

        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.count == 2)
        #expect(reloaded.sessions.last?.name == "生产库 副本")
    }

    @Test func touch更新最近使用且持久化() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        let a = SessionConfig(host: "a")
        store.upsert(a)
        #expect(store.sessions.first?.lastUsed == nil)

        store.touch(a.id)
        #expect(store.sessions.first?.lastUsed != nil)

        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.first?.lastUsed != nil)
    }

    @Test func 损坏数据库被备份且从空库启动() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        // 写入损坏的数据库文件
        try "{ 这不是合法sqlite [[[ ".data(using: .utf8)!.write(to: URL(fileURLWithPath: f.dbPath))

        let db = try AppDatabase.openDatabase(at: f.dbPath)
        let store = SessionStore(database: db)
        #expect(store.sessions.isEmpty)

        // 备份文件存在
        let names = (try? FileManager.default.contentsOfDirectory(atPath: f.dir.path)) ?? []
        #expect(names.contains {
            $0.hasPrefix("test.sqlite") && $0.contains(".bak")
        }, "损坏数据库应被备份，实际文件: \(names)")

        // 重建后的库可正常写入
        store.upsert(SessionConfig(host: "fresh"))
        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.count == 1)
    }

    @Test func 收藏切换与分组重命名持久化() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        var a = SessionConfig(host: "a"); a.group = "生产"
        var b = SessionConfig(host: "b"); b.group = "生产"
        store.upsert(a)
        store.upsert(b)

        // 收藏
        #expect(store.sessions.allSatisfy { !$0.isFavorite })
        store.toggleFavorite(a.id)
        #expect(store.sessions.first?.isFavorite == true)
        #expect(store.groups == ["生产"])

        // 重命名分组
        store.renameGroup("生产", to: "生产环境")
        #expect(store.groups == ["生产环境"])
        #expect(store.sessions.allSatisfy { $0.group == "生产环境" })

        // 重载验证两项均持久化
        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.first?.isFavorite == true)
        #expect(reloaded.groups == ["生产环境"])

        // 收藏星标导入旧 JSON 时缺字段默认 false
        let legacyData = try JSONEncoder().encode([a])
        let legacy = try JSONDecoder().decode([SessionConfig].self, from: legacyData)
        #expect(legacy.first?.isFavorite == false)
    }

    @Test func 分组列表排序与查询() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        var a = SessionConfig(host: "1"); a.group = "生产"
        var b = SessionConfig(host: "2"); b.group = "测试"
        var c = SessionConfig(host: "3"); c.group = "生产"
        var d = SessionConfig(host: "4"); d.group = ""
        store.upsert(a); store.upsert(b); store.upsert(c); store.upsert(d)

        #expect(Set(store.groups) == ["测试", "生产"])
        #expect(store.groups.count == 2)
        #expect(store.sessions(inGroup: "生产").count == 2)
        #expect(store.sessions(inGroup: "未分组").isEmpty)
    }

    @Test func 旧版JSON数据自动导入SQLite() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        // 预置旧版 sessions.json（v0.3.x 格式）
        var legacy1 = SessionConfig(host: "legacy-a")
        legacy1.name = "旧会话A"
        var legacy2 = SessionConfig(host: "legacy-b")
        legacy2.group = "旧分组"
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode([legacy1, legacy2])
        try data.write(to: f.dir.appendingPathComponent("sessions.json"))

        // 打开库：触发导入
        let db = try AppDatabase.openDatabase(at: f.dbPath, legacyJSONDir: f.dir)
        let store = SessionStore(database: db)
        #expect(store.sessions.count == 2)
        #expect(store.sessions.map(\.host).contains("legacy-a"))
        #expect(store.groups == ["旧分组"])

        // 原文件已归档（改名），不再存在原路径
        #expect(!FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("sessions.json").path))
        let names = (try? FileManager.default.contentsOfDirectory(atPath: f.dir.path)) ?? []
        #expect(names.contains { $0.hasPrefix("sessions.json.migrated") })

        // 已有数据时不重复导入：第二个旧文件原样保留
        var legacy3 = SessionConfig(host: "legacy-c")
        legacy3.name = "第三次"
        try encoder.encode([legacy3]).write(to: f.dir.appendingPathComponent("sessions.json"))
        _ = try AppDatabase.openDatabase(at: f.dbPath, legacyJSONDir: f.dir)
        let db2 = try AppDatabase.openDatabase(at: f.dbPath)
        #expect(try db2.scalarInt("SELECT COUNT(*) FROM session") == 2)
        #expect(FileManager.default.fileExists(atPath: f.dir.appendingPathComponent("sessions.json").path),
               "表非空时不应再次导入归档")
    }

    // MARK: - v0.28.5 操作系统名（osName 列 / schema v7 / 表格 OS 图标数据源）

    @Test func 主机规格回写含osName并可重载() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        var config = SessionConfig(host: "10.0.0.10")
        config.name = "规格机"
        store.upsert(config)

        // 监控采集回写：CPU/内存 + osName
        store.updateHostSpec(id: config.id, cpuCores: 8, memTotalBytes: 4_294_967_296, osName: "Ubuntu 22.04.4 LTS")
        #expect(store.sessions.first?.cpuCores == 8)
        #expect(store.sessions.first?.memTotalBytes == 4_294_967_296)
        #expect(store.sessions.first?.osName == "Ubuntu 22.04.4 LTS")

        // 重载持久化验证
        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.first?.osName == "Ubuntu 22.04.4 LTS")

        // 5 分钟去重内不重复写库；osName 传 nil 不清除既有值（SQL COALESCE）
        let db = try AppDatabase.openDatabase(at: f.dbPath)
        let before = ((try? db.query(
            "SELECT hostSpecAt FROM session WHERE host = '10.0.0.10'",
            map: { $0.double(0) })) ?? []).first ?? 0
        store.updateHostSpec(id: config.id, cpuCores: 8, memTotalBytes: 4_294_967_296, osName: "Ubuntu 22.04.4 LTS")
        let after = ((try? db.query(
            "SELECT hostSpecAt FROM session WHERE host = '10.0.0.10'",
            map: { $0.double(0) })) ?? []).first ?? 0
        #expect(before == after, "规格未变化时 5 分钟内不应重复写库")

        store.updateHostSpec(id: config.id, cpuCores: 16, memTotalBytes: 8_589_934_592, osName: nil)
        #expect(store.sessions.first?.osName == "Ubuntu 22.04.4 LTS", "osName 传 nil 不清除既有值")
        #expect(store.sessions.first?.cpuCores == 16)
    }

    // v0.31.1 命令中心：监控采集实测 init/Shell 回写（仅填充空位，不覆盖手动指定；落库持久化）
    @Test func 主机规格回写实测init与shell() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        let store = try makeStore(f)
        var config = SessionConfig(host: "10.0.0.20")
        config.name = "探测机"
        store.upsert(config)

        // PID 1 实测 systemd + $SHELL 实测 bash → 回写命令中心识别字段
        store.updateHostSpec(id: config.id, cpuCores: 4, memTotalBytes: 2_147_483_648,
                             osName: nil, initSystem: "systemd", loginShell: "bash")
        #expect(store.sessions.first?.protoSettings.commandInit == "systemd")
        #expect(store.sessions.first?.protoSettings.commandShell == "bash")

        // 落库持久化（protoSettingsJSON 一并更新）
        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.first?.protoSettings.commandInit == "systemd")
        #expect(reloaded.sessions.first?.protoSettings.commandShell == "bash")

        // 手动指定不被探测覆盖：Shell 手动 zsh、init 手动 init 后再探测不覆盖
        var manual = SessionConfig(host: "10.0.0.21")
        manual.name = "手动机"
        manual.protoSettings.commandShell = "zsh"
        manual.protoSettings.commandInit = "init"
        store.upsert(manual)
        store.updateHostSpec(id: manual.id, cpuCores: 4, memTotalBytes: 1_073_741_824,
                             osName: nil, initSystem: "systemd", loginShell: "bash")
        let updated = store.sessions.first { $0.id == manual.id }
        #expect(updated?.protoSettings.commandShell == "zsh", "探测回写不得覆盖手动指定的 Shell")
        #expect(updated?.protoSettings.commandInit == "init", "探测回写不得覆盖手动指定的 init 系统")

        // 无法识别的 Shell 串（ShellType 白名单外）不回写
        var plain = SessionConfig(host: "10.0.0.22")
        plain.name = "白名单机"
        store.upsert(plain)
        store.updateHostSpec(id: plain.id, cpuCores: 2, memTotalBytes: 536_870_912,
                             osName: nil, initSystem: nil, loginShell: "weird-shell")
        let plainUpdated = store.sessions.first { $0.id == plain.id }
        #expect(plainUpdated?.protoSettings.commandShell == nil, "白名单外的 Shell 串不回写（保守）")
    }

    @Test func v6库升级v7自动补osName列() throws {
        let f = try makeFixture()
        defer { teardown(f) }

        // 先建到 v7 再降回 v6 形态（DROP 列 + 降版本），模拟老库
        let db = try AppDatabase.openDatabase(at: f.dbPath)
        try db.run("ALTER TABLE session DROP COLUMN osName")
        try db.run("PRAGMA user_version = 6")
        let hasColumn = try db.scalarInt(
            "SELECT COUNT(*) FROM pragma_table_info('session') WHERE name = 'osName'"
        )
        #expect(hasColumn == 0, "前提：v6 库不应有 osName 列")
        #expect(try db.scalarInt("PRAGMA user_version") == 6)

        // 重新打开 → 迁移到当前 schema（v0.28.13 P2 时为 8：含 rdp_trusted_cert 表）→ 列补齐
        let db2 = try AppDatabase.openDatabase(at: f.dbPath)
        let migrated = try db2.scalarInt(
            "SELECT COUNT(*) FROM pragma_table_info('session') WHERE name = 'osName'"
        )
        let version = try db2.scalarInt("PRAGMA user_version")
        #expect(migrated == 1, "迁移后应补 osName 列")
        #expect(version == 28, "schema 版本应升到 28（v27 SOCKS5 认证列 + v28 证书表与 agentIdentity）")

        // 补列后读写正常（旧行 osName 为 NULL → 读出 nil）
        let store = SessionStore(database: db2)
        #expect(store.sessions.isEmpty)
        var config = SessionConfig(host: "migrated-host")
        store.upsert(config)
        store.updateHostSpec(id: config.id, cpuCores: 4, memTotalBytes: 2_147_483_648, osName: "CentOS Linux 7.9.2009")
        let reloaded = try makeStore(f)
        #expect(reloaded.sessions.first?.osName == "CentOS Linux 7.9.2009")
    }
}

/// 便捷构造
private extension SessionConfig {
    init(host: String) {
        self.init()
        self.host = host
    }
}
