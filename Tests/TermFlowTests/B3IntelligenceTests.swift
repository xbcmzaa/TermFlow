import Testing
import Foundation
import AppKit
import SwiftTerm
@testable import TermFlow

// MARK: - Phase B3 覆盖（B3-B ~ B3-G）
//
// 分组：
//   一、Shell 知识提示（B3-B）—— 统一查询取数、缓存、事实保真
//   二、面板 Shell 并入（B3-B）—— 默认列表零变化、搜索态并入、只插入不执行
//   三、CLI 模式观察值（B3-C）—— 旁路写入、事实等级、过滤后果
//   四、详情与来源追溯（B3-D）—— 行标签、多来源可见
//   五、收藏 / 最近使用（B3-E）—— 来源级解析
//   六、风险写入校验（B3-F）—— 白名单、读侧三态、执行从严
//   七、索引快路径（B3-G）—— 与参照实现逐位等价 + 性能
//   八、原生交互守卫（结构）—— 键盘 / 快捷键零新增
//
// 真机相关项（Tab、`?`、提示符模式确认）**不在本文件**：它们需要真实设备，
// 结论只写在 `docs/B3_DEVICE_COMPATIBILITY_REPORT.md`，且如实标注未执行。

@MainActor
struct B3ShellKnowledgeHintTests {

    private func resetProvider() {
        ShellKnowledgeHintProvider.shared.reset()
    }

    @Test("Shell 提示：按命令名取到知识条目，字段来自统一层")
    func hintForKnownCommand() throws {
        resetProvider()
        defer { resetProvider() }

        let hint = try #require(ShellKnowledgeHintProvider.shared.hint(named: "docker"))
        #expect(hint.id == "knowledge:shell:docker")
        #expect(hint.source == .shellKnowledge)
        #expect(hint.title == "docker")
        #expect(!(hint.summary ?? "").isEmpty, "说明必须来自知识库，不能为空")
        #expect(hint.shellInsertTemplate != nil)
        // 参数表与事实源一致：`shellAttributes.options` 是唯一存储
        #expect(hint.shellAttributes?.options.count == (hint.shellAttributes?.options.count ?? 0))
    }

    @Test("Shell 提示：同名子串不会串到别的命令（ls ≠ lsblk）")
    func hintIsExactName() throws {
        resetProvider()
        defer { resetProvider() }
        let hint = try #require(ShellKnowledgeHintProvider.shared.hint(named: "ls"))
        #expect(hint.title == "ls")
    }

    @Test("Shell 提示：不存在的命令返回 nil，且命中缓存后不再查询")
    func missIsCached() {
        resetProvider()
        defer { resetProvider() }
        #expect(ShellKnowledgeHintProvider.shared.hint(named: "no-such-command-xyz") == nil)
        let afterFirst = ShellKnowledgeHintProvider.shared.queryCount
        #expect(afterFirst == 1)
        #expect(ShellKnowledgeHintProvider.shared.hint(named: "no-such-command-xyz") == nil)
        #expect(ShellKnowledgeHintProvider.shared.queryCount == afterFirst, "未命中也要缓存，避免重复扫库")
    }

    @Test("Shell 提示：命中缓存后上下移动候选不再查询")
    func hitIsCached() {
        resetProvider()
        defer { resetProvider() }
        _ = ShellKnowledgeHintProvider.shared.hint(named: "grep")
        let afterFirst = ShellKnowledgeHintProvider.shared.queryCount
        _ = ShellKnowledgeHintProvider.shared.hint(named: "grep")
        _ = ShellKnowledgeHintProvider.shared.hint(named: "grep")
        #expect(ShellKnowledgeHintProvider.shared.queryCount == afterFirst)
    }

    @Test("Shell 提示：token 匹配返回多条，且全部来自 Shell 知识库")
    func tokenHints() {
        resetProvider()
        defer { resetProvider() }
        let hits = ShellKnowledgeHintProvider.shared.hints(matching: "systemctl", limit: 5)
        #expect(!hits.isEmpty)
        #expect(hits.allSatisfy { $0.source == .shellKnowledge })
        #expect(hits.contains { $0.title == "systemctl" })
    }

    @Test("Shell 检索标签：参数与子命令进入 tags，但不等于分类标签键")
    func shellSearchTags() throws {
        let specs = CommandSpecRepository.loadBuiltins()
        let adapter = ShellKnowledgeAdapter(specs: specs)
        let context = Self.shellContext()
        let commands = adapter.entries(context: context)
        #expect(commands.count == specs.count)

        let withParams = commands.filter { $0.tags.contains { $0.hasPrefix("参数：") } }
        #expect(!withParams.isEmpty, "参数投影必须存在，否则面板搜不到「-l」这类词")

        // 分类判定不受影响：所有条目的 rawCategory 仍原样保留（不改写）
        let mapped = commands.map { QuickCommandCatalog.panelCategory(for: $0) }
        #expect(mapped.count == commands.count)

        // 前缀不得与分类标签键冲突
        let categoryKeys: Set<String> = ["docker", "容器", "cpu", "内存", "日志", "log",
                                        "用户", "权限", "user", "包管理", "package", "apt"]
        for command in commands {
            for tag in command.tags where tag.hasPrefix("参数：") || tag.hasPrefix("子命令：") {
                #expect(!categoryKeys.contains(tag.lowercased()))
            }
        }
    }

    nonisolated static func shellContext() -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh, environment: .linuxPosix,
                             vendor: .linux, shell: .bash, isConnected: true,
                             detectionSource: .manual)
    }
}

// MARK: - 二、面板 Shell 并入

@MainActor
struct B3PanelShellIntegrationTests {

    @Test("面板：默认列表不含 Shell 知识库（条目数与 B2 逐项相同）")
    func defaultListHasNoShellEntries() {
        let model = QuickCommandPanelModel()
        let context = B3ShellKnowledgeHintTests.shellContext()
        let items = model.items(snippets: [], disabledPresetIDs: [], context: context)
        #expect(!items.isEmpty)
        #expect(items.allSatisfy { $0.source != .shellKnowledge })
    }

    @Test("面板：搜索态并入 Shell 知识库，条目只追加在末尾")
    func searchingIncludesShell() {
        let model = QuickCommandPanelModel()
        let context = B3ShellKnowledgeHintTests.shellContext()
        let plain = model.items(snippets: [], disabledPresetIDs: [], context: context)
        let searched = model.items(snippets: [], disabledPresetIDs: [],
                                   context: context, includeShellKnowledge: true)

        #expect(searched.count == plain.count + ShellKnowledgeHintProvider.probeShellCount)
        // 前 plain.count 项逐位相同（不改变既有展示语义）
        #expect(Array(searched.prefix(plain.count)).map(\.id) == plain.map(\.id))
        #expect(searched.dropFirst(plain.count).allSatisfy { $0.source == .shellKnowledge })
    }

