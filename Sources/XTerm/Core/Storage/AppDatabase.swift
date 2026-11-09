import Foundation

/// 应用数据库：session / known_host / workspace 三表 + schema 版本 + 旧 JSON 数据自动导入
///
/// 设计：
/// - 生产路径 `AppDatabase.shared()` → ~/Library/Application Support/XTerm/xterm.sqlite，
///   并在该目录发现旧版 JSON（sessions.json / known_hosts.json / workspace.json）时自动导入、归档原文件
/// - 测试路径 `openDatabase(at:legacyJSONDir:)` 显式注入，绝不触碰真实用户数据
enum AppDatabase {

    private static let schemaVersion: Int64 = 8

    /// 惰性单例（生产路径）
    nonisolated(unsafe) private static var cached: SQLiteDatabase?

    static func shared() throws -> SQLiteDatabase {
        if let cached { return cached }
        let path = URL.applicationSupportDir.appendingPathComponent("xterm.sqlite").path
        let db = try openDatabase(at: path, legacyJSONDir: URL.applicationSupportDir)
        cached = db
        return db
    }

    /// 打开（或新建）数据库：建 schema → 可选导入旧 JSON → 损坏时备份重建
    static func openDatabase(at path: String, legacyJSONDir: URL? = nil) throws -> SQLiteDatabase {
        do {
            let db = try openAndMigrate(at: path)
            if let legacyJSONDir {
                SessionStore.importLegacyJSON(db: db, dir: legacyJSONDir)
                KnownHostsStore.importLegacyJSON(db: db, dir: legacyJSONDir)
                WorkspaceService.importLegacyJSON(db: db, dir: legacyJSONDir)
            }
            return db
        } catch {
            // 打开/建库失败（多半文件损坏）：备份后重建空库
            let fm = FileManager.default
            if fm.fileExists(atPath: path) {
                let backup = "\(path).corrupted-\(Int(Date().timeIntervalSince1970)).bak"
                try? fm.moveItem(atPath: path, toPath: backup)
                NSLog("XTerm: 数据库打开失败，已备份到 \(backup)，错误: \(error)")
            }
            let fresh = try SQLiteDatabase(path: path)
            try migrate(fresh)
            return fresh
        }
    }

    private static func openAndMigrate(at path: String) throws -> SQLiteDatabase {
        let db = try SQLiteDatabase(path: path)
        try migrate(db)
        return db
    }

    // MARK: - Schema

    /// 逐版本迁移（user_version 驱动，向后兼容）
    private static func migrate(_ db: SQLiteDatabase) throws {
        let current = try db.scalarInt("PRAGMA user_version")

        if current < 1 {
            try db.exec("""
            CREATE TABLE IF NOT EXISTS session (
                id          TEXT PRIMARY KEY,
                name        TEXT NOT NULL,
                host        TEXT NOT NULL,
                port        INTEGER NOT NULL,
                username    TEXT NOT NULL,
                auth        TEXT NOT NULL,
                keyPath     TEXT NOT NULL DEFAULT '',
                groupName   TEXT NOT NULL DEFAULT '',
                lastUsed    REAL,
                sortKey     INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS known_host (
                host          TEXT NOT NULL,
                port          INTEGER NOT NULL,
                keyType       TEXT NOT NULL,
                blobBase64    TEXT NOT NULL,
                fingerprint   TEXT NOT NULL,
                firstTrustedAt REAL NOT NULL,
                PRIMARY KEY (host, port)
            );
            CREATE TABLE IF NOT EXISTS workspace (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            """)
        }

        if current < 2 {
            // v0.4.0：会话收藏标记
            try? db.exec("ALTER TABLE session ADD COLUMN isFavorite INTEGER NOT NULL DEFAULT 0")
        }

        if current < 3 {
            // v0.4.0：命令片段库
            try db.exec("""
            CREATE TABLE IF NOT EXISTS snippet (
                id          TEXT PRIMARY KEY,
                name        TEXT NOT NULL,
                content     TEXT NOT NULL,
                note        TEXT NOT NULL DEFAULT '',
                sortKey     INTEGER NOT NULL DEFAULT 0
            );
            """)
        }

        if current < 4 {
            // v0.25.0：会话扩展字段此前只存在于内存（重启即丢），补列持久化
            try? db.exec("ALTER TABLE session ADD COLUMN jumpSessionID TEXT")
            try? db.exec("ALTER TABLE session ADD COLUMN themeID TEXT NOT NULL DEFAULT ''")
            try? db.exec("ALTER TABLE session ADD COLUMN forwardsJSON TEXT NOT NULL DEFAULT '[]'")
            try? db.exec("ALTER TABLE session ADD COLUMN note TEXT NOT NULL DEFAULT ''")
            try? db.exec("ALTER TABLE session ADD COLUMN loginCommand TEXT NOT NULL DEFAULT ''")
            try? db.exec("ALTER TABLE session ADD COLUMN connectTimeoutSeconds INTEGER NOT NULL DEFAULT 30")
        }

        if current < 5 {
            // v0.26.0：多协议会话（Telnet / 串口 / RDP / VNC）
            try? db.exec("ALTER TABLE session ADD COLUMN proto TEXT NOT NULL DEFAULT 'ssh'")
            try? db.exec("ALTER TABLE session ADD COLUMN protoSettingsJSON TEXT NOT NULL DEFAULT '{}'")
        }

        if current < 6 {
            // v0.28.2：主机规格缓存（最近一次监控采集的 CPU 核数/内存总量，未连接过 = NULL）
            try? db.exec("ALTER TABLE session ADD COLUMN cpuCores INTEGER")
            try? db.exec("ALTER TABLE session ADD COLUMN memTotalBytes REAL")
            try? db.exec("ALTER TABLE session ADD COLUMN hostSpecAt REAL")
        }

        if current < 7 {
            // v0.28.5：操作系统名（监控采集的 PRETTY_NAME 回写，表格名称列 OS 图标数据源）
            try? db.exec("ALTER TABLE session ADD COLUMN osName TEXT")
        }

        if current < 8 {
            // v0.28.13（RDP 认证改造 P2）：服务器证书信任库——TermFlow 自有信任决策
            // （host:port → SHA256 指纹；真实会话经 /cert:fingerprint 钉死）
            try db.exec("""
            CREATE TABLE IF NOT EXISTS rdp_trusted_cert (
                host              TEXT NOT NULL,
                port              INTEGER NOT NULL,
                fingerprintSHA256 TEXT NOT NULL,
                subjectSummary    TEXT NOT NULL DEFAULT '',
                firstTrustedAt    REAL NOT NULL,
                PRIMARY KEY (host, port)
            );
            """)
        }

        try db.run("PRAGMA user_version = \(schemaVersion)")
    }
}
