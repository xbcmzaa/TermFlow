import Testing
import Foundation
@testable import TermFlow

// MARK: - B3-B：Shell 智能补全统一查询迁移 · 验收测试
//
// 覆盖任务书 §10 的十类必测：
//  ①统一查询服务 Shell 专项 ②引擎迁移 ③候选集合等价 ④候选排序等价 ⑤参数/详情映射
//  ⑥缓存与并发 ⑦快速连续输入 ⑧键盘行为回归（结构 + 全量）⑨安全门控 ⑩构建与全量
//
// ## 参照实现的独立性（任务书 §7.3）
//
// | 参照 | 独立性 |
// |---|---|
// | `FrozenLegacyKnowledgeBase` | 自己读源 JSON、自己的文件清单、自己的合并去重；**不调用** `CommandSpecRepository.loadBuiltins()`，也不经过统一层 |
// | `GoldenCandidates` | 纯字面量（迁移前实测记录），**不调用任何实现** |
// | 迁移后 | `ShellCandidateCatalog` → 统一查询服务 |
//
// 三者交叉验证：字面量盯住「用户可见结果没变」，冻结知识库盯住「数据没变」，
// 迁移后实现分别与两者比对 —— 任何一侧退化成「自己和自己比」都会立刻暴露。

// MARK: - ① 统一查询服务 Shell 专项

@Suite("B3-B 统一查询服务 Shell 专项")
struct B3BShellQueryTests {

    /// Shell 专项查询（与 `ShellCandidateCatalog` 内部同参数）
    private func shellQuery(_ catalog: ShellCandidateCatalog) -> [UnifiedCommand] {
        var query = CommandQuery()
        query.sourceKinds = [.shellKnowledge]
        query.deduplicatesResults = false
        query.preservesSourceOrder = true
        return catalog.service().query(query, context: ShellCandidateCatalog.context)
    }

    @Test("只返回 Shell 知识库来源，条数与知识库一致")
    func returnsOnlyShellKnowledge() throws {
        let frozen = try FrozenLegacyKnowledgeBase.specs()
        let results = shellQuery(ShellCandidateCatalog())
        #expect(results.count == frozen.count, "实际 \(results.count) 条")
        #expect(results.allSatisfy { $0.source == .shellKnowledge })
        #expect(!results.contains { $0.source == .vendorKnowledge })
        #expect(!results.contains { $0.source == .systemPreset })
        #expect(!results.contains { $0.source == .userSnippet })
    }

    @Test("结果顺序 = 知识库声明顺序（保序查询）")
    func preservesDeclarationOrder() throws {
        let frozen = try FrozenLegacyKnowledgeBase.specs()
        #expect(ShellCandidateCatalog().specs().map(\.name) == frozen.map(\.name))
    }

    @Test("ID 规则沿用统一层（knowledge:shell:<name>），未新增规则")
    func keepsUnifiedIdentifierRule() {
        let results = shellQuery(ShellCandidateCatalog())
        for command in results {
            #expect(command.id == CommandID.shellKnowledge(command.title),
                    "\(command.title) 的 ID 为 \(command.id)")
            #expect(!command.sourceReferences.isEmpty, "\(command.title) 缺来源引用")
            #expect(command.sourceReferences.contains { $0.source == .shellKnowledge })
        }
    }

    @Test("反向映射不丢条目：查询条数 == 还原条数")
    func restoredCountMatchesQueried() {
        let catalog = ShellCandidateCatalog()
        let specs = catalog.specs()
        #expect(catalog.lastQueriedCount == specs.count,
                "查询 \(catalog.lastQueriedCount) 条，还原 \(specs.count) 条")
        #expect(specs.count == 106)
    }
}

// MARK: - ② 引擎迁移（生产路径不再直读 Repository）

@Suite("B3-B 引擎数据入口迁移")
struct B3BEngineMigrationTests {