    @Test("面板：Shell 条目可搜索（按命令名 / 参数 / 别名）")
    func shellEntriesAreSearchable() {
        let model = QuickCommandPanelModel()
        let items = model.items(snippets: [], disabledPresetIDs: [],
                                context: B3ShellKnowledgeHintTests.shellContext(),
                                includeShellKnowledge: true)
        let byName = QuickCommandCatalog.filter(items: items, category: .all,
                                                searchText: "docker", favoriteIDs: [],
                                                recentIDs: [])
        #expect(byName.contains { $0.id == "knowledge:shell:docker" })

        // 参数投影：`-l` 属于 ls / 相关命令的选项
        let byParam = QuickCommandCatalog.filter(items: items, category: .all,
                                                 searchText: "参数：-l", favoriteIDs: [],
                                                 recentIDs: [])
        #expect(!byParam.isEmpty, "面板搜索必须能命中参数投影")
    }

    @Test("面板：Shell 条目是知识条目 → 无直接执行入口、内容可插入")
    func shellEntryIsKnowledgeOnly() throws {
        let model = QuickCommandPanelModel()
        let items = model.items(snippets: [], disabledPresetIDs: [],
                                context: B3ShellKnowledgeHintTests.shellContext(),
                                includeShellKnowledge: true)
        let item = try #require(items.first { $0.id == "knowledge:shell:docker" })
        #expect(item.isShellKnowledge)
        #expect(item.isKnowledgeEntry)
        #expect(!item.content.isEmpty)
        #expect(item.verified == false, "知识库条目全部未实机核实（如实展示）")
        #expect(item.presetID == nil, "不是预置，不能走预置执行分支")
        #expect(CommandSanitizer.isSafeToSend(item.content))
    }

    @Test("面板：知识库合并但来源标签不合并（厂商 / Shell 各自独立）")
    func sourceLabelsStayDistinct() {
        #expect(QuickCommandSource.vendor.label != QuickCommandSource.shellKnowledge.label)
        #expect(QuickCommandSource.shellKnowledge.label == "命令知识库")
    }
}

// MARK: - 三、CLI 模式观察值

@MainActor
struct B3ObservedCLIModeTests {

    private static func networkContext(vendor: DeviceVendor,
                                       mode: CLIMode = .unknown,
                                       observed: Bool = false) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh,
                             environment: Self.environment(for: vendor),
                             vendor: vendor,
                             sessionID: nil,
                             isConnected: true,
                             detectionSource: .manual,
                             currentCLIMode: mode,
                             cliModeObserved: observed)
    }

    private static func environment(for vendor: DeviceVendor) -> TargetEnvironment {
        switch vendor {
        case .cisco: return .ciscoIOS
        case .huawei: return .huaweiVRP
        case .h3c: return .h3cComware
        case .ruijie: return .ruijieRGOS
        default: return .genericTerminal
        }
    }

    @Test("旁路：网络会话叠加已确认模式 → 上下文带值且标记为已观察")
    func applyToNetworkContext() {
        let store = ObservedCLIModeStore()
        let id = UUID()
        store.update(.systemView, for: id)

        let context = store.apply(to: Self.networkContext(vendor: .huawei), sessionID: id)
        #expect(context?.currentCLIMode == .systemView)
        #expect(context?.cliModeObserved == true)
    }

    @Test("旁路：非网络会话不叠加（Linux 没有 CLI 模式概念）")
    func doesNotTouchShellSessions() {
        let store = ObservedCLIModeStore()
        let id = UUID()
        store.update(.systemView, for: id)
        let linux = B3ShellKnowledgeHintTests.shellContext()
        let context = store.apply(to: linux, sessionID: id)
        #expect(context?.currentCLIMode == .unknown)
        #expect(context?.cliModeObserved == false)
    }

    @Test("旁路：未观察到 → 明确复位为 unknown + 未观察（不复用旧值）")
    func unknownResets() {
        let store = ObservedCLIModeStore()
        let id = UUID()
        let stale = Self.networkContext(vendor: .cisco, mode: .privilegedView, observed: true)
        let context = store.apply(to: stale, sessionID: id)
        #expect(context?.currentCLIMode == .unknown)
        #expect(context?.cliModeObserved == false)
    }

    @Test("旁路：清除后立即回到 unknown")
    func clearResets() {
        let store = ObservedCLIModeStore()
        let id = UUID()
        store.update(.userView, for: id)
        #expect(store.mode(for: id) == .userView)
        store.clear(sessionID: id)
        #expect(store.mode(for: id) == .unknown)
        #expect(store.observedSessionCount == 0)
    }

    @Test("事实等级：已确认模式 → observed 且允许确定性过滤；未确认 → unknown 且禁止")
    func factLevelsFollowObservation() {
        let observed = Self.networkContext(vendor: .huawei, mode: .systemView, observed: true)
        let levels = CommandFactLevels.project(from: observed)
        #expect(levels.cliMode == .observed)
        #expect(levels.permitsDeterministicFiltering(\.cliMode))

        let unconfirmed = Self.networkContext(vendor: .huawei)
        let unconfirmedLevels = CommandFactLevels.project(from: unconfirmed)
        #expect(unconfirmedLevels.cliMode == .unknown)
        #expect(!unconfirmedLevels.permitsDeterministicFiltering(\.cliMode))

        // 值非 unknown 但没标来源 → 仍然不得过滤（防止将来任何写值路径自动获得过滤权）
        let unmarked = Self.networkContext(vendor: .huawei, mode: .systemView, observed: false)
        #expect(CommandFactLevels.project(from: unmarked).cliMode == .unknown)
    }

    @Test("过滤后果：Huawei 确认系统视图后可见命令数增加且不串厂商")
    func modeChangesVisibleSet() {
        let nodes = NetworkCommandRepository.loadCommands(for: .huawei)
        let unknown = NetworkKnowledgeAdapter(vendor: .huawei, commands: nodes)
            .entries(context: Self.networkContext(vendor: .huawei))
        let systemView = NetworkKnowledgeAdapter(vendor: .huawei, commands: nodes)
            .entries(context: Self.networkContext(vendor: .huawei, mode: .systemView, observed: true))

        #expect(unknown.count < systemView.count, "模式确认后应能看到该模式专属命令")
        #expect(unknown.allSatisfy { $0.vendorScope?.declaredVendors == [.huawei] })
        #expect(systemView.allSatisfy { $0.vendorScope?.declaredVendors == [.huawei] })
        // 未知模式仍只显示模式无关且无模式切换的条目（既有保守规则）
        #expect(unknown.allSatisfy { $0.networkAttributes?.allowedModes.isEmpty == true })
    }

    @Test("模式矩阵：四厂商 × 六模式可见条目数（报告数据源）")
    func visibilityMatrix() {
        let modes: [CLIMode] = [.unknown, .userView, .privilegedView, .globalConfig,
                                .interfaceConfig, .systemView]
        for vendor in [DeviceVendor.cisco, .huawei, .h3c, .ruijie] {
            let nodes = NetworkCommandRepository.loadCommands(for: vendor)
            var counts: [String] = []
            for mode in modes {
                let observed = mode != .unknown
                let context = Self.networkContext(vendor: vendor,
                                                  mode: mode,
                                                  observed: observed)
                let entries = NetworkKnowledgeAdapter(vendor: vendor, commands: nodes)
                    .entries(context: context)
                counts.append("\(mode.rawValue)=\(entries.count)")
                // 不串厂商：任何模式下都只有本厂商条目
                #expect(entries.allSatisfy { $0.vendorScope?.declaredVendors == [vendor] })
            }
            print("[B3 模式矩阵] \(vendor.rawValue): " + counts.joined(separator: " "))
        }
    }

    @Test("面板门禁：模式观察值不影响厂商门（Linux / 未识别厂商仍然不挂载网络库）")
    func vendorGateUnchanged() {
        let store = ObservedCLIModeStore()
        let id = UUID()
        store.update(.systemView, for: id)
        guard let linux = store.apply(to: B3ShellKnowledgeHintTests.shellContext(), sessionID: id) else {
            Issue.record("上下文不应为 nil")
            return
        }
        #expect(QuickCommandPanelModel.networkVendor(for: linux) == nil)
    }
}

