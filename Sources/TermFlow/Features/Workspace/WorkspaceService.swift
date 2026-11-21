import Foundation

/// 工作区快照（v0.7.0：终端标签含分屏 pane 数；分屏宽度比例不持久化，恢复为等分）
/// 持久化：SQLite workspace 表（快照整体序列化为一个值）
struct WorkspaceSnapshot: Codable {
    struct Tab: Codable {
        let configID: UUID
        let kind: String   // "terminal" | "files"
        /// 终端标签的分屏附加 pane 数（0-7 = SSHWorkspaceLayout.maxPanes-1，不含主会话；files 恒为 0；旧快照无此字段 → 0）
        let paneCount: Int

        init(configID: UUID, kind: String, paneCount: Int = 0) {
            self.configID = configID
            self.kind = kind
            self.paneCount = paneCount
        }

        /// 旧快照（无 paneCount 字段）兼容解码
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            configID = try c.decode(UUID.self, forKey: .configID)
            kind = try c.decode(String.self, forKey: .kind)
            paneCount = try c.decodeIfPresent(Int.self, forKey: .paneCount) ?? 0
        }

        private enum CodingKeys: String, CodingKey {
            case configID, kind, paneCount
        }
    }

    var tabs: [Tab]
    var activeConfigID: UUID?
}

@MainActor
enum WorkspaceService {

    /// 测试注入：非 nil 时读写该库（避免测试污染真实工作区）
    nonisolated(unsafe) static var overrideDatabase: SQLiteDatabase?

    nonisolated private static func database() throws -> SQLiteDatabase {
        if let overrideDatabase { return overrideDatabase }
        return try AppDatabase.shared()
    }

    nonisolated static func load() -> WorkspaceSnapshot? {
        guard let db = try? database(),
              let value = (try? db.query(
                  "SELECT value FROM workspace WHERE key = 'snapshot'",
                  map: { $0.text(0) }
              ))?.first,
              let data = value.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(WorkspaceSnapshot.self, from: data)
    }

    static func save(tabs: [OpenTab], activeConfigID: UUID?) {
        guard let db = try? database() else { return }
        let allTabs: [WorkspaceSnapshot.Tab] = tabs.map { tab in
                switch tab {
                case .terminal(let session):
                    return WorkspaceSnapshot.Tab(
                        configID: tab.configID,
                        kind: "terminal",
                        // TF-WORKSPACE-MULTISESSION Phase 6：v0.11.0 起网格上限 3 → 8 视图（1 主 + 7 附加），
                        // 持久化跟随真实 pane 数并与恢复侧 restore 上限对齐（旧版快照 ≤3 自然兼容）
                        paneCount: min(session.panes.count, SSHWorkspaceLayout.maxPanes - 1)
                    )
                case .files:
                    return WorkspaceSnapshot.Tab(configID: tab.configID, kind: "files")
                case .rdp:
                    // RDP Tab 不持久化（远程会话不自动重连——恢复语义与终端一致）
                    return WorkspaceSnapshot.Tab(configID: tab.configID, kind: "rdp")
                case .vnc:
                    return WorkspaceSnapshot.Tab(configID: tab.configID, kind: "vnc")
                case .telnet:
                    return WorkspaceSnapshot.Tab(configID: tab.configID, kind: "telnet")
                case .serial:
                    return WorkspaceSnapshot.Tab(configID: tab.configID, kind: "serial")
                }
        }
        // 远程/串口会话不落快照（不自动重连，恢复语义与 RDP 一致）
        let transientKinds: Set<String> = ["rdp", "vnc", "telnet", "serial"]
        let snapshot = WorkspaceSnapshot(
            tabs: allTabs.filter { !transientKinds.contains($0.kind) },
            activeConfigID: activeConfigID
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? db.run(
            "INSERT INTO workspace(key, value) VALUES('snapshot', ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [.text(String(decoding: data, as: UTF8.self))]
        )
    }

    // MARK: - 旧 JSON 数据导入

    /// workspace 表无快照且 dir 下存在旧 workspace.json 时导入，并把原文件改名归档
    nonisolated static func importLegacyJSON(db: SQLiteDatabase, dir: URL) {
        let legacy = dir.appendingPathComponent("workspace.json")
        guard let count = try? db.scalarInt("SELECT COUNT(*) FROM workspace WHERE key = 'snapshot'"), count == 0,
              let data = try? Data(contentsOf: legacy) else { return }
        guard let snapshot = try? JSONDecoder().decode(WorkspaceSnapshot.self, from: data) else { return }
        guard let encoded = try? JSONEncoder().encode(snapshot) else { return }
        try? db.run(
            "INSERT INTO workspace(key, value) VALUES('snapshot', ?) ON CONFLICT(key) DO NOTHING",
            [.text(String(decoding: encoded, as: UTF8.self))]
        )
        archiveLegacyFile(legacy, imported: snapshot.tabs.count, label: "工作区标签")
    }
}