    @Test("引擎与业务层不再直接读 Shell JSON（源码级守卫）")
    func productionDoesNotLoadRepositoryDirectly() throws {
        let allowed: Set<String> = [
            "Sources/TermFlow/Features/CommandSuggestion/CommandSpecRepository.swift",
            // 唯一解析点：知识库 → Shell Adapter → 统一查询服务
            "Sources/TermFlow/Features/Commands/ShellCandidateCatalog.swift",
        ]
        var offenders: [String] = []
        for path in try MigrationFixtures.allSourceFiles() {
            guard let code = try? MigrationFixtures.code(path) else { continue }
            guard code.contains("CommandSpecRepository.loadBuiltins")
                || code.contains("CommandSpecRepository.load(jsonNamed:") else { continue }
            if !allowed.contains(path) { offenders.append(path) }
        }
        #expect(offenders.isEmpty, "以下生产文件仍直接加载知识库：\(offenders)")
    }

    @Test("补全引擎源码不引用 Repository（无隐蔽旧路径）")
    func engineSourceHasNoFallback() throws {
        let code = try MigrationFixtures.code(
            "Sources/TermFlow/Features/CommandSuggestion/CommandSuggestionEngine.swift")
        #expect(!code.contains("CommandSpecRepository"),
                "引擎不得保留旧数据入口作为长期 fallback（任务书 §6.4）")
        #expect(code.contains("ShellCandidateCatalog"), "引擎必须经统一查询入口取数")
    }

    @Test("Adapter 不再保留「默认加载 JSON」的参数（无第二个入口）")
    func adapterHasNoDefaultLoader() throws {
        let code = try MigrationFixtures.code(
            "Sources/TermFlow/Features/Commands/ShellKnowledgeAdapter.swift")
        #expect(!code.contains("CommandSpecRepository"), "Adapter 不得自带加载默认值")
        #expect(code.contains("init(specs: [CommandSpec])"), "初始化必须显式传参")
    }

    @Test("引擎内置目录来自统一查询服务，且与冻结知识库逐项一致")
    func engineCatalogComesFromUnifiedService() throws {
        let engine = CommandSuggestionEngine.builtins(maxCandidates: 10)
        let frozen = try FrozenLegacyKnowledgeBase.specs()
        #expect(engine.catalog.count == frozen.count)
        #expect(engine.catalog.map(\.name) == frozen.map(\.name))
        #expect(engine.catalog.map(\.summary) == frozen.map(\.summary))
    }

    @Test("只解析一次、只建一次索引（不重复加载 JSON）")
    func singleParseAndSingleIndexBuild() {
        let catalog = ShellCandidateCatalog()
        _ = catalog.specs()
        _ = catalog.specs()
        _ = catalog.service()
        #expect(catalog.buildCount == 1, "实际构建 \(catalog.buildCount) 次")
        #expect(catalog.service().indexBuildCount == 1)
    }

    @Test("并发首次访问结果一致（构建幂等）")
    func concurrentFirstAccessIsConsistent() {
        let catalog = ShellCandidateCatalog()
        let lock = NSLock()
        var counts: Set<Int> = []
        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            let n = catalog.specs().count
            lock.lock()
            counts.insert(n)
            lock.unlock()
        }
        #expect(counts == [106], "并发返回的条数集合为 \(counts)")
        #expect(catalog.buildCount <= 12, "构建次数 \(catalog.buildCount)")
    }
}

// MARK: - ③④ 候选集合与顺序等价

@Suite("B3-B 候选等价性（命令位置）")
struct B3BCandidateEquivalenceTests {

    @Test("命令位置候选与迁移前快照逐项一致")
    func matchesGolden() {
        let engine = CommandSuggestionEngine.builtins(maxCandidates: 10)
        for (token, expected) in GoldenCandidates.commandPosition {
            let actual = engine.commandSuggestions(for: token).map {
                "\($0.spec.name):\(GoldenCandidates.label($0.matchKind))"
            }
            #expect(actual == expected, "输入「\(token)」：实际 \(actual)，期望 \(expected)")
        }
    }

