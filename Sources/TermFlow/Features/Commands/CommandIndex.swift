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
}

// MARK: - 静态索引

/// 静态知识索引（不可变快照；构建后只读，原子替换）
///
/// `all` 中的命令**已去重**（同一条命令的多个来源折叠为一条，全部来源引用保留）。
struct KnowledgeIndex: Sendable {

    /// 全部命令（已去重）
    let all: [UnifiedCommand]
    /// 名称 / 别名 / 标签 的小写 token → 命令 ID 倒排
    let tokenBuckets: [String: Set<String>]
    /// 分类 → 命令 ID
    let categoryBuckets: [UnifiedCommandCategory: Set<String>]
    /// 来源 → 命令 ID
    let sourceBuckets: [CommandSourceKind: Set<String>]

    // ── 实现附加字段（不改变上表语义，只为查询期避免重复计算）──
    /// ID → 命令（`byID` 查询用；O(1)）
    let commandsByID: [String: UnifiedCommand]
    /// ID → 预计算的小写搜索文本（构建期算一次，查询期不再拼串）
    let searchHaystacks: [String: String]
    /// ID → 预计算的小写标题 / 命令文本（排序期计算匹配质量用，避免逐次 `lowercased()` 分配）
    let rankingTexts: [String: RankingText]

    /// 排序期需要的小写文本（构建期算一次）
    struct RankingText: Sendable, Hashable {
        let title: String
        let command: String
    }

    static let empty = KnowledgeIndex(all: [],
                                      tokenBuckets: [:],
                                      categoryBuckets: [:],
                                      sourceBuckets: [:],
                                      commandsByID: [:],
                                      searchHaystacks: [:],
                                      rankingTexts: [:])

    /// 构建索引（**含去重**）。
    ///
    /// - Parameter commands: 各 Adapter 产出的原始条目（可含重复命令）
    /// - Returns: 去重后的不可变索引快照
    static func build(_ commands: [UnifiedCommand]) -> KnowledgeIndex {
        let deduplicated = CommandDeduplication.deduplicate(commands)

        var tokenBuckets: [String: Set<String>] = [:]
        var categoryBuckets: [UnifiedCommandCategory: Set<String>] = [:]
        var sourceBuckets: [CommandSourceKind: Set<String>] = [:]
        var byID: [String: UnifiedCommand] = [:]
        var haystacks: [String: String] = [:]
        var ranking: [String: RankingText] = [:]
        haystacks.reserveCapacity(deduplicated.count)
        byID.reserveCapacity(deduplicated.count)
        ranking.reserveCapacity(deduplicated.count)

        for command in deduplicated {
            byID[command.id] = command
            haystacks[command.id] = command.searchableText.lowercased()
            ranking[command.id] = RankingText(title: command.title.lowercased(),
                                              command: command.command.lowercased())

            categoryBuckets[command.category, default: []].insert(command.id)
            sourceBuckets[command.source, default: []].insert(command.id)
            for token in Self.tokens(of: command) {
                tokenBuckets[token, default: []].insert(command.id)
            }
        }

        return KnowledgeIndex(all: deduplicated,
                              tokenBuckets: tokenBuckets,
                              categoryBuckets: categoryBuckets,
                              sourceBuckets: sourceBuckets,
                              commandsByID: byID,
                              searchHaystacks: haystacks,
                              rankingTexts: ranking)
    }

    /// 取一条命令（nil = 不在索引内）
    func command(id: String) -> UnifiedCommand? { commandsByID[id] }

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
