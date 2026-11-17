import Foundation
import Testing
@testable import TermFlow

// MARK: - Phase A 索引 / 去重 / 查询 / 排序测试
//
// 覆盖迁移计划 Phase A「测试要求」：
//   - 去重：预置与知识库同名命令合并；不同厂商同名**不**合并；来源引用不丢失
//   - 索引：分桶正确；`byID` 可反查被折叠来源
//   - 查询：来源 / 分类 / 标签 / 关键词 / 收藏 / 最近使用 / 上限
//   - 排序：收藏 > 最近 > 匹配质量 > 来源优先级 > 名称短 > 字典序
//   - 规模：100 / 1 000 / 10 000 条的构建与查询耗时

@Suite("统一命令索引、去重与查询")
struct CommandIndexTests {

    // MARK: 上下文与命令构造

    static func linuxContext() -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh, environment: .linuxPosix,
                             vendor: .linux, shell: .bash, sessionID: UUID(),
                             isConnected: true, detectionSource: .manual,
                             systemdAvailable: true)
    }

    static func ciscoContext(cliMode: CLIMode = .privilegedView) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh, environment: .ciscoIOS,
                             vendor: .cisco, sessionID: UUID(), isConnected: true,
                             detectionSource: .manual, currentCLIMode: cliMode)
    }

    /// 构造一条最小可用命令（用于去重 / 索引 / 排序的单变量测试）
    func makeCommand(id: String,
                     source: CommandSourceKind,
                     title: String,
                     command: String,
                     category: UnifiedCommandCategory = .network,
                     tags: [String] = [],
                     vendors: Set<DeviceVendor> = [],
                     risk: CommandRisk = .readOnly) -> UnifiedCommand {
        let safety = CommandSafety(risk: risk, outputSensitivity: .normal)
        let execution = CommandExecutionPolicy.derived(from: risk)
        let vendorScope: VendorScope
        switch source {
        case .userSnippet: vendorScope = .userDeclared(vendors)
        case .systemPreset: vendorScope = .strict(vendors)
        case .vendorKnowledge: vendorScope = .singleVendor(vendors.first ?? .unknown)
        case .shellKnowledge: vendorScope = .notApplicable
        }
        let reference = CommandSourceReference(source: source,
                                               originalID: CommandID.localID(of: id),
                                               originalCommand: command,
                                               rawCategory: "network",
                                               parameters: [],
                                               safety: safety,
                                               declaredRisk: safety.risk,
                                               execution: execution,
                                               verified: false,
                                               versionConstraint: nil,
                                               vendorScope: vendorScope,
                                               presetAttributes: nil,
                                               shellAttributes: nil,
                                               networkAttributes: nil)
        return UnifiedCommand(id: id, source: source, sourceReferences: [reference],
                              kind: .readOnlyQuery, title: title, command: command,
                              summary: nil, category: category, tags: tags,
                              vendorScope: vendorScope, safety: safety,
                              execution: execution)
    }

    // MARK: 去重

    @Test("同名同厂商：预置与厂商知识库合并为一条，主导来源为预置")
    func dedupPresetAndVendorKnowledge() {
        let preset = makeCommand(id: "preset:cisco.show-version", source: .systemPreset,
                                 title: "查看版本", command: "show version", vendors: [.cisco])
        let vendor = makeCommand(id: "knowledge:vendor:cisco:show version", source: .vendorKnowledge,
                                 title: "show version", command: "show version", vendors: [.cisco])

        let merged = CommandDeduplication.deduplicate([preset, vendor])
        #expect(merged.count == 1)
        guard let command = merged.first else { return }
        #expect(command.id == "preset:cisco.show-version", "主导来源 ID 成为统一 ID")
        #expect(command.source == .systemPreset)
        #expect(command.sourceReferences.count == 2)
        #expect(command.hasMultipleSources)
        #expect(Set(command.sourceReferences.map(\.source)) == [.systemPreset, .vendorKnowledge])
        #expect(command.sourceReferences.first?.source == .systemPreset,
                "主导来源引用应在首位")
    }

    @Test("不同厂商同名命令不合并（绝不跨厂商归一）")
    func dedupNeverMergesAcrossVendors() {
        let cisco = makeCommand(id: "knowledge:vendor:cisco:show version", source: .vendorKnowledge,
                                title: "show version", command: "show version", vendors: [.cisco])
        let huawei = makeCommand(id: "knowledge:vendor:huawei:display version",
                                 source: .vendorKnowledge, title: "display version",
                                 command: "display version", vendors: [.huawei])
        #expect(CommandDeduplication.deduplicate([cisco, huawei]).count == 2)

        // 同一文本、不同厂商 → 也不合并
        let huaweiSameText = makeCommand(id: "knowledge:vendor:huawei:show version",
                                         source: .vendorKnowledge, title: "show version",
                                         command: "show version", vendors: [.huawei])
        #expect(CommandDeduplication.deduplicate([cisco, huaweiSameText]).count == 2)
    }

    @Test("去重键只折叠空白，不做命令族与叶名归一")
    func dedupConservativeNormalization() {
        #expect(CommandDeduplication.normalize("  show   version  ") == "show version")

        let show = makeCommand(id: "knowledge:vendor:cisco:show", source: .vendorKnowledge,
                               title: "show", command: "show", vendors: [.cisco])
        let display = makeCommand(id: "knowledge:vendor:cisco:display", source: .vendorKnowledge,
                                  title: "display", command: "display", vendors: [.cisco])
        #expect(CommandDeduplication.deduplicate([show, display]).count == 2, "show ≠ display")

        let neighbor = makeCommand(id: "knowledge:vendor:cisco:n1", source: .vendorKnowledge,
                                   title: "n1", command: "display lldp neighbor", vendors: [.cisco])
        let neighborInfo = makeCommand(id: "knowledge:vendor:cisco:n2", source: .vendorKnowledge,
                                       title: "n2", command: "display lldp neighbor-information",
                                       vendors: [.cisco])
        #expect(CommandDeduplication.deduplicate([neighbor, neighborInfo]).count == 2,
                "display lldp neighbor ≠ display lldp neighbor-information")
    }

    @Test("空白差异仍可合并（折叠连续空白 + 去首尾）")
    func dedupWhitespaceOnly() {
        let a = makeCommand(id: "preset:x", source: .systemPreset, title: "x",
                            command: "show  version", vendors: [.cisco])
        let b = makeCommand(id: "knowledge:vendor:cisco:show version", source: .vendorKnowledge,
                            title: "show version", command: " show version ", vendors: [.cisco])
        #expect(CommandDeduplication.deduplicate([a, b]).count == 1)
    }

    @Test("用户自定义优先级最高：折叠后 id 为 snippet 且预置引用保留")
    func dedupUserSnippetDominates() {
        let snippetID = CommandID.snippet(UUID())
        let snippet = makeCommand(id: snippetID, source: .userSnippet, title: "我的版本命令",
                                  command: "show version", category: .custom, vendors: [.cisco])
        let preset = makeCommand(id: "preset:cisco.show-version", source: .systemPreset,
                                 title: "查看版本", command: "show version", vendors: [.cisco])

        let merged = CommandDeduplication.deduplicate([preset, snippet])
        #expect(merged.count == 1)
        #expect(merged.first?.id == snippetID)
        #expect(merged.first?.source == .userSnippet)
        #expect(merged.first?.sourceReferences.count == 2)
    }

    @Test("不同来源但厂商声明不同时不合并（避免把限厂商命令并到不限厂商条目）")
    func dedupDifferentVendorDeclarations() {
        let snippet = makeCommand(id: "snippet:a", source: .userSnippet, title: "show version",
                                  command: "show version", vendors: [])
        let preset = makeCommand(id: "preset:b", source: .systemPreset, title: "查看版本",
                                 command: "show version", vendors: [.cisco])
        #expect(CommandDeduplication.deduplicate([snippet, preset]).count == 2)
    }

    // MARK: 索引

    @Test("索引分桶：token / 分类 / 来源均正确")
    func indexBuckets() {
        let commands = [
            makeCommand(id: "knowledge:shell:df", source: .shellKnowledge, title: "df",
                        command: "df -h", category: .diskFiles, tags: ["磁盘"]),
            makeCommand(id: "preset:linux.uptime", source: .systemPreset, title: "运行时长",
                        command: "uptime", category: .systemInfo, vendors: [.linux]),
        ]
        let index = KnowledgeIndex.build(commands)

        #expect(index.all.count == 2)
        #expect(index.sourceBuckets[.shellKnowledge] == ["knowledge:shell:df"])
        #expect(index.sourceBuckets[.systemPreset] == ["preset:linux.uptime"])
        #expect(index.categoryBuckets[.diskFiles] == ["knowledge:shell:df"])
        #expect(index.categoryBuckets[.systemInfo] == ["preset:linux.uptime"])
        #expect(index.tokenBuckets["df"] == ["knowledge:shell:df"])
        #expect(index.tokenBuckets["磁盘"] == ["knowledge:shell:df"])
        #expect(index.command(id: "knowledge:shell:df")?.title == "df")
        #expect(index.command(id: "不存在") == nil)
    }

    @Test("空来源不阻塞：索引为空而非崩溃")
    func emptyIndex() {
        let index = KnowledgeIndex.build([])
        #expect(index.all.isEmpty)
        #expect(index.tokenBuckets.isEmpty)
        #expect(index.commandsByID.isEmpty)
        #expect(KnowledgeIndex.empty.all.isEmpty)
    }

    // MARK: 查询

    @Test("按来源过滤")
    func queryBySource() {
        let service = CommandCenterQueryService(adapters: [
            UserSnippetAdapter(snippets: []),
            PresetCommandAdapter(),
            ShellKnowledgeAdapter(specs: CommandSpecRepository.loadBuiltins()),
        ])
        var query = CommandQuery()
        query.sourceKinds = [.shellKnowledge]
        let results = service.query(query, context: Self.linuxContext())
        #expect(!results.isEmpty)
        #expect(results.allSatisfy { $0.source == .shellKnowledge })

        query.sourceKinds = [.systemPreset]
        #expect(service.query(query, context: Self.linuxContext())
            .allSatisfy { $0.source == .systemPreset })
    }

    @Test("按分类过滤；虚拟分类视为开关")
    func queryByCategory() {
        let service = CommandCenterQueryService(adapters: [
            ShellKnowledgeAdapter(specs: CommandSpecRepository.loadBuiltins()),
        ])
        // Shell 知识库的 5 类分类映射后落在 systemInfo / network / services / docker
        var query = CommandQuery(categories: [.systemInfo])
        let systemInfo = service.query(query, context: Self.linuxContext())
        #expect(!systemInfo.isEmpty)
        #expect(systemInfo.allSatisfy { $0.category == .systemInfo })

        // .all 视为不过滤
        query.categories = [.all]
        let all = service.query(query, context: Self.linuxContext())
        #expect(all.count > systemInfo.count)
    }

    @Test("关键词：命中标题 / 命令 / 标签，且不区分大小写")
    func queryKeyword() {
        let service = CommandCenterQueryService(adapters: [
            ShellKnowledgeAdapter(specs: CommandSpecRepository.loadBuiltins()),
        ])
        let results = service.query(CommandQuery(keyword: "FREE"), context: Self.linuxContext())
        #expect(results.contains { $0.title == "free" })

        // 标签（别名 / 关键词）也可命中
        let specs = CommandSpecRepository.loadBuiltins()
        if let withAlias = specs.first(where: { !$0.aliases.isEmpty }) {
            let alias = withAlias.aliases[0]
            let byAlias = service.query(CommandQuery(keyword: alias), context: Self.linuxContext())
            #expect(byAlias.contains { $0.title == withAlias.name })
        }
    }

    @Test("关键词排序：精确 > 前缀 > 模糊")
    func queryMatchOrdering() {
        let commands = [
            makeCommand(id: "a", source: .shellKnowledge, title: "xxls", command: "xxls"),
            makeCommand(id: "b", source: .shellKnowledge, title: "ls", command: "ls"),
            makeCommand(id: "c", source: .shellKnowledge, title: "lsblk", command: "lsblk"),
        ]
        let sorted = CommandCenterQueryService.sorted(commands, keyword: "ls",
                                                      state: .empty)
        #expect(sorted.map(\.title) == ["ls", "lsblk", "xxls"])
    }

    @Test("收藏优先，其次最近使用（按最近顺序），其余按匹配")
    func querySortingWithDynamicState() {
        let commands = [
            makeCommand(id: "a", source: .shellKnowledge, title: "aaa", command: "aaa"),
            makeCommand(id: "b", source: .shellKnowledge, title: "bbb", command: "bbb"),
            makeCommand(id: "c", source: .shellKnowledge, title: "ccc", command: "ccc"),
        ]
        let state = DynamicCommandState(favorites: ["c"], recents: ["b", "a"])
        let sorted = CommandCenterQueryService.sorted(commands, keyword: "", state: state)
        #expect(sorted.map(\.id) == ["c", "b", "a"])
    }

    @Test("仅收藏 / 仅最近使用过滤")
    func queryFavoritesAndRecents() {
        let specs = CommandSpecRepository.loadBuiltins()
        let shell = ShellKnowledgeAdapter(specs: specs)
        let id = CommandID.shellKnowledge(specs[0].name)
        let state = DynamicCommandState(favorites: [id], recents: [id])
        let service = CommandCenterQueryService(adapters: [shell], dynamicState: state)

        let favorites = service.query(CommandQuery(favoritesOnly: true), context: Self.linuxContext())
        #expect(favorites.map(\.id) == [id])

        let recents = service.query(CommandQuery(recentOnly: true), context: Self.linuxContext())
        #expect(recents.map(\.id) == [id])

        // 通过分类传入虚拟分类等价于开关
        let viaCategory = service.query(CommandQuery(categories: [.favorites]),
                                        context: Self.linuxContext())
        #expect(viaCategory.map(\.id) == [id])
    }

    @Test("结果上限生效")
    func queryLimit() {
        let service = CommandCenterQueryService(adapters: [
            ShellKnowledgeAdapter(specs: CommandSpecRepository.loadBuiltins()),
        ])
        let limited = service.query(CommandQuery(limit: 5), context: Self.linuxContext())
        #expect(limited.count == 5)
        #expect(service.query(CommandQuery(limit: 0), context: Self.linuxContext()).isEmpty)
    }

    @Test("标签过滤：交集非空即命中")
    func queryTags() {
        let commands = [
            makeCommand(id: "a", source: .shellKnowledge, title: "a", command: "a", tags: ["内核"]),
            makeCommand(id: "b", source: .shellKnowledge, title: "b", command: "b", tags: ["网络"]),
        ]
        let service = CommandCenterQueryService(adapters: [StubAdapter(commands: commands)])
        let results = service.query(CommandQuery(tags: ["内核"]), context: Self.linuxContext())
        #expect(results.map(\.id) == ["a"])
    }

    @Test("平台过滤仅作用于 platformScope，nil 不限")
    func queryPlatform() {
        let scoped = makeCommand(id: "a", source: .systemPreset, title: "a", command: "a",
                                 vendors: [.linux])
        // 追加平台范围
        let withScope = UnifiedCommand(id: scoped.id, source: scoped.source,
                                       sourceReferences: scoped.sourceReferences,
                                       kind: scoped.kind, title: scoped.title,
                                       command: scoped.command, category: scoped.category,
                                       platformScope: PlatformScope(protocols: nil,
                                                                    environments: [.linuxPosix]),
                                       vendorScope: scoped.vendorScope,
                                       safety: scoped.safety, execution: scoped.execution)
        let service = CommandCenterQueryService(adapters: [StubAdapter(commands: [withScope])])

        #expect(service.query(CommandQuery(platform: .linuxPosix), context: Self.linuxContext()).count == 1)
        #expect(service.query(CommandQuery(platform: .ciscoIOS), context: Self.linuxContext()).isEmpty)
        #expect(service.query(CommandQuery(platform: nil), context: Self.linuxContext()).count == 1)
    }

    @Test("byID 可反查被折叠来源的原始 ID")
    func byIDResolvesFoldedSource() {
        let snippet = makeCommand(id: "snippet:x", source: .userSnippet, title: "t1",
                                  command: "show version", vendors: [.cisco])
        let preset = makeCommand(id: CommandID.preset("cisco.show-version"), source: .systemPreset,
                                 title: "t2", command: "show version", vendors: [.cisco])
        let service = CommandCenterQueryService(adapters: [StubAdapter(commands: [snippet, preset])])

        #expect(service.byID("snippet:x", context: Self.ciscoContext())?.id == "snippet:x")
        // 预置被折叠，仍应能按自己的 ID 查到同一份统一命令
        let viaPreset = service.byID(CommandID.preset("cisco.show-version"),
                                     context: Self.ciscoContext())
        #expect(viaPreset?.id == "snippet:x")
        #expect(service.byID("不存在", context: Self.ciscoContext()) == nil)
    }

    // MARK: 缓存

    @Test("同一上下文只构建一次索引；sessionID 不同仍复用")
    func indexCacheReuse() {
        let service = CommandCenterQueryService(adapters: [
            ShellKnowledgeAdapter(specs: CommandSpecRepository.loadBuiltins()),
        ])
        let first = Self.linuxContext()
        _ = service.query(CommandQuery(), context: first)
        #expect(service.cachedContextCount == 1)

        var second = Self.linuxContext()
        second.sessionID = UUID()
        _ = service.query(CommandQuery(), context: second)
        #expect(service.cachedContextCount == 1, "sessionID 不参与签名，应复用同一份索引")

        // 上下文语义变化 → 新的一份
        var changed = Self.linuxContext()
        changed.shell = .zsh
        _ = service.query(CommandQuery(), context: changed)
        #expect(service.cachedContextCount == 2)

        service.invalidateCache()
        #expect(service.cachedContextCount == 0)
    }

    @Test("动态状态更新不重建索引")
    func dynamicStateDoesNotRebuildIndex() {
        let service = CommandCenterQueryService(adapters: [
            ShellKnowledgeAdapter(specs: CommandSpecRepository.loadBuiltins()),
        ])
        let context = Self.linuxContext()
        let before = service.index(for: context)
        service.updateDynamicState(DynamicCommandState(favorites: ["knowledge:shell:free"]))
        let after = service.index(for: context)
        #expect(before.all.count == after.all.count)
        #expect(service.cachedContextCount == 1)
    }

    // MARK: 规模

    @Test("规模：100 / 300 / 1 000 / 10 000 条的构建与查询耗时")
    func performanceAtScale() {
        for size in [100, 300, 1_000, 10_000] {
            let commands = (0..<size).map { index in
                makeCommand(id: "knowledge:shell:cmd\(index)",
                                 source: .shellKnowledge,
                                 title: "cmd\(index)",
                                 command: "cmd\(index) --flag \(index)")
            }
            let buildStart = Date()
            let index = KnowledgeIndex.build(commands)
            let buildMS = Date().timeIntervalSince(buildStart) * 1000
            #expect(index.all.count == size)

            let service = CommandCenterQueryService(adapters: [StubAdapter(commands: commands)])
            let context = Self.linuxContext()
            _ = service.query(CommandQuery(), context: context)   // 预热索引

            // 只过滤不排序（关键词无命中 → 结果为空，跳过排序）
            let filterOnlyStart = Date()
            let none = service.query(CommandQuery(keyword: "zzz-no-such-command"),
                                     context: context)
            let filterOnlyMS = Date().timeIntervalSince(filterOnlyStart) * 1000
            #expect(none.isEmpty)

            let queryStart = Date()
            let results = service.query(CommandQuery(keyword: "cmd1"), context: context)
            let queryMS = Date().timeIntervalSince(queryStart) * 1000

            #expect(!results.isEmpty)
            // 断言为**宽松上界**（避免 CI 抖动误判），实测值写入验收报告
            #expect(buildMS < 5_000, "\(size) 条索引构建耗时 \(buildMS) ms 超出上界")
            #expect(queryMS < 200, "\(size) 条查询耗时 \(queryMS) ms 超出上界")
            print("[规模] \(size) 条：构建 \(String(format: "%.2f", buildMS)) ms，"
                  + "纯过滤 \(String(format: "%.2f", filterOnlyMS)) ms，"
                  + "过滤+排序 \(String(format: "%.2f", queryMS)) ms")
        }
    }

    // MARK: 测试替身

    /// 固定快照 Adapter（用于单变量查询测试，不受真实知识库内容影响）
    private struct StubAdapter: CommandSourceAdapter {
        let kind: CommandSourceKind = .shellKnowledge
        let commands: [UnifiedCommand]
        func entries(context: CommandCenterContext) -> [UnifiedCommand] { commands }
        func catalogEntries() -> [UnifiedCommand] { commands }
    }
}