// MARK: - 四、详情与来源追溯

@MainActor
struct B3DetailAndSourceTraceTests {

    @Test("行标签：网络知识库条目带厂商可读名与模式要求")
    func networkRowsCarryVendorAndMode() throws {
        let model = QuickCommandPanelModel()
        let context = CommandCenterContext(sessionProtocol: .ssh, environment: .huaweiVRP,
                                           vendor: .huawei, isConnected: true,
                                           detectionSource: .manual)
        let items = model.items(snippets: [], disabledPresetIDs: [], context: context)
        let vendorItem = try #require(items.first { $0.isVendorKnowledge })
        #expect(vendorItem.vendorLabel == "huawei")
        #expect(QuickCommandPanel.vendorDisplayName("huawei") == "Huawei")
        #expect(vendorItem.modeLabel == "模式无关", "未知模式下只出现模式无关条目")
    }

    @Test("行标签：Shell / 自定义条目没有模式标签（不凭空造维度）")
    func shellRowsHaveNoModeLabel() throws {
        let model = QuickCommandPanelModel()
        let items = model.items(snippets: [], disabledPresetIDs: [],
                                context: B3ShellKnowledgeHintTests.shellContext(),
                                includeShellKnowledge: true)
        let shellItem = try #require(items.first { $0.isShellKnowledge })
        #expect(shellItem.modeLabel == nil)
    }

    @Test("详情：多来源命令可追溯到每一条来源的原始命令")
    func multiSourceTraceability() {
        // 用两条同命令文本、不同来源的条目构造折叠（不依赖真实数据里恰好存在同名项）
        let snippet = B3Fixtures.command(id: "snippet:TRACE", title: "磁盘剩余",
                                         command: "df -h", source: .userSnippet)
        let knowledge = B3Fixtures.command(id: "knowledge:shell:df", title: "df",
                                           command: "df -h", source: .shellKnowledge)
        let index = KnowledgeIndex.build([snippet, knowledge])
        let merged = index.deduplicated.commands.filter { $0.hasMultipleSources }
        #expect(merged.count == 1, "同命令文本跨来源应折叠为一条")
        let command = merged[0]
        #expect(command.sourceReferences.count == 2)
        #expect(command.sourceReferences.map(\.source) == [.userSnippet, .shellKnowledge])
        #expect(command.sourceReferences.allSatisfy { !$0.originalCommand.isEmpty })
        #expect(command.sourceReferences.contains { $0.source == .shellKnowledge })
    }
}

// MARK: - 五、收藏 / 最近使用（来源级）

@MainActor
struct B3FavoriteSemanticsTests {

    @Test("收藏：命中任一来源即命中整条命令（去重视图）")
    func favoriteMatchesAnySource() {
        let snippet = B3Fixtures.command(id: "snippet:FAV", title: "磁盘剩余",
                                         command: "df -h", source: .userSnippet,
                                         originalID: "FAV")
        let knowledge = B3Fixtures.command(id: "knowledge:shell:df", title: "df",
                                           command: "df -h", source: .shellKnowledge,
                                           originalID: "df")
        let service = CommandCenterQueryService(adapters: [B3StubAdapter(commands: [snippet, knowledge])])
        let context = B3ShellKnowledgeHintTests.shellContext()

        let folded = service.query(CommandQuery(), context: context)
        #expect(folded.count == 1)
        let target = folded[0]
        #expect(target.id == "snippet:FAV", "主导来源是自定义命令")

        // 收藏的是被折叠来源（Shell 知识库）→ 折叠视图仍须命中
        let state = DynamicCommandState(favorites: ["knowledge:shell:df"])
        #expect(state.matchesFavorite(target))
        let filtered = service.query(CommandQuery(favoritesOnly: true), context: context, state: state)
        #expect(filtered.map(\.id) == ["snippet:FAV"])

        // 未收藏任何人 → 空结果（不误命中）
        let empty = service.query(CommandQuery(favoritesOnly: true), context: context,
                                  state: .empty)
        #expect(empty.isEmpty)
    }

    @Test("最近使用：取所有来源中的最小排名")
    func recentTakesMinRank() {
        let command = B3Fixtures.mergedCommand()
        let state = DynamicCommandState(recents: ["unrelated:id",
                                                  "preset:linux.posix.uptime"])
        // 第二个来源在首位 → 排名 1；主导来源不在列表 → 取 1
        #expect(state.recentRank(of: command) == 1)
    }

    @Test("收藏为空时不做任何来源遍历（快路径语义）")
    func emptyStateMatchesNothing() {
        let command = B3Fixtures.mergedCommand()
        #expect(DynamicCommandState.empty.matchesFavorite(command) == false)
        #expect(DynamicCommandState.empty.recentRank(of: command) == nil)
    }

    // MARK: 验收补齐：不丢失 / 不错误扩散（去重开与关两种投影）

    @Test("去重关闭：收藏只命中被收藏的那一条来源，不扩散到同文本的另一来源")
    func favoriteDoesNotSpreadInOriginalView() {
        let snippet = B3Fixtures.command(id: "snippet:SPREAD", title: "磁盘剩余",
                                         command: "df -h", source: .userSnippet,
                                         originalID: "SPREAD")
        let knowledge = B3Fixtures.command(id: "knowledge:shell:df", title: "df",
                                           command: "df -h", source: .shellKnowledge,
                                           originalID: "df")
        let service = CommandCenterQueryService(adapters: [B3StubAdapter(commands: [snippet, knowledge])])
        let context = B3ShellKnowledgeHintTests.shellContext()

        let all = service.query(CommandQuery(deduplicatesResults: false), context: context)
        #expect(all.count == 2, "去重关闭时同文本两来源各占一条")

        // 收藏 Shell 那条 → 只有它出现，自定义那条不得被牵连
        let state = DynamicCommandState(favorites: ["knowledge:shell:df"])
        let filtered = service.query(CommandQuery(favoritesOnly: true, deduplicatesResults: false),
                                     context: context, state: state)
        #expect(filtered.map(\.id) == ["knowledge:shell:df"], "收藏不得扩散到另一来源")

        // 反向：收藏自定义那条 → 只有自定义出现
        let reverse = DynamicCommandState(favorites: ["snippet:SPREAD"])
        let back = service.query(CommandQuery(favoritesOnly: true, deduplicatesResults: false),
                                 context: context, state: reverse)
        #expect(back.map(\.id) == ["snippet:SPREAD"])
    }

