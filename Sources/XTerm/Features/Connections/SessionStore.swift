import Foundation

/// 会话库：SQLite `session` 表读写（Phase 2 自 JSON 迁移；密码仍在钥匙串）
@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var sessions: [SessionConfig] = []

    private let db: SQLiteDatabase
    private var nextSortKey: Int64 = 0

    init(database: SQLiteDatabase? = nil) {
        if let database {
            self.db = database
        } else if let shared = try? AppDatabase.shared() {
            self.db = shared
        } else if let memory = try? SQLiteDatabase(path: ":memory:") {
            // 数据库彻底不可用（磁盘满等）：退化为内存库，应用仍可运行
            self.db = memory
        } else {
            fatalError("SQLite 内存库无法初始化")
        }
        load()
    }

    // MARK: - CRUD

    func upsert(_ session: SessionConfig) {
        var updated = session
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            updated.lastUsed = sessions[idx].lastUsed
            sessions[idx] = updated
            write(updated, sortKey: sortKey(of: session.id))
        } else {
            sessions.append(updated)
            write(updated, sortKey: nextSortKey)
            nextSortKey += 1
        }
    }

    func touch(_ id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].lastUsed = Date()
        let config = sessions[idx]
        try? db.run(
            "UPDATE session SET lastUsed = ? WHERE id = ?",
            [.real(config.lastUsed!.timeIntervalSince1970), .text(config.id.uuidString)]
        )
    }

    func delete(id: UUID) {
        sessions.removeAll { $0.id == id }
        try? db.run("DELETE FROM session WHERE id = ?", [.text(id.uuidString)])
    }

    func duplicate(_ id: UUID) -> SessionConfig? {
        guard let src = sessions.first(where: { $0.id == id }) else { return nil }
        var copy = src
        copy.id = UUID()
        copy.name = src.name.isEmpty ? "" : "\(src.name) 副本"
        sessions.append(copy)
        write(copy, sortKey: nextSortKey)
        nextSortKey += 1
        return copy
    }

    func sessions(inGroup group: String) -> [SessionConfig] {
        sessions.filter { $0.group == group }
    }

    /// 收藏/取消收藏（立即落库）
    func toggleFavorite(_ id: UUID) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].isFavorite.toggle()
        let value = sessions[idx].isFavorite
        try? db.run(
            "UPDATE session SET isFavorite = ? WHERE id = ?",
            [.int(value ? 1 : 0), .text(id.uuidString)]
        )
    }

    /// 重命名分组：批量改写该组所有会话
    func renameGroup(_ oldName: String, to newName: String) {
        guard !newName.isEmpty, oldName != newName else { return }
        for idx in sessions.indices where sessions[idx].group == oldName {
            sessions[idx].group = newName
        }
        try? db.run(
            "UPDATE session SET groupName = ? WHERE groupName = ?",
            [.text(newName), .text(oldName)]
        )
    }

    /// 分组名列表（去重、稳定排序；空分组不计入）
    var groups: [String] {
        Array(Set(sessions.map(\.group))).filter { !$0.isEmpty }.sorted { $0.localizedCompare($1) == .orderedAscending }
    }

    // MARK: - SQLite 读写

    private func load() {
        sessions = (try? db.query(
            """
            SELECT id, name, host, port, username, auth, keyPath, groupName, lastUsed, sortKey, isFavorite,
                   jumpSessionID, themeID, forwardsJSON, note, loginCommand, connectTimeoutSeconds,
                   proto, protoSettingsJSON, cpuCores, memTotalBytes, hostSpecAt, osName
            FROM session ORDER BY sortKey
            """,
            map: SessionStore.rowToConfig
        )) ?? []
        nextSortKey = ((try? db.scalarInt("SELECT COALESCE(MAX(sortKey), -1) + 1 FROM session")) ?? 0)
    }

    /// 主机规格缓存回写（v0.28.2：监控采集到 CPU/内存后回写，表格在未连接时也能展示；
    /// v0.28.5：同步回写 osName——表格名称列 OS 图标数据源）
    func updateHostSpec(id: UUID, cpuCores: Int?, memTotalBytes: UInt64?, osName: String?) {
        guard cpuCores != nil || memTotalBytes != nil || osName != nil else { return }
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        // 与库中一致且新鲜（5 分钟内）则不重复写——采集每轮都会调
        if sessions[idx].cpuCores == cpuCores, sessions[idx].memTotalBytes == memTotalBytes,
           sessions[idx].osName == osName,
           let at = sessions[idx].hostSpecAt, Date().timeIntervalSince(at) < 300 { return }
        sessions[idx].cpuCores = cpuCores
        sessions[idx].memTotalBytes = memTotalBytes
        sessions[idx].osName = osName ?? sessions[idx].osName
        sessions[idx].hostSpecAt = Date()
        try? db.run(
            "UPDATE session SET cpuCores = ?, memTotalBytes = ?, hostSpecAt = ?, osName = COALESCE(?, osName) WHERE id = ?",
            [cpuCores.map { SQLValue.int(Int64($0)) } ?? .null,
             memTotalBytes.map { SQLValue.real(Double($0)) } ?? .null,
             .real(Date().timeIntervalSince1970),
             osName.map { SQLValue.text($0) } ?? .null,
             .text(id.uuidString)]
        )
    }

    private func write(_ config: SessionConfig, sortKey: Int64) {
        try? db.run(
            """
            INSERT INTO session (id, name, host, port, username, auth, keyPath, groupName, lastUsed, sortKey, isFavorite,
                                 jumpSessionID, themeID, forwardsJSON, note, loginCommand, connectTimeoutSeconds,
                                 proto, protoSettingsJSON, cpuCores, memTotalBytes, hostSpecAt, osName)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, host = excluded.host, port = excluded.port,
                username = excluded.username, auth = excluded.auth, keyPath = excluded.keyPath,
                groupName = excluded.groupName, lastUsed = excluded.lastUsed,
                isFavorite = excluded.isFavorite,
                jumpSessionID = excluded.jumpSessionID, themeID = excluded.themeID,
                forwardsJSON = excluded.forwardsJSON, note = excluded.note,
                loginCommand = excluded.loginCommand,
                connectTimeoutSeconds = excluded.connectTimeoutSeconds,
                proto = excluded.proto, protoSettingsJSON = excluded.protoSettingsJSON,
                cpuCores = excluded.cpuCores, memTotalBytes = excluded.memTotalBytes,
                hostSpecAt = excluded.hostSpecAt, osName = excluded.osName
            """,
            [
                .text(config.id.uuidString),
                .text(config.name),
                .text(config.host),
                .int(Int64(config.port)),
                .text(config.username),
                .text(config.auth.rawValue),
                .text(config.keyPath),
                .text(config.group),
                config.lastUsed.map { .real($0.timeIntervalSince1970) } ?? .null,
                .int(sortKey),
                .int(config.isFavorite ? 1 : 0),
            ] + Self.extraColumns(config)
        )
    }

    private func sortKey(of id: UUID) -> Int64 {
        let rows = (try? db.query(
            "SELECT sortKey FROM session WHERE id = ?",
            [.text(id.uuidString)],
            map: { $0.int(0) }
        )) ?? []
        return rows.first ?? nextSortKey
    }

    // MARK: - 行映射（AppDatabase 旧数据导入共用）

    nonisolated static func rowToConfig(_ row: SQLRow) -> SessionConfig {
        var config = SessionConfig()
        config.id = UUID(uuidString: row.text(0)) ?? UUID()
        config.name = row.text(1)
        config.host = row.text(2)
        config.port = Int(row.int(3))
        config.username = row.text(4)
        config.auth = AuthMethod(rawValue: row.text(5)) ?? .password
        config.keyPath = row.text(6)
        config.group = row.text(7)
        config.lastUsed = Date(timeIntervalSince1970: row.double(8))
        config.isFavorite = row.int(10) != 0
        config.jumpSessionID = UUID(uuidString: row.text(11))
        config.themeID = row.text(12)
        config.forwards = Self.decodeForwards(row.text(13))
        config.note = row.text(14)
        config.loginCommand = row.text(15)
        let timeout = Int(row.int(16))
        config.connectTimeoutSeconds = timeout > 0 ? timeout : 30
        config.proto = SessionProtocol(rawValue: row.text(17)) ?? .ssh
        if let data = row.text(18).data(using: .utf8),
           let settings = try? JSONDecoder().decode(ProtocolSettings.self, from: data) {
            config.protoSettings = settings
        }
        // v0.28.2：主机规格缓存
        let cores = row.int(19)
        config.cpuCores = cores > 0 ? Int(cores) : nil
        let mem = row.double(20)
        config.memTotalBytes = mem > 0 ? UInt64(mem) : nil
        config.hostSpecAt = row.double(21) > 0 ? Date(timeIntervalSince1970: row.double(21)) : nil
        // v0.28.5：操作系统名（列可空；唯一调用方 load() 的 SELECT 恒含此列）
        let osText = row.text(22)
        config.osName = osText.isEmpty ? nil : osText
        return config
    }

    /// 扩展字段统一取值顺序（与 SELECT / INSERT 列顺序一致）
    nonisolated static func extraColumns(_ config: SessionConfig) -> [SQLValue] {
        [
            config.jumpSessionID.map { SQLValue.text($0.uuidString) } ?? .null,
            .text(config.themeID),
            .text(encodeForwards(config.forwards)),
            .text(config.note),
            .text(config.loginCommand),
            .int(Int64(config.connectTimeoutSeconds)),
            .text(config.proto.rawValue),
            .text(encodeProtoSettings(config.protoSettings)),
            // v0.28.2：主机规格缓存 + v0.28.5：操作系统名
            config.cpuCores.map { SQLValue.int(Int64($0)) } ?? .null,
            config.memTotalBytes.map { SQLValue.real(Double($0)) } ?? .null,
            config.hostSpecAt.map { SQLValue.real($0.timeIntervalSince1970) } ?? .null,
            config.osName.map { SQLValue.text($0) } ?? .null,
        ]
    }

    nonisolated static func encodeProtoSettings(_ settings: ProtocolSettings) -> String {
        guard let data = try? JSONEncoder().encode(settings),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    nonisolated static func encodeForwards(_ forwards: [ForwardRule]) -> String {
        guard let data = try? JSONEncoder().encode(forwards),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    nonisolated static func decodeForwards(_ text: String) -> [ForwardRule] {
        guard let data = text.data(using: .utf8),
              let rules = try? JSONDecoder().decode([ForwardRule].self, from: data) else { return [] }
        return rules
    }

    nonisolated static func insertRow(db: SQLiteDatabase, config: SessionConfig, sortKey: Int64) {
        try? db.run(
            """
            INSERT INTO session (id, name, host, port, username, auth, keyPath, groupName, lastUsed, sortKey, isFavorite,
                                 jumpSessionID, themeID, forwardsJSON, note, loginCommand, connectTimeoutSeconds,
                                 proto, protoSettingsJSON, cpuCores, memTotalBytes, hostSpecAt, osName)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO NOTHING
            """,
            [
                .text(config.id.uuidString),
                .text(config.name),
                .text(config.host),
                .int(Int64(config.port)),
                .text(config.username),
                .text(config.auth.rawValue),
                .text(config.keyPath),
                .text(config.group),
                config.lastUsed.map { .real($0.timeIntervalSince1970) } ?? .null,
                .int(sortKey),
                .int(config.isFavorite ? 1 : 0),
            ] + Self.extraColumns(config)
        )
    }

    // MARK: - 旧 JSON 数据导入（v0.3.x → v0.4.0 自动迁移）

    /// session 表为空且 dir 下存在旧 sessions.json 时导入，并把原文件改名归档
    nonisolated static func importLegacyJSON(db: SQLiteDatabase, dir: URL) {
        let legacy = dir.appendingPathComponent("sessions.json")
        guard let count = try? db.scalarInt("SELECT COUNT(*) FROM session"), count == 0,
              let data = try? Data(contentsOf: legacy) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let imported = try? decoder.decode([SessionConfig].self, from: data) else { return }
        for (offset, config) in imported.enumerated() {
            insertRow(db: db, config: config, sortKey: Int64(offset))
        }
        archiveLegacyFile(legacy, imported: imported.count, label: "会话")
    }
}

/// 归档已导入的旧 JSON 文件（不删除用户数据）
func archiveLegacyFile(_ url: URL, imported: Int, label: String) {
    let archived = url.appendingPathExtension("migrated-\(Int(Date().timeIntervalSince1970)).bak")
    try? FileManager.default.moveItem(at: url, to: archived)
    NSLog("XTerm: 已导入 \(imported) 条\(label)（JSON → SQLite），原文件归档为 \(archived.lastPathComponent)")
}

extension URL {
    /// ~/Library/Application Support/XTerm（不存在则创建）
    static var applicationSupportDir: URL {
#if DEBUG
        // 调试实例数据隔离（仅 DEBUG 构建生效）：TERMFLOW_DB_DIR 指定时用独立数据目录，
        // 避免裸二进制调试运行时读写用户真实库（曾发生过误用，退出快照会写入生产库）
        if let dir = ProcessInfo.processInfo.environment["TERMFLOW_DB_DIR"] {
            let url = URL(fileURLWithPath: dir, isDirectory: true)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
#endif
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("XTerm", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
