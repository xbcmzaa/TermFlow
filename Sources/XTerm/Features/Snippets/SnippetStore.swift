import Foundation

/// 命令片段：常用命令快捷发送到当前终端
struct Snippet: Codable, Identifiable, Equatable, Hashable {
    var id: UUID = UUID()
    var name: String = ""
    /// 命令内容（发送时追加换行）
    var content: String = ""
    /// 备注（可空）
    var note: String = ""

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
            "SELECT id, name, content, note, sortKey FROM snippet ORDER BY sortKey",
            map: SnippetStore.rowToSnippet
        )) ?? []
        nextSortKey = ((try? db.scalarInt("SELECT COALESCE(MAX(sortKey), -1) + 1 FROM snippet")) ?? 0)
    }

    private func write(_ snippet: Snippet, sortKey: Int64) {
        try? db.run(
            """
            INSERT INTO snippet (id, name, content, note, sortKey)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, content = excluded.content, note = excluded.note
            """,
            [
                .text(snippet.id.uuidString),
                .text(snippet.name),
                .text(snippet.content),
                .text(snippet.note),
                .int(sortKey),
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
        return snippet
    }
}