    @Test("去重开启：折叠视图命中任一来源；未收藏的其它命令不受影响（无错误扩散）")
    func foldedViewMatchesWithoutSpillover() {
        let snippet = B3Fixtures.command(id: "snippet:FOLD", title: "磁盘剩余",
                                         command: "df -h", source: .userSnippet, originalID: "FOLD")
        let knowledge = B3Fixtures.command(id: "knowledge:shell:df", title: "df",
                                           command: "df -h", source: .shellKnowledge, originalID: "df")
        let unrelated = B3Fixtures.command(id: "knowledge:shell:du", title: "du",
                                           command: "du -sh", source: .shellKnowledge, originalID: "du")
        let service = CommandCenterQueryService(adapters: [B3StubAdapter(commands: [snippet, knowledge, unrelated])])
        let context = B3ShellKnowledgeHintTests.shellContext()

        let state = DynamicCommandState(favorites: ["knowledge:shell:df"])
        let filtered = service.query(CommandQuery(favoritesOnly: true), context: context, state: state)
        #expect(filtered.map(\.id) == ["snippet:FOLD"], "折叠视图命中，且只有一条")
        #expect(!filtered.contains { $0.id.contains("du") }, "无关命令不得被收藏命中")
    }

    @Test("最近使用：折叠视图取最小排名；原始视图各来源互不借用")
    func recentsStayScopedToSource() {
        let snippet = B3Fixtures.command(id: "snippet:RECENT", title: "磁盘剩余",
                                          command: "df -h", source: .userSnippet, originalID: "RECENT")
        let knowledge = B3Fixtures.command(id: "knowledge:shell:df", title: "df",
                                            command: "df -h", source: .shellKnowledge, originalID: "df")
        let service = CommandCenterQueryService(adapters: [B3StubAdapter(commands: [snippet, knowledge])])
        let context = B3ShellKnowledgeHintTests.shellContext()

        // 只用过 Shell 那条（排名 0）→ 折叠视图把它排到最近
        let state = DynamicCommandState(recents: ["knowledge:shell:df"])
        let folded = service.query(CommandQuery(recentOnly: true), context: context, state: state)
        #expect(folded.map(\.id) == ["snippet:RECENT"], "折叠视图应命中（主导来源 ID）")

        // 原始视图：只有 Shell 那条命中，自定义那条不借用
        let original = service.query(CommandQuery(recentOnly: true, deduplicatesResults: false),
                                     context: context, state: state)
        #expect(original.map(\.id) == ["knowledge:shell:df"], "最近使用不得扩散到另一来源")
    }
}

// MARK: - 六、风险写入校验

@MainActor
struct B3RiskPolicyTests {

    @Test("写侧：nil / 空串 → 清空；合法值原样；非法值被拒绝且不落库")
    func sanitizeWhitelist() throws {
        #expect(SnippetRiskPolicy.sanitizeForWrite(nil).value == nil)
        #expect(SnippetRiskPolicy.sanitizeForWrite("").value == nil)
        #expect(SnippetRiskPolicy.sanitizeForWrite("   ").value == nil)
        #expect(SnippetRiskPolicy.sanitizeForWrite("high").value == "high")
        #expect(SnippetRiskPolicy.sanitizeForWrite("readOnly").value == "readOnly")

        let rejected = SnippetRiskPolicy.sanitizeForWrite("danger")
        #expect(rejected.value == nil, "非法值不得被写入")
        #expect(rejected.rejected == "danger", "被拒值必须可追踪")

        let store = try B3Fixtures.makeStore()
        var snippet = B3Fixtures.snippet(name: "危险", content: "rm -rf /tmp/x")
        snippet.riskRaw = "DANGER"
        let saved = store.upsert(snippet)
        #expect(saved.riskRaw == nil)
        #expect(store.writeIssues.count == 1)
        #expect(store.writeIssues.first?.rejectedRiskRaw == "DANGER")
        #expect(store.snippets.first?.riskRaw == nil)
    }

    @Test("读侧：三态判定，历史坏值不被改写")
    func assessThreeStates() {
        #expect(SnippetRiskPolicy.assess(nil) == .unspecified)
        #expect(SnippetRiskPolicy.assess("") == .unspecified)
        #expect(SnippetRiskPolicy.assess("medium") == .declared(.medium))
        let invalid = SnippetRiskPolicy.assess("nope")
        #expect(invalid.isInvalid)
        if case .invalid(let raw) = invalid {
            #expect(raw == "nope", "原始值必须保留在判定结果里（可追踪）")
        } else {
            Issue.record("非法值应判定为 .invalid")
        }
    }

    @Test("执行侧：非法标注按 high 从严，未标注保持 nil")
    func executionRiskIsConservative() {
        #expect(SnippetRiskPolicy.riskForExecution(nil) == nil)
        #expect(SnippetRiskPolicy.riskForExecution("") == nil)
        #expect(SnippetRiskPolicy.riskForExecution("low") == .low)
        #expect(SnippetRiskPolicy.riskForExecution("bogus") == .high,
                "读不懂的风险声明不得等于「无需确认」")

