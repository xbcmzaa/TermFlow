import Foundation

/// 命令（原“片段”）：常用命令快捷发送到当前终端
struct Snippet: Codable, Identifiable, Equatable, Hashable {
    var id: UUID = UUID()
    var name: String = ""
    /// 命令内容（发送时追加换行）
    var content: String = ""
    /// 备注（可空）
    var note: String = ""
    /// 分类（运维 / 部署 / 监控 / 网络）
    var category: String = Snippet.defaultCategory
    /// 是否显示在 SSH 终端底部的快捷命令栏
    var showInQuickBar: Bool = true
    // v0.31.0 命令中心增量字段（全部可空；旧数据无 → nil）
    /// 适用协议（逗号分隔 SessionProtocol rawValue；空 = 旧命令，仅 SSH 快捷栏展示）
    var protocolsRaw: String?
    /// 适用环境（逗号分隔 TargetEnvironment rawValue；空 = 不限环境）
    var environmentsRaw: String?
    /// 适用厂商（逗号分隔 DeviceVendor rawValue；空 = 不限厂商）
    var vendorsRaw: String?
    /// 风险标注（CommandRisk rawValue；空 = 未标注）
    var riskRaw: String?
    /// 输出敏感标注（OutputSensitivity rawValue；空 = 未标注）
    var outputSensitivityRaw: String?

    /// 风险等级（未标注时为 nil）
    var risk: CommandRisk? { riskRaw.flatMap { CommandRisk(rawValue: $0) } }
    /// 输出敏感性（未标注时为 nil）
    var outputSensitivity: OutputSensitivity? { outputSensitivityRaw.flatMap { OutputSensitivity(rawValue: $0) } }

    static let categories = ["运维", "部署", "监控", "网络"]
    static let defaultCategory = "运维"

    var isValid: Bool {
        !name.trimmingCharacters(in: .whitespaces).isEmpty
            && !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// 命令片段库：SQLite snippet 表读写
@MainActor
final class SnippetStore: ObservableObject {

    @Published private(set) var snippets: [Snippet] = []

    private let db: SQLiteDatabase
    private var nextSortKey: Int64 = 0

    init(database: SQLiteDatabase? = nil) {
        if let database {
            self.db = database
        } else if let shared = try? AppDatabase.shared() {
            self.db = shared
        } else if let memory = try? SQLiteDatabase(path: ":memory:") {
            self.db = memory
        } else {
            fatalError("SQLite 内存库无法初始化")
        }
        load()
    }

    // MARK: - CRUD

    @discardableResult
    func upsert(_ snippet: Snippet) -> Snippet {
        var normalized = snippet
        normalized.name = normalized.name.trimmingCharacters(in: .whitespaces)
        if let idx = snippets.firstIndex(where: { $0.id == snippet.id }) {
            snippets[idx] = normalized
            write(normalized, sortKey: sortKey(of: normalized.id))
        } else {
            snippets.append(normalized)
            write(normalized, sortKey: nextSortKey)
            nextSortKey += 1
        }
        return normalized
    }

    func delete(id: UUID) {
        snippets.removeAll { $0.id == id }
        try? db.run("DELETE FROM snippet WHERE id = ?", [.text(id.uuidString)])
    }

    // MARK: - SQLite 读写

    private func load() {
        snippets = (try? db.query(
            "SELECT id, name, content, note, sortKey, category, showInQuickBar, protocols, environments, vendors, risk, outputSensitivity FROM snippet ORDER BY sortKey",
            map: SnippetStore.rowToSnippet
        )) ?? []
        nextSortKey = ((try? db.scalarInt("SELECT COALESCE(MAX(sortKey), -1) + 1 FROM snippet")) ?? 0)
    }

    private func write(_ snippet: Snippet, sortKey: Int64) {
        try? db.run(
            """
            INSERT INTO snippet (id, name, content, note, sortKey, category, showInQuickBar,
                                  protocols, environments, vendors, risk, outputSensitivity)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, content = excluded.content, note = excluded.note,
                category = excluded.category, showInQuickBar = excluded.showInQuickBar,
                protocols = excluded.protocols, environments = excluded.environments,
                vendors = excluded.vendors, risk = excluded.risk,
                outputSensitivity = excluded.outputSensitivity
            """,
            [
                .text(snippet.id.uuidString),
                .text(snippet.name),
                .text(snippet.content),
                .text(snippet.note),
                .int(sortKey),
                .text(snippet.category),
                .int(snippet.showInQuickBar ? 1 : 0),
                .text(snippet.protocolsRaw ?? ""),
                .text(snippet.environmentsRaw ?? ""),
                .text(snippet.vendorsRaw ?? ""),
                .text(snippet.riskRaw ?? ""),
                .text(snippet.outputSensitivityRaw ?? ""),
            ]
        )
    }

    private func sortKey(of id: UUID) -> Int64 {
        let rows = (try? db.query(
            "SELECT sortKey FROM snippet WHERE id = ?",
            [.text(id.uuidString)],
            map: { $0.int(0) }
        )) ?? []
        return rows.first ?? nextSortKey
    }

    static func rowToSnippet(_ row: SQLRow) -> Snippet {
        var snippet = Snippet()
        snippet.id = UUID(uuidString: row.text(0)) ?? UUID()
        snippet.name = row.text(1)
        snippet.content = row.text(2)
        snippet.note = row.text(3)
        let category = row.text(5)
        snippet.category = category.isEmpty ? Snippet.defaultCategory : category
        snippet.showInQuickBar = row.int(6) != 0
        // v0.31.0 增量列：空字符串按 nil 处理（旧命令语义）
        snippet.protocolsRaw = Self.nilIfEmpty(row.text(7))
        snippet.environmentsRaw = Self.nilIfEmpty(row.text(8))
        snippet.vendorsRaw = Self.nilIfEmpty(row.text(9))
        snippet.riskRaw = Self.nilIfEmpty(row.text(10))
        snippet.outputSensitivityRaw = Self.nilIfEmpty(row.text(11))
        return snippet
    }

    private static func nilIfEmpty(_ value: String) -> String? {
        value.isEmpty ? nil : value
    }
}
