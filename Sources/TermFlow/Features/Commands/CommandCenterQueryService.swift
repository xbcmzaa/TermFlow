import Darwin
import Foundation

// MARK: - 统一命令中心 · 查询服务（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §4.3 / §4.4 / §4.5 / §4.6 / §4.7 / §4.8 / §4.9。
//
// 职责：组合多个 Adapter → 去重成静态索引 → 按查询条件过滤 + 排序 → 返回结果。
//
// **本阶段不接入任何消费者**：不改面板、不改补全、不改 AI、不改任何执行路径。
// 因此这里没有任何「执行」代码 —— 统一层只产出元数据与数据视图。

// MARK: - 查询服务

/// 统一查询服务实现
///
/// ## 缓存（架构 §4.6.1 第 1 类）
/// 统一层**自持**一份「按上下文签名分桶」的索引快照：
/// - Key = 上下文签名（**不含 `sessionID`**，同厂商多分屏天然复用）；
/// - 失效 = 来源数据变化（`invalidateCache()`）或上下文签名变化；
/// - 并发 = `NSLock` 保护的「单写多读 + 整份替换」，不暴露可变内部状态。
///
/// **不触碰**现有两类缓存（Shell 补全组装缓存 / 网络补全解析缓存），
/// 也不给任何 Repository 加缓存（Q-9 未决）。
final class CommandCenterQueryService: CommandQueryService, @unchecked Sendable {

    private let adapters: [any CommandSourceAdapter]

    private let lock = NSLock()
    /// 上下文签名 → 索引快照
    private var cache: [String: KnowledgeIndex] = [:]
    /// 缓存上限（防御性：上下文种类通常为个位数；超限时整体清空，不引入 LRU 复杂度）
    private let cacheLimit = 16
    /// 动态用户状态（收藏 / 最近使用）；**不触发索引重建**
    private var dynamicState: DynamicCommandState
    /// 实际写入缓存的索引构建次数（诊断 / 测试用：验证「翻转去重开关不重建索引」）
    private var buildCount = 0

    init(adapters: [any CommandSourceAdapter],
         dynamicState: DynamicCommandState = .empty) {
        self.adapters = adapters
        self.dynamicState = dynamicState
    }

    /// 用四类既有来源的默认快照构造（Shell / 网络知识库的解析由调用方按需提供）
    ///
    /// - Note: 网络知识库**必须**按当前厂商单独构造，不做「四厂商合并」的默认值 —— 那是懒加载红线。
    convenience init(snippets: [Snippet] = [],
                     presets: [PresetCommand] = PresetCommandLibrary.all,
                     disabledPresetIDs: Set<String> = [],
                     shellSpecs: [CommandSpec]? = nil,
                     network: (vendor: DeviceVendor, commands: [NetworkCommandNode])? = nil,
                     dynamicState: DynamicCommandState = .empty) {
        var adapters: [any CommandSourceAdapter] = [
            UserSnippetAdapter(snippets: snippets),
            PresetCommandAdapter(presets: presets, disabledPresetIDs: disabledPresetIDs),
        ]
        if let shellSpecs {
            adapters.append(ShellKnowledgeAdapter(specs: shellSpecs))
        }
        if let network {
            adapters.append(NetworkKnowledgeAdapter(vendor: network.vendor,
                                                    commands: network.commands))
        }
        self.init(adapters: adapters, dynamicState: dynamicState)
    }

    // MARK: 动态状态

    /// 更新动态用户状态（收藏 / 最近使用变化时调用；**不重建索引**）
    func updateDynamicState(_ state: DynamicCommandState) {
        lock.lock()
        dynamicState = state
        lock.unlock()
    }

    /// 当前动态状态（快照）
    func currentDynamicState() -> DynamicCommandState {
        lock.lock()
        defer { lock.unlock() }
        return dynamicState
    }

    // MARK: 缓存控制

    /// 失效全部索引快照（来源数据变化时调用）
    func invalidateCache() {
        lock.lock()
        cache.removeAll(keepingCapacity: true)
        // 目录索引同样来自这批 Adapter —— 来源数据变了它也过期
        catalogSnapshot = nil
        catalogCacheKey = nil
        lock.unlock()
    }