    @Test("迁移后目录与冻结目录在引擎层给出同一候选")
    func migratedAndFrozenCatalogsAgree() throws {
        let frozen = try FrozenLegacyKnowledgeBase.specs()
        let migrated = ShellCandidateCatalog().specs()
        let legacyEngine = CommandSuggestionEngine(specs: frozen, maxCandidates: 10)
        let newEngine = CommandSuggestionEngine(specs: migrated, maxCandidates: 10)

        for (token, _) in GoldenCandidates.commandPosition {
            let old = legacyEngine.commandSuggestions(for: token)
            let new = newEngine.commandSuggestions(for: token)
            #expect(old.map(\.id) == new.map(\.id), "输入「\(token)」候选 ID 不一致")
            #expect(old.map(\.matchKind) == new.map(\.matchKind), "输入「\(token)」匹配类型不一致")
            #expect(old.map { $0.spec.summary } == new.map { $0.spec.summary },
                    "输入「\(token)」说明不一致")
            #expect(old.map { $0.highlightRanges } == new.map { $0.highlightRanges },
                    "输入「\(token)」高亮区间不一致")
        }
    }

    @Test("候选上限变更（12）时集合仍一致")
    func honorsCandidateLimit() throws {
        let frozen = try FrozenLegacyKnowledgeBase.specs()
        let old = CommandSuggestionEngine(specs: frozen, maxCandidates: 12)
        let new = CommandSuggestionEngine(specs: ShellCandidateCatalog().specs(), maxCandidates: 12)
        for token in ["ls", "ps", "s", "d"] {
            #expect(old.commandSuggestions(for: token).map(\.id)
                    == new.commandSuggestions(for: token).map(\.id),
                    "输入「\(token)」")
        }
    }

    @Test("置顶 / 频次权重对排序的影响与迁移前一致")
    func rankingStillApplies() throws {
        let frozen = try FrozenLegacyKnowledgeBase.specs()
        let migrated = ShellCandidateCatalog().specs()
        var ranking = CommandRanking()
        ranking.pinned = ["openssl"]
        ranking.weights = ["less": 9, "lsblk": 3]

        let old = CommandSuggestionEngine(specs: frozen)
            .commandSuggestions(for: "ls", ranking: ranking)
        let new = CommandSuggestionEngine(specs: migrated)
            .commandSuggestions(for: "ls", ranking: ranking)
        #expect(old.map(\.id) == new.map(\.id))
        #expect(new.first?.spec.name == "openssl",
                "置顶仍应排第一，实际 \(new.first?.spec.name ?? "nil")")
    }
}

@Suite("B3-B 候选等价性（子命令 / 参数位置）")
struct B3BSubcommandEquivalenceTests {

    @Test("子命令与参数候选与迁移前快照一致")
    func matchesGolden() {
        let engine = CommandSuggestionEngine.builtins(maxCandidates: 10)
        for (line, expected) in GoldenCandidates.otherPositions {
            let context = CommandContextParser.parse(line: line, cursorOffset: line.count)
            let actual = engine.suggestions(for: context).map {
                "\($0.subcommand?.name ?? $0.option?.name ?? "?"):\(GoldenCandidates.label($0.matchKind))"
            }
            #expect(actual == expected, "输入「\(line)」：实际 \(actual)，期望 \(expected)")
        }
    }

