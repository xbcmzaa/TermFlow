import Foundation

// MARK: - 安全设置的只读服务器目录（Phase 9B/9C）
//
// 设置页不创建第二个 SessionStore，也不依赖主工作区状态：
// 直接从 session 表读取稳定的配置 ID、名称与分组，供策略作用范围与审计筛选使用。

struct AIServerRef: Identifiable, Equatable, Sendable {
    let id: UUID
    let name: String
    let host: String
    let username: String
    let group: String
    /// 稳定分组 ID（schema v19）；空表示未分组或迁移前数据
    let groupID: String

    var displayName: String {
        if !name.isEmpty { return name }
        return username.isEmpty ? host : "\(username)@\(host)"
    }
}

struct AIGroupRef: Identifiable, Equatable, Sendable, Hashable {
    /// 稳定 ID（策略作用范围绑定此值）
    let id: String
    let name: String
}

@MainActor
enum AISecurityDirectory {

    static func servers() -> [AIServerRef] {
        guard let db = try? AppDatabase.shared() else { return [] }
        let rows = (try? db.query(
            """
            SELECT id, name, host, username, groupName,
                   COALESCE(NULLIF(groupID, ''),
                            (SELECT id FROM server_group WHERE name = TRIM(session.groupName)), '')
            FROM session ORDER BY sortKey ASC, rowid ASC
            """
        ) { row in
            AIServerRef(id: UUID(uuidString: row.text(0)) ?? UUID(),
                        name: row.text(1),
                        host: row.text(2),
                        username: row.text(3),
                        group: row.text(4),
                        groupID: row.text(5))
        }) ?? []
        return rows.filter { $0.host != "" || !$0.name.isEmpty }
    }

    /// 现有分组（只返回仍有会话的分组；空分组会被回收）
    static func groups() -> [AIGroupRef] {
        guard let db = try? AppDatabase.shared() else { return [] }
        return (try? db.query(
            """
            SELECT id, name FROM server_group
            WHERE id IN (SELECT groupID FROM session WHERE groupID <> '')
            ORDER BY name ASC
            """
        ) { row in
            AIGroupRef(id: row.text(0), name: row.text(1))
        }) ?? []
    }

    static func groups(from servers: [AIServerRef]) -> [AIGroupRef] {
        var seen: [String: String] = [:]
        for server in servers where !server.groupID.isEmpty {
            seen[server.groupID] = server.group
        }
        return seen.map { AIGroupRef(id: $0.key, name: $0.value) }
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    static func displayName(for configID: UUID?, servers: [AIServerRef]) -> String {
        guard let configID else { return "—" }
        if let server = servers.first(where: { $0.id == configID }) {
            return server.displayName
        }
        // 服务器已删除：审计事件仍保留，如实显示短 ID，不伪造名称
        return "已删除的服务器（\(configID.uuidString.prefix(8))）"
    }

    static func group(for configID: UUID?, servers: [AIServerRef]) -> String {
        guard let configID else { return "" }
        return servers.first(where: { $0.id == configID })?.group ?? ""
    }

    static func groupID(for configID: UUID?, servers: [AIServerRef]) -> String {
        guard let configID else { return "" }
        return servers.first(where: { $0.id == configID })?.groupID ?? ""
    }
}
