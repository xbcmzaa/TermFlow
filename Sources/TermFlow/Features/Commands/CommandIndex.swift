import Foundation

// MARK: - 统一命令中心 · 静态知识索引与动态状态（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §4.5 / §4.7 / §4.9（ADR-015）。
//
// 职责分离（1.1 的核心调整）：
//   - `KnowledgeIndex`：**静态**不可变快照（命令内容 + 分桶），构建后只读、原子替换；
//   - `DynamicCommandState`：**动态**用户状态（收藏 / 最近使用），由既有
//     `QuickCommandStateStore` 持有，**不进索引**、**不触发重建**。
//
// Phase A 不接入任何消费者：本文件不读写 UserDefaults、不触碰 SQLite。

// MARK: - 动态状态

/// 动态用户状态快照（只读值；真实数据仍由既有 `QuickCommandStateStore` 管理）
///
/// **不迁移数据、不改存储**：`QuickCommandStateStore` 的 UserDefaults key
/// （`termflow.quickcmd.state.v1`）与写入时机完全不变。
struct DynamicCommandState: Sendable, Equatable {
    /// 收藏的命令 ID（完整 ID，含 `snippet:` / `preset:` 等前缀）
    let favorites: Set<String>
    /// 最近使用（**已按时间倒序**，与 `QuickCommandStateStore.recentIDs()` 同序）
    let recents: [String]

    init(favorites: Set<String> = [], recents: [String] = []) {
        self.favorites = favorites
        self.recents = recents
    }

    static let empty = DynamicCommandState()

    func isFavorite(_ id: String) -> Bool { favorites.contains(id) }

    /// 最近使用排名（0 = 最近；nil = 不在最近列表）
    func recentRank(of id: String) -> Int? {
        recents.firstIndex(of: id)
    }

    // MARK: 来源级解析（B3-E / ADR-025）

    /// 收藏命中判定：**命令 ID 或任一来源引用的统一 ID**。
    ///
    /// 语义：收藏的是「一条具体命令来源」，不是「某次查询的投影」。
    /// 去重视图里 `command.id` 只是主导来源的 ID —— 若用户收藏的是被折叠来源
    /// （例如预置与 Shell 知识库同名，主导来源是预置），旧实现会判定为「未收藏」，
    /// 表现为收藏后该条从「收藏」分类里消失。
    ///
    /// 单来源命令走快路径（`hasMultipleSources == false`），不构造任何额外数组。
    func matchesFavorite(_ command: UnifiedCommand) -> Bool {
        if favorites.isEmpty { return false }
        if favorites.contains(command.id) { return true }
        guard command.hasMultipleSources else { return false }
        return command.sourceReferences.contains { reference in
            favorites.contains(CommandCenterQueryService.unifiedID(for: reference))
        }
    }

    /// 最近使用排名（来源级）：取**所有命中来源中的最小排名**（0 = 最近）。
    ///
    /// 为什么取最小：用户刚用过「同一命令的某个来源」，这条命令就应该被排到最近；
    /// 取最大会把刚用过的命令压到后面，与「最近」直觉相反。
    func recentRank(of command: UnifiedCommand) -> Int? {
        var best = recentRank(of: command.id)
        guard command.hasMultipleSources else { return best }
        for reference in command.sourceReferences {
            let id = CommandCenterQueryService.unifiedID(for: reference)
            if let rank = recentRank(of: id) {
                best = min(best ?? Int.max, rank)
            }
        }
        return best
    }
}

// MARK: - 静态索引

/// 静态知识索引（不可变快照；构建后只读，原子替换）
///
/// **同一份快照同时持有两份视图**（ADR-019 约束 ①）：
/// - `deduplicated`：跨来源去重后的结果（Phase A 的 `all` 即此视图）；
/// - `original`：各 Adapter 的原始条目（未折叠），供 `deduplicatesResults == false` 使用。
///
/// 两份视图在**同一次** `build` 中产出、共用同一个上下文签名缓存条目 ——
/// 因此翻转去重开关**不会**触发索引重建（Phase B 验收条件 6）。
struct KnowledgeIndex: Sendable {