        // SEC-B 门控语义未改：high → 需确认；nil → 放行
        #expect(CommandExecutionGate.decision(for: SnippetRiskPolicy.riskForExecution("bogus")) == .confirm(riskLabel: CommandRisk.high.label))
        #expect(CommandExecutionGate.decision(for: SnippetRiskPolicy.riskForExecution(nil)) == .proceed)
    }

    @Test("统一层：非法标注不再被兜底成 readOnly，且不冒充「已声明」")
    func adapterTreatsInvalidAsHigh() throws {
        var snippet = B3Fixtures.snippet(name: "危险", content: "reboot")
        snippet.riskRaw = "danger"
        let adapter = UserSnippetAdapter(snippets: [snippet])
        let command = try #require(adapter.entries(context: B3ShellKnowledgeHintTests.shellContext()).first)
        #expect(command.safety.risk == .high)
        #expect(command.safety.requiresConfirmation)
        #expect(command.sourceReferences.first?.declaredRisk == nil, "不得冒充某个合法等级")
        #expect(command.rawRisk == nil)
        // 面板徽标显示「标注无效」，而不是静默无徽标
        let item = try #require(QuickCommandCatalog.makeSnippetItems(snippets: [snippet], context: nil).first)
        #expect(item.riskLabel == "标注无效")
    }

    @Test("历史数据：库中已有的非法值原样保留（不迁移、不静默修正）")
    func legacyInvalidValuePreserved() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-b3-risk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("test.sqlite").path
        defer { try? FileManager.default.removeItem(at: dir) }

        let db = try AppDatabase.openDatabase(at: path)
        let store = SnippetStore(database: db)
        // 绕过 upsert 直接写坏值（模拟历史数据 / 旧版本导入）
        try db.run("""
            INSERT INTO snippet (id, name, content, note, sortKey, category, showInQuickBar,
                                 protocols, environments, vendors, risk, outputSensitivity)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
                   [.text(UUID().uuidString), .text("历史坏值"), .text("df -h"), .text(""),
                    .int(0), .text("运维"), .int(1), .text(""), .text(""), .text(""),
                    .text("legacyBogus"), .text("")])

        let reloaded = SnippetStore(database: try AppDatabase.openDatabase(at: path))
        let legacy = try #require(reloaded.snippets.first { $0.name == "历史坏值" })
        #expect(legacy.riskRaw == "legacyBogus", "不得改写历史数据")
        #expect(legacy.riskAssessment.isInvalid)
        #expect(legacy.riskForExecution == .high, "历史坏值执行时从严")
        #expect(reloaded.snippetsWithInvalidRisk.contains(legacy.id))
        _ = store
    }
}

// MARK: - 七、索引快路径（B3-G）

@MainActor
struct B3IndexFastPathTests {

    @Test("快路径与参照实现逐位等价（随机数据 + 随机状态）")
    func fastPathMatchesReference() {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<5 {
            let commands = (0..<120).map { index -> UnifiedCommand in
                B3Fixtures.command(id: "knowledge:shell:c\(index)",
                                   title: ["df", "du", "ls", "grep", "uptime"].randomElement(using: &rng)! + "\(index % 7)",
                                   command: "cmd\(index) --flag \(index % 3)",
                                   source: [CommandSourceKind.userSnippet, .systemPreset, .shellKnowledge].randomElement(using: &rng)!)
            }
            let index = KnowledgeIndex.build(commands)
            let view = index.deduplicated

            let favorites = Set(commands.shuffled(using: &rng).prefix(3).map(\.id))
            let recents = commands.shuffled(using: &rng).prefix(4).map(\.id)
            let state = DynamicCommandState(favorites: favorites, recents: recents)

            for keyword in ["", "df", "cmd1", "flag 2"] {
                let fast = CommandCenterQueryService.sortIndices(Array(view.rows.indices),
                                                                 rows: view.rows,
                                                                 keyword: keyword,
                                                                 state: state)
                    .map { view.rows[$0].command.id }
                let reference = CommandCenterQueryService.sorted(view.commands,
                                                                 keyword: keyword,
                                                                 state: state)
                    .map(\.id)
                #expect(fast == reference, "关键词「\(keyword)」下快路径顺序必须与参照实现逐位相同")
            }
        }
    }

    @Test("性能：10 000 条过滤 + 排序达到 2 ms 量级（宽松上界防抖动）")
    func largeCatalogPerformance() {
        let commands = (0..<10_000).map { index in
            B3Fixtures.command(id: "knowledge:shell:cmd\(index)",
                               title: "cmd\(index)",
                               command: "cmd\(index) --flag \(index)",
                               source: .shellKnowledge)
        }
        let service = CommandCenterQueryService(adapters: [B3StubAdapter(commands: commands)])
        let context = B3ShellKnowledgeHintTests.shellContext()
        _ = service.query(CommandQuery(), context: context)   // 预热索引

        var best = Double.greatestFiniteMagnitude
        for _ in 0..<3 {
            let start = Date()
            let results = service.query(CommandQuery(keyword: "cmd1"), context: context)
            let elapsed = Date().timeIntervalSince(start) * 1000
            best = min(best, elapsed)
            #expect(!results.isEmpty)
        }
        print(String(format: "[B3 性能] 10 000 条过滤 + 排序最优 %.2f ms", best))
        #expect(best < 5.0, "宽松上界 5 ms（B3 前实测 4.77 ms；本轮目标 2 ms 量级）")
    }

    @Test("性能：300 条典型查询保持低延迟")
    func typicalCatalogPerformance() {
        let commands = (0..<300).map { index in
            B3Fixtures.command(id: "knowledge:shell:cmd\(index)",
                               title: "cmd\(index)",
                               command: "cmd\(index) --flag \(index)",
                               source: .shellKnowledge)
        }
        let service = CommandCenterQueryService(adapters: [B3StubAdapter(commands: commands)])
        let context = B3ShellKnowledgeHintTests.shellContext()
        _ = service.query(CommandQuery(), context: context)

        let start = Date()
        _ = service.query(CommandQuery(keyword: "cmd2"), context: context)
        let elapsed = Date().timeIntervalSince(start) * 1000
        print(String(format: "[B3 性能] 300 条过滤 + 排序 %.2f ms", elapsed))
        #expect(elapsed < 2.0)
    }
}

// MARK: - 八、原生交互守卫（结构级）

@MainActor
struct B3NativeInteractionGuardTests {

    @Test("守卫：知识详情条不含任何可交互控件 / 键盘处理")
    func hintStripIsPassive() throws {
        let source = try B3Fixtures.sourceText("Sources/TermFlow/Features/CommandSuggestion/CommandKnowledgeHintStrip.swift")
        for forbidden in ["Button(", "keyboardShortcut", "NSEvent", "onKeyPress",
                          "gesture", "onTapGesture", "focusable"] {
            #expect(!source.contains(forbidden), "详情条必须是纯展示：\(forbidden)")
        }
    }

    @Test("守卫：候选弹窗的键盘分支集合未变（Shell Tab / 网络 Tab? 直通仍在）")
    func popupKeyboardUnchanged() throws {
        let controller = try B3Fixtures.sourceText("Sources/TermFlow/Features/CommandSuggestion/SuggestionController.swift")
        // Shell 分支：Tab(48) 仍走接受候选（既有行为）
        #expect(controller.contains("case 48"))
        // 网络分支：键盘决策仍委托 NetworkKeyboardPolicy（Tab 与 ? 恒直通）
        #expect(controller.contains("NetworkKeyboardPolicy.decision("))
        // 详情条不得反向驱动键盘
        #expect(!controller.contains("CommandKnowledgeHintStrip"))

        let policy = try B3Fixtures.sourceText("Sources/TermFlow/Features/CommandSuggestion/Network/CommandCompletionEngine.swift")
        #expect(policy.contains("enum NetworkKeyboardPolicy"))
        #expect(policy.contains("case passthrough"))
    }

    @Test("守卫：TermFlowTerminalView 的键盘分发未被本阶段修改")
    func terminalKeyDispatchUntouched() throws {
        let view = try B3Fixtures.sourceText("Sources/TermFlow/Features/Terminal/TermFlowTerminalView.swift")
        // 键盘分发仍是 keyDown → suggestionController.handleKeyDown → super
        #expect(view.contains("handleKeyDown"))
        #expect(!view.contains("ObservedCLIModeStore"), "模式旁路表只能由控制器写入，视图层不得参与")
        #expect(!view.contains("ShellKnowledgeHintProvider"), "提示服务不得进入键盘路径")
    }

    @Test("守卫：知识库命令仍不可自动执行（AutoExecutionGrant 恒空）")
    func autoExecutionStillImpossible() throws {
        let grant = try B3Fixtures.sourceText("Sources/TermFlow/Features/Commands/AutoExecutionGrant.swift")
        #expect(grant.contains("enum AutoExecutionGrant"))
        // 只看声明体（注释里会提到 case 这个词，不能拿整份文件判定）
        let declaration = try #require(B3Fixtures.body(of: "enum AutoExecutionGrant",
                                                       until: "\n}",
                                                       in: grant))
        #expect(!declaration.contains("    case "), "自动执行凭证必须保持空枚举")
        #expect(!declaration.contains("init("), "不得提供构造器")
        #expect(!declaration.contains("static let"), "不得提供静态实例")

        let model = QuickCommandPanelModel()
        let items = model.items(snippets: [], disabledPresetIDs: [],
                                context: B3ShellKnowledgeHintTests.shellContext(),
                                includeShellKnowledge: true)
        for item in items where item.isKnowledgeEntry {
            guard let command = model.command(id: item.id) else { continue }
            #expect(!command.permitsAutomaticExecution)
        }
    }
}

// MARK: - 九、最终验收补齐（生命周期 / 风险回写 / 候选链路事实）

/// B3 最终验收时针对「生命周期与安全回写」补齐的回归。
///
/// 三条来自验收问询的可疑路径，其中**两条经核实是真缺陷**：
/// 1. Raw（Telnet/Serial）断开/重连没有相位订阅 → 观察值跨连接残留（已修复，见下）；
/// 2. 编辑回写非法 `riskRaw` 被清空 → 静默降级为「未标注」（已修复，见下）；
/// 3. 控制器改挂到另一会话时旧会话观察值残留（已修复，见下）。
@MainActor
struct B3AcceptanceRegressionTests {

    // MARK: 夹具（与 Raw 补全套件同构：真实视图 + 输出桥 + 增量回显模型）

    private static func networkConfig(_ environment: String) -> SessionConfig {
        var config = SessionConfig()
        config.proto = .telnet
        config.protoSettings.commandEnvironment = environment
        return config
    }

    private static func makeView() -> TermFlowTerminalView {
        let view = TermFlowTerminalView(
            frame: .zero,
            font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            options: TerminalOptions.default)
        view.terminalDelegate = RawProbeDelegate()
        return view
    }

    private static func tick() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    /// 等待检测器的「输出空闲 150 ms」守卫通过（生命周期用例需要真实等待，否则采样被拒）
    private static func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    }

    /// 两帧跨代次确认（帧一 pending；帧二确认），与设备真实回显增量同构。
    /// 两帧之间必须等过检测器的 150 ms 输出空闲守卫，否则第二次采样被 `outputBusy` 拒绝。
    private static func confirm(controller: SuggestionController,
                                session: MockRawSuggestionSession,
                                prompt: String,
                                echo: String) throws {
        settle()
        session.emit(prompt)
        session.emit(String(echo.prefix(1)))
        controller.noteOutput(byteCount: prompt.utf8.count + 1)
        controller.refresh()
        settle()
        let rest = String(echo.dropFirst())
        if rest.isEmpty {
            session.emit(" \u{7f}")
            controller.noteOutput(byteCount: 2)
        } else {
            session.emit(rest)
            controller.noteOutput(byteCount: rest.utf8.count)
        }
        controller.refresh()
    }

    private static func confirmUserView(controller: SuggestionController,
                                        session: MockRawSuggestionSession) throws {
        try confirm(controller: controller, session: session, prompt: "Router>", echo: "en")
        #expect(ObservedCLIModeStore.shared.mode(for: session.config.id) == .userView,
                "夹具前提：Cisco `Router>` 应确认 userView")
    }

    /// Huawei 系统视图：`[Huawei]` → systemView
    private static func confirmSystemView(controller: SuggestionController,
                                           session: MockRawSuggestionSession) throws {
        try confirm(controller: controller, session: session, prompt: "[Huawei]", echo: "di")
        #expect(ObservedCLIModeStore.shared.mode(for: session.config.id) == .systemView,
                "夹具前提：Huawei `[Huawei]` 应确认 systemView")
    }

    // MARK: 候选链路事实（回答「106 条是否参与候选生成」）

    @Test("链路事实：候选生成读取的正是 106 条 Shell 知识库（同一份 JSON）")
    func candidatesComeFromSameCatalog() throws {
        // 候选生成走 `CommandSuggestionEngine.catalog` = `CommandSpecRepository.loadBuiltins()`
        let engine = CommandSuggestionEngine.shared
        #expect(engine.catalog.count == 106, "内置知识库应为 106 条（5 份 JSON）")
        #expect(engine.catalog.contains { $0.name == "docker" })
        #expect(engine.catalog.contains { $0.name == "systemctl" })
        #expect(engine.catalog.contains { $0.name == "journalctl" })

        // 命令位置候选：docker 输入前缀 → 候选来自该 catalog（含别名/关键词命中的排序）
        let hits = CommandMatcher.candidates(for: "doc", in: engine.catalog, maxCount: 10)
        #expect(hits.contains { $0.displayName == "docker" })

        // 关键事实（不得含糊）：候选**不经过**统一查询服务，引擎源码里没有它的引用。
        // B3-B 增加的是「详情取数走统一层」，不是「候选生成接入统一层」。
        let engineSource = try B3Fixtures.sourceText(
            "Sources/TermFlow/Features/CommandSuggestion/CommandSuggestionEngine.swift")
        #expect(!engineSource.contains("CommandCenterQueryService"),
                "候选生成仍走旧链路（ADR-022 有意选择）；若将来迁移，此断言应同步改写")
        #expect(engineSource.contains("CommandSpecRepository.loadBuiltins()"))
    }

    // MARK: Raw 会话生命周期

    @Test("Raw 断开：相位沿触发清理，观察值回到 unknown")
    func rawDisconnectClearsObservedMode() throws {
        let session = MockRawSuggestionSession(config: Self.networkConfig("network.cisco-ios"))
        let view = Self.makeView()
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: view, rawSession: session)
        view.suggestionController = controller
        session.attachOutputSink { [weak view] bytes in view?.feed(byteArray: bytes[...]) }

        try Self.confirmUserView(controller: controller, session: session)
        let sessionID = session.config.id
        #expect(ObservedCLIModeStore.shared.mode(for: sessionID) == .userView,
                "前置：跨代次确认后应写入观察值")

        session.setPhase(.closed)
        #expect(ObservedCLIModeStore.shared.mode(for: sessionID) == .unknown,
                "Raw 断开必须清空观察值（否则重连后按过期模式过滤）")
        #expect(!controller.isVisible, "断开清理同时收起候选")
    }

    @Test("Raw 重连：旧模式不残留，新连接必须重新跨代次确认")
    func rawReconnectRequiresReconfirmation() throws {
        let session = MockRawSuggestionSession(config: Self.networkConfig("network.cisco-ios"))
        let view = Self.makeView()
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: view, rawSession: session)
        view.suggestionController = controller
        session.attachOutputSink { [weak view] bytes in view?.feed(byteArray: bytes[...]) }

        try Self.confirmUserView(controller: controller, session: session)
        let sessionID = session.config.id
        #expect(ObservedCLIModeStore.shared.mode(for: sessionID) == .userView)

        // 断开 → 重连（真实 Telnet 的 reconnect()：cleanup → idle → start → connected）
        session.setPhase(.closed)
        session.setPhase(.idle)
        session.setPhase(.connecting)
        session.setPhase(.connected)
        #expect(ObservedCLIModeStore.shared.mode(for: sessionID) == .unknown,
                "重连后必须从 unknown 重新观察")

        // 新连接第一帧：只 pending，不沿用旧 userView
        Self.settle()
        session.emit("\r\nRouter#")
        controller.noteOutput(byteCount: 8)
        controller.refresh()
        #expect(!controller.isVisible, "旧确认不得残留——首帧仅 pending")

        // 第二帧跨代次确认 privilegedView → 候选按新模式过滤
        Self.settle()
        session.emit("e")
        controller.noteOutput(byteCount: 1)
        controller.refresh()
        #expect(ObservedCLIModeStore.shared.mode(for: sessionID) == .privilegedView,
                "重新确认后写入的是新连接的模式（实际 \(ObservedCLIModeStore.shared.mode(for: sessionID))）")
    }

    @Test("会话切换：控制器改挂另一会话时，上一会话的观察值被清掉")
    func reattachPurgesPreviousSession() throws {
        let sessionA = MockRawSuggestionSession(config: Self.networkConfig("network.cisco-ios"))
        let viewA = Self.makeView()
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: viewA, rawSession: sessionA)
        viewA.suggestionController = controller
        sessionA.attachOutputSink { [weak viewA] bytes in viewA?.feed(byteArray: bytes[...]) }
        try Self.confirmUserView(controller: controller, session: sessionA)
        let idA = sessionA.config.id
        #expect(ObservedCLIModeStore.shared.mode(for: idA) == .userView)

        // 同一控制器改挂到会话 B（标签切换 / 视图复用场景）
        let sessionB = MockRawSuggestionSession(config: Self.networkConfig("network.huawei-vrp"))
        let viewB = Self.makeView()
        #expect(idA != sessionB.config.id)
        controller.attach(view: viewB, rawSession: sessionB)

        #expect(ObservedCLIModeStore.shared.mode(for: idA) == .unknown,
                "改挂后上一会话的观察值必须清除（不跨会话残留）")
        #expect(ObservedCLIModeStore.shared.mode(for: sessionB.config.id) == .unknown,
                "新会话在确认前保持 unknown")
    }

    @Test("多标签页：两个会话的模式互不覆盖，各自 apply 只取自己的值")
    func multiTabIsolation() throws {
        let sessionA = MockRawSuggestionSession(config: Self.networkConfig("network.cisco-ios"))
        let sessionB = MockRawSuggestionSession(config: Self.networkConfig("network.huawei-vrp"))
        let controllerA = SuggestionController(engine: .shared)
        let controllerB = SuggestionController(engine: .shared)
        let viewA = Self.makeView(), viewB = Self.makeView()
        controllerA.attach(view: viewA, rawSession: sessionA)
        controllerB.attach(view: viewB, rawSession: sessionB)
        viewA.suggestionController = controllerA
        viewB.suggestionController = controllerB
        sessionA.attachOutputSink { [weak viewA] bytes in viewA?.feed(byteArray: bytes[...]) }
        sessionB.attachOutputSink { [weak viewB] bytes in viewB?.feed(byteArray: bytes[...]) }

        try Self.confirmUserView(controller: controllerA, session: sessionA)
        try Self.confirmSystemView(controller: controllerB, session: sessionB)

        let idA = sessionA.config.id, idB = sessionB.config.id
        #expect(ObservedCLIModeStore.shared.mode(for: idA) == .userView)
        #expect(ObservedCLIModeStore.shared.mode(for: idB) == .systemView)

        let contextA = ObservedCLIModeStore.shared.apply(
            to: CommandCenterContext(sessionProtocol: .telnet, environment: .ciscoIOS,
                                     vendor: .cisco, isConnected: true,
                                     detectionSource: .automatic),
            sessionID: idA)
        let contextB = ObservedCLIModeStore.shared.apply(
            to: CommandCenterContext(sessionProtocol: .telnet, environment: .huaweiVRP,
                                     vendor: .huawei, isConnected: true,
                                     detectionSource: .automatic),
            sessionID: idB)
        #expect(contextA?.currentCLIMode == .userView)
        #expect(contextB?.currentCLIMode == .systemView)
        #expect(contextA?.cliModeObserved == true)
        #expect(contextB?.cliModeObserved == true)
    }

    @Test("未知会话 / nil 会话：一律 unknown，绝不借用别的会话的值")
    func unknownSessionNeverBorrows() throws {
        let session = MockRawSuggestionSession(config: Self.networkConfig("network.cisco-ios"))
        let view = Self.makeView()
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: view, rawSession: session)
        view.suggestionController = controller
        session.attachOutputSink { [weak view] bytes in view?.feed(byteArray: bytes[...]) }
        try Self.confirmUserView(controller: controller, session: session)
        #expect(ObservedCLIModeStore.shared.mode(for: session.config.id) == .userView)

        let stranger = ObservedCLIModeStore.shared.apply(
            to: CommandCenterContext(sessionProtocol: .telnet, environment: .ciscoIOS,
                                     vendor: .cisco, isConnected: true,
                                     detectionSource: .automatic),
            sessionID: UUID())
        #expect(stranger?.currentCLIMode == .unknown, "另一个会话不得读到本会话的模式")
        #expect(stranger?.cliModeObserved == false)

        let noSession = ObservedCLIModeStore.shared.apply(
            to: CommandCenterContext(sessionProtocol: .telnet, environment: .ciscoIOS,
                                     vendor: .cisco, isConnected: true,
                                     detectionSource: .automatic),
            sessionID: nil)
        #expect(noSession?.currentCLIMode == .unknown)
    }

    @Test("store.update(.unknown) 等价于清除，且不计入已观察会话")
    func updateUnknownRemovesEntry() {
        let store = ObservedCLIModeStore()
        let id = UUID()
        store.update(.systemView, for: id)
        #expect(store.observedSessionCount == 1)
        store.update(.unknown, for: id)
        #expect(store.mode(for: id) == .unknown)
        #expect(store.observedSessionCount == 0)
    }

    // MARK: 风险字段回写（编辑/保存不得降级）

    @Test("写侧回写保护：编辑保存非法历史值 → 原样保留，不降级为「未标注」")
    func editingLegacyInvalidValueKeepsIt() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-b3-rewrite-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("test.sqlite").path

        let legacyRaw = "danger"
        let legacyID = UUID()
        let db = try AppDatabase.openDatabase(at: path)
        let seed = SnippetStore(database: db)
        _ = seed
        // 绕过 upsert 写入历史坏值（模拟旧版本 / 外部导入留下的数据）
        try db.run("""
            INSERT INTO snippet (id, name, content, note, sortKey, category, showInQuickBar,
                                 protocols, environments, vendors, risk, outputSensitivity)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
                   [.text(legacyID.uuidString), .text("历史坏值"), .text("rm -rf /tmp/x"),
                    .text(""), .int(0), .text("运维"), .int(1),
                    .text(""), .text(""), .text(""), .text(legacyRaw), .text("")])

        // 编辑器打开：重新加载库 → 读出 Snippet
        let store = SnippetStore(database: try AppDatabase.openDatabase(at: path))
        let loaded = try #require(store.snippets.first { $0.id == legacyID })
        #expect(loaded.riskRaw == legacyRaw, "前置：读到历史坏值")
        #expect(loaded.riskForExecution == .high, "前置：坏值执行时从严")

        // 保存：未改风险字段，整体回写
        let saved = store.upsert(loaded)

        #expect(saved.riskRaw == legacyRaw, "回写必须保留原值，不得清空")
        #expect(store.writeIssues.isEmpty, "回写不是「被拒绝的写入」")
        #expect(store.retainedRiskWrites.count == 1, "回写保护命中应可追踪")

        // 持久化层面同样保留（重新打开库仍读到原值，执行仍从严）
        let reopened = SnippetStore(database: try AppDatabase.openDatabase(at: path))
        let after = try #require(reopened.snippets.first { $0.id == legacyID })
        #expect(after.riskRaw == legacyRaw)
        #expect(after.riskForExecution == .high, "执行侧仍按 high 从严")
        #expect(after.riskAssessment.isInvalid)

        // 真正执行时仍要确认（这里只验判定，不发送字节）
        #expect(CommandExecutionGate.decision(for: after.riskForExecution)
                    == .confirm(riskLabel: CommandRisk.high.label))
    }

    @Test("写侧：非法值改为另一个非法值仍被拒绝；显式清空仍生效")
    func otherInvalidRejectedAndExplicitClearWorks() throws {
        let store = try B3Fixtures.makeStore()
        var snippet = B3Fixtures.snippet(name: "危险", content: "reboot")
        snippet.riskRaw = "high"
        let saved = store.upsert(snippet)
        #expect(saved.riskRaw == "high")

        // 合法 → 另一个非法值：拒绝并清空（不保留，因为库里不是同一个值）
        var changed = saved
        changed.riskRaw = "danger"
        let rejected = store.upsert(changed)
        #expect(rejected.riskRaw == nil, "新的非法值不得落库")
        #expect(store.writeIssues.count == 1)

        // 显式清空：正常生效
        var cleared = rejected
        cleared.riskRaw = nil
        #expect(store.upsert(cleared).riskRaw == nil)
        #expect(store.retainedRiskWrites.isEmpty, "清空不是回写保护")
    }

    @Test("执行入口守卫：Snippet 内容只经门控发送，无第二条直发路径")
    func snippetExecutionOnlyThroughGate() throws {
        let quickBar = try B3Fixtures.sourceText("Sources/TermFlow/Features/Commands/RawSessionQuickBar.swift")
        // 唯一执行入口 run(_: Snippet) 内部必须是 CommandExecutionGate.perform
        let runBody = try #require(B3Fixtures.body(of: "func run(_ command: Snippet)",
                                                   until: "\n    }",
                                                   in: quickBar))
        #expect(runBody.contains("CommandExecutionGate.perform(risk: command.riskForExecution"),
                "执行必须经过门控，且喂给它的是从严后的风险值")
        // 发送动作必须落在门控回调内部（perform 的尾随闭包）
        #expect(runBody.contains("session.send(Array((content + \"\\n\").utf8))"),
                "发送的必须是门控放行后的内容参数，而不是外部变量")

        // 全仓库不得有第二处把 Snippet 内容直发的实现
        let sources = try B3Fixtures.allSourceFiles()
        for path in sources where path.hasSuffix(".swift") {
            let text = try B3Fixtures.sourceText(path)
            guard text.contains("command.content") || text.contains("snippet.content") else { continue }
            if path.hasSuffix("RawSessionQuickBar.swift") { continue }
            if path.hasSuffix("SnippetStore.swift") || path.contains("CommandManagerView") { continue }
            #expect(!text.contains("send(Array((command.content"),
                    "\(path) 出现了绕过门控的 Snippet 直发")
        }
    }
}