    @Test("子命令 / 参数说明与属性未被压平")
    func subcommandAndOptionDetailsSurvive() throws {
        let frozen = try FrozenLegacyKnowledgeBase.specs()
        let migrated = ShellCandidateCatalog().specs()
        let old = CommandSuggestionEngine(specs: frozen, maxCandidates: 10)
        let new = CommandSuggestionEngine(specs: migrated, maxCandidates: 10)

        for (line, _) in GoldenCandidates.otherPositions {
            let context = CommandContextParser.parse(line: line, cursorOffset: line.count)
            let a = old.suggestions(for: context)
            let b = new.suggestions(for: context)
            #expect(a.map { $0.subcommand?.summary } == b.map { $0.subcommand?.summary },
                    "「\(line)」子命令说明")
            #expect(a.map { $0.option?.summary } == b.map { $0.option?.summary },
                    "「\(line)」参数说明")
            #expect(a.map { $0.option?.requiresValue } == b.map { $0.option?.requiresValue },
                    "「\(line)」requiresValue")
            #expect(a.map { $0.option?.valueType } == b.map { $0.option?.valueType },
                    "「\(line)」valueType")
        }
    }
}

// MARK: - ⑤ 字段映射无损

@Suite("B3-B 字段映射无损")
struct B3BFieldMappingTests {

    @Test("106 条逐字段还原：名称/分类/别名/关键词/插入文本/远端验证/中英说明/参数/子命令")
    func allFieldsRestored() throws {
        let frozen = try FrozenLegacyKnowledgeBase.specs()
        let migrated = ShellCandidateCatalog().specs()
        #expect(migrated.count == frozen.count)

        for (expected, actual) in zip(frozen, migrated) {
            #expect(actual.name == expected.name)
            #expect(actual.summary == expected.summary, "\(expected.name) 中文说明")
            #expect(actual.summaryEN == expected.summaryEN, "\(expected.name) 英文说明")
            #expect(actual.category == expected.category, "\(expected.name) 分类")
            #expect(actual.aliases == expected.aliases, "\(expected.name) 别名")
            #expect(actual.keywords == expected.keywords, "\(expected.name) 关键词")
            #expect(actual.insertText == expected.insertText, "\(expected.name) 插入文本")
            #expect(actual.requiresRemoteValidation == expected.requiresRemoteValidation,
                    "\(expected.name) 远端验证标记")
            #expect((actual.options ?? []) == (expected.options ?? []), "\(expected.name) 参数表")
            #expect((actual.subcommands ?? []) == (expected.subcommands ?? []), "\(expected.name) 子命令表")
        }
    }

    @Test("空参数表归一为 nil（唯一归一化，语义不可观测）")
    func emptyOptionArraysNormalizeToNil() throws {
        let frozen = try FrozenLegacyKnowledgeBase.specs()
        let migrated = ShellCandidateCatalog().specs()
        let emptyBefore = frozen.filter { $0.options?.isEmpty == true }.count
        #expect(emptyBefore == 66, "冻结知识库中空参数表条数为 \(emptyBefore)")
        #expect(migrated.allSatisfy { $0.options?.isEmpty != true },
                "迁移后不应残留空数组")
        // 可观测值（参数条数）必须相同
        #expect(frozen.map { $0.options?.count ?? 0 } == migrated.map { $0.options?.count ?? 0 })
        // 而且这些命令的参数候选都为空（空表与 nil 走同一条 `?? []` 分支）
        let engine = CommandSuggestionEngine(specs: migrated, maxCandidates: 10)
        let context = CommandContextParser.parse(line: "less -", cursorOffset: 6)
        #expect(engine.suggestions(for: context).isEmpty, "less 无参数知识，不应给出参数候选")
    }

    @Test("详情读取（弹窗知识条）取到的仍是同一条知识")
    @MainActor
    func detailProviderResolvesSameEntry() throws {
        let frozen = try FrozenLegacyKnowledgeBase.specs()
        let provider = ShellKnowledgeHintProvider()
        for spec in frozen {
            guard let command = provider.hint(named: spec.name) else {
                Issue.record("详情取不到「\(spec.name)」")
                continue
            }
            #expect(command.title == spec.name)
            #expect(command.summary ?? "" == spec.summary, "\(spec.name) 说明")
            #expect(command.shellAttributes?.aliases == spec.aliases, "\(spec.name) 别名")
            #expect(command.shellAttributes?.keywords == spec.keywords, "\(spec.name) 关键词")
            #expect(command.shellAttributes?.insertText == spec.insertText, "\(spec.name) 插入文本")
            #expect(command.shellAttributes?.summaryEN == spec.summaryEN, "\(spec.name) 英文说明")
            #expect(command.shellAttributes?.options == (spec.options ?? []), "\(spec.name) 参数")
            #expect(command.shellAttributes?.subcommands == (spec.subcommands ?? []), "\(spec.name) 子命令")
            #expect(command.requiresRemoteValidation == spec.requiresRemoteValidation)
            #expect(command.source == .shellKnowledge)
        }
    }

    @Test("详情查询不重建索引（与补全目录共用一份）")
    @MainActor
    func detailQueriesDoNotRebuildIndex() {
        let shared = ShellCandidateCatalog.shared
        let baseline = shared.service().indexBuildCount
        for _ in 0..<20 { _ = ShellKnowledgeHintProvider.shared.hint(named: "docker") }
        for _ in 0..<20 { _ = ShellKnowledgeHintProvider.shared.hint(named: "systemctl") }
        #expect(shared.service().indexBuildCount == baseline, "详情查询不得重建索引")
    }

    @Test("非 Shell 来源不会被反向映射伪造出知识条目")
    func reverseMappingRejectsForeignSources() {
        let entries = PresetCommandAdapter(presets: PresetCommandLibrary.all,
                                           disabledPresetIDs: []).entries(context: ShellCandidateCatalog.context)
        #expect(!entries.isEmpty, "前置：预置命令非空")
        for entry in entries.prefix(5) {
            #expect(CommandSpec.shellKnowledge(from: entry) == nil,
                    "预置命令不应被还原成 Shell 知识条目：\(entry.title)")
        }
    }
}

