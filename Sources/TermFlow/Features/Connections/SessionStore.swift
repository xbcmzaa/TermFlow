import Foundation

/// 会话库：SQLite `session` 表读写（Phase 2 自 JSON 迁移；密码仍在钥匙串）
@MainActor
final class SessionStore: ObservableObject {
    @Published private(set) var sessions: [SessionConfig] = []

    private let db: SQLiteDatabase
    /// 底层数据库（供 AppState 让传输仓储与本次运行实例共用同一个库：
    /// 生产为共享库；测试注入临时库时，传输任务也只写临时库，不污染用户数据）
    var database: SQLiteDatabase { db }
    private var nextSortKey: Int64 = 0
    private var reloadObserver: NSObjectProtocol?

    /// 外部批量修改（如删除主题后替换服务器主题引用）时请求所有会话库重新加载
    static let reloadNotification = Notification.Name("termflow.sessions.reload")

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
        reloadObserver = NotificationCenter.default.addObserver(
            forName: Self.reloadNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.load() }
        }
    }

    // MARK: - CRUD

    func upsert(_ session: SessionConfig) {
        var updated = session
        let groupName = session.group.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.group = groupName
        updated.groupID = resolvedGroupID(for: groupName)
        if let idx = sessions.firstIndex(where: { $0.id == session.id }) {
            updated.lastUsed = sessions[idx].lastUsed
            sessions[idx] = updated
            write(updated, sortKey: sortKey(of: session.id))
        } else {
            sessions.append(updated)
            write(updated, sortKey: nextSortKey)
            nextSortKey += 1
        }
        pruneEmptyGroups()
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
        pruneEmptyGroups()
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

    /// 拖动排序：把 `id` 插到 `targetID` 之前（目标行所在分组即新分组），并持久化顺序。
    /// sortKey 是展示顺序的唯一依据；只重写目标分组内的 sortKey，不影响其他分组。
    @discardableResult
    func move(id: UUID, before targetID: UUID) -> Bool {
        guard id != targetID,
              let source = sessions.first(where: { $0.id == id }),
              let target = sessions.first(where: { $0.id == targetID }) else { return false }
        let targetGroup = target.group.trimmingCharacters(in: .whitespacesAndNewlines)
        if source.group.trimmingCharacters(in: .whitespacesAndNewlines) != targetGroup {
            try? db.run(
                "UPDATE session SET groupName = ?, groupID = ? WHERE id = ?",
                [.text(targetGroup),
                 .text(resolvedGroupID(for: targetGroup)),
                 .text(id.uuidString)]
            )
        }
        var order = sessions.filter {
            $0.group.trimmingCharacters(in: .whitespacesAndNewlines) == targetGroup && $0.id != id
        }.map(\.id)
        let insertIndex = order.firstIndex(of: targetID) ?? order.count
        order.insert(id, at: insertIndex)
        let base = nextSortKey
        for (offset, sessionID) in order.enumerated() {
            try? db.run(
                "UPDATE session SET sortKey = ? WHERE id = ?",
                [.int(base + Int64(offset)), .text(sessionID.uuidString)]
            )
        }
        nextSortKey = base + Int64(order.count)
        load()
        pruneEmptyGroups()
        return true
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

    /// 重命名分组：groupID 保持不变，策略继续作用于同一分组。
    /// 新名称与现有分组同名时拒绝重命名（避免把两个分组意外合并）。
    @discardableResult
    func renameGroup(_ oldName: String, to newName: String) -> Bool {
        let old = oldName.trimmingCharacters(in: .whitespacesAndNewlines)
        let new = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !old.isEmpty, !new.isEmpty, old != new else { return old == new && !old.isEmpty }
        if existsGroup(named: new) { return false }
        for idx in sessions.indices where sessions[idx].group == old {
            sessions[idx].group = new
        }
        try? db.run(
            "UPDATE session SET groupName = ? WHERE groupName = ?",
            [.text(new), .text(old)]
        )
        try? db.run(
            "UPDATE server_group SET name = ?, updatedAt = ? WHERE name = ?",
            [.text(new), .real(Date().timeIntervalSince1970), .text(old)]
        )
        return true
    }

    /// 分组名列表（去重、稳定排序；空分组不计入）
    var groups: [String] {
        Array(Set(sessions.map(\.group))).filter { !$0.isEmpty }.sorted { $0.localizedCompare($1) == .orderedAscending }
    }

    // MARK: - 分组稳定身份（v0.28.123 / schema v19）

    private func existsGroup(named name: String) -> Bool {
        let rows = (try? db.query(
            "SELECT 1 FROM server_group WHERE name = ? LIMIT 1",
            [.text(name)],
            map: { $0.int(0) }
        )) ?? []
        return !rows.isEmpty
    }

    /// 取得（必要时创建）分组的稳定 ID。空名称返回空串。
    private func resolvedGroupID(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if let existing = (try? db.query(
            "SELECT id FROM server_group WHERE name = ? LIMIT 1",
            [.text(trimmed)],
            map: { $0.text(0) }
        ))?.first, !existing.isEmpty {
            return existing
        }
        let id = UUID().uuidString.lowercased()
        let now = Date().timeIntervalSince1970
        try? db.run(
            "INSERT OR IGNORE INTO server_group(id, name, createdAt, updatedAt) VALUES(?, ?, ?, ?)",
            [.text(id), .text(trimmed), .real(now), .real(now)]
        )
        // INSERT OR IGNORE 可能因并发/重名被忽略，重新读取真实 ID
        return (try? db.query(
            "SELECT id FROM server_group WHERE name = ? LIMIT 1",
            [.text(trimmed)],
            map: { $0.text(0) }
        ))?.first ?? id
    }

    /// 分组没有任何会话后删除其身份；之后同名重建会得到新的 groupID，
    /// 旧策略不会误套用到新分组。
    private func pruneEmptyGroups() {
        try? db.run(
            "DELETE FROM server_group WHERE id NOT IN (SELECT groupID FROM session WHERE groupID <> '')",
            []
        )
    }

    // MARK: - SQLite 读写

    private func load() {
        sessions = (try? db.query(
            """
            SELECT id, name, host, port, username, auth, keyPath, groupName, lastUsed, sortKey, isFavorite,
                   jumpSessionID, themeID, forwardsJSON, note, loginCommand, connectTimeoutSeconds,
                   proto, protoSettingsJSON, cpuCores, memTotalBytes, hostSpecAt, osName, groupID,
                   identityID, proxyMode, proxyProfileID, rdpCredentialID
            FROM session ORDER BY sortKey
            """,
            map: SessionStore.rowToConfig
        )) ?? []
        nextSortKey = ((try? db.scalarInt("SELECT COALESCE(MAX(sortKey), -1) + 1 FROM session")) ?? 0)
    }

    /// 主机规格缓存回写（v0.28.2：监控采集到 CPU/内存后回写，表格在未连接时也能展示；
    /// v0.28.5：同步回写 osName——表格名称列 OS 图标数据源；
    /// v0.31.1：initSystem（PID 1 实测，如 "systemd"）与 loginShell（$SHELL 实测）
    /// 回写命令中心识别字段——仅在用户未手动指定时填充（探测补全，不覆盖手动值））
    func updateHostSpec(id: UUID, cpuCores: Int?, memTotalBytes: UInt64?, osName: String?,
                        initSystem: String? = nil, loginShell: String? = nil) {
        guard cpuCores != nil || memTotalBytes != nil || osName != nil
                || initSystem != nil || loginShell != nil else { return }
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        // 与库中一致且新鲜（5 分钟内）则不重复写——采集每轮都会调
        if sessions[idx].cpuCores == cpuCores, sessions[idx].memTotalBytes == memTotalBytes,
           sessions[idx].osName == osName,
           let at = sessions[idx].hostSpecAt, Date().timeIntervalSince(at) < 300 { return }
        sessions[idx].cpuCores = cpuCores
        sessions[idx].memTotalBytes = memTotalBytes
        sessions[idx].osName = osName ?? sessions[idx].osName
        sessions[idx].hostSpecAt = Date()
        if sessions[idx].protoSettings.commandInit == nil, let initSystem, !initSystem.isEmpty {
            sessions[idx].protoSettings.commandInit = initSystem
        }
        if sessions[idx].protoSettings.commandShell == nil, let loginShell,
           ShellType(rawValue: loginShell) != nil {
            sessions[idx].protoSettings.commandShell = loginShell
        }
        try? db.run(
            "UPDATE session SET cpuCores = ?, memTotalBytes = ?, hostSpecAt = ?, osName = COALESCE(?, osName), protoSettingsJSON = ? WHERE id = ?",
            [cpuCores.map { SQLValue.int(Int64($0)) } ?? .null,
             memTotalBytes.map { SQLValue.real(Double($0)) } ?? .null,
             .real(Date().timeIntervalSince1970),
             osName.map { SQLValue.text($0) } ?? .null,
             .text(Self.encodeProtoSettings(sessions[idx].protoSettings)),
             .text(id.uuidString)]
        )
    }

    private func write(_ config: SessionConfig, sortKey: Int64) {
        try? db.run(
            """
            INSERT INTO session (id, name, host, port, username, auth, keyPath, groupName, groupID, lastUsed, sortKey, isFavorite,
                                 jumpSessionID, themeID, forwardsJSON, note, loginCommand, connectTimeoutSeconds,
                                 proto, protoSettingsJSON, cpuCores, memTotalBytes, hostSpecAt, osName,
                                 identityID, proxyMode, proxyProfileID, rdpCredentialID)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, host = excluded.host, port = excluded.port,
                username = excluded.username, auth = excluded.auth, keyPath = excluded.keyPath,
                groupName = excluded.groupName, groupID = excluded.groupID,
                lastUsed = excluded.lastUsed,
                isFavorite = excluded.isFavorite,
                jumpSessionID = excluded.jumpSessionID, themeID = excluded.themeID,
                forwardsJSON = excluded.forwardsJSON, note = excluded.note,
                loginCommand = excluded.loginCommand,
                connectTimeoutSeconds = excluded.connectTimeoutSeconds,
                proto = excluded.proto, protoSettingsJSON = excluded.protoSettingsJSON,
                cpuCores = excluded.cpuCores, memTotalBytes = excluded.memTotalBytes,
                hostSpecAt = excluded.hostSpecAt, osName = excluded.osName,
                identityID = excluded.identityID, proxyMode = excluded.proxyMode,
                proxyProfileID = excluded.proxyProfileID, rdpCredentialID = excluded.rdpCredentialID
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
                .text(config.groupID),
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
        // 从未使用过的会话 lastUsed 为 NULL/0：不能解析成 1970-01-01，
        // 否则界面相对时间会显示「56 年前」。未使用 = 不显示相对时间。
        let lastUsedRaw = row.double(8)
        config.lastUsed = lastUsedRaw > 0 ? Date(timeIntervalSince1970: lastUsedRaw) : nil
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
        // v0.28.123：稳定分组 ID（schema v19）
        config.groupID = row.text(23)
        // TF-OPS-01（schema v26）：资源引用；列可空，旧库/旧 JSON 回落 nil / direct。
        config.identityID = UUID(uuidString: row.text(24))
        config.proxyMode = ProxyMode(rawValue: row.text(25)) ?? .direct
        config.proxyProfileID = UUID(uuidString: row.text(26))
        config.rdpCredentialID = UUID(uuidString: row.text(27))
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
            // TF-OPS-01（schema v26）：资源引用与代理模式
            config.identityID.map { SQLValue.text($0.uuidString) } ?? .null,
            .text(config.proxyMode.rawValue),
            config.proxyProfileID.map { SQLValue.text($0.uuidString) } ?? .null,
            config.rdpCredentialID.map { SQLValue.text($0.uuidString) } ?? .null,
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
                                 proto, protoSettingsJSON, cpuCores, memTotalBytes, hostSpecAt, osName,
                                 identityID, proxyMode, proxyProfileID, rdpCredentialID)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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
    NSLog("TermFlow: 已导入 \(imported) 条\(label)（JSON → SQLite），原文件归档为 \(archived.lastPathComponent)")
}

extension URL {
    /// ~/Library/Application Support/TermFlow（不存在则创建）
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
        let dir = base.appendingPathComponent("TermFlow", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
}
