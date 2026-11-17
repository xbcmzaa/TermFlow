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

    /// 风险等级（未标注 / 标注非法时为 nil）
    ///
    /// **展示与「尽力解析」用**：非法值会得到 `nil`（看起来像未标注）。
    /// 安全判定请用 `riskForExecution`（非法值从严），分类请用 `riskAssessment`。
    var risk: CommandRisk? { riskRaw.flatMap { CommandRisk(rawValue: $0) } }

    /// 风险字段判定（B3-F）：未标注 / 已声明 / **标注无效**三态
    ///
    /// 与 `risk` 的区别：`risk` 把「非法值」和「没标注」都压成 `nil`，
    /// 而两者的安全含义完全不同 —— 这里保留区分，供展示与执行侧使用。
    var riskAssessment: SnippetRiskAssessment { SnippetRiskPolicy.assess(riskRaw) }

    /// 执行侧应使用的风险值（B3-F）：非法标注 → `.high`（从严）
    var riskForExecution: CommandRisk? { SnippetRiskPolicy.riskForExecution(riskRaw) }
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

    /// 全局共享实例（B4）
    ///
    /// 为什么需要单例：命令中心是**独立窗口场景**，与主工作台不是同一个视图树，
    /// 靠参数注入拿不到同一个 Store。两个实例各自订阅同一张 SQLite 表，
    /// 一边新增、一边看不到 —— 用户会以为「保存了但列表没变」。
    /// 单例保证全进程只有一份内存态、一份通知源。
    ///
    /// **不改变存储**：`AppDatabase.shared()` 与既有写法完全一致（同一张 `snippet` 表）。
    /// 测试仍可用 `SnippetStore(database:)` 造独立的内存库实例。
    static let shared = SnippetStore()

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
        // B3-F（ADR-026）：风险字段写入白名单 —— 非法值不落库，并记录诊断。
        // 不改任何既有合法值的语义，也不修改历史数据（只在写入这一刻把关）。
        let risk = SnippetRiskPolicy.sanitizeForWrite(normalized.riskRaw)
        if let rejected = risk.rejected {
            // ⚠️ 回写保护：非法值**原样回写**时必须保留，不能清空。
            //
            // 编辑器的保存流程是「读出 Snippet → 改字段 → 整体 upsert」，`riskRaw`
            // 会原样带回。如果这里一律写成 `nil`，那么「打开编辑器 → 什么都不改 → 确定」
            // 就会把「标注无效（执行侧按 high 从严）」静默降级成「未标注（执行不弹确认）」
            // —— 一个只在保存动作上触发的安全回归（B3 验收发现的缺陷）。
            //
            // 判据：库里同一条目的当前值与本次非法值**完全相同** → 视为回写，保留原值；
            // 其余情况（新条目 / 值被改成另一个非法值）→ 拒绝写入并记录诊断。
            let stored = snippets.first(where: { $0.id == normalized.id })?.riskRaw
            if stored == rejected {
                normalized.riskRaw = rejected
                retainedRiskWrites.append(WriteIssue(snippetID: normalized.id,
                                                     rejectedRiskRaw: rejected))
            } else {
                normalized.riskRaw = nil
                writeIssues.append(WriteIssue(snippetID: normalized.id, rejectedRiskRaw: rejected))
            }
        } else {
            normalized.riskRaw = risk.value
        }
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

    /// 一次写入中被拒绝的字段（诊断 / 测试 / 将来的 UI 提示用；不持久化）
    struct WriteIssue: Equatable, Sendable {
        let snippetID: UUID
        /// 被拒绝的原始值（唯一保留它的地方 —— 库里不会存）
        let rejectedRiskRaw: String
    }

    /// 本次进程内发生的写入拒绝（只增不减；仅供诊断，不落库、不进 UserDefaults）
    private(set) var writeIssues: [WriteIssue] = []

    /// 被拒绝但**原样保留**的非法值写入（回写保护命中；只增不减，仅诊断用）
    ///
    /// 与 `writeIssues` 分开记：一个是「这次写入被丢弃了什么」，一个是
    /// 「这次写入本会被丢弃、但因为库里本来就是同一个值所以保留了」。
    private(set) var retainedRiskWrites: [WriteIssue] = []

    func delete(id: UUID) {
        snippets.removeAll { $0.id == id }
        try? db.run("DELETE FROM snippet WHERE id = ?", [.text(id.uuidString)])
    }

    /// 历史上带「非法风险标注」的命令 ID（只读诊断；**不迁移、不改写、不隐藏**）
    ///
    /// B3-F 要求「对历史非法值采用安全、可追踪的处理方式」：
    /// - 安全 = 执行侧按 `.high` 从严（`Snippet.riskForExecution`）；
    /// - 可追踪 = 这里列得出来（面板同时会把该条风险徽标显示为「标注无效」）。
    var snippetsWithInvalidRisk: [UUID] {
        snippets.filter { $0.riskAssessment.isInvalid }.map(\.id)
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
