import Foundation
import Testing
@testable import TermFlow

// MARK: - B2：网络设备知识库接入验收
//
// 覆盖任务书 §九 的七组要求：
//   1. 数据完整性（逐厂商、逐条，不只验证总数）
//   2. 厂商矩阵（12 行：四厂商 × SSH/Telnet/Serial + 未知厂商 + 未连接 + Linux/BusyBox）
//   3. CLI 模式矩阵（4 厂商 × 5 模式；`allowedModes` 与预置的 `requiredCLIMode` 分开验证）
//   4. 事实等级矩阵（observed / inferred / unknown；CLI 模式不冒充已确认）
//   5. 搜索与详情（厂商 / 命令 / 描述 / 参数 / CLI 模式；详情取回不张冠李戴）
//   6. 安全（不得自动执行、不得出现直接执行入口）
//   7. 原生交互（快捷键集合与键盘处理未被触碰；**实机回归见验收报告，无设备可用时如实登记**）
//
// 断言尽量打**真实面板** `QuickCommandPanel.allItems`，只有纯过滤矩阵直接用 Adapter ——
// 避免在测试里复刻生产逻辑。

@Suite("网络设备知识库接入（B2）")
@MainActor
struct VendorKnowledgePanelTests {

    // MARK: - 夹具

    static let vendors: [DeviceVendor] = [.cisco, .huawei, .h3c, .ruijie]

    nonisolated static func environment(for vendor: DeviceVendor) -> TargetEnvironment {
        switch vendor {
        case .cisco: return .ciscoIOS
        case .huawei: return .huaweiVRP
        case .h3c: return .h3cComware
        case .ruijie: return .ruijieRGOS
        default: return .genericTerminal
        }
    }