    /// 一种结果视图（折叠 / 原始）。
    ///
    /// **B3-G（ADR-027）结构变更**：原先是「`commands` 数组 + 三张按 ID 的字典」
    /// （`searchHaystacks` / `rankingTexts` + `commandsByID`），每条命令的小写文本
    /// 存两遍、且查询期每条都要做一次 `String` 哈希查找。
    /// 现改为**平行行数组**：每行自带「命令 + 搜索小写文本 + 排序小写文本」，
    /// 查询按**下标**过滤与排序，热路径上零哈希、零字典查找。
    ///
    /// `commandsByID` 保留 —— `byID` 需要 O(1) 精确反查（含被折叠来源）。
    /// 两份视图各一份，语义不变（ADR-019 约束 ②）。
    struct View: Sendable {
        /// 一行 = 一条命令 + 它的预计算文本
        struct Row: Sendable {
            let command: UnifiedCommand
            /// `title.lowercased()`（匹配质量 + 排序用）
            let titleLower: String
            /// `command.lowercased()`（匹配质量用）
            let commandLower: String
        }

        let rows: [Row]
        /// 全部搜索文本拼成的**一段连续 UTF-8 字节**
        ///
        /// 为什么不是 `[String]` 或 `[[UInt8]]`：关键词过滤是 10 000 条规模下
        /// 唯一「每条都要跑」的操作。`String.utf8` 视图有构造开销；
        /// `[[UInt8]]` 的每次下标访问都会 retain 内层数组（实测每条约 40 ns，占过滤一半）。
        /// 拼成一段连续存储后，过滤期只有一个裸指针 + `memmem`，零 retain。
        let haystackBytes: [UInt8]
        /// 每条命令在 `haystackBytes` 中的起止（长度 = `rows.count + 1`）
        let haystackOffsets: [Int]
        let commandsByID: [String: UnifiedCommand]

        static let empty = View(rows: [], haystackBytes: [], haystackOffsets: [0], commandsByID: [:])

        /// 结果命令（按插入序）。计算属性：查询热路径**不用**它（用下标），
        /// 仅兼容既有调用点（测试 / 调试）。
        var commands: [UnifiedCommand] { rows.map(\.command) }

        func command(id: String) -> UnifiedCommand? { commandsByID[id] }
    }

    /// 排序期需要的小写文本（`sorted(_:keyword:state:rankingTexts:)` 的入参类型）
    ///
    /// B3-G 起索引内部不再按 ID 存这张表；该类型仅供**参照实现** `sorted` 使用
    /// （小规模调用与测试），与索引快路径等价性由对照测试锁定。
    struct RankingText: Sendable, Hashable {
        let title: String
        let command: String
    }

    /// 折叠视图（已去重）
    let deduplicated: View
    /// 原始视图（未去重，保持 Adapter 输出顺序）
    let original: View

    /// 名称 / 别名 / 标签 的小写 token → 命令 ID 倒排（**基于折叠视图**；查询期不使用）
    let tokenBuckets: [String: Set<String>]
    /// 分类 → 命令 ID（**基于折叠视图**；查询期不使用）
    let categoryBuckets: [UnifiedCommandCategory: Set<String>]
    /// 来源 → 命令 ID（**基于折叠视图**；查询期不使用）
    let sourceBuckets: [CommandSourceKind: Set<String>]

    // ── Phase A 兼容访问器（一律指向折叠视图，既有调用点零改动）──
    var all: [UnifiedCommand] { deduplicated.commands }
    var commandsByID: [String: UnifiedCommand] { deduplicated.commandsByID }

    static let empty = KnowledgeIndex(deduplicated: .empty,
                                      original: .empty,
                                      tokenBuckets: [:],
                                      categoryBuckets: [:],
                                      sourceBuckets: [:])