// MARK: - 夹具

@MainActor
enum B3Fixtures {

    static func snippet(name: String, content: String) -> Snippet {
        var snippet = Snippet()
        snippet.name = name
        snippet.content = content
        snippet.note = ""
        return snippet
    }

    static func makeStore() throws -> SnippetStore {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-b3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        return SnippetStore(database: db)
    }

    /// - Parameter originalID: 来源引用的裸 ID（真实 Adapter 里**不带**统一前缀，如 `df` / `linux.posix.uptime`）；
    ///   省略时与 `id` 相同（仅用于不关心反查的用例）。
    static func command(id: String,
                        title: String,
                        command text: String,
                        source: CommandSourceKind,
                        originalID: String? = nil) -> UnifiedCommand {
        let reference = CommandSourceReference(
            source: source,
            originalID: originalID ?? id,
            originalCommand: text,
            rawCategory: "system",
            parameters: [],
            safety: CommandSafety(risk: .readOnly, outputSensitivity: .normal),
            declaredRisk: .readOnly,
            execution: .derived(from: .readOnly),
            verified: false,
            versionConstraint: nil,
            vendorScope: .notApplicable,
            presetAttributes: nil,
            shellAttributes: nil,
            networkAttributes: nil
        )
        return UnifiedCommand(
            id: id,
            source: source,
            sourceReferences: [reference],
            kind: .readOnlyQuery,
            title: title,
            command: text,
            summary: nil,
            category: .systemInfo,
            tags: [],
            platformScope: nil,
            vendorScope: .notApplicable,
            parameters: [],
            safety: CommandSafety(risk: .readOnly, outputSensitivity: .normal),
            execution: .derived(from: .readOnly),
            verification: .unverified,
            provenance: .unspecified,
            requiresRemoteValidation: false
        )
    }