// MARK: - ⑥⑦ 缓存 / 并发 / 快速连续输入

@Suite("B3-B 缓存与连续输入")
struct B3BCacheAndInputTests {

    @Test("快速连续输入不触发任何统一查询（击键期零查询）")
    func typingDoesNotQueryUnifiedLayer() {
        let catalog = ShellCandidateCatalog()
        let engine = CommandSuggestionEngine(specs: catalog.specs(), maxCandidates: 10)
        let buildsBefore = catalog.buildCount
        let indexesBefore = catalog.service().indexBuildCount

        let typed = ["d", "do", "doc", "dock", "docke", "docker", "docker ", "docker p", ""]
        for prefix in typed { _ = engine.commandSuggestions(for: prefix) }
        for i in 0..<300 { _ = engine.commandSuggestions(for: typed[i % typed.count]) }

        #expect(catalog.buildCount == buildsBefore, "击键期不得重新构建目录")
        #expect(catalog.service().indexBuildCount == indexesBefore, "击键期不得重建索引")
    }

    @Test("同输入重复求值结果完全一致（无隐藏状态）")
    func repeatedEvaluationIsStable() {
        let engine = CommandSuggestionEngine.builtins(maxCandidates: 10)
        let first = engine.commandSuggestions(for: "ls")
        for _ in 0..<50 {
            #expect(engine.commandSuggestions(for: "ls").map(\.id) == first.map(\.id))
        }
        #expect(engine.commandSuggestions(for: "").isEmpty, "清空输入即无候选")
        #expect(engine.commandSuggestions(for: "   ").isEmpty)
    }

    @Test("引擎是同步纯函数（不存在旧结果覆盖新结果）")
    func engineIsSynchronous() throws {
        let text = try MigrationFixtures.sourceText(
            "Sources/TermFlow/Features/CommandSuggestion/CommandSuggestionEngine.swift")
        #expect(!text.contains("async "), "引擎不得引入异步")
        #expect(!text.contains("await "), "引擎不得引入 await")
        #expect(text.contains("struct CommandSuggestionEngine"), "引擎仍应是值类型")
    }