    /// 取指定视图（`true` = 折叠视图）
    func view(deduplicated flag: Bool) -> View { flag ? deduplicated : original }

    /// 构建索引（**同时产出折叠视图与原始视图**，一次构建）。
    ///
    /// - Parameter commands: 各 Adapter 产出的原始条目（可含重复命令）
    static func build(_ commands: [UnifiedCommand]) -> KnowledgeIndex {
        let foldedCommands = CommandDeduplication.deduplicate(commands)

        var tokenBuckets: [String: Set<String>] = [:]
        var categoryBuckets: [UnifiedCommandCategory: Set<String>] = [:]
        var sourceBuckets: [CommandSourceKind: Set<String>] = [:]

        for command in foldedCommands {
            categoryBuckets[command.category, default: []].insert(command.id)
            sourceBuckets[command.source, default: []].insert(command.id)
            for token in Self.tokens(of: command) {
                tokenBuckets[token, default: []].insert(command.id)
            }
        }

        return KnowledgeIndex(deduplicated: makeView(foldedCommands),
                              original: makeView(commands),
                              tokenBuckets: tokenBuckets,
                              categoryBuckets: categoryBuckets,
                              sourceBuckets: sourceBuckets)
    }

    /// 为一批命令构建视图（行数组 + ID 表）
    ///
    /// 小写化只做一次（原实现同样一次，但结果分存两处；现在随行存放）。
    private static func makeView(_ commands: [UnifiedCommand]) -> View {
        var rows: [View.Row] = []
        var byID: [String: UnifiedCommand] = [:]
        rows.reserveCapacity(commands.count)
        byID.reserveCapacity(commands.count)

        var bytes: [UInt8] = []
        var offsets: [Int] = [0]
        bytes.reserveCapacity(commands.count * 48)
        offsets.reserveCapacity(commands.count + 1)

        for command in commands {
            // 防御：同 ID 重复时保留首次（原始视图正常不会出现；折叠视图 ID 唯一）
            if byID[command.id] == nil { byID[command.id] = command }
            rows.append(View.Row(command: command,
                                 titleLower: command.title.lowercased(),
                                 commandLower: command.command.lowercased()))
            bytes.append(contentsOf: command.searchableText.lowercased().utf8)
            offsets.append(bytes.count)
        }

        return View(rows: rows,
                    haystackBytes: bytes,
                    haystackOffsets: offsets,
                    commandsByID: byID)
    }

    /// 取一条命令（nil = 不在索引内）。**始终查折叠视图**（ADR-019 约束 ③）
    func command(id: String) -> UnifiedCommand? { deduplicated.commandsByID[id] }

    /// token 分词：标题分词 + 标签全文（小写）。
    ///
    /// **只用于倒排分桶**，不参与「关键词是否命中」的判定
    /// （命中判定沿用与面板一致的子串语义，见 `CommandCenterQueryService`）。
    private static func tokens(of command: UnifiedCommand) -> Set<String> {
        var tokens: Set<String> = []
        let separators = CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters)
            .union(.symbols)
        for word in command.title.lowercased().components(separatedBy: separators)
        where !word.isEmpty {
            tokens.insert(word)
        }
        for tag in command.tags {
            let lowered = tag.lowercased()
            if !lowered.isEmpty { tokens.insert(lowered) }
        }
        return tokens
    }
}

// MARK: - 去重

/// 去重：把「同一命令的多个来源」折叠为一条，**但保留全部来源信息**。
///
/// ## 去重键
/// `normalize(command) + vendor`
///
/// ## normalize 规则（**保守，绝不跨厂商归一**）
/// - 折叠连续空白 → 单空格
/// - 去除首尾空白
/// - **不做**命令族归一（`show` ≠ `display`）
/// - **不做**叶名归一（`display lldp neighbor` ≠ `display lldp neighbor-information`）
/// - **不做**大小写归一（Linux 下 `LS` 与 `ls` 不是同一条命令；宁可少合并）
///
/// ## 保留优先级
/// 用户自定义 > 系统预置 > 厂商知识库 > Shell 知识库
enum CommandDeduplication {