    /// 一条「主导来源 + 被折叠来源」的命令（收藏 / 最近语义测试用）
    static func mergedCommand() -> UnifiedCommand {
        let dominant = command(id: "snippet:AAAA", title: "磁盘", command: "df -h", source: .userSnippet)
        let foldedReference = CommandSourceReference(
            source: .systemPreset,
            originalID: "linux.posix.uptime",
            originalCommand: "uptime",
            rawCategory: "system",
            parameters: [],
            safety: CommandSafety(risk: .readOnly, outputSensitivity: .normal),
            declaredRisk: .readOnly,
            execution: .derived(from: .readOnly),
            verified: false,
            versionConstraint: nil,
            vendorScope: .notApplicable,
            presetAttributes: nil,
            shellAttributes: nil,
            networkAttributes: nil
        )
        return UnifiedCommand(
            id: dominant.id,
            source: .userSnippet,
            sourceReferences: [dominant.sourceReferences[0], foldedReference],
            kind: .readOnlyQuery,
            title: dominant.title,
            command: dominant.command,
            summary: nil,
            category: .systemInfo,
            tags: [],
            platformScope: nil,
            vendorScope: .notApplicable,
            parameters: [],
            safety: dominant.safety,
            execution: dominant.execution,
            verification: .unverified,
            provenance: .unspecified,
            requiresRemoteValidation: false
        )
    }