    @Test("补全目录与面板共用同一份知识库快照")
    @MainActor
    func panelSharesCatalogSnapshot() {
        let specs = ShellCandidateCatalog.shared.specs()
        let store = CommandCompletionStore(defaults: MigrationFixtures.ephemeralDefaults())
        #expect(store.builtins.count == specs.count)
        #expect(store.builtins.map(\.name) == specs.map(\.name))
    }

    @Test("补全目录仍包含自定义与历史命令（未被统一层吞掉）")
    @MainActor
    func customAndHistorySurviveTheMigration() throws {
        let store = CommandCompletionStore.makeForTesting(
            builtins: ShellCandidateCatalog.shared.specs(),
            defaults: MigrationFixtures.ephemeralDefaults())
        try store.upsertCustom(CustomCompletionCommand(command: "my-deploy", note: "自定义发布脚本"))
        store.recordUsage("deploy.sh")

        let catalog = store.catalog
        #expect(catalog.contains { $0.name == "my-deploy" && $0.origin == .custom })
        #expect(catalog.contains { $0.origin == .history })
        #expect(catalog.filter { $0.origin == .builtin }.count == 106)

        let engine = CommandSuggestionEngine(specs: catalog, maxCandidates: 10)
        #expect(engine.commandSuggestions(for: "my-dep").first?.spec.name == "my-deploy")
        // 自定义命令不会挤进「Shell 知识库」候选的来源标注
        #expect(engine.commandSuggestions(for: "my-dep").first?.source == .knowledge)
    }

    @Test("隐藏（删除）知识库条目仍然生效，语义未变")
    @MainActor
    func hidingStillWorks() {
        let store = CommandCompletionStore.makeForTesting(
            builtins: ShellCandidateCatalog.shared.specs(),
            defaults: MigrationFixtures.ephemeralDefaults())
        store.hide("docker-compose")
        #expect(CommandSuggestionEngine(specs: store.catalog, maxCandidates: 10)
            .commandSuggestions(for: "docker").map(\.spec.name) == ["docker"])
        store.restore("docker-compose")
        #expect(CommandSuggestionEngine(specs: store.catalog, maxCandidates: 10)
            .commandSuggestions(for: "docker").count == 2)
    }
}

// MARK: - ⑧⑨ 键盘与安全结构守卫

@Suite("B3-B 键盘与安全边界（结构守卫）")
struct B3BGuardTests {

    @Test("补全控制器不参与知识库查询（键盘路径零改动）")
    func controllerDoesNotQueryKnowledgeBase() throws {
        let code = try MigrationFixtures.code(
            "Sources/TermFlow/Features/CommandSuggestion/SuggestionController.swift")
        #expect(!code.contains("ShellCandidateCatalog"),
                "控制器不得自行查知识库——候选数据由引擎持有，与键盘分发无关")
        #expect(!code.contains("CommandCenterQueryService"))
        #expect(code.contains("func handleKeyDown"))
    }

    @Test("Tab / `?` 直通逻辑未被迁移触碰")
    func nativePassthroughIntact() throws {
        // Shell 分支：Tab(48) 仍走既有「接受候选」；网络分支仍委托 NetworkKeyboardPolicy
        let controller = try MigrationFixtures.code(
            "Sources/TermFlow/Features/CommandSuggestion/SuggestionController.swift")
        #expect(controller.contains("case 48"))
        #expect(controller.contains("NetworkKeyboardPolicy.decision("))

        // 网络设备键盘策略：Tab 与 `?` 恒直通（B3-C 红线），且不依赖知识库查询
        let policy = try MigrationFixtures.code(
            "Sources/TermFlow/Features/CommandSuggestion/Network/CommandCompletionEngine.swift")
        #expect(policy.contains("enum NetworkKeyboardPolicy"))
        #expect(policy.contains("case passthrough"))
        #expect(!policy.contains("ShellCandidateCatalog"))
        #expect(!policy.contains("CommandCenterQueryService"))
    }

    @Test("执行门控未被迁移改动")
    func executionGateUntouched() throws {
        let gate = try MigrationFixtures.code(
            "Sources/TermFlow/Features/Commands/CommandExecutionGate.swift")
        #expect(!gate.contains("ShellCandidateCatalog"))
        #expect(!gate.contains("CommandSpec"))
        #expect(gate.contains("static func decision(for risk: CommandRisk?)"))
    }

    @Test("补全候选仍只是「建议 + 插入」，无发送路径")
    func suggestionsCannotSend() throws {
        let engine = try MigrationFixtures.sourceText(
            "Sources/TermFlow/Features/CommandSuggestion/CommandSuggestionEngine.swift")
        for forbidden in ["session.send", ".send(", ".write(", "AutoExecutionGrant"] {
            #expect(!engine.contains(forbidden), "引擎不得出现「\(forbidden)」")
        }
    }

    @Test("统一层不产出自动执行策略")
    func catalogNeverAllowsAutoExecution() {
        let catalog = ShellCandidateCatalog()
        var query = CommandQuery()
        query.sourceKinds = [.shellKnowledge]
        query.preservesSourceOrder = true
        for command in catalog.service().query(query, context: ShellCandidateCatalog.context) {
            // `.autoExecuteAllowed` 需要 `AutoExecutionGrant` 实例，而后者无任何实例；
            // 因此这里只可能落在另外两个 case 上 —— 逐条断言，不留「默认通过」的口子。
            switch command.execution {
            case .neverAutoExecute, .requireConfirmation:
                break
            case .autoExecuteAllowed:
                Issue.record("\(command.title) 出现了自动执行策略（安全边界被突破）")
            }
            #expect(command.availability == .insertAllowed,
                    "\(command.title) 的可用性应为「仅插入」")
        }
    }
}

