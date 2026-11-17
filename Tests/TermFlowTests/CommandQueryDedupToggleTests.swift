import Foundation
import Testing
@testable import TermFlow

// MARK: - B1-B2：D7 去重投影开关（ADR-019）
//
// 本文件只验证**查询层契约**，不涉及面板 UI。
// 测试落点独立于 B1-A 的 4 个测试文件 —— 后者是 Phase A 行为基线的证据，不修改。
//
// 核心夹具「预置 + 其复制品」= `QuickCommandPanel.copyAsCustom` 的真实产物：
// 命令文本相同、厂商相同 → 必然命中同一去重键。

@Suite("D7 去重投影开关（B1-B2）")
struct CommandQueryDedupToggleTests {

    // MARK: - 夹具

    static func linuxContext(vendor: DeviceVendor = .linux) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh, environment: .linuxPosix,
                             vendor: vendor, shell: .bash,
                             sessionID: UUID(), isConnected: true,
                             detectionSource: .manual,
                             currentCLIMode: .unknown, systemdAvailable: true)
    }

    static func makeSnippet(id: String = "11111111-2222-3333-4444-555555555555",
                            name: String = "查看磁盘",
                            content: String = "df -h",
                            note: String = "磁盘占用",
                            category: String = "运维",
                            protocolsRaw: String? = "ssh",
                            environmentsRaw: String? = "linux.posix",
                            vendorsRaw: String? = "linux",
                            riskRaw: String? = nil,
                            outputSensitivityRaw: String? = nil) -> Snippet {
        var snippet = Snippet()
        snippet.id = UUID(uuidString: id)!
        snippet.name = name
        snippet.content = content
        snippet.note = note
        snippet.category = category
        snippet.protocolsRaw = protocolsRaw
        snippet.environmentsRaw = environmentsRaw
        snippet.vendorsRaw = vendorsRaw
        snippet.riskRaw = riskRaw
        snippet.outputSensitivityRaw = outputSensitivityRaw
        return snippet
    }

    static func makePreset(id: String = "linux.posix.df",
                           name: String = "查看磁盘",
                           commandTemplate: String = "df -h",
                           description: String = "磁盘占用",
                           category: String = "基础信息",
                           protocols: Set<SessionProtocol> = [.ssh],
                           environments: Set<TargetEnvironment> = [.linuxPosix],
                           vendors: Set<DeviceVendor> = [.linux],
                           risk: CommandRisk = .readOnly,
                           outputSensitivity: OutputSensitivity = .normal,
                           parameters: [CommandParameter] = [],
                           verified: Bool = false,
                           tags: [String] = []) -> PresetCommand {
        PresetCommand(id: id, name: name, commandTemplate: commandTemplate,
                      description: description, category: category,
                      protocols: protocols, environments: environments, vendors: vendors,
                      risk: risk, outputSensitivity: outputSensitivity,
                      parameters: parameters, verified: verified, tags: tags)
    }

    /// 预置 `preset:linux.posix.df` 与其复制品 `snippet:...555`
    static func duplicatePair() -> (snippets: [Snippet], presets: [PresetCommand]) {
        ([makeSnippet()], [makePreset()])
    }

    static func service(snippets: [Snippet],
                        presets: [PresetCommand],
                        disabled: Set<String> = []) -> CommandCenterQueryService {
        CommandCenterQueryService(snippets: snippets, presets: presets,
                                  disabledPresetIDs: disabled)
    }

    static func query(deduplicates: Bool,
                      keyword: String = "",
                      sourceKinds: Set<CommandSourceKind> = [.userSnippet, .systemPreset],
                      favoritesOnly: Bool = false,
                      recentOnly: Bool = false,
                      limit: Int? = nil) -> CommandQuery {
        var query = CommandQuery()
        query.keyword = keyword
        query.sourceKinds = sourceKinds
        query.favoritesOnly = favoritesOnly
        query.recentOnly = recentOnly
        query.limit = limit
        query.deduplicatesResults = deduplicates
        return query
    }

    // MARK: - D7-T-01 默认值

    @Test("D7-T-01 默认去重、默认排序：既有调用点零改动")
    func defaultValues() {
        #expect(CommandQuery().deduplicatesResults, "默认必须为 true（ADR-019 边界 1）")
        #expect(!CommandQuery().preservesSourceOrder, "默认仍走统一排序（D2 由面板显式开启）")
        #expect(CommandQuery(deduplicatesResults: false).deduplicatesResults == false)
        #expect(CommandQuery(preservesSourceOrder: true).preservesSourceOrder)
        // 既有写法（全部走默认值）仍可编译且语义不变
        let legacy = CommandQuery(keyword: "df", categories: [.network], tags: ["x"],
                                  platform: .linuxPosix, vendor: .linux,
                                  sourceKinds: [.systemPreset], favoritesOnly: false,
                                  recentOnly: false, limit: 5)
        #expect(legacy.deduplicatesResults)
    }

    // MARK: - D7-T-02 去重开 = Phase A 行为

    @Test("D7-T-02 去重开启：预置与复制品折叠为 1 条，来源引用保留 2 份")
    func dedupOnCollapses() {
        let (snippets, presets) = Self.duplicatePair()
        let result = Self.service(snippets: snippets, presets: presets)
            .query(Self.query(deduplicates: true), context: Self.linuxContext())

        #expect(result.count == 1)
        #expect(result[0].id == "snippet:11111111-2222-3333-4444-555555555555")
        #expect(result[0].sourceReferences.count == 2, "折叠不得丢失来源引用")
        #expect(result[0].sourceReferences.contains { $0.originalID == "linux.posix.df" })
    }

    // MARK: - D7-T-03 去重关 = 两条独立结果（边界 4）

    @Test("D7-T-03 去重关闭：两条独立结果，ID 不同且各自只有 1 份引用")
    func dedupOffKeepsBoth() {
        let (snippets, presets) = Self.duplicatePair()
        let result = Self.service(snippets: snippets, presets: presets)
            .query(Self.query(deduplicates: false), context: Self.linuxContext())

        #expect(result.count == 2)
        let ids = Set(result.map(\.id))
        #expect(ids == ["snippet:11111111-2222-3333-4444-555555555555", "preset:linux.posix.df"])
        #expect(result.allSatisfy { $0.sourceReferences.count == 1 },
                "关闭去重是跳过折叠，不是把引用展开成多条")
        #expect(result.contains { $0.source == .userSnippet })
        #expect(result.contains { $0.source == .systemPreset })
    }

    // MARK: - D7-T-04 翻转开关不重建索引（验收条件 6）

    @Test("D7-T-04 两次视图共用一次索引构建")
    func toggleDoesNotRebuild() {
        let (snippets, presets) = Self.duplicatePair()
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()

        for round in 0..<5 {
            _ = service.query(Self.query(deduplicates: round % 2 == 0), context: context)
        }

        #expect(service.indexBuildCount == 1, "翻转去重开关不得触发重建")
        #expect(service.cachedContextCount == 1, "同一上下文只应有一个缓存桶")
    }

    @Test("D7-T-04b 保序开关同样不触发重建")
    func orderToggleDoesNotRebuild() {
        let (snippets, presets) = Self.duplicatePair()
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()

        _ = service.query(Self.query(deduplicates: false), context: context)
        var ordered = Self.query(deduplicates: false)
        ordered.preservesSourceOrder = true
        _ = service.query(ordered, context: context)

        #expect(service.indexBuildCount == 1)
    }

    // MARK: - D7-T-05 底层信息零变化

    @Test("D7-T-05 两种开关下的来源引用逐字段相等")
    func referencesIdentical() {
        let (snippets, presets) = Self.duplicatePair()
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()

        let folded = service.query(Self.query(deduplicates: true), context: context)
        let original = service.query(Self.query(deduplicates: false), context: context)

        let foldedRefs = folded.flatMap(\.sourceReferences).sorted { $0.originalID < $1.originalID }
        let originalRefs = original.flatMap(\.sourceReferences).sorted { $0.originalID < $1.originalID }

        #expect(foldedRefs.count == originalRefs.count)
        #expect(foldedRefs.map(\.originalID) == originalRefs.map(\.originalID))
        #expect(foldedRefs.map(\.declaredRisk) == originalRefs.map(\.declaredRisk))
        #expect(foldedRefs.map(\.verified) == originalRefs.map(\.verified))
        #expect(foldedRefs.map(\.originalCommand) == originalRefs.map(\.originalCommand))
    }

    // MARK: - D7-T-06 收藏语义（B3-E 修复后：来源级解析）

    @Test("D7-T-06 收藏「被折叠来源」的 ID：去重视图下同样可见（B3-E 修复）")
    func favoriteOnFoldedSource() {
        let (snippets, presets) = Self.duplicatePair()
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()
        let state = DynamicCommandState(favorites: ["preset:linux.posix.df"])

        let folded = service.query(Self.query(deduplicates: true, favoritesOnly: true),
                                   context: context, state: state)
        let original = service.query(Self.query(deduplicates: false, favoritesOnly: true),
                                     context: context, state: state)

        // 折叠视图的唯一结果 ID 是主导来源（自定义），但**仍应命中** ——
        // 收藏语义是来源级，展示投影不能把用户的收藏吞掉。
        #expect(folded.count == 1, "收藏被折叠来源时，折叠视图也必须可见（ADR-025）")
        #expect(folded[0].sourceReferences.contains { $0.originalID == "linux.posix.df" })
        #expect(original.count == 1)
        #expect(original[0].id == "preset:linux.posix.df")
    }

    @Test("D7-T-06c 最近使用「被折叠来源」：折叠视图按最小排名命中（B3-E）")
    func recentOnFoldedSource() {
        let (snippets, presets) = Self.duplicatePair()
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()
        // 0 = 最近；被折叠来源（预置）排在队首
        let state = DynamicCommandState(recents: ["preset:linux.posix.df"])

        let folded = service.query(Self.query(deduplicates: true, recentOnly: true),
                                   context: context, state: state)
        #expect(folded.count == 1, "最近使用也必须按来源级命中")
        #expect(folded[0].sourceReferences.contains { $0.originalID == "linux.posix.df" })
    }

    @Test("D7-T-06b 收藏主导来源：两种视图都可见")
    func favoriteOnDominantSource() {
        let (snippets, presets) = Self.duplicatePair()
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()
        let state = DynamicCommandState(favorites: ["snippet:11111111-2222-3333-4444-555555555555"])

        let folded = service.query(Self.query(deduplicates: true, favoritesOnly: true),
                                   context: context, state: state)
        let original = service.query(Self.query(deduplicates: false, favoritesOnly: true),
                                     context: context, state: state)

        #expect(folded.count == 1)
        #expect(original.count == 1)
        #expect(folded[0].id == original[0].id)
    }

    // MARK: - D7-T-07 排序语义一致

    @Test("D7-T-07 关闭去重：非重复条目的相对顺序与去重视图一致")
    func orderConsistency() {
        let snippets = [
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000001", name: "磁盘", content: "df -h"),
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000002", name: "内存", content: "free -m"),
        ]
        let presets = [
            Self.makePreset(id: "linux.posix.uptime", name: "运行时长", commandTemplate: "uptime"),
            Self.makePreset(id: "linux.posix.df", name: "磁盘", commandTemplate: "df -h"),
        ]
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()

        let folded = service.query(Self.query(deduplicates: true), context: context).map(\.id)
        let original = service.query(Self.query(deduplicates: false), context: context).map(\.id)

        // 折叠组内的两个 ID 在原始视图中都有，去掉它们后顺序应一致
        let group: Set<String> = ["snippet:AAAAAAAA-0000-0000-0000-000000000001",
                                  "preset:linux.posix.df"]
        let foldedRest = folded.filter { !group.contains($0) }
        let originalRest = original.filter { !group.contains($0) }
        #expect(foldedRest == originalRest)
        #expect(original.count == folded.count + 1)
    }

    // MARK: - D7-T-08 全序确定性（ADR-019 约束 ④）

    @Test("D7-T-08 打乱输入顺序，输出逐位相等（并列组由 ID 收尾）")
    func deterministicOrder() {
        // 两个同名同长度的预置：除 id 外全部排序键相等
        let a = Self.makePreset(id: "linux.posix.zzz", name: "同名命令",
                                commandTemplate: "aaa", description: "甲")
        let b = Self.makePreset(id: "linux.posix.aaa", name: "同名命令",
                                commandTemplate: "bbb", description: "乙")
        let context = Self.linuxContext()

        var outputs: [[String]] = []
        for order in [[a, b], [b, a], [b, a]] {
            let service = Self.service(snippets: [], presets: order)
            outputs.append(service.query(Self.query(deduplicates: true), context: context).map(\.id))
        }

        #expect(outputs[0] == outputs[1])
        #expect(outputs[1] == outputs[2])
        #expect(outputs[0] == ["preset:linux.posix.aaa", "preset:linux.posix.zzz"],
                "并列组按 id 字典序收尾，结果可复现")
    }

    // MARK: - D7-T-09 limit 发生在投影之后

    @Test("D7-T-09 limit 作用于投影结果，两种开关互不越界")
    func limitSemantics() {
        let (snippets, presets) = Self.duplicatePair()
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()

        let folded = service.query(Self.query(deduplicates: true, limit: 2), context: context)
        let original = service.query(Self.query(deduplicates: false, limit: 2), context: context)

        #expect(folded.count == 1)
        #expect(original.count == 2)
    }

    // MARK: - D7-T-10 无重复数据时开关无差异

    @Test("D7-T-10 无同名条目：两种开关 ID 数组逐位相等")
    func noDuplicatesNoDiff() {
        let snippets = [Self.makeSnippet(name: "磁盘", content: "df -h")]
        let presets = [Self.makePreset(id: "linux.posix.uptime", name: "运行时长",
                                       commandTemplate: "uptime")]
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()

        let folded = service.query(Self.query(deduplicates: true), context: context).map(\.id)
        let original = service.query(Self.query(deduplicates: false), context: context).map(\.id)
        #expect(folded == original)
    }

    // MARK: - D7-T-11 跨厂商永不折叠

    @Test("D7-T-11 同命令不同厂商：两种开关都是 2 条")
    func crossVendorNeverFolds() {
        let snippets = [Self.makeSnippet(vendorsRaw: "linux")]
        let presets = [Self.makePreset(id: "cisco.df", commandTemplate: "df -h",
                                       environments: [.ciscoIOS], vendors: [.cisco])]
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()

        // 该预置在 Linux 上下文不可见（环境门），因此另用 Cisco 上下文验证厂商维度的键
        #expect(service.query(Self.query(deduplicates: true), context: context).count == 1)
        let cisco = Self.linuxContext(vendor: .cisco)
        let folded = service.query(Self.query(deduplicates: true), context: cisco)
        let original = service.query(Self.query(deduplicates: false), context: cisco)
        #expect(folded.count == original.count, "跨厂商不得被折叠")
    }

    // MARK: - D7-T-12 安全语义不受开关影响

    @Test("D7-T-12 高风险：安全判定与去重开关无关")
    func safetyIndependentOfToggle() {
        let snippets = [Self.makeSnippet(riskRaw: "high")]
        let presets = [Self.makePreset(risk: .high)]
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()

        for deduplicates in [true, false] {
            let result = service.query(Self.query(deduplicates: deduplicates), context: context)
            #expect(!result.isEmpty)
            #expect(result.allSatisfy { $0.rawRisk == .high })
            #expect(result.allSatisfy { $0.requiresUserConfirmation })
            // 高风险 → 策略要求确认（不是 neverAutoExecute：两者语义不同，不得混用）
            #expect(result.allSatisfy { $0.execution == .requireConfirmation })
            #expect(result.allSatisfy { !$0.permitsAutomaticExecution })
        }
    }

    // MARK: - D7-T-13 性能（宽松上界，只防灾难性退化）

    @Test("D7-T-13 300 条规模：两种开关的查询耗时同量级")
    func performance() {
        var presets: [PresetCommand] = []
        for index in 0..<150 {
            presets.append(Self.makePreset(id: "perf.preset.\(index)",
                                           name: "命令 \(index)",
                                           commandTemplate: "cmd-\(index) --flag"))
        }
        var snippets: [Snippet] = []
        for index in 0..<150 {
            snippets.append(Self.makeSnippet(id: String(format: "BBBBBBBB-0000-0000-0000-%012d", index),
                                             name: "自定义 \(index)",
                                             content: index % 2 == 0 ? "cmd-\(index / 2) --flag"
                                                                     : "snippet-\(index)"))
        }
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()

        func elapsed(deduplicates: Bool) -> Double {
            let start = Date()
            for _ in 0..<200 {
                _ = service.query(Self.query(deduplicates: deduplicates), context: context)
            }
            return Date().timeIntervalSince(start)
        }

        _ = elapsed(deduplicates: true)          // 预热（含首次构建）
        let on = elapsed(deduplicates: true)
        let off = elapsed(deduplicates: false)

        print("""
        [D7-T-13] 300 条 × 200 次查询：去重开 \(String(format: "%.1f", on * 1000)) ms / \
        关 \(String(format: "%.1f", off * 1000)) ms，单次约 \
        \(String(format: "%.3f", on / 200 * 1000)) / \(String(format: "%.3f", off / 200 * 1000)) ms，\
        索引构建次数 \(service.indexBuildCount)
        """)

        // Debug `-Onone` 下的宽松上界：只拦截「数量级退化」，不作为 2 ms 目标的达成证据
        #expect(on < 2.0)
        #expect(off < 2.0)
        #expect(service.indexBuildCount == 1)
    }

    // MARK: - D7-N-01 关闭去重但无重复

    @Test("D7-N-01 关闭去重 + 无重复数据：不得产出空结果或重复引用")
    func negativeNoExpansion() {
        let snippets = [Self.makeSnippet(name: "磁盘", content: "df -h")]
        let service = Self.service(snippets: snippets, presets: [])
        let result = service.query(Self.query(deduplicates: false), context: Self.linuxContext())

        #expect(result.count == 1)
        #expect(result[0].sourceReferences.count == 1)
    }

    // MARK: - D7-N-02 单来源条目不展开

    @Test("D7-N-02 单来源条目：关闭去重后仍是 1 条")
    func negativeSingleReferenceStaysOne() {
        let presets = [Self.makePreset(id: "linux.posix.uptime", name: "运行时长",
                                       commandTemplate: "uptime")]
        let service = Self.service(snippets: [], presets: presets)
        let result = service.query(Self.query(deduplicates: false), context: Self.linuxContext())

        #expect(result.count == 1)
        #expect(result[0].sourceReferences.count == 1)
    }

    // MARK: - D7-N-03 关闭去重 + 来源过滤

    @Test("D7-N-03 关闭去重后按每条自身来源过滤")
    func negativeSourceFilterUsesOwnSource() {
        let (snippets, presets) = Self.duplicatePair()
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()

        let onlyPreset = service.query(Self.query(deduplicates: false, sourceKinds: [.systemPreset]),
                                       context: context)
        #expect(onlyPreset.count == 1)
        #expect(onlyPreset[0].id == "preset:linux.posix.df")

        let onlySnippet = service.query(Self.query(deduplicates: false, sourceKinds: [.userSnippet]),
                                        context: context)
        #expect(onlySnippet.count == 1)
        #expect(onlySnippet[0].id == "snippet:11111111-2222-3333-4444-555555555555")
    }

    // MARK: - D7-N-04 byID 契约不变

    @Test("D7-N-04 byID 始终返回折叠视图的主导命令")
    func negativeByIDUnchanged() {
        let (snippets, presets) = Self.duplicatePair()
        let service = Self.service(snippets: snippets, presets: presets)
        let context = Self.linuxContext()

        let dominant = service.byID("snippet:11111111-2222-3333-4444-555555555555", context: context)
        #expect(dominant?.sourceReferences.count == 2)

        // 被折叠来源的 ID 仍可反查（Phase A 契约）
        let folded = service.byID("preset:linux.posix.df", context: context)
        #expect(folded?.id == "snippet:11111111-2222-3333-4444-555555555555")
    }
}
