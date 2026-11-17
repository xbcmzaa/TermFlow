import Foundation
import Testing
@testable import TermFlow

// MARK: - B1-A：统一命令 → 面板条目映射测试
//
// 本套测试只验证**映射层**，不接任何调用方（面板仍走 `makeItems`）。
//
// 核心手法：**同一份来源数据，两条路径各产出一次 `QuickCommandItem`，直接比较值相等**。
//   - 路径 A（现状）：`QuickCommandCatalog.makeItems(...)`
//   - 路径 B（统一层）：`Adapter.entries(context:)` → `QuickCommandCatalog.items(from:)`
// `QuickCommandItem` 是 `Hashable` 值类型，`==` 覆盖全部 13 个字段 ——
// 任何字段漂移（分类、风险徽标、验证状态、标签、厂商文案…）都会让断言失败，
// 不依赖人工逐字段比对，也不允许「差不多相等」。

@Suite("统一命令 → 面板条目映射（B1-A）")
struct QuickCommandCatalogUnifiedTests {

    // MARK: - 夹具

    /// Linux SSH 上下文（预置五道门全部可通过）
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

    static func makePreset(id: String = "linux.posix.uptime",
                           name: String = "系统运行时长",
                           commandTemplate: String = "uptime",
                           description: String = "查看开机时长与负载",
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

    /// 路径 A：现状面板取数（预置假设已按 visible 过滤，这里直接给已匹配的预置）
    static func legacyItems(snippets: [Snippet],
                            presets: [PresetCommand],
                            context: CommandCenterContext) -> [QuickCommandItem] {
        QuickCommandCatalog.makeItems(snippets: snippets, presets: presets, context: context)
    }

    /// 路径 B：统一层取数（Adapter → 映射）
    static func unifiedItems(snippets: [Snippet],
                             presets: [PresetCommand],
                             context: CommandCenterContext) -> [QuickCommandItem] {
        let commands = UserSnippetAdapter(snippets: snippets).entries(context: context)
            + PresetCommandAdapter(presets: presets).entries(context: context)
        return QuickCommandCatalog.items(from: commands)
    }

    // MARK: - TCR-5 黄金用例：逐字段等价

    @Test("TCR-5 自定义命令：统一映射与 makeItems 逐字段完全相等")
    func snippetGoldenEqualsLegacy() {
        let context = Self.linuxContext()
        let snippet = Self.makeSnippet(riskRaw: "low", outputSensitivityRaw: "sensitive")

        let legacy = Self.legacyItems(snippets: [snippet], presets: [], context: context)
        let unified = Self.unifiedItems(snippets: [snippet], presets: [], context: context)

        #expect(unified.count == 1)
        #expect(unified == legacy, "13 个字段任一漂移都会在这里失败")

        // 关键字段的可读性断言（失败时能立刻看出是哪个语义）
        let item = unified[0]
        #expect(item.id == "snippet:11111111-2222-3333-4444-555555555555")
        #expect(item.name == "查看磁盘")
        #expect(item.detail == "磁盘占用")
        #expect(item.content == "df -h")
        #expect(item.source == .custom)
        #expect(item.tags.isEmpty)
        #expect(item.platformLabel == "linux.posix")
        #expect(item.vendorLabel == "linux")
        #expect(item.riskLabel == "低风险")
        #expect(item.isSensitive)
        #expect(!item.requiresParameters)
    }

    @Test("TCR-5 系统预置：统一映射与 makeItems 逐字段完全相等")
    func presetGoldenEqualsLegacy() {
        let context = Self.linuxContext()
        let preset = Self.makePreset(verified: false, tags: ["基础", "状态"])

        let legacy = Self.legacyItems(snippets: [], presets: [preset], context: context)
        let unified = Self.unifiedItems(snippets: [], presets: [preset], context: context)

        #expect(unified.count == 1)
        #expect(unified == legacy)

        let item = unified[0]
        #expect(item.id == "preset:linux.posix.uptime")
        #expect(item.source == .system)
        #expect(item.category == .systemInfo)
        #expect(item.riskLabel == "只读")
        #expect(item.tags == ["基础", "状态"])
        #expect(!item.verified, "预置的 verified 必须跟随来源，不得被映射层改写")
    }

    // MARK: - 规则 ②：风险徽标（不得把「未标注」变成「只读」）

    @Test("未标注风险的自定义命令：无风险徽标（与现状一致）")
    func snippetWithoutRiskHasNoBadge() {
        let context = Self.linuxContext()
        let snippet = Self.makeSnippet(riskRaw: nil)

        let item = Self.unifiedItems(snippets: [snippet], presets: [], context: context)[0]
        #expect(item.riskLabel == nil, "未标注 ≠ 只读；兜底的 .readOnly 不得变成徽标")

        let command = UserSnippetAdapter(snippets: [snippet]).entries(context: context)[0]
        #expect(command.safety.risk == .readOnly, "安全判定仍用兜底值")
        #expect(command.rawRisk == nil, "展示用的原始标注为 nil")
    }

    @Test("显式标注只读的自定义命令：显示「只读」（现状如此，不可与未标注合并）")
    func snippetWithExplicitReadOnlyShowsBadge() {
        let context = Self.linuxContext()
        // 「复制为自定义命令」会把预置的 risk 写进新命令 → 显式只读在真实数据中存在
        let snippet = Self.makeSnippet(riskRaw: "readOnly")

        let item = Self.unifiedItems(snippets: [snippet], presets: [], context: context)[0]
        #expect(item.riskLabel == "只读")
        #expect(item == Self.legacyItems(snippets: [snippet], presets: [], context: context)[0])
    }

    @Test("高风险标注：徽标为「高风险」，且执行策略仍为 neverAutoExecute")
    func highRiskBadgeAndExecutionPolicy() {
        let context = Self.linuxContext()
        let snippet = Self.makeSnippet(riskRaw: "high")
        let command = UserSnippetAdapter(snippets: [snippet]).entries(context: context)[0]

        #expect(command.rawRisk == .high)
        #expect(command.safety.requiresConfirmation)
        // 高风险 → `requireConfirmation`（不是 `neverAutoExecute`：两者语义不同，见 ADR-008）
        #expect(command.execution == .requireConfirmation)
        #expect(!command.permitsAutomaticExecution, "Phase A Adapter 不得产出自动执行授权")
        #expect(Self.unifiedItems(snippets: [snippet], presets: [], context: context)[0].riskLabel == "高风险")
    }

    // MARK: - 规则 ③：验证状态（Snippet 恒 true）

    @Test("TCR-4 自定义命令 verified 恒 true（不因来源无字段而出现「待验证」）")
    func snippetAlwaysVerifiedInPanel() {
        let context = Self.linuxContext()
        let command = UserSnippetAdapter(snippets: [Self.makeSnippet()]).entries(context: context)[0]
        #expect(command.verification == .unverified, "统一层：来源无 verified 字段 → 不推断为已验证")

        let item = QuickCommandCatalog.items(from: [command])[0]
        #expect(item.verified, "面板层：自定义命令无「待验证」概念，保持现状 true")
    }

    @Test("TCR-4 预置命令 verified 跟随来源（true / false 两态都不改写）")
    func presetVerifiedFollowsSource() {
        #expect(QuickCommandCatalog.items(from: PresetCommandAdapter(presets: [Self.makePreset(verified: true)])
            .entries(context: Self.linuxContext()))[0].verified)
        #expect(!QuickCommandCatalog.items(from: PresetCommandAdapter(presets: [Self.makePreset(verified: false)])
            .entries(context: Self.linuxContext()))[0].verified)
    }

    // MARK: - 规则 ①：分类（不得被 G8 细分拖走）

    @Test("自定义命令分类：面板仍是「自定义」，不被统一层 G8 细分改到「系统信息」")
    func snippetCategoryStaysCustom() {
        let context = Self.linuxContext()
        for (snippetCategory, unifiedCategory) in [("运维", UnifiedCommandCategory.systemInfo),
                                                   ("部署", .packages),
                                                   ("监控", .cpuMemory),
                                                   ("网络", .network)] {
            let snippet = Self.makeSnippet(category: snippetCategory)
            let command = UserSnippetAdapter(snippets: [snippet]).entries(context: context)[0]
            #expect(command.category == unifiedCategory, "统一层按 G8 细分（\(snippetCategory)）")

            let item = QuickCommandCatalog.items(from: [command])[0]
            #expect(item.category == .custom,
                    "面板现状：\(snippetCategory) 未命中面板映射表 → .custom；直译统一分类会造成分类漂移")
        }
    }

    @Test("预置命令分类：两路径都走同一张映射表")
    func presetCategoryDelegatesToPanelTable() {
        let context = Self.linuxContext()
        for (category, expected) in [("基础信息", QuickCommandCategory.systemInfo),
                                     ("网络诊断", .network),
                                     ("进程与资源", .processes),
                                     ("服务与日志", .services),
                                     ("文件与磁盘", .diskFiles),
                                     ("完全未知分类", .systemInfo)] {
            let preset = Self.makePreset(id: "t.\(category)", category: category)
            let unified = Self.unifiedItems(snippets: [], presets: [preset], context: context)
            let legacy = Self.legacyItems(snippets: [], presets: [preset], context: context)
            #expect(unified[0].category == expected)
            #expect(unified == legacy)
        }
    }

    // MARK: - TCR-6：14 类同构

    @Test("TCR-6 两套分类枚举 rawValue 逐一同构（14 类全覆盖）")
    func categoryEnumsAreIsomorphic() {
        let quick = QuickCommandCategory.allCases.map(\.rawValue)
        let unified = UnifiedCommandCategory.allCases.map(\.rawValue)
        #expect(quick.count == 14)
        #expect(unified.count == 14)
        #expect(Set(quick) == Set(unified))

        for raw in quick {
            #expect(QuickCommandCategory(rawValue: raw) != nil)
            #expect(UnifiedCommandCategory(rawValue: raw) != nil)
            // 展示名必须委托同一份文案（不复制第二套标签）
            #expect(UnifiedCommandCategory(rawValue: raw)?.label == QuickCommandCategory(rawValue: raw)?.label)
        }
    }

    // MARK: - 顺序：映射层不改序

    @Test("映射层保持输入顺序（排序属 B1-B，本层不重排）")
    func mappingPreservesInputOrder() {
        let context = Self.linuxContext()
        let snippets = [Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000001", content: "a"),
                        Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000002", content: "b"),
                        Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000003", content: "c")]
        let presets = [Self.makePreset(id: "p.1", commandTemplate: "x"),
                       Self.makePreset(id: "p.2", commandTemplate: "y")]

        let commands = UserSnippetAdapter(snippets: snippets).entries(context: context)
            + PresetCommandAdapter(presets: presets).entries(context: context)
        let inputIDs = commands.map(\.id)
        let outputIDs = QuickCommandCatalog.items(from: commands).map(\.id)

        #expect(outputIDs == inputIDs, "映射层只做字段翻译，绝不重排")
        #expect(outputIDs.count == 5)
    }

    @Test("空输入返回空数组（不构造占位项）")
    func emptyInputYieldsEmptyOutput() {
        #expect(QuickCommandCatalog.items(from: []).isEmpty)
    }

    // MARK: - 标签语义

    @Test("平台标签只取环境维度：仅声明协议的命令不产生标签")
    func platformLabelUsesEnvironmentsOnly() {
        let context = Self.linuxContext()
        // 仅有协议、无环境：现状面板标签为 nil（标签只拼 environments）
        let snippets = [Self.makeSnippet(id: "BBBBBBBB-0000-0000-0000-000000000001",
                                         content: "only-protocols",
                                         environmentsRaw: nil),
                        Self.makeSnippet(id: "BBBBBBBB-0000-0000-0000-000000000002",
                                         content: "two-environments",
                                         environmentsRaw: "linux.posix,generic.terminal")]

        let unified = Self.unifiedItems(snippets: snippets, presets: [], context: context)
        let legacy = Self.legacyItems(snippets: snippets, presets: [], context: context)

        #expect(unified[0].platformLabel == nil)
        #expect(unified[1].platformLabel == "generic.terminal/linux.posix", "排序后 / 连接，与现状一致")
        #expect(unified == legacy)
    }

    @Test("厂商标签：自定义取声明首元素，预置空→nil / 单→名称 / 多→「多厂商」")
    func vendorLabelRules() {
        // 自定义：单厂商
        let context = Self.linuxContext()
        let snippetItem = Self.unifiedItems(snippets: [Self.makeSnippet()], presets: [], context: context)[0]
        #expect(snippetItem.vendorLabel == "linux")

        // 自定义：未限定厂商 → nil
        let openSnippet = Self.makeSnippet(content: "ls", vendorsRaw: nil)
        #expect(Self.unifiedItems(snippets: [openSnippet], presets: [], context: context)[0].vendorLabel == nil)

        // 预置：单厂商 / 多厂商（cisco 上下文下两台厂商集合都能匹配）
        let ciscoContext = Self.linuxContext(vendor: .cisco)
        let single = Self.makePreset(id: "p.single", commandTemplate: "show version",
                                     environments: [.linuxPosix], vendors: [.cisco])
        #expect(Self.unifiedItems(snippets: [], presets: [single], context: ciscoContext)[0].vendorLabel == "cisco")
        let multi = Self.makePreset(id: "p.multi", commandTemplate: "show clock",
                                    environments: [.linuxPosix], vendors: [.cisco, .huawei])
        #expect(Self.unifiedItems(snippets: [], presets: [multi], context: ciscoContext)[0].vendorLabel == "多厂商")
    }

    // MARK: - 其余字段

    @Test("参数需求与敏感输出：两路径一致")
    func parametersAndSensitivity() {
        let context = Self.linuxContext()
        let parameter = CommandParameter(name: "接口", placeholder: "{IF}", type: .text)
        let parameterized = Self.makePreset(id: "p.param", commandTemplate: "show interface {IF}",
                                            outputSensitivity: .sensitive,
                                            parameters: [parameter])

        let unified = Self.unifiedItems(snippets: [], presets: [parameterized], context: context)
        let legacy = Self.legacyItems(snippets: [], presets: [parameterized], context: context)

        #expect(unified[0].requiresParameters)
        #expect(unified[0].isSensitive)
        #expect(unified == legacy)
    }

    @Test("说明为空时 detail 为空字符串（不是占位文案）")
    func emptyDetailStaysEmptyString() {
        let context = Self.linuxContext()
        let preset = Self.makePreset(id: "p.nodesc", commandTemplate: "whoami", description: "")
        let item = Self.unifiedItems(snippets: [], presets: [preset], context: context)[0]
        #expect(item.detail.isEmpty)
        #expect(item == Self.legacyItems(snippets: [], presets: [preset], context: context)[0])
    }

    // MARK: - 组合等价：经查询服务仍与现状一致（集合层）

    @Test("经统一查询服务取数：条目集合与现状完全一致（逐条值相等）")
    func queryServiceProducesSameItemsAsLegacy() throws {
        let context = Self.linuxContext()
        let snippets = [
            Self.makeSnippet(id: "CCCCCCCC-0000-0000-0000-000000000001", content: "df -h"),
            Self.makeSnippet(id: "CCCCCCCC-0000-0000-0000-000000000002", content: "free -m",
                             category: "监控", riskRaw: "low"),
            Self.makeSnippet(id: "CCCCCCCC-0000-0000-0000-000000000003", content: "journalctl -xe",
                             note: "", category: "部署"),
            Self.makeSnippet(id: "CCCCCCCC-0000-0000-0000-000000000004", content: "ip addr",
                             category: "网络"),
        ]
        let presets = [
            Self.makePreset(id: "p.1", commandTemplate: "uptime"),
            Self.makePreset(id: "p.2", commandTemplate: "ps aux", category: "进程与资源",
                            tags: ["process"]),
            Self.makePreset(id: "p.3", commandTemplate: "systemctl status {UNIT}",
                            category: "服务与日志",
                            parameters: [CommandParameter(name: "服务", placeholder: "{UNIT}", type: .text)]),
        ]

        // 现状路径：面板收到的预置已按 `visible(in:isEnabled:)` 过滤。
        // 这里用同一条表达式过滤**注入的快照**（`visible` 固定作用于 `Library.all`，无法注入夹具）。
        let visiblePresets = presets.filter { $0.matches(context) }
        let legacy = Self.legacyItems(snippets: snippets,
                                      presets: visiblePresets,
                                      context: context)
        #expect(visiblePresets.count == presets.count, "夹具预置必须全部匹配上下文，否则测的不是映射")

        // 统一路径（B1 的 sourceKinds 固定为两类）
        let service = CommandCenterQueryService(snippets: snippets, presets: presets)
        let commands = service.query(CommandQuery(sourceKinds: [.userSnippet, .systemPreset]),
                                     context: context)
        let unified = QuickCommandCatalog.items(from: commands)

        #expect(unified.count == legacy.count, "条目数量必须一致（不多不少）")
        #expect(unified.map(\.id).sorted() == legacy.map(\.id).sorted(), "ID 集合一致")

        // 同一条命令的两条路径结果逐字段相等（顺序差异属 B1-B，不在本层断言）
        for item in unified {
            let identifier = item.id
            guard let counterpart = legacy.first(where: { $0.id == identifier }) else {
                Issue.record("统一层不得凭空产生条目：\(identifier)")
                continue
            }
            if counterpart != item {
                Issue.record("字段映射发生漂移：\(identifier)")
            }
        }
    }

    // MARK: - 已知阻断项：去重会折叠「预置 + 其复制品」

    @Test("已知：同命令同厂商的预置与自定义命令会被去重折叠为 1 条（B1-C 前必须决策）")
    func deduplicationCollapsesCopiedPreset() {
        let context = Self.linuxContext()
        // 真实场景：「复制为自定义命令」产出与预置同命令、同厂商的自定义命令
        let snippet = Self.makeSnippet(content: "uptime", vendorsRaw: "linux")
        let preset = Self.makePreset(id: "p.uptime", commandTemplate: "uptime")

        let legacy = Self.legacyItems(snippets: [snippet], presets: [preset], context: context)
        #expect(legacy.count == 2, "现状面板：自定义与内置各一条")

        let service = CommandCenterQueryService(snippets: [snippet], presets: [preset])
        let commands = service.query(CommandQuery(sourceKinds: [.userSnippet, .systemPreset]),
                                     context: context)
        let unified = QuickCommandCatalog.items(from: commands)

        #expect(commands.count == 1, "统一层按「命令文本 + 厂商」折叠")
        #expect(commands[0].source == .userSnippet, "用户自定义优先级最高 → 成为主导来源")
        #expect(commands[0].sourceReferences.count == 2, "被折叠的预置来源仍完整保留在引用里")
        #expect(unified.count == 1)

        // 记录差异：这正是 B1-C 必须先解决的口径问题（详见 B1-A 报告「阻断项」）
        #expect(unified.count != legacy.count)
    }
}