// MARK: - 夹具

enum MigrationFixtures {

    static func root() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static func sourceText(_ relativePath: String) throws -> String {
        try String(contentsOf: root().appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// 去掉注释后的源码（结构守卫用）
    ///
    /// 为什么必须去注释：迁移后的源码会在**文档注释里**说明「以前是
    /// `CommandSpecRepository.loadBuiltins()`」，直接全文匹配会把注释当成代码，
    /// 逼着实现为了过测试而不敢写解释。守卫要盯的是**可执行代码**。
    ///
    /// 只处理 `//`（含 `///`）行注释与 `/* */` 块注释；字符串里的 `//`（如 URL）
    /// 会被截断——对「关键词不得出现」这类断言无影响（只会让断言更宽松地被满足，
    /// 而不会误报）。
    static func code(_ relativePath: String) throws -> String {
        let text = try sourceText(relativePath)
        var output: [String] = []
        var inBlockComment = false
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine
            if inBlockComment {
                guard let end = line.range(of: "*/") else { continue }
                line = String(line[end.upperBound...])
                inBlockComment = false
            }
            if let start = line.range(of: "/*") {
                if let end = line.range(of: "*/", range: start.upperBound..<line.endIndex) {
                    line = String(line[line.startIndex..<start.lowerBound])
                        + String(line[end.upperBound...])
                } else {
                    line = String(line[line.startIndex..<start.lowerBound])
                    inBlockComment = true
                }
            }
            if let comment = line.range(of: "//") {
                line = String(line[line.startIndex..<comment.lowerBound])
            }
            output.append(line)
        }
        return output.joined(separator: "\n")
    }

    /// 生产源码相对路径清单（只扫 `Sources/TermFlow`）
    static func allSourceFiles() throws -> [String] {
        let base = root().appendingPathComponent("Sources/TermFlow")
        guard let enumerator = FileManager.default.enumerator(at: base,
                                                             includingPropertiesForKeys: nil) else {
            return []
        }
        var paths: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            paths.append("Sources/TermFlow/" + url.path.replacingOccurrences(of: base.path + "/", with: ""))
        }
        return paths
    }

    /// 独立 UserDefaults 域（不污染真实设置）
    static func ephemeralDefaults() -> UserDefaults {
        let suite = "b3b.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}