    /// 去重并合并来源引用。
    ///
    /// - 主导来源 = 优先级最高者；其 `id` 成为统一命令的 `id`（收藏 / 最近使用因此仍命中）
    /// - 组内**所有**来源各自生成一条 `CommandSourceReference`，全部保留（主导来源在首位）
    /// - `parameters` / `safety` / `execution` / `verification` / 来源专属属性取主导来源的，
    ///   其余来源的对应信息保存在其引用内（§4.7 步骤 ⑤⑥）
    ///
    /// 输出顺序 = 各命令首次出现的顺序（稳定，便于测试与排序复现）。
    static func deduplicate(_ commands: [UnifiedCommand]) -> [UnifiedCommand] {
        guard commands.count > 1 else { return commands }

        var order: [String] = []
        var groups: [String: [UnifiedCommand]] = [:]

        for command in commands {
            let key = deduplicationKey(for: command)
            if groups[key] == nil {
                order.append(key)
                groups[key] = [command]
            } else {
                groups[key]?.append(command)
            }
        }

        guard order.count != commands.count else { return commands }

        return order.compactMap { key in
            guard let group = groups[key] else { return nil }
            guard let dominant = dominantCommand(in: group) else { return nil }
            guard group.count > 1 else { return dominant }
            return merge(group, dominant: dominant)
        }
    }

    /// 组内主导来源：优先级数值最小者；同优先级取**首次出现**（稳定）
    private static func dominantCommand(in group: [UnifiedCommand]) -> UnifiedCommand? {
        var best: UnifiedCommand?
        for command in group {
            guard let current = best else {
                best = command
                continue
            }
            if command.source.dedupPriority < current.source.dedupPriority {
                best = command
            }
        }
        return best
    }

    /// 去重键（供单测与追溯使用）
    static func deduplicationKey(for command: UnifiedCommand) -> String {
        "\(normalize(command.command))|\(vendorComponent(of: command))"
    }

    /// 命令文本归一：折叠空白 + 去首尾空白（**不改大小写、不做命令族归一**）
    static func normalize(_ command: String) -> String {
        command.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // MARK: 内部

    /// 去重键的厂商分量：按声明厂商排序拼接（空 = 无厂商维度 / 不限厂商）
    ///
    /// 用**排序后全量拼接**而非「取第一个」：
    /// 多厂商声明（现状无）不会与单厂商声明误合并，跨厂商**永不**合并。
    private static func vendorComponent(of command: UnifiedCommand) -> String {
        let vendors = command.vendorScope?.declaredVendors ?? []
        return vendors.map(\.rawValue).sorted().joined(separator: ",")
    }

    /// 合并一组同键命令（`group` 已按输入顺序，`dominant` 为其中优先级最高者）
    private static func merge(_ group: [UnifiedCommand],
                              dominant: UnifiedCommand) -> UnifiedCommand {
        var references = dominant.sourceReferences
        var seen = Set(references.map(\.identity))

        for command in group where command.id != dominant.id {
            for reference in command.sourceReferences where seen.insert(reference.identity).inserted {
                references.append(reference)
            }
        }

        return UnifiedCommand(
            id: dominant.id,
            source: dominant.source,
            sourceReferences: references,
            kind: dominant.kind,
            title: dominant.title,
            command: dominant.command,
            summary: dominant.summary,
            category: dominant.category,
            tags: dominant.tags,
            platformScope: dominant.platformScope,
            vendorScope: dominant.vendorScope,
            parameters: dominant.parameters,
            safety: dominant.safety,
            availability: dominant.availability,
            execution: dominant.execution,
            verification: dominant.verification,
            provenance: dominant.provenance,
            requiresRemoteValidation: dominant.requiresRemoteValidation,
            presetAttributes: dominant.presetAttributes,
            shellAttributes: dominant.shellAttributes,
            networkAttributes: dominant.networkAttributes
        )
    }
}