    nonisolated static func context(vendor: DeviceVendor,
                        proto: SessionProtocol = .ssh,
                        environment: TargetEnvironment? = nil,
                        mode: CLIMode = .unknown,
                        detectionSource: DetectionSource = .manual,
                        connected: Bool = true) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: proto,
                             environment: environment ?? Self.environment(for: vendor),
                             vendor: vendor,
                             isConnected: connected,
                             detectionSource: detectionSource,
                             currentCLIMode: mode)
    }

    static func snippet(id: String = "CCCCCCCC-0000-0000-0000-000000000001",
                        name: String = "看磁盘",
                        content: String = "df -h") -> Snippet {
        var snippet = Snippet()
        snippet.id = UUID(uuidString: id)!
        snippet.name = name
        snippet.content = content
        snippet.note = name
        snippet.category = "运维"
        snippet.showInQuickBar = true
        // 三列留空 = 不限协议 / 环境 / 厂商（任何上下文都可见，用于验证"旧条目顺序不变"）
        return snippet
    }

    struct Harness {
        let store: SnippetStore
        let presetStates: CommandPresetStateStore
        let stateStore: QuickCommandStateStore
        let appState: AppState
    }

    static func harness(_ snippets: [Snippet] = []) throws -> Harness {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("b2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("b2.sqlite").path)
        let store = SnippetStore(database: db)
        for snippet in snippets { _ = store.upsert(snippet) }
        let defaults = UserDefaults(suiteName: "B2Panel.\(UUID().uuidString)")!
        return Harness(store: store,
                       presetStates: CommandPresetStateStore(database: db),
                       stateStore: QuickCommandStateStore(defaults: defaults),
                       appState: AppState(store: SessionStore(database: db)))
    }

    static func panel(_ h: Harness,
                      context: CommandCenterContext?,
                      model: QuickCommandPanelModel = QuickCommandPanelModel()) -> QuickCommandPanel {
        QuickCommandPanel(store: h.store,
                          stateStore: h.stateStore,
                          presetStateStore: h.presetStates,
                          context: context,
                          appState: h.appState,
                          model: model,
                          fillCommand: { _, _ in true },
                          canFill: true,
                          focusSessionID: nil,
                          currentInputLine: { "" },
                          clearInputLine: {},
                          onManage: {},
                          isPresented: .constant(true))
    }

    // MARK: - 一、数据完整性

    @Test("数据完整性：四厂商节点数与原始资源一致（27 / 19 / 18 / 17 = 81）")
    func dataIntegrityPerVendor() {
        let expected: [(DeviceVendor, Int)] = [(.cisco, 27), (.huawei, 19), (.h3c, 18), (.ruijie, 17)]
        var total = 0
        for (vendor, count) in expected {
            let nodes = NetworkCommandRepository.loadCommands(for: vendor)
            let actual = NetworkCommandRepository.totalNodeCount(nodes)
            #expect(actual == count, "\(vendor.label)：原始资源应为 \(count) 节点，实际 \(actual)")
            total += actual
        }
        #expect(total == 81, "四厂商合计必须为 81")
    }

    @Test("数据完整性：全模式合并后每个节点都可达且 ID 全局唯一（逐条核对，不看总数）")
    func everyNodeReachableAndUnique() {
        let modes: [CLIMode] = [.userView, .privilegedView, .systemView, .globalConfig, .interfaceConfig]
        for vendor in Self.vendors {
            let nodes = NetworkCommandRepository.loadCommands(for: vendor)
            let adapter = NetworkKnowledgeAdapter(vendor: vendor, commands: nodes)
            var union = Set<String>()
            for mode in modes {
                let ids = adapter.entries(context: Self.context(vendor: vendor, mode: mode)).map(\.id)
                #expect(Set(ids).count == ids.count, "\(vendor.label)/\(mode.rawValue)：同模式内 ID 必须唯一")
                union.formUnion(ids)
            }
            #expect(union.count == NetworkCommandRepository.totalNodeCount(nodes),
                    "\(vendor.label)：全模式合并必须覆盖全部节点（\(union.count) vs \(NetworkCommandRepository.totalNodeCount(nodes))）")
            #expect(union.allSatisfy { $0.hasPrefix("knowledge:vendor:\(vendor.rawValue):") },
                    "\(vendor.label)：ID 必须落在本厂商命名空间")
        }
    }

    @Test("字段保留：参数 / 风险 / 验证 / 来源 / 模式属性逐字段不丢")
    func fieldPreservation() throws {
        let nodes = NetworkCommandRepository.loadCommands(for: .huawei)
        let commands = NetworkKnowledgeAdapter(vendor: .huawei, commands: nodes)
            .entries(context: Self.context(vendor: .huawei, mode: .userView))
        let command = try #require(commands.first { $0.command == "display interface" },
                                   "知识库缺少 display interface")

        #expect(command.id == "knowledge:vendor:huawei:display interface")
        #expect(command.source == .vendorKnowledge)
        #expect(command.category == .network, "网络命令统一归「网络诊断」（D5）")
        #expect(command.verification == .unverified, "未实机核实必须如实标注")
        #expect(command.rawRisk == .readOnly, "来源显式标注的风险必须保留（declaredRisk）")
        #expect(command.safety.risk == .readOnly)
        #expect(command.permitsInsertion, "知识库命令可插入")
        #expect(!command.permitsAutomaticExecution, "知识库命令不得自动执行")

        // 参数：名称 / 必填 / 格式 / 远端枚举策略逐项保留
        #expect(command.parameters.count == 1)
        let parameter = try #require(command.parameters.first)
        #expect(parameter.name == "interface")
        #expect(parameter.isRequired == true, "知识库显式 required=true 必须保留")
        #expect(parameter.formatHint == "interface-name")
        #expect(parameter.kind == .interface)
        #expect(parameter.remoteEnumeration == "reserved")
        #expect(parameter.remoteEnumerationPolicy == .reserved)
        #expect(parameter.summary?.contains("GigabitEthernet") == true, "参数说明必须保留")
        // 审计 G-7：数据模型无默认值字段 → 不得编造
        #expect(parameter.defaultValue == nil)

        // 来源追溯
        #expect(command.sourceReferences.count == 1)
        let reference = try #require(command.sourceReferences.first)
        #expect(reference.originalID == "display interface")
        #expect(reference.rawCategory == "network")
        #expect(reference.declaredRisk == .readOnly)
        #expect(reference.verified == false)
        #expect(command.provenance.source?.isEmpty == false, "资料来源不得丢失")
        #expect(command.networkAttributes?.allowedModes == [], "空数组 = 模式无关，不得被改写")
    }

    // MARK: - 二、厂商矩阵

    struct VendorCase: Sendable, CustomStringConvertible {
        let label: String
        let context: CommandCenterContext?
        /// nil = 该会话不得出现任何厂商知识库命令
        let expected: DeviceVendor?
        var description: String { label }
    }

    nonisolated static func vendorCases() -> [VendorCase] {
        [
            VendorCase(label: "Cisco SSH", context: context(vendor: .cisco), expected: .cisco),
            VendorCase(label: "Huawei SSH", context: context(vendor: .huawei), expected: .huawei),
            VendorCase(label: "H3C SSH", context: context(vendor: .h3c), expected: .h3c),
            VendorCase(label: "Ruijie SSH", context: context(vendor: .ruijie), expected: .ruijie),
            VendorCase(label: "Cisco Telnet", context: context(vendor: .cisco, proto: .telnet), expected: .cisco),
            VendorCase(label: "Huawei Telnet", context: context(vendor: .huawei, proto: .telnet), expected: .huawei),
            VendorCase(label: "H3C Serial", context: context(vendor: .h3c, proto: .serial), expected: .h3c),
            VendorCase(label: "Ruijie Serial", context: context(vendor: .ruijie, proto: .serial), expected: .ruijie),
            // 厂商未知：不假装已确认（环境写着 Cisco，但厂商没确认 → 一条都不出）
            VendorCase(label: "未知厂商",
                       context: context(vendor: .unknown, environment: .ciscoIOS),
                       expected: nil),
            // 未连接：回退通路只出自定义命令
            VendorCase(label: "未连接 SSH",
                       context: context(vendor: .cisco, connected: false),
                       expected: nil),
            // Linux / BusyBox：不混入任何厂商专属网络命令
            VendorCase(label: "Linux SSH",
                       context: context(vendor: .linux, environment: .linuxPosix),
                       expected: nil),
            VendorCase(label: "BusyBox SSH",
                       context: context(vendor: .linux, environment: .linuxBusybox),
                       expected: nil),
        ]
    }

    @Test("厂商矩阵：12 种会话各自只看得见本厂商命令", arguments: vendorCases())
    func vendorMatrix(row: VendorCase) throws {
        let h = try Self.harness([Self.snippet()])
        let items = Self.panel(h, context: row.context, model: QuickCommandPanelModel()).allItems
        let knowledge = items.filter(\.isVendorKnowledge)

        guard let expected = row.expected else {
            #expect(knowledge.isEmpty, "\(row.label)：不得出现任何厂商知识库命令")
            return
        }

        #expect(!knowledge.isEmpty, "\(row.label)：应出现本厂商知识库命令")
        #expect(knowledge.allSatisfy { $0.id.hasPrefix("knowledge:vendor:\(expected.rawValue):") },
                "\(row.label)：知识库命令必须全部属于 \(expected.label)")
        for other in Self.vendors where other != expected {
            #expect(!knowledge.contains { $0.id.hasPrefix("knowledge:vendor:\(other.rawValue):") },
                    "\(row.label)：不得混入 \(other.label) 命令")
        }
        #expect(knowledge.allSatisfy { $0.source == .vendor && $0.category == .network },
                "\(row.label)：来源与分类必须是「厂商知识库 / 网络诊断」")
    }

    @Test("厂商矩阵补充：VNC 桌面会话不出现网络命令")
    func vncHasNoVendorKnowledge() throws {
        let h = try Self.harness()
        let context = CommandCenterContext(sessionProtocol: .vnc, environment: .unknownDesktop,
                                           vendor: .unknown, isConnected: true,
                                           detectionSource: .manual)
        let items = Self.panel(h, context: context).allItems
        #expect(items.isEmpty || items.allSatisfy { !$0.isVendorKnowledge })
    }

    // MARK: - 三、CLI 模式矩阵

    struct ModeCase: Sendable, CustomStringConvertible {
        let vendor: DeviceVendor
        let mode: CLIMode
        let expected: Int
        var description: String { "\(vendor.rawValue)/\(mode.rawValue)" }
    }

    /// 期望值 = 审计报告 §2.4 的模式可见数表（独立于实现的第二份数据）
    nonisolated static func modeCases() -> [ModeCase] {
        [
            ModeCase(vendor: .cisco, mode: .userView, expected: 22),
            ModeCase(vendor: .cisco, mode: .privilegedView, expected: 24),
            ModeCase(vendor: .cisco, mode: .systemView, expected: 18),
            ModeCase(vendor: .cisco, mode: .globalConfig, expected: 23),
            ModeCase(vendor: .cisco, mode: .interfaceConfig, expected: 22),
            ModeCase(vendor: .cisco, mode: .unknown, expected: 17),

            ModeCase(vendor: .huawei, mode: .userView, expected: 16),
            ModeCase(vendor: .huawei, mode: .privilegedView, expected: 9),
            ModeCase(vendor: .huawei, mode: .systemView, expected: 18),
            ModeCase(vendor: .huawei, mode: .globalConfig, expected: 9),
            ModeCase(vendor: .huawei, mode: .interfaceConfig, expected: 17),
            ModeCase(vendor: .huawei, mode: .unknown, expected: 8),

            ModeCase(vendor: .h3c, mode: .userView, expected: 15),
            ModeCase(vendor: .h3c, mode: .privilegedView, expected: 9),
            ModeCase(vendor: .h3c, mode: .systemView, expected: 17),
            ModeCase(vendor: .h3c, mode: .globalConfig, expected: 9),
            ModeCase(vendor: .h3c, mode: .interfaceConfig, expected: 16),
            ModeCase(vendor: .h3c, mode: .unknown, expected: 8),

            ModeCase(vendor: .ruijie, mode: .userView, expected: 13),
            ModeCase(vendor: .ruijie, mode: .privilegedView, expected: 14),
            ModeCase(vendor: .ruijie, mode: .systemView, expected: 9),
            ModeCase(vendor: .ruijie, mode: .globalConfig, expected: 14),
            ModeCase(vendor: .ruijie, mode: .interfaceConfig, expected: 13),
            ModeCase(vendor: .ruijie, mode: .unknown, expected: 8),
        ]
    }

    @Test("CLI 模式矩阵：4 厂商 × 5 模式 + unknown 的可见数逐格核对", arguments: modeCases())
    func cliModeMatrix(row: ModeCase) {
        let nodes = NetworkCommandRepository.loadCommands(for: row.vendor)
        let count = NetworkKnowledgeAdapter(vendor: row.vendor, commands: nodes)
            .entries(context: Self.context(vendor: row.vendor, mode: row.mode))
            .count
        #expect(count == row.expected, "\(row.description)：应可见 \(row.expected) 条，实际 \(count)")
    }

    @Test("CLI 模式：allowedModes 与模式切换分别生效（不合并成字符串判断）")
    func modeRulesAreDistinct() {
        let nodes = NetworkCommandRepository.loadCommands(for: .cisco)
        func visible(_ path: String, _ mode: CLIMode) -> Bool {
            NetworkKnowledgeAdapter(vendor: .cisco, commands: nodes)
                .entries(context: Self.context(vendor: .cisco, mode: mode))
                .contains { $0.command == path }
        }

        // ① 模式无关（allowedModes 为空、无切换）→ 任何模式（含 unknown）可见
        for mode in [CLIMode.userView, .privilegedView, .systemView, .globalConfig,
                     .interfaceConfig, .unknown] {
            #expect(visible("show version", mode), "show version 应模式无关可见（\(mode.rawValue)）")
        }

        // ② allowedModes 限定 → 只在声明的模式可见
        #expect(visible("configure terminal", .privilegedView))
        #expect(!visible("configure terminal", .userView))
        #expect(!visible("configure terminal", .globalConfig))
        #expect(!visible("configure terminal", .unknown), "模式未确认时不得展示需特定模式的命令")

        // ③ 多模式允许 → 每个声明模式都可见
        for mode in [CLIMode.userView, .privilegedView, .globalConfig, .interfaceConfig] {
            #expect(visible("show running-config", mode), "show running-config 在 \(mode.rawValue) 应可见")
        }
        #expect(!visible("show running-config", .systemView), "未声明的模式不得可见")
        #expect(!visible("show running-config", .unknown),
                "声明了允许模式但模式未确认 → 不得展示（既有保守规则：unknown 只放行模式无关条目）")

        // ④ 有模式切换 → unknown 下一律不可见（即使 allowedModes 为空）
        #expect(!visible("exit", .unknown), "含模式切换的命令在模式未确认时不得展示")
        for mode in [CLIMode.userView, .privilegedView, .systemView, .globalConfig, .interfaceConfig] {
            #expect(visible("exit", mode), "exit 在 \(mode.rawValue) 应可见（allowedModes 为空）")
        }
    }

    @Test("CLI 模式：requiredCLIMode（预置·执行权限）与 allowedModes（网络·可见性）是两件事")
    func requiredCLIModeIsDistinctFromAllowedModes() throws {
        let userMode = Self.context(vendor: .cisco, mode: .userView)
        let preset = try #require(PresetCommandLibrary.byID("cisco.ios.show-running-config"))
        #expect(preset.requiredCLIMode == .privilegedView)

        // 预置：模式不满足只影响「直接执行」，不影响可见性（既有语义，B2 未改）
        #expect(!preset.allowsDirectExecution(context: userMode),
                "模式不满足 → 不得直接执行")
        #expect(PresetCommandLibrary.visible(in: userMode, isEnabled: { _ in true })
            .contains { $0.id == preset.id },
                "可见性与执行权限是两件事：预置在模式未满足时仍可浏览 / 插入")

        // 网络：allowedModes 直接控制可见性（不满足 → 根本不展示）
        let nodes = NetworkCommandRepository.loadCommands(for: .cisco)
        let entries = NetworkKnowledgeAdapter(vendor: .cisco, commands: nodes)
            .entries(context: userMode)
        #expect(!entries.contains { $0.command == "configure terminal" },
                "网络命令模式不满足 → 不作为当前适用命令展示")
        // show running-config 声明 [userView, privilegedView, globalConfig, interfaceConfig]：
        // userView 下**可见**（声明里就有），systemView 下不可见 —— 证明过滤按集合判定，不是字符串前缀
        #expect(entries.contains { $0.command == "show running-config" },
                "userView 在声明集合内 → 应可见")
        let systemMode = Self.context(vendor: .cisco, mode: .systemView)
        let systemEntries = NetworkKnowledgeAdapter(vendor: .cisco, commands: nodes)
            .entries(context: systemMode)
        #expect(!systemEntries.contains { $0.command == "show running-config" },
                "systemView 不在声明集合内 → 不展示")
    }

    // MARK: - 四、事实等级

    @Test("事实等级：inferred / unknown 厂商不得作为确定性过滤依据")
    func factLevelsGateNetworkLoading() {
        let observed = Self.context(vendor: .cisco, detectionSource: .manual)
        #expect(CommandFactLevels.project(from: observed).vendor == .observed)
        #expect(QuickCommandPanelModel.networkVendor(for: observed) == .cisco)

        // SSH 自动识别路径产不出网络环境；即使人为构造，automatic 的厂商等级是 inferred
        let inferred = Self.context(vendor: .cisco, detectionSource: .automatic)
        #expect(CommandFactLevels.project(from: inferred).vendor == .inferred)
        #expect(QuickCommandPanelModel.networkVendor(for: inferred) == nil,
                "推断厂商不得用于确定性过滤 → 不加载知识库")

        let unknownVendor = Self.context(vendor: .unknown, environment: .ciscoIOS)
        #expect(CommandFactLevels.project(from: unknownVendor).vendor == .unknown)
        #expect(QuickCommandPanelModel.networkVendor(for: unknownVendor) == nil,
                "厂商未知不得假装已确认")

        // CLI 模式事实等级恒 unknown（ADR-017）：环境确认不会让模式"看起来已确认"
        #expect(CommandFactLevels.project(from: observed).cliMode == .unknown)
        #expect(observed.currentCLIMode == .unknown)
    }

    @Test("会话解析：只有手动指定网络环境才产生设备上下文")
    func resolveFromSessionConfig() throws {
        var cisco = SessionConfig()
        cisco.proto = .ssh
        cisco.protoSettings.commandEnvironment = "network.cisco-ios"
        cisco.protoSettings.commandVendor = "cisco"
        let ctx = try #require(CommandCenterContext.resolve(for: cisco, isConnected: true))
        #expect(ctx.environment == .ciscoIOS)
        #expect(ctx.detectionSource == .manual)
        #expect(QuickCommandPanelModel.networkVendor(for: ctx) == .cisco)

        // 只设环境不设厂商 → 厂商未知，不加载
        var envOnly = SessionConfig()
        envOnly.proto = .ssh
        envOnly.protoSettings.commandEnvironment = "network.cisco-ios"
        let unknown = try #require(CommandCenterContext.resolve(for: envOnly, isConnected: true))
        #expect(unknown.vendor == .unknown)
        #expect(QuickCommandPanelModel.networkVendor(for: unknown) == nil)

        // 什么都不设 → 通用终端，不猜厂商
        var unset = SessionConfig()
        unset.proto = .ssh
        let auto = try #require(CommandCenterContext.resolve(for: unset, isConnected: true))
        #expect(auto.environment == .genericTerminal)
        #expect(QuickCommandPanelModel.networkVendor(for: auto) == nil)

        // RDP 无上下文（B1-C 既定行为不变）
        var rdp = SessionConfig()
        rdp.proto = .rdp
        #expect(CommandCenterContext.resolve(for: rdp, isConnected: true) == nil)
    }

    // MARK: - 五、搜索

    static func search(_ items: [QuickCommandItem], _ text: String) -> [QuickCommandItem] {
        QuickCommandCatalog.filter(items: items, category: .all, searchText: text,
                                   favoriteIDs: [], recentIDs: [])
    }

    @Test("搜索：厂商 / 命令 / 描述 / 参数 / CLI 模式全部可命中")
    func searchCoverage() throws {
        let h = try Self.harness()
        let context = Self.context(vendor: .huawei, mode: .systemView)
        let items = Self.panel(h, context: context).allItems

        let byVendor = Self.search(items, "Huawei")
        #expect(byVendor.contains { $0.isVendorKnowledge }, "搜厂商名应命中知识库命令")

        let byCommand = Self.search(items, "display version")
        #expect(byCommand.contains { $0.id == "knowledge:vendor:huawei:display version" },
                "搜命令文本应命中")

        let bySummary = Self.search(items, "LLDP")
        #expect(bySummary.contains { $0.id.contains("lldp") }, "搜描述应命中")

        let byParameter = Self.search(items, "GigabitEthernet")
        #expect(byParameter.contains { $0.id == "knowledge:vendor:huawei:display interface" },
                "搜参数说明应命中（参数检索标签）")

        let byMode = Self.search(items, "系统视图")
        #expect(!byMode.isEmpty, "搜 CLI 模式应命中")
        #expect(byMode.allSatisfy { $0.isVendorKnowledge }, "模式检索标签只挂在网络知识库条目上")
    }

    @Test("搜索：结果不突破上下文过滤（不会先混入其它厂商再靠 UI 隐藏）")
    func searchDoesNotLeakOtherVendors() throws {
        let h = try Self.harness()
        let items = Self.panel(h, context: Self.context(vendor: .cisco)).allItems
        for keyword in ["Huawei", "display", "H3C", "Ruijie", "GigabitEthernet"] {
            let hits = Self.search(items, keyword)
            #expect(hits.allSatisfy { !$0.id.hasPrefix("knowledge:vendor:huawei:") },
                    "Cisco 会话搜「\(keyword)」不得出现 Huawei 命令")
            #expect(hits.allSatisfy { !$0.id.hasPrefix("knowledge:vendor:h3c:") },
                    "Cisco 会话搜「\(keyword)」不得出现 H3C 命令")
            #expect(hits.allSatisfy { !$0.id.hasPrefix("knowledge:vendor:ruijie:") },
                    "Cisco 会话搜「\(keyword)」不得出现 Ruijie 命令")
        }
    }

    @Test("搜索：网络命令归「网络诊断」分类，且分类判定不受检索标签影响")
    func categoryStaysNetworkDespiteSearchTags() throws {
        let h = try Self.harness()
        for vendor in Self.vendors {
            for mode in [CLIMode.userView, .privilegedView, .systemView, .globalConfig,
                         .interfaceConfig, .unknown] {
                let items = Self.panel(h, context: Self.context(vendor: vendor, mode: mode)).allItems
                let knowledge = items.filter(\.isVendorKnowledge)
                #expect(knowledge.allSatisfy { $0.category == .network },
                        "\(vendor.label)/\(mode.rawValue)：分类必须恒为 .network（D5）")
            }
        }
    }

    // MARK: - 六、详情

    @Test("详情：按条目 ID 取回本视图那一条（同名命令既有点预置也有知识库，不张冠李戴）")
    func detailLookupKeepsSourceIdentity() throws {
        let h = try Self.harness()
        let context = Self.context(vendor: .cisco, mode: .userView)
        let model = QuickCommandPanelModel()
        let items = Self.panel(h, context: context, model: model).allItems

        let presetID = "preset:cisco.ios.show-version"
        let knowledgeID = "knowledge:vendor:cisco:show version"
        #expect(items.contains { $0.id == presetID }, "预置 entry 应存在")
        #expect(items.contains { $0.id == knowledgeID }, "知识库 entry 应存在（会话去重关闭）")

        let knowledge = try #require(model.command(id: knowledgeID))
        #expect(knowledge.source == .vendorKnowledge, "点知识库条目必须拿到知识库那条")
        #expect(knowledge.sourceReferences.count == 1)
        #expect(knowledge.provenance.source?.isEmpty == false, "详情必须能展示资料来源")

        let preset = try #require(model.command(id: presetID))
        #expect(preset.source == .systemPreset, "点预置条目必须拿到预置那条")
    }

    @Test("详情：CLI 模式 / 模式切换 / 参数 均可从统一命令读出")
    func detailFieldsAvailable() throws {
        let h = try Self.harness()
        let model = QuickCommandPanelModel()
        let context = Self.context(vendor: .huawei, mode: .userView)
        _ = Self.panel(h, context: context, model: model).allItems

        // 模式切换命令：允许模式 + 目标模式都要能读出来
        let systemView = try #require(model.command(id: "knowledge:vendor:huawei:system-view"))
        #expect(systemView.networkAttributes?.allowedModes == [.userView])
        #expect(systemView.networkAttributes?.modeTransition?.type == .enter)
        #expect(systemView.networkAttributes?.modeTransition?.targetMode == .systemView)
        #expect(systemView.networkAttributes?.platform == "VRP 5 / VRP 8")

        // 参数命令：参数名 / 必填 / 格式 / 说明
        let displayInterface = try #require(
            model.command(id: "knowledge:vendor:huawei:display interface"))
        #expect(displayInterface.parameters.count == 1)
        #expect(displayInterface.parameters.first?.name == "interface")
        #expect(displayInterface.parameters.first?.isRequired == true)
        #expect(displayInterface.parameters.first?.formatHint == "interface-name")
    }

    // MARK: - 七、顺序与去重

    @Test("顺序：知识库条目全部追加在末尾，旧条目（自定义 / 预置）相对顺序不变")
    func knowledgeAppendedLast() throws {
        let h = try Self.harness([Self.snippet()])
        let items = Self.panel(h, context: Self.context(vendor: .cisco, mode: .userView)).allItems

        let firstKnowledge = try #require(items.firstIndex { $0.isVendorKnowledge })
        #expect(items[firstKnowledge...].allSatisfy { $0.isVendorKnowledge },
                "知识库条目必须连续位于末尾")
        #expect(items.first?.source == .custom, "自定义命令必须仍在最前")
        #expect(items.prefix(firstKnowledge).contains { $0.source == .system }, "预置仍在知识库之前")
    }

    @Test("顺序：收藏 / 最近使用不改变含知识库的面板顺序")
    func favoritesDoNotReorder() throws {
        let h = try Self.harness([Self.snippet()])
        let panel = Self.panel(h, context: Self.context(vendor: .h3c, mode: .systemView))
        let before = panel.allItems.map(\.id)
        #expect(before.count > 3)

        let target = try #require(before.last)
        h.stateStore.toggleFavorite(target)
        h.stateStore.recordUse(target)
        #expect(panel.allItems.map(\.id) == before, "收藏 / 最近不得重排")
    }

    @Test("去重：面板关闭去重（预置与知识库各占一条），查询层默认开启时折叠且保留 2 条来源")
    func dedupBoundaries() throws {
        let h = try Self.harness()
        let context = Self.context(vendor: .cisco, mode: .userView)
        let items = Self.panel(h, context: context).allItems
        #expect(items.contains { $0.id == "preset:cisco.ios.show-version" })
        #expect(items.contains { $0.id == "knowledge:vendor:cisco:show version" },
                "面板显式 deduplicatesResults=false（D7-A）→ 两个来源各一条")

        // TCR-9：默认（去重开启）时折叠为一条，且两个来源的引用都保留
        let service = CommandCenterQueryService(
            presets: PresetCommandLibrary.all,
            network: (vendor: .cisco, commands: NetworkCommandRepository.loadCommands(for: .cisco)))
        var query = CommandQuery()
        query.keyword = "show version"
        query.sourceKinds = [.systemPreset, .vendorKnowledge]
        let results = service.query(query, context: context)
        let matches = results.filter { $0.command == "show version" }
        #expect(matches.count == 1, "去重开启时同名命令应折叠为一条")
        let folded = try #require(matches.first)
        #expect(folded.source == .systemPreset, "主导来源 = 优先级更高的预置")
        #expect(folded.sourceReferences.count == 2)
        #expect(Set(folded.sourceReferences.map(\.source)) == [.systemPreset, .vendorKnowledge],
                "被折叠的知识库来源必须仍可追溯")
    }

    // MARK: - 八、安全

    @Test("安全：网络知识库命令只可插入、绝不可自动执行")
    func networkCommandsNeverAutoExecute() {
        for vendor in Self.vendors {
            for mode in [CLIMode.userView, .privilegedView, .systemView, .globalConfig,
                         .interfaceConfig, .unknown] {
                let commands = VendorKnowledgeTestSupport
                    .visibleNetworkCommands(Self.context(vendor: vendor, mode: mode))
                #expect(!commands.isEmpty)
                for command in commands {
                    #expect(command.availability == .insertAllowed,
                            "\(command.id)：可用性必须为 insertAllowed")
                    #expect(!command.permitsAutomaticExecution,
                            "\(command.id)：知识库命令不得自动执行")
                    #expect(!command.execution.permitsAutomaticExecution,
                            "\(command.id)：执行策略不得为自动执行")
                    #expect(command.safety.risk != .high || command.requiresUserConfirmation,
                            "\(command.id)：高风险必须要求确认")
                }
            }
        }
    }

    @Test("安全：面板不为知识库条目提供「直接执行」入口（只在预置分支内）")
    func panelHasNoDirectExecuteForVendorKnowledge() throws {
        let panel = try Self.sourceText("Sources/TermFlow/Views/Workspace/QuickCommandPanel.swift")
        let menu = try #require(Self.body(of: ".contextMenu {", until: "// MARK: 底部提示栏", in: panel),
                                "找不到面板右键菜单，守卫前提已失效")
        #expect(menu.contains("if let preset = presetFor(item), !preset.requiresParameters"),
                "直接执行仍必须受「预置 + 无参 + 模式允许」三重门约束")
        #expect(menu.contains("Button(\"直接执行\")"))

        let vendorStart = try #require(menu.range(of: "if item.isVendorKnowledge"),
                                       "知识库分支不存在，守卫前提已失效")
        let vendorBlock = String(menu[vendorStart.lowerBound...])
        let untilDivider = String(vendorBlock.prefix(upTo: vendorBlock.range(of: "Divider()")!.lowerBound))
        #expect(untilDivider.contains("查看详情…"), "知识库条目应提供详情入口")
        #expect(!untilDivider.contains("直接执行"), "知识库条目不得出现直接执行入口")
    }

    // MARK: - 九、原生交互（结构守卫；实机回归见验收报告）

    @Test("原生交互守卫：面板快捷键集合与键盘处理零改动")
    func nativeInteractionGuards() throws {
        let panel = try Self.sourceText("Sources/TermFlow/Views/Workspace/QuickCommandPanel.swift")
        let shortcutCount = panel.components(separatedBy: ".keyboardShortcut(").count - 1
        #expect(shortcutCount == 5, "面板只允许原有的 5 个快捷键（↑↓⏎EscTab），实际 \(shortcutCount)")
        for key in [".downArrow", ".upArrow", ".return", ".escape"] {
            #expect(panel.contains("keyboardShortcut(\(key)"), "缺少原有快捷键 \(key)")
        }
        #expect(panel.contains("KeyEquivalent(\"\\t\")"), "Tab 仍用于切换面板焦点（不是补全）")

        for forbidden in ["keyDown", "NSEvent", "performKeyEquivalent", "onKeyPress",
                          "NetworkCLICompletionEngine", "PromptModeDetector", "SuggestionController"] {
            #expect(!panel.contains(forbidden),
                    "面板不得接入原生键盘 / 补全引擎：\(forbidden)")
        }
    }

    @Test("懒加载：只读当前厂商那一份 JSON，且每厂商只读一次")
    func lazyLoadingBoundary() throws {
        let h = try Self.harness()
        let model = QuickCommandPanelModel()
        #expect(model.loadedNetworkVendors.isEmpty, "初始不得预读任何厂商")

        _ = Self.panel(h, context: Self.context(vendor: .linux, environment: .linuxPosix),
                       model: model).allItems
        #expect(model.loadedNetworkVendors.isEmpty, "Linux 会话不得读网络 JSON")

        _ = Self.panel(h, context: Self.context(vendor: .cisco), model: model).allItems
        #expect(model.loadedNetworkVendors == [.cisco], "只读当前厂商那一份")

        _ = Self.panel(h, context: Self.context(vendor: .huawei), model: model).allItems
        #expect(model.loadedNetworkVendors == [.cisco, .huawei], "切换厂商后各自加载，绝不四厂商合并")
    }

    // MARK: - 源码工具

    private static func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // TermFlowTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 仓库根
    }

    private static func sourceText(_ relativePath: String) throws -> String {
        try String(contentsOf: repositoryRoot().appendingPathComponent(relativePath),
                   encoding: .utf8)
    }

    private static func body(of signature: String, until nextSignature: String,
                             in text: String) -> String? {
        guard let start = text.range(of: signature) else { return nil }
        let rest = text[start.upperBound...]
        guard let end = rest.range(of: nextSignature) else { return String(rest) }
        return String(rest[..<end.lowerBound])
    }
}