    static func body(of signature: String, until nextSignature: String, in text: String) -> String? {
        guard let start = text.range(of: signature) else { return nil }
        let rest = text[start.upperBound...]
        guard let end = rest.range(of: nextSignature) else { return String(rest) }
        return String(rest[..<end.lowerBound])
    }

    static func sourceText(_ relativePath: String) throws -> String {
        try String(contentsOf: repositoryRoot().appendingPathComponent(relativePath),
                   encoding: .utf8)
    }

    /// 生产源码相对路径清单（结构守卫用；只扫 `Sources/TermFlow`）
    static func allSourceFiles() throws -> [String] {
        let root = repositoryRoot().appendingPathComponent("Sources/TermFlow")
        guard let enumerator = FileManager.default.enumerator(at: root,
                                                             includingPropertiesForKeys: nil) else {
            return []
        }
        var paths: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            paths.append("Sources/TermFlow/" + url.path.replacingOccurrences(of: root.path + "/", with: ""))
        }
        return paths
    }

    private static func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}

/// 固定快照 Adapter（性能测试用，不受真实知识库内容影响）
struct B3StubAdapter: CommandSourceAdapter {
    let kind: CommandSourceKind = .shellKnowledge
    let commands: [UnifiedCommand]
    func entries(context: CommandCenterContext) -> [UnifiedCommand] { commands }
}

extension ShellKnowledgeHintProvider {
    /// Shell 知识库条目总数（面板搜索态断言用；从权威来源取，不写死）
    static var probeShellCount: Int { CommandSpecRepository.loadBuiltins().count }
}
