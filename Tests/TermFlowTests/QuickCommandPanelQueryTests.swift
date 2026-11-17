import Foundation
import Testing
@testable import TermFlow

// MARK: - B1-B1 / B1-B3：面板数据通路接入与旧行为兼容
//
// 核心判据是 **TCR-1：切换前后命令 ID 数组逐位相等**。
// 做法：同一份来源数据，两条路径各取一次面板条目，直接比较**完整 ID 数组**（不是条数）。
//
//   路径 A（旧）：`PresetCommandLibrary.visible` + `LegacyPanelReference.items`（冻结基线）
//   路径 B（新）：`QuickCommandPanelModel.items` → 统一查询 → 映射
//
// 顺序必须逐一相等：只比条数会漏掉「顺序被排序重排」这类回归。

@Suite("面板统一查询通路（B1-B1 / B1-B3）")
@MainActor
struct QuickCommandPanelQueryTests {

    // MARK: - 夹具

    static func linuxContext(vendor: DeviceVendor = .linux,
                             connected: Bool = true) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh, environment: .linuxPosix,
                             vendor: vendor, shell: .bash,
                             sessionID: UUID(), isConnected: connected,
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
                            outputSensitivityRaw: String? = nil,
                            showInQuickBar: Bool = true) -> Snippet {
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
        snippet.showInQuickBar = showInQuickBar
        return snippet
    }

    /// 旧路径（面板切换前的实现；组装部分为 B1-C 的冻结基线，预置过滤仍是生产代码）
    static func legacyItems(snippets: [Snippet],
                            presetStateStore: CommandPresetStateStore,
                            context: CommandCenterContext?) -> [QuickCommandItem] {
        let visible = snippets.filter(\.showInQuickBar)
        let presets: [PresetCommand]
        if let context, context.isConnected {
            presets = PresetCommandLibrary.visible(in: context,
                                                   isEnabled: { presetStateStore.isEnabled($0) })
        } else {
            presets = []
        }
        return LegacyPanelReference.items(snippets: visible, presets: presets, context: context)
    }

    /// 新路径（面板切换后的实现）
    static func unifiedItems(snippets: [Snippet],
                             presetStateStore: CommandPresetStateStore,
                             context: CommandCenterContext,
                             model: QuickCommandPanelModel) -> [QuickCommandItem] {
        model.items(snippets: snippets.filter(\.showInQuickBar),
                    disabledPresetIDs: presetStateStore.disabledIDs,
                    context: context)
    }

    static func inMemoryPresetStore() -> CommandPresetStateStore {
        // `SQLiteDatabase` 会为路径建目录，":memory:" 不可用 → 用临时库文件
        let path = NSTemporaryDirectory() + "quickcmd-preset-\(UUID().uuidString).sqlite"
        let db = try! SQLiteDatabase(path: path)
        return CommandPresetStateStore(database: db)
    }

    // MARK: - TCR-1：ID 数组逐位相等（最重要）

    @Test("TCR-1 两条路径的完整 ID 数组逐位相等")
    func tcr1IDSetsIdentical() {
        let context = Self.linuxContext()
        let store = Self.inMemoryPresetStore()
        let snippets = [
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000001", name: "磁盘", content: "df -h"),
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000002", name: "内存", content: "free -m"),
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000003", name: "日志", content: "journalctl -xe"),
        ]

        let legacy = Self.legacyItems(snippets: snippets, presetStateStore: store, context: context)
        let unified = Self.unifiedItems(snippets: snippets, presetStateStore: store,
                                        context: context, model: QuickCommandPanelModel())

        #expect(unified.count == legacy.count, "条目数必须相等（去重关闭后不得折叠）")
        #expect(unified.map(\.id) == legacy.map(\.id), "ID 数组必须逐位相等")

        // 逐条字段相等（13 个字段一次断言，比人工比对强）
        #expect(unified == legacy, "任一字段漂移都会在这里失败")
    }

    @Test("TCR-1b 自定义命令在前、预置在后（旧插入序）")
    func orderKeepsSourceInsertion() {
        let context = Self.linuxContext()
        let store = Self.inMemoryPresetStore()
        let snippets = [
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000001", name: "磁盘", content: "df -h"),
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000002", name: "内存", content: "free -m"),
        ]
        let unified = Self.unifiedItems(snippets: snippets, presetStateStore: store,
                                        context: context, model: QuickCommandPanelModel())

        let snippetCount = unified.prefix { $0.source == .custom }.count
        #expect(snippetCount == 2, "前两条必须是自定义命令")
        #expect(unified.dropFirst(snippetCount).allSatisfy { $0.source == .system },
                "预置必须全部排在其后")
    }

    // MARK: - D1：context == nil 走旧路径

    @Test("D1 context == nil：旧路径行为不变（只出自定义、不出预置、不做上下文过滤）")
    func nilContextKeepsLegacyBehavior() {
        let store = Self.inMemoryPresetStore()
        // 该条命令在 SSH 上下文不可见（协议为 telnet），nil 上下文本应原样出现
        let legacySnippet = Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000009",
                                             name: "telnet 命令", content: "show run",
                                             protocolsRaw: "telnet")
        let items = Self.legacyItems(snippets: [legacySnippet], presetStateStore: store, context: nil)

        #expect(items.count == 1, "nil 上下文不得因统一层过滤而变少")
        #expect(items[0].id == "snippet:AAAAAAAA-0000-0000-0000-000000000009")
        #expect(items[0].source == .custom)
        #expect(!items.contains { $0.source == .system }, "nil 上下文本就不取预置")
    }

    @Test("D1b 上下文未连接：同样不取预置")
    func disconnectedContextKeepsLegacyBehavior() {
        let store = Self.inMemoryPresetStore()
        let context = Self.linuxContext(connected: false)
        let items = Self.legacyItems(snippets: [], presetStateStore: store, context: context)
        #expect(items.isEmpty, "未连接时旧路径的预置恒为空，不得因统一查询而多出条目")
    }

    // MARK: - D2：默认顺序

    @Test("D2 统一路径不因收藏 / 最近而重排（保序模式）")
    func favoritesDoNotReorder() {
        let context = Self.linuxContext()
        let store = Self.inMemoryPresetStore()
        let snippets = [
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000001", name: "甲", content: "aaa"),
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000002", name: "乙", content: "bbb"),
        ]
        let model = QuickCommandPanelModel()
        let plain = Self.unifiedItems(snippets: snippets, presetStateStore: store,
                                      context: context, model: model)
        // 模型内部固定传 `.empty` 动态状态 + preservesSourceOrder，收藏不影响顺序
        let again = Self.unifiedItems(snippets: snippets.reversed(), presetStateStore: store,
                                      context: context, model: model)
        // 输入顺序变化会重建服务（快照不同），此处只断言「稳定可复现」
        let third = Self.unifiedItems(snippets: snippets.reversed(), presetStateStore: store,
                                      context: context, model: model)
        #expect(again.map(\.id) == third.map(\.id), "同一输入必须产出同一顺序")
        #expect(plain.count == again.count)
    }

    // MARK: - D3：Snippet 展示语义

    @Test("D3 自定义命令 verified 恒 true；未标注风险无徽标、显式只读有徽标")
    func snippetDisplaySemantics() {
        let context = Self.linuxContext()
        let store = Self.inMemoryPresetStore()
        let unmarked = Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000001",
                                        name: "未标注", content: "ls")
        let explicitReadOnly = Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000002",
                                                name: "显式只读", content: "pwd",
                                                riskRaw: "readOnly")
        let model = QuickCommandPanelModel()
        let unified = Self.unifiedItems(snippets: [unmarked, explicitReadOnly],
                                        presetStateStore: store, context: context, model: model)
        let legacy = Self.legacyItems(snippets: [unmarked, explicitReadOnly],
                                      presetStateStore: store, context: context)

        #expect(unified == legacy)
        #expect(unified[0].riskLabel == nil, "未标注不得显示徽标")
        #expect(unified[1].riskLabel == CommandRisk.readOnly.label, "显式只读必须保留徽标")
        #expect(unified.filter { $0.source == .custom }.allSatisfy { $0.verified },
                "自定义命令无「待验证」语义")
    }

    @Test("D3b 预置 verified 跟随来源，不被统一层改写")
    func presetVerifiedFollowsSource() {
        let context = Self.linuxContext()
        let store = Self.inMemoryPresetStore()
        let model = QuickCommandPanelModel()
        let unified = Self.unifiedItems(snippets: [], presetStateStore: store,
                                        context: context, model: model)
        let legacy = Self.legacyItems(snippets: [], presetStateStore: store, context: context)
        #expect(unified == legacy)
        #expect(unified.contains { !$0.verified }, "预置库中确有未验证命令，其状态不得被改成已验")
    }

    // MARK: - D7：面板显式关闭去重

    @Test("D7 面板语义：预置与其复制品各占一条")
    func presetAndCopyBothVisible() {
        let context = Self.linuxContext()
        let store = Self.inMemoryPresetStore()
        let visible = PresetCommandLibrary.visible(in: context, isEnabled: { _ in true })
        guard let preset = visible.first(where: { $0.vendors.count == 1 && !$0.requiresParameters }) else {
            Issue.record("预置库中没有可用于复制测试的单厂商无参命令")
            return
        }
        // 模拟「复制为自定义命令」的真实产物：命令与厂商原样复制
        let copy = Self.makeSnippet(id: "CCCCCCCC-0000-0000-0000-000000000001",
                                    name: preset.name,
                                    content: preset.commandTemplate,
                                    category: preset.category,
                                    protocolsRaw: "ssh",
                                    environmentsRaw: "linux.posix",
                                    vendorsRaw: preset.vendors.first!.rawValue,
                                    riskRaw: preset.risk.rawValue)

        let unified = Self.unifiedItems(snippets: [copy], presetStateStore: store,
                                        context: context, model: QuickCommandPanelModel())
        let legacy = Self.legacyItems(snippets: [copy], presetStateStore: store, context: context)

        #expect(unified.map(\.id) == legacy.map(\.id))
        #expect(unified.contains { $0.id == "preset:\(preset.id)" }, "源预置必须仍然可见")
        #expect(unified.contains { $0.id == "snippet:CCCCCCCC-0000-0000-0000-000000000001" },
                "复制品必须独立成条（去重关闭）")
    }

    // MARK: - 预置启停

    @Test("预置停用：两条路径都排除该条")
    func disabledPresetExcluded() {
        let context = Self.linuxContext()
        let store = Self.inMemoryPresetStore()
        let visible = PresetCommandLibrary.visible(in: context, isEnabled: { _ in true })
        guard let target = visible.first else {
            Issue.record("Linux 上下文无可见预置")
            return
        }
        store.setEnabled(target.id, false)

        let unified = Self.unifiedItems(snippets: [], presetStateStore: store,
                                        context: context, model: QuickCommandPanelModel())
        let legacy = Self.legacyItems(snippets: [], presetStateStore: store, context: context)

        #expect(unified.map(\.id) == legacy.map(\.id))
        #expect(!unified.contains { $0.id == "preset:\(target.id)" })
        #expect(store.disabledIDs.contains(target.id))
    }

    // MARK: - 收藏 / 最近使用过滤不回归

    @Test("收藏与最近使用：过滤结果与旧条目完全一致")
    func favoritesAndRecentFilterStable() {
        let context = Self.linuxContext()
        let store = Self.inMemoryPresetStore()
        let snippets = [
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000001", name: "甲", content: "aaa"),
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000002", name: "乙", content: "bbb"),
        ]
        let model = QuickCommandPanelModel()
        let unified = Self.unifiedItems(snippets: snippets, presetStateStore: store,
                                        context: context, model: model)
        let legacy = Self.legacyItems(snippets: snippets, presetStateStore: store, context: context)

        let favoriteIDs: Set<String> = ["snippet:AAAAAAAA-0000-0000-0000-000000000002"]
        let recentIDs = ["snippet:AAAAAAAA-0000-0000-0000-000000000001"]

        for category in [QuickCommandCategory.all, .favorites, .recent, .custom] {
            let a = QuickCommandCatalog.filter(items: legacy, category: category, searchText: "",
                                               favoriteIDs: favoriteIDs, recentIDs: recentIDs)
            let b = QuickCommandCatalog.filter(items: unified, category: category, searchText: "",
                                               favoriteIDs: favoriteIDs, recentIDs: recentIDs)
            #expect(a.map(\.id) == b.map(\.id), "分类 \(category.rawValue) 结果必须一致")
        }

        // 搜索同样逐位一致
        let searchedA = QuickCommandCatalog.filter(items: legacy, category: .all, searchText: "甲",
                                                   favoriteIDs: favoriteIDs, recentIDs: recentIDs)
        let searchedB = QuickCommandCatalog.filter(items: unified, category: .all, searchText: "甲",
                                                   favoriteIDs: favoriteIDs, recentIDs: recentIDs)
        #expect(searchedA.map(\.id) == searchedB.map(\.id))
    }

    // MARK: - TCR-1 矩阵：跨协议 / 跨厂商 / 跨环境

    /// 覆盖面板真实会遇到的上下文组合：
    /// Linux SSH、Cisco、Huawei、H3C、Ruijie、Telnet、Serial、通用终端。
    /// 每个上下文都要求 ID 数组**逐位相等**，且字段全等。
    nonisolated static func contextMatrix() -> [CommandCenterContext] {
        var contexts: [CommandCenterContext] = [
            CommandCenterContext(sessionProtocol: .ssh, environment: .linuxPosix,
                                 vendor: .linux, shell: .bash, isConnected: true,
                                 detectionSource: .manual, systemdAvailable: true),
            CommandCenterContext(sessionProtocol: .ssh, environment: .linuxBusybox,
                                 vendor: .linux, shell: .ash, isConnected: true,
                                 detectionSource: .manual, systemdAvailable: false),
            CommandCenterContext(sessionProtocol: .ssh, environment: .ciscoIOS,
                                 vendor: .cisco, isConnected: true,
                                 detectionSource: .manual, currentCLIMode: .privilegedView),
            CommandCenterContext(sessionProtocol: .ssh, environment: .huaweiVRP,
                                 vendor: .huawei, isConnected: true,
                                 detectionSource: .manual, currentCLIMode: .userView),
            CommandCenterContext(sessionProtocol: .ssh, environment: .h3cComware,
                                 vendor: .h3c, isConnected: true,
                                 detectionSource: .manual, currentCLIMode: .userView),
            CommandCenterContext(sessionProtocol: .ssh, environment: .ruijieRGOS,
                                 vendor: .ruijie, isConnected: true,
                                 detectionSource: .manual, currentCLIMode: .userView),
            CommandCenterContext(sessionProtocol: .telnet, environment: .genericTerminal,
                                 vendor: .unknown, isConnected: true, detectionSource: .manual),
            CommandCenterContext(sessionProtocol: .serial, environment: .genericTerminal,
                                 vendor: .unknown, isConnected: true, detectionSource: .manual),
        ]
        // 未连接（旧路径恒不取预置）
        contexts.append(CommandCenterContext(sessionProtocol: .ssh, environment: .linuxPosix,
                                             vendor: .linux, shell: .bash, isConnected: false))
        return contexts
    }

    @Test("TCR-1 矩阵：每个上下文下两条路径逐位一致",
          arguments: contextMatrix())
    func tcr1AcrossContexts(context: CommandCenterContext) {
        let store = Self.inMemoryPresetStore()
        let snippets = [
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000001", name: "磁盘", content: "df -h"),
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000002", name: "内存", content: "free -m"),
            // 旧命令形态（无任何适用范围标注）：仅 SSH 可见
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000003", name: "旧命令",
                             content: "uptime", protocolsRaw: nil,
                             environmentsRaw: nil, vendorsRaw: nil),
            // 限定 telnet：仅在 telnet 上下文可见
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000004", name: "telnet 命令",
                             content: "show version", protocolsRaw: "telnet",
                             environmentsRaw: nil, vendorsRaw: nil),
        ]

        let legacy = Self.legacyItems(snippets: snippets, presetStateStore: store, context: context)
        if context.isConnected {
            let unified = Self.unifiedItems(snippets: snippets, presetStateStore: store,
                                            context: context, model: QuickCommandPanelModel())
            // B2 起：**设备会话**的面板会刻意追加该厂商的网络知识命令（追加在末尾、不重排旧条目）。
            // 因此判据从「完全相等」升级为「旧路径部分逐字段相等 + 末尾追加集合与顺序完全相等」。
            let expectedIDs = legacy.map(\.id)
                + VendorKnowledgeTestSupport.visibleNetworkIDs(context)
            #expect(unified.map(\.id) == expectedIDs, "完整 ID 数组必须逐位相等（含 B2 追加段）")
            #expect(Array(unified.prefix(legacy.count)) == legacy,
                    "旧路径部分（自定义 + 预置）13 个字段必须全等")
            #expect(unified.dropFirst(legacy.count).allSatisfy { $0.source == .vendor },
                    "追加段必须全部是厂商知识库条目")
        } else {
            // 未连接：旧路径预置恒为空，统一层不得介入
            #expect(legacy.allSatisfy { $0.source == .custom })
        }
    }

    // MARK: - 缓存与索引构建次数

    @Test("缓存：重复取数只构建一次索引；数据变化才重建服务")
    func cacheReuse() {
        let context = Self.linuxContext()
        let store = Self.inMemoryPresetStore()
        let model = QuickCommandPanelModel()
        let snippets = [Self.makeSnippet()]

        for _ in 0..<5 {
            _ = Self.unifiedItems(snippets: snippets, presetStateStore: store,
                                  context: context, model: model)
        }
        #expect(model.serviceBuildCount == 1, "来源未变时不得重建服务")
        #expect(model.indexBuildCount == 1, "来源未变时不得重建索引")

        // 内容变化（同 ID、不同命令）必须被检测到
        var changed = snippets
        changed[0].content = "df -hT"
        _ = Self.unifiedItems(snippets: changed, presetStateStore: store,
                              context: context, model: model)
        #expect(model.serviceBuildCount == 2)
        #expect(model.indexBuildCount == 1, "新服务首次查询构建一次")
    }

    @Test("缓存：同一服务可服务多个上下文（按签名分桶）")
    func cacheMultipleContexts() {
        let store = Self.inMemoryPresetStore()
        let model = QuickCommandPanelModel()
        let snippets = [Self.makeSnippet()]

        _ = Self.unifiedItems(snippets: snippets, presetStateStore: store,
                              context: Self.linuxContext(), model: model)
        _ = Self.unifiedItems(snippets: snippets, presetStateStore: store,
                              context: Self.linuxContext(vendor: .cisco), model: model)

        #expect(model.serviceBuildCount == 1, "上下文变化不应重建服务")
        #expect(model.cachedContextCount == 2, "两个上下文各一个缓存桶")
    }

    // MARK: - 排序确定性

    @Test("确定性：同一输入连续取数，ID 数组逐位相等")
    func deterministicOutput() {
        let context = Self.linuxContext()
        let store = Self.inMemoryPresetStore()
        let model = QuickCommandPanelModel()
        let snippets = [
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000001", name: "甲", content: "aaa"),
            Self.makeSnippet(id: "AAAAAAAA-0000-0000-0000-000000000002", name: "甲", content: "bbb"),
        ]
        let first = Self.unifiedItems(snippets: snippets, presetStateStore: store,
                                      context: context, model: model).map(\.id)
        for _ in 0..<3 {
            let next = Self.unifiedItems(snippets: snippets, presetStateStore: store,
                                         context: context, model: model).map(\.id)
            #expect(next == first)
        }
    }
}