    /// 当前缓存的上下文签名数量（测试与诊断用）
    var cachedContextCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }

    /// 实际发生过的索引构建次数（测试与诊断用）
    ///
    /// 缓存命中、切换 `deduplicatesResults` / `preservesSourceOrder` **都不会**增加该计数。
    var indexBuildCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return buildCount
    }

    /// 目录索引缓存（**与上下文索引彼此独立**）
    ///
    /// 目录索引的来源是 `adapter.catalogEntries()`（不做会话上下文过滤），
    /// 与 `cache`（按上下文签名分桶）**不是同一份数据**，因此单独缓存。
    /// Key = 调用方给的「来源快照签名」—— 数据变了就该重建。
    private var catalogCacheKey: String?
    private var catalogSnapshot: KnowledgeIndex?
    /// 目录索引的构建次数（诊断 / 测试用）
    private var catalogBuildCount = 0

    /// 目录索引的构建次数（诊断 / 测试用）
    var catalogIndexBuildCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return catalogBuildCount
    }

    // MARK: 查询

    func query(_ query: CommandQuery, context: CommandCenterContext) -> [UnifiedCommand] {
        let state = currentDynamicState()
        return self.query(query, context: context, state: state)
    }

    /// 带显式动态状态的查询（消费者可传入自己那一份快照，避免与全局状态耦合）
    func query(_ query: CommandQuery,
               context: CommandCenterContext,
               state: DynamicCommandState) -> [UnifiedCommand] {
        let index = index(for: context)
        // 去重视图 / 原始视图：**同一次构建产出**，翻转开关不重建索引（ADR-019 约束 ①②）
        return Self.project(index.view(deduplicated: query.deduplicatesResults),
                            query: query,
                            state: state)
    }

    // MARK: 目录查询（B4）

    /// 目录查询（**不做会话上下文过滤**）
    ///
    /// 用于命令中心的「全量命令目录」：用户在**没有绑定任何会话**时浏览四类来源的全部命令。
    ///
    /// 与 `query(_:context:state:)` 的唯一差别是**数据来源**：
    /// - `query` → `index(for: context)` → `adapter.entries(context:)`（**会话过滤后**）
    /// - `catalog` → `catalogIndex(snapshotKey:)` → `adapter.catalogEntries()`（**未过滤**）
    ///
    /// **过滤 / 排序逻辑完全共用**（`Self.project`）—— 两者的结果集合语义一致，
    /// 只有「进入集合之前」的那一步不同。
    ///
    /// - Parameter snapshotKey: 来源快照签名（数据变了就换 key，触发重建）
    func catalog(_ query: CommandQuery,
                 snapshotKey: String,
                 state: DynamicCommandState) -> [UnifiedCommand] {
        let index = catalogIndex(snapshotKey: snapshotKey)
        return Self.project(index.view(deduplicated: query.deduplicatesResults),
                            query: query,
                            state: state)
    }

    /// 取（或构建）目录索引快照
    func catalogIndex(snapshotKey: String) -> KnowledgeIndex {
        lock.lock()
        if let cached = catalogSnapshot, catalogCacheKey == snapshotKey {
            lock.unlock()
            return cached
        }
        lock.unlock()

        // 构建在锁外进行（只读不可变快照，幂等）
        var entries: [UnifiedCommand] = []
        entries.reserveCapacity(512)
        for adapter in adapters {
            entries.append(contentsOf: adapter.catalogEntries())
        }
        let built = KnowledgeIndex.build(entries)

        lock.lock()
        if let existing = catalogSnapshot, catalogCacheKey == snapshotKey {
            lock.unlock()
            return existing
        }
        catalogSnapshot = built
        catalogCacheKey = snapshotKey
        catalogBuildCount += 1
        lock.unlock()
        return built
    }

    /// 失效目录索引（来源数据变化时调用）
    func invalidateCatalogCache() {
        lock.lock()
        catalogSnapshot = nil
        catalogCacheKey = nil
        lock.unlock()
    }

    // MARK: 共用投影层（过滤 + 排序）

    /// 从一个结果视图投影出最终结果（过滤 + 排序 + 截断）
    ///
    /// **B4 抽出**：会话查询与目录查询共用同一份投影逻辑 ——
    /// 两者的差别只在「进入集合前的数据来源」，**不在**「集合内怎么筛、怎么排」。
    /// 抽出来是为了杜绝「面板按一套规则排、目录按另一套规则排」的语义漂移。
    private static func project(_ view: KnowledgeIndex.View,
                                query: CommandQuery,
                                state: DynamicCommandState) -> [UnifiedCommand] {
        let rows = view.rows
        guard !rows.isEmpty else { return [] }

        // ── 过滤条件预先解析（循环内不重复判断组合）──
        let keyword = query.keyword.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let virtualCategories = query.categories.filter(\.isVirtual)
        let realCategories = query.categories.filter { !$0.isVirtual }
        // 来源级判定（B3-E / ADR-025）：折叠视图的 `id` 只是主导来源的 ID，
        // 收藏 / 最近命中必须遍历该命令的全部来源引用，否则「收藏被折叠来源」会消失。
        let favoritesOnly = query.favoritesOnly || virtualCategories.contains(.favorites)
        let recentOnly = query.recentOnly || virtualCategories.contains(.recent)

        // ── 关键词过滤（B3-G：先做最省的一步，且只在字节数组上跑）──
        //
        // 顺序很重要：关键词通常是**选择性最强**的条件。先按字节数组筛出候选下标，
        // 后续条件只对幸存者求值 —— 避免为 10 000 条全部做一次 `UnifiedCommand` 结构体拷贝
        // （它含十多个引用计数成员，一次拷贝就足够吃掉几十纳秒）。
        var indices: [Int]
        if keyword.isEmpty {
            indices = Array(rows.indices)
        } else {
            let needle = Array(keyword.utf8)
            indices = Self.matchIndices(haystackBytes: view.haystackBytes,
                                        offsets: view.haystackOffsets,
                                        needle: needle)
        }

        // ── 其余过滤（按下标，热路径零字典查找）──
        if !query.sourceKinds.isEmpty || !realCategories.isEmpty || favoritesOnly || recentOnly
            || !query.tags.isEmpty || query.platform != nil {
            var survivors: [Int] = []
            survivors.reserveCapacity(indices.count)
            for position in indices {
                let command = rows[position].command
                if !query.sourceKinds.isEmpty, !query.sourceKinds.contains(command.source) { continue }
                if !realCategories.isEmpty, !realCategories.contains(command.category) { continue }
                if favoritesOnly, !state.matchesFavorite(command) { continue }
                if recentOnly, state.recentRank(of: command) == nil { continue }
                if !query.tags.isEmpty, query.tags.isDisjoint(with: command.tags) { continue }
                if let platform = query.platform,
                   !Self.matches(platformScope: command.platformScope, platform: platform) { continue }
                survivors.append(position)
            }
            indices = survivors
        }

        // ── 排序（`preservesSourceOrder` = 面板语义：保持来源插入序，跳过排序）──
        let ordered: [UnifiedCommand]
        if query.preservesSourceOrder {
            ordered = indices.map { rows[$0].command }
        } else {
            ordered = Self.sortIndices(indices,
                                       rows: rows,
                                       keyword: keyword,
                                       state: state)
                .map { rows[$0].command }
        }

        if let limit = query.limit, limit >= 0, ordered.count > limit {
            return Array(ordered.prefix(limit))
        }
        return ordered
    }

    func byID(_ id: String, context: CommandCenterContext) -> UnifiedCommand? {
        let index = index(for: context)
        if let direct = index.command(id: id) { return direct }
        // 折叠来源的 ID：去重后统一命令的 `id` 取主导来源，
        // 被折叠来源的原始 ID 仍应可反查（否则调用方拿着 `preset:` ID 会查不到）。
        return index.all.first { command in
            command.sourceReferences.contains { reference in
                Self.unifiedID(for: reference) == id
            }
        }
    }

    // MARK: 索引

    /// 取（或构建）某上下文对应的索引快照
    func index(for context: CommandCenterContext) -> KnowledgeIndex {
        let key = Self.signature(of: context)

        lock.lock()
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        // 构建在锁外进行：构建只读 adapters 与不可变快照，不持有锁更安全；
        // 并发首次构建可能重复一次（幂等），随后仍以先写入者为准。
        var entries: [UnifiedCommand] = []
        entries.reserveCapacity(256)
        for adapter in adapters {
            entries.append(contentsOf: adapter.entries(context: context))
        }
        let built = KnowledgeIndex.build(entries)

        lock.lock()
        if let existing = cache[key] {
            lock.unlock()
            return existing
        }
        if cache.count >= cacheLimit {
            // 上下文种类异常增多时整体重置：宁可重建，也不无限增长
            cache.removeAll(keepingCapacity: true)
        }
        cache[key] = built
        buildCount += 1
        lock.unlock()
        return built
    }

    // MARK: 上下文签名

    /// 上下文签名：**影响 Adapter 过滤结果**的字段集合。
    ///
    /// **不含 `sessionID`** —— 同配置的多个分屏必须复用同一份索引（架构 §4.6.1）。
    static func signature(of context: CommandCenterContext) -> String {
        [
            context.sessionProtocol.rawValue,
            context.environment.rawValue,
            context.vendor.rawValue,
            context.shell.rawValue,
            context.platform ?? "",
            context.softwareVersion ?? "",
            context.isConnected ? "1" : "0",
            context.detectionSource.rawValue,
            context.currentCLIMode.rawValue,
            // B3-C：模式值相同但「是否已确认」不同 → 过滤结果不同（网络命令可见集合），
            // 两者必须分开缓存，否则未确认会话会复用已确认会话的索引。
            context.cliModeObserved ? "o" : "-",
            context.systemdAvailable ? "1" : "0",
        ].joined(separator: "|")
    }

    // MARK: 平台匹配

    /// 平台过滤：`platformScope` 为 nil 或environments 为 nil（不限）→ 命中
    private static func matches(platformScope: PlatformScope?, platform: TargetEnvironment) -> Bool {
        guard let environments = platformScope?.environments else { return true }
        return environments.contains(platform)
    }

    // MARK: 引用 ID

    /// 来源引用 → 它的统一 ID（用于 `byID` 反查被折叠来源）
    static func unifiedID(for reference: CommandSourceReference) -> String {
        switch reference.source {
        case .userSnippet:
            return CommandID.snippetPrefix + reference.originalID
        case .systemPreset:
            return CommandID.presetPrefix + reference.originalID
        case .shellKnowledge:
            return CommandID.shellKnowledgePrefix + reference.originalID
        case .vendorKnowledge:
            // originalID 为完整路径；厂商从该引用自己的厂商声明取（**逐来源保真**）
            let vendor = reference.vendorScope?.declaredVendors.first
            guard let vendor else { return CommandID.vendorKnowledgePrefix + reference.originalID }
            return CommandID.vendorKnowledge(vendor: vendor, path: reference.originalID)
        }
    }

    // MARK: 排序

    /// 排序快路径（B3-G）：对**下标**排序，不构造带 `String` 的键。
    ///
    /// 与参照实现 `sorted(_:keyword:state:rankingTexts:)` **逐字段同序**：
    /// ① 收藏 + 最近使用分组 ② 匹配质量 ③ 来源优先级 ④ 标题长度
    /// ⑤ 标题（**原始大小写**，与参照实现一致）⑥ 命令 ID（总序收尾）。
    ///
    /// 与参照实现的差别只在实现方式：
    /// - 键是 5 个 `Int`（元组式结构，无 ARC）；
    /// - 收藏 / 最近为空时走快路径，不做任何 `Set` / `Array` 查找；
    /// - 小写文本取自行数组，不再逐条查字典。
    ///
    /// 等价性由 `CommandIndexTests` 的「快路径 vs 参照实现」对照用例锁定。
    static func sortIndices(_ indices: [Int],
                            rows: [KnowledgeIndex.View.Row],
                            keyword: String,
                            state: DynamicCommandState) -> [Int] {
        struct Key {
            let group: Int
            let recentRank: Int
            let match: Int
            let sourcePriority: Int
            let titleLength: Int
            let row: Int
        }

        let stateIsEmpty = state.favorites.isEmpty && state.recents.isEmpty
        var keyed: [Key] = []
        keyed.reserveCapacity(indices.count)

        for rowIndex in indices {
            let row = rows[rowIndex]
            let command = row.command
            let group: Int
            let recentRank: Int
            if stateIsEmpty {
                group = 2
                recentRank = Int.max
            } else {
                let isFavorite = state.matchesFavorite(command)
                let rank = state.recentRank(of: command)
                group = isFavorite ? 0 : (rank != nil ? 1 : 2)
                recentRank = rank ?? Int.max
            }
            keyed.append(Key(group: group,
                             recentRank: recentRank,
                             match: matchRank(command,
                                              keyword: keyword,
                                              titleLower: row.titleLower,
                                              commandLower: row.commandLower),
                             sourcePriority: command.source.dedupPriority,
                             titleLength: command.title.count,
                             row: rowIndex))
        }

        keyed.sort { lhs, rhs in
            if lhs.group != rhs.group { return lhs.group < rhs.group }
            if lhs.recentRank != rhs.recentRank { return lhs.recentRank < rhs.recentRank }
            if lhs.match != rhs.match { return lhs.match < rhs.match }
            if lhs.sourcePriority != rhs.sourcePriority {
                return lhs.sourcePriority < rhs.sourcePriority
            }
            if lhs.titleLength != rhs.titleLength { return lhs.titleLength < rhs.titleLength }
            let leftTitle = rows[lhs.row].command.title
            let rightTitle = rows[rhs.row].command.title
            if leftTitle != rightTitle { return leftTitle < rightTitle }
            return rows[lhs.row].command.id < rows[rhs.row].command.id
        }
        return keyed.map(\.row)
    }

    /// 排序（架构 §4.8）：
    /// ① 收藏 + 最近使用命中优先
    /// ② 匹配质量：精确 > 前缀 > 模糊 > 关键词（权重取自 `MatchKind`，**不修改其本身**）
    /// ③ 来源优先级：用户自定义 > 系统预置 > 厂商知识库 > Shell 知识库
    /// ④ 名称短优先
    /// ⑤ 字典序
    /// ⑥ **ID 字典序（总序收尾）** —— ADR-019 约束 ④
    ///
    /// 为什么必须有 ⑥：去重关闭后，同一条命令的多来源条目（甚至两个同名同长度的 Snippet）
    /// 可以在 ①~⑤ **全部相等**，而 Swift `sorted(by:)` **不保证稳定** →
    /// 顺序不确定会破坏 TCR-1 的逐位比较。加上 `id` 后判定键成为全序，
    /// 对**原本已确定**的顺序零影响（只在全等并列组内生效）。
    ///
    /// - Parameter rankingTexts: 索引预计算的小写标题 / 命令（避免排序期逐条 `lowercased()` 分配）；
    ///   传空字典时退化为现算（仅测试与无索引场景使用）。
    static func sorted(_ commands: [UnifiedCommand],
                       keyword: String,
                       state: DynamicCommandState,
                       rankingTexts: [String: KnowledgeIndex.RankingText] = [:]) -> [UnifiedCommand] {
        struct Key {
            let group: Int
            let recentRank: Int
            let match: Int
            let sourcePriority: Int
            let titleLength: Int
            let title: String
            let id: String
        }

        let keyed = commands.map { command -> (Key, UnifiedCommand) in
            let isFavorite = state.matchesFavorite(command)
            let recentRank = state.recentRank(of: command)
            let group: Int
            if isFavorite {
                group = 0
            } else if recentRank != nil {
                group = 1
            } else {
                group = 2
            }
            let texts = rankingTexts[command.id]
            return (Key(group: group,
                        recentRank: recentRank ?? Int.max,
                        match: matchRank(command,
                                         keyword: keyword,
                                         titleLower: texts?.title,
                                         commandLower: texts?.command),
                        sourcePriority: command.source.dedupPriority,
                        titleLength: command.title.count,
                        title: command.title,
                        id: command.id),
                    command)
        }

        return keyed.sorted { lhs, rhs in
            if lhs.0.group != rhs.0.group { return lhs.0.group < rhs.0.group }
            if lhs.0.recentRank != rhs.0.recentRank { return lhs.0.recentRank < rhs.0.recentRank }
            if lhs.0.match != rhs.0.match { return lhs.0.match < rhs.0.match }
            if lhs.0.sourcePriority != rhs.0.sourcePriority {
                return lhs.0.sourcePriority < rhs.0.sourcePriority
            }
            if lhs.0.titleLength != rhs.0.titleLength {
                return lhs.0.titleLength < rhs.0.titleLength
            }
            if lhs.0.title != rhs.0.title { return lhs.0.title < rhs.0.title }
            return lhs.0.id < rhs.0.id
        }.map(\.1)
    }

    /// 匹配质量（**复用 `MatchKind` 的权重**，不修改 `CommandMatcher` 本身）
    ///
    /// 统一层的匹配是「子串包含」，因此只用到其中四档：
    /// exact(0) / prefix(1) / fuzzy(3) / keyword(5)。
    private static func matchRank(_ command: UnifiedCommand,
                                  keyword: String,
                                  titleLower: String?,
                                  commandLower: String?) -> Int {
        guard !keyword.isEmpty else { return MatchKind.exact.rawValue }
        let title = titleLower ?? command.title.lowercased()
        let content = commandLower ?? command.command.lowercased()
        if title == keyword { return MatchKind.exact.rawValue }
        if title.hasPrefix(keyword) { return MatchKind.prefix.rawValue }
        if content.hasPrefix(keyword) { return MatchKind.prefix.rawValue }
        if containsLowered(title, keyword) || containsLowered(content, keyword) {
            return MatchKind.fuzzy.rawValue
        }
        return MatchKind.keyword.rawValue
    }

    // MARK: 子串查找

    /// UTF-8 字节级子串查找（`memmem`）。
    ///
    /// **为什么不用 `String.contains(_:)`**：Foundation 的实现走
    /// `range(of:)` → CFString 的 ICU 路径，单次约 1 µs；
    /// 10 000 条规模的线性过滤会因此达到 ~10 ms，远超架构 §11.2 的目标。
    ///
    /// **语义等价**：UTF-8 是自同步编码，字节序列包含关系与字符序列包含关系一致
    /// （两者均已小写归一，故大小写语义不变）。
    /// 非连续存储时退回标准库实现，保证正确性不依赖优化是否生效。
    static func containsLowered(_ haystack: String, _ needle: String) -> Bool {
        guard !needle.isEmpty else { return true }
        if let fast = byteLevelContains(haystack, needle) { return fast }
        return haystack.contains(needle)
    }

    /// 在一段连续字节中逐条做子串匹配，返回命中的行下标（B3-G 热路径）
    ///
    /// 全程只有一个裸指针区间 + `memmem`：不构造 `String`、不 retain 任何元素。
    static func matchIndices(haystackBytes bytes: [UInt8],
                             offsets: [Int],
                             needle: [UInt8]) -> [Int] {
        guard !needle.isEmpty, offsets.count >= 2 else { return [] }
        var matched: [Int] = []
        matched.reserveCapacity(offsets.count / 4)
        bytes.withUnsafeBufferPointer { hay in
            needle.withUnsafeBufferPointer { pin in
                guard let hayBase = hay.baseAddress, let pinBase = pin.baseAddress else { return }
                for position in 0..<(offsets.count - 1) {
                    let start = offsets[position]
                    let length = offsets[position + 1] - start
                    if memmem(hayBase + start, length, pinBase, pin.count) != nil {
                        matched.append(position)
                    }
                }
            }
        }
        return matched
    }

    /// 字节级子串查找（B3-G 热路径专用；两侧均已小写归一）
    ///
    /// 与 `containsLowered(_:_:)` 逐字节等价 —— 后者是它的 `String` 包装。
    static func containsBytes(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty else { return true }
        guard haystack.count >= needle.count else { return false }
        return haystack.withUnsafeBufferPointer { hay in
            needle.withUnsafeBufferPointer { pin in
                guard let hayBase = hay.baseAddress, let pinBase = pin.baseAddress else { return false }
                return memmem(hayBase, hay.count, pinBase, pin.count) != nil
            }
        }
    }

    /// 返回 nil 表示当前字符串无法提供连续 UTF-8 存储（调用方退回标准库实现）
    private static func byteLevelContains(_ haystack: String, _ needle: String) -> Bool? {
        var result: Bool?
        _ = haystack.utf8.withContiguousStorageIfAvailable { hay -> Void in
            let inner = needle.utf8.withContiguousStorageIfAvailable { pin -> Bool in
                guard let hayBase = hay.baseAddress, let pinBase = pin.baseAddress else {
                    return false
                }
                return memmem(hayBase, hay.count, pinBase, pin.count) != nil
            }
            result = inner
        }
        return result
    }
}
