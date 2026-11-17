import Foundation
import Testing
@testable import TermFlow

// MARK: - Phase A 四来源 Adapter 测试
//
// 覆盖迁移计划 Phase A「测试要求」的字段映射部分：
//   - 四个来源各 ≥ 1 组黄金用例（逐字段对照）
//   - 上下文过滤**委托既有实现**（不重写规则）的行为断言
//   - 来源专属属性、厂商声明、验证状态、远端验证标记完整保留

@Suite("四来源 Adapter 字段映射")
struct CommandSourceAdapterTests {

    // MARK: 上下文构造

    static func linuxSSHContext(vendor: DeviceVendor = .linux,
                                shell: ShellType = .bash,
                                systemd: Bool = true,
                                cliMode: CLIMode = .unknown) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh, environment: .linuxPosix,
                             vendor: vendor, shell: shell,
                             sessionID: UUID(), isConnected: true,
                             detectionSource: .manual,
                             currentCLIMode: cliMode, systemdAvailable: systemd)
    }

    static func networkContext(vendor: DeviceVendor,
                               environment: TargetEnvironment,
                               cliMode: CLIMode = .unknown) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh, environment: environment,
                             vendor: vendor, sessionID: UUID(), isConnected: true,
                             detectionSource: .manual, currentCLIMode: cliMode)
    }

    // MARK: 用户自定义

    @Test("Snippet 黄金用例：字段逐一映射，ID 前缀不变")
    func snippetGoldenCase() {
        var snippet = Snippet()
        snippet.id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        snippet.name = "查看磁盘"
        snippet.content = "df -h"
        snippet.note = "磁盘占用"
        snippet.category = "运维"
        snippet.protocolsRaw = "ssh"
        snippet.environmentsRaw = "linux.posix"
        snippet.vendorsRaw = "linux"
        snippet.riskRaw = "low"
        snippet.outputSensitivityRaw = "normal"

        let commands = UserSnippetAdapter(snippets: [snippet]).entries(context: Self.linuxSSHContext())
        #expect(commands.count == 1)
        guard let command = commands.first else { return }

        #expect(command.id == "snippet:11111111-2222-3333-4444-555555555555")
        #expect(command.source == .userSnippet)
        #expect(command.title == "查看磁盘")
        #expect(command.command == "df -h")
        #expect(command.summary == "磁盘占用")
        #expect(command.category == .systemInfo)
        #expect(command.tags.isEmpty, "Snippet 侧暂无标签概念")
        #expect(command.parameters.isEmpty)
        #expect(command.safety.risk == .low)
        #expect(command.safety.outputSensitivity == .normal)
        #expect(command.availability == .insertAllowed)
        #expect(command.execution == .neverAutoExecute)
        #expect(command.verification == .unverified)
        #expect(command.kind == .mutation, "risk = .low 不是只读 → 投影为 mutation")
        #expect(command.vendorScope?.declaredVendors == [.linux])
        #expect(command.platformScope?.protocols == [.ssh])
        #expect(command.platformScope?.environments == [.linuxPosix])
        #expect(command.rawCategory == "运维")
        #expect(command.presetAttributes == nil)
        #expect(command.shellAttributes == nil)
        #expect(command.networkAttributes == nil)
    }

    @Test("Snippet 未标注风险与敏感度时显式兜底为只读 / 普通")
    func snippetOptionalFieldsFallback() {
        var snippet = Snippet()
        snippet.name = "临时"
        snippet.content = "whoami"
        snippet.protocolsRaw = "ssh"
        #expect(snippet.risk == nil)
        #expect(snippet.outputSensitivity == nil)

        let command = UserSnippetAdapter(snippets: [snippet])
            .entries(context: Self.linuxSSHContext()).first
        #expect(command?.safety.risk == .readOnly)
        #expect(command?.safety.outputSensitivity == .normal)
        #expect(command?.execution == .neverAutoExecute)
    }

    @Test("Snippet 可见性委托既有 isVisible：旧命令仅 SSH")
    func snippetLegacyOnlySSH() {
        var legacy = Snippet()
        legacy.name = "旧命令"
        legacy.content = "ls"
        #expect(legacy.isLegacyCommand)

        let adapter = UserSnippetAdapter(snippets: [legacy])
        #expect(adapter.entries(context: Self.linuxSSHContext()).count == 1)

        let telnet = CommandCenterContext(sessionProtocol: .telnet, environment: .linuxPosix,
                                          vendor: .linux, sessionID: UUID(), isConnected: true,
                                          detectionSource: .manual)
        #expect(adapter.entries(context: telnet).isEmpty)
    }

    @Test("Snippet 声明厂商时按既有 isVisible 严格过滤")
    func snippetDeclaredVendorFiltered() {
        var snippet = Snippet()
        snippet.name = "仅 Cisco"
        snippet.content = "show version"
        snippet.protocolsRaw = "ssh"
        snippet.vendorsRaw = "cisco"

        let adapter = UserSnippetAdapter(snippets: [snippet])
        #expect(adapter.entries(context: Self.linuxSSHContext()).isEmpty)
        #expect(adapter.entries(context: Self.networkContext(vendor: .cisco,
                                                             environment: .ciscoIOS)).count == 1)
    }

    @Test("Snippet 厂商为空 = 不限厂商（不得被统一层收紧）")
    func snippetEmptyVendorMeansUnrestricted() {
        var snippet = Snippet()
        snippet.name = "通用"
        snippet.content = "echo hi"
        snippet.protocolsRaw = "ssh"
        let adapter = UserSnippetAdapter(snippets: [snippet])

        let cisco = Self.networkContext(vendor: .cisco, environment: .ciscoIOS)
        #expect(adapter.entries(context: cisco).count == 1,
                "appliesToVendors 为空 = 不限厂商，任何厂商下都应可见")
        #expect(adapter.entries(context: cisco).first?.vendorScope?.isGeneric == true)
    }

    // MARK: 系统预置

    @Test("预置黄金用例：来源专属属性、参数、验证状态完整保留")
    func presetGoldenCase() {
        let preset = PresetCommand(
            id: "linux.posix.uptime",
            name: "运行时长与平均负载",
            commandTemplate: "uptime",
            description: "开机时长、登录用户数、平均负载",
            category: "基础信息",
            protocols: [.ssh],
            environments: [.linuxPosix],
            vendors: [.linux],
            risk: .readOnly,
            parameters: [CommandParameter(name: "目标", placeholder: "{HOST}", type: .host,
                                          description: "主机名", isRequired: false)],
            requiredCLIMode: nil,
            requiresSystemd: true,
            isInteractive: false,
            isShellSpecific: true,
            verified: false,
            tags: ["内核", "系统"]
        )

        let commands = PresetCommandAdapter(presets: [preset]).entries(context: Self.linuxSSHContext())
        #expect(commands.count == 1)
        guard let command = commands.first else { return }

        #expect(command.id == "preset:linux.posix.uptime")
        #expect(command.source == .systemPreset)
        #expect(command.category == .systemInfo)
        #expect(command.tags == ["内核", "系统"])
        #expect(command.parameters.count == 1)
        #expect(command.parameters.first?.placeholder == "{HOST}")
        #expect(command.parameters.first?.isRequired == false)
        #expect(command.safety.risk == .readOnly)
        #expect(command.verification == .unverified)
        #expect(command.presetAttributes?.requiresSystemd == true)
        #expect(command.presetAttributes?.isShellSpecific == true)
        #expect(command.presetAttributes?.isInteractive == false)
        #expect(command.presetAttributes?.requiredCLIMode == nil)
        #expect(command.vendorScope?.declaredVendors == [.linux])
        #expect(command.shellAttributes == nil)
        #expect(command.networkAttributes == nil)
        #expect(command.rawCategory == "基础信息")
    }

    @Test("预置高风险命令：execution 派生为 requireConfirmation 且必须确认")
    func presetHighRisk() {
        let preset = PresetCommand(id: "probe.high", name: "危险命令", commandTemplate: "rm -rf /tmp/x",
                                   category: "文件与磁盘", protocols: [.ssh],
                                   environments: [.linuxPosix], vendors: [.linux],
                                   risk: .high, outputSensitivity: .sensitive)
        let command = PresetCommandAdapter(presets: [preset])
            .entries(context: Self.linuxSSHContext()).first
        #expect(command?.execution == .requireConfirmation)
        #expect(command?.requiresUserConfirmation == true)
        #expect(command?.permitsAutomaticExecution == false)
        #expect(command?.safety.outputSensitivity == .sensitive)
    }

    @Test("预置停用集合生效（无记录 = 默认启用）")
    func presetDisabledFiltered() {
        let preset = PresetCommand(id: "p1", name: "n", commandTemplate: "true",
                                    category: "基础信息", protocols: [.ssh],
                                    environments: [.linuxPosix], vendors: [.linux])
        #expect(PresetCommandAdapter(presets: [preset]).entries(context: Self.linuxSSHContext()).count == 1)
        #expect(PresetCommandAdapter(presets: [preset], disabledPresetIDs: ["p1"])
            .entries(context: Self.linuxSSHContext()).isEmpty)
    }

    @Test("预置厂商未知时一条都不显示（委托既有 matches 的严格厂商门）")
    func presetUnknownVendorShowsNothing() {
        let unknownVendorContext = CommandCenterContext(sessionProtocol: .ssh,
                                                        environment: .genericTerminal,
                                                        vendor: .unknown, sessionID: UUID(),
                                                        isConnected: true, detectionSource: .none)
        let adapter = PresetCommandAdapter()
        #expect(adapter.entries(context: unknownVendorContext).isEmpty,
                "83 条预置全部声明单一厂商，厂商未知时应为空（既有行为）")
    }

    @Test("预置库全量可映射（83 条无一条丢失）")
    func presetLibraryFullyMapped() {
        let context = Self.linuxSSHContext()
        let commands = PresetCommandAdapter().entries(context: context)
        let expected = PresetCommandLibrary.all.filter { $0.matches(context) }.count
        #expect(commands.count == expected)
        #expect(!commands.isEmpty)
        // 全部为预置来源，且 ID 前缀正确
        #expect(commands.allSatisfy { $0.source == .systemPreset })
        #expect(commands.allSatisfy { $0.id.hasPrefix("preset:") })
        // 现有 83 条全部 readOnly → 全部 neverAutoExecute
        #expect(commands.allSatisfy { $0.execution == .neverAutoExecute })
        #expect(commands.allSatisfy { !$0.permitsAutomaticExecution })
    }

    // MARK: Shell 知识库

    @Test("Shell 知识库 106 条全部可映射（无丢失）")
    func shellLibraryFullyMapped() {
        let specs = CommandSpecRepository.loadBuiltins()
        #expect(specs.count == 106)
        let commands = ShellKnowledgeAdapter(specs: specs).entries(context: Self.linuxSSHContext())
        #expect(commands.count == specs.count)
        #expect(Set(commands.map(\.id)).count == specs.count, "ID 不得重复")
        #expect(commands.allSatisfy { $0.id.hasPrefix("knowledge:shell:") })
    }

    @Test("Shell 黄金用例：选项只取 requiresValue，subcommands 不进参数")
    func shellGoldenCase() {
        let spec = CommandSpec(name: "grep", summary: "文本搜索", summaryEN: "search text",
                               category: .basic, aliases: ["egrep"], keywords: ["搜索"],
                               insertText: "grep",
                               requiresRemoteValidation: true,
                               subcommands: [SubcommandSpec(name: "--color", summary: "着色", options: nil)],
                               options: [OptionSpec(name: "-A", summary: "命中后 N 行",
                                                    requiresValue: true, valueType: nil),
                                         OptionSpec(name: "-i", summary: "忽略大小写",
                                                    requiresValue: false, valueType: nil)])
        let commands = ShellKnowledgeAdapter(specs: [spec])
            .entries(context: Self.linuxSSHContext())
        #expect(commands.count == 1)
        guard let command = commands.first else { return }

        #expect(command.id == "knowledge:shell:grep")
        #expect(command.title == "grep")
        #expect(command.command == "grep")
        #expect(command.summary == "文本搜索")
        #expect(command.category == .systemInfo)
        #expect(command.parameters.count == 1, "只有 requiresValue == true 的 -A 进入参数")
        #expect(command.parameters.first?.name == "-A")
        #expect(command.parameters.first?.isRequired == nil)
        #expect(command.shellAttributes?.options.count == 2, "开关型选项保留在 shellAttributes")
        #expect(command.shellAttributes?.subcommands.count == 1)
        #expect(command.shellAttributes?.aliases == ["egrep"])
        #expect(command.requiresRemoteValidation)
        #expect(command.safety.risk == .readOnly)
        #expect(command.execution == .neverAutoExecute)
        #expect(command.verification == .unverified)
        #expect(command.vendorScope?.declaration == .notDeclared)
        #expect(command.tags.contains("egrep"))
        #expect(command.tags.contains("搜索"))
        #expect(command.rawCategory == "basic")
    }

    @Test("Shell 知识库不参与厂商过滤（来源无厂商维度）")
    func shellIgnoresVendor() {
        let specs = CommandSpecRepository.loadBuiltins()
        let adapter = ShellKnowledgeAdapter(specs: specs)
        let linux = adapter.entries(context: Self.linuxSSHContext())
        let cisco = adapter.entries(context: Self.networkContext(vendor: .cisco,
                                                                 environment: .ciscoIOS))
        #expect(linux.count == cisco.count, "Shell 知识库不做厂商过滤；是否展示由消费者按来源收敛")
    }

    @Test("Shell 远端验证标记被保留（16 条）")
    func shellRemoteValidationPreserved() {
        let commands = ShellKnowledgeAdapter(specs: CommandSpecRepository.loadBuiltins())
            .entries(context: Self.linuxSSHContext())
        let flagged = commands.filter(\.requiresRemoteValidation)
        #expect(!flagged.isEmpty)
        #expect(flagged.allSatisfy { $0.verification == .unverified },
                "无 verified 字段 → 一律 .unverified，不推断")
    }

    // MARK: 网络知识库

    @Test("网络知识库四厂商节点全部可映射（81 节点）")
    func networkAllVendorsFullyMapped() {
        var total = 0
        for (vendor, environment) in Self.vendorEnvironments {
            let nodes = NetworkCommandRepository.loadCommands(for: vendor)
            let adapter = NetworkKnowledgeAdapter(vendor: vendor, commands: nodes)

            // 模式门会隐藏部分条目，故取「所有模式的并集」验证覆盖率
            var seen = Set<String>()
            for mode in CLIMode.allCases {
                let context = Self.networkContext(vendor: vendor, environment: environment,
                                                  cliMode: mode)
                let commands = adapter.entries(context: context)
                #expect(commands.allSatisfy { $0.source == .vendorKnowledge })
                #expect(commands.allSatisfy { $0.id.hasPrefix("knowledge:vendor:\(vendor.rawValue):") })
                for command in commands { seen.insert(command.id) }
            }
            #expect(seen.count == NetworkCommandRepository.totalNodeCount(nodes),
                    "\(vendor) 有节点未被任何模式覆盖")
            total += seen.count
        }
        #expect(total == 81, "四厂商节点总数应为 81，实际 \(total)")
    }

    @Test("网络黄金用例：来源专属属性与厂商声明完整保留")
    func networkGoldenCase() {
        let node = NetworkCommandNode(
            name: "interface",
            children: [],
            summary: "接口配置",
            vendor: .cisco,
            platform: "IOS / IOS XE",
            softwareRange: "15.x",
            allowedModes: [.globalConfig],
            modeTransition: nil,
            parameters: [NetworkCommandParameter(name: "interface", type: "interface",
                                                 summary: "接口名", required: true,
                                                 format: "interface-name",
                                                 remoteEnumeration: "reserved")],
            category: .network,
            risk: .medium,
            verified: false,
            knowledgeSource: "Cisco 官方配置指南整理"
        )
        let commands = NetworkKnowledgeAdapter(vendor: .cisco, commands: [node])
            .entries(context: Self.networkContext(vendor: .cisco, environment: .ciscoIOS,
                                                  cliMode: .globalConfig))
        #expect(commands.count == 1)
        guard let command = commands.first else { return }

        #expect(command.id == "knowledge:vendor:cisco:interface")
        #expect(command.title == "interface")
        #expect(command.category == .network)
        #expect(command.networkAttributes?.allowedModes == [.globalConfig])
        #expect(command.networkAttributes?.platform == "IOS / IOS XE")
        #expect(command.networkAttributes?.softwareRange == "15.x")
        #expect(command.parameters.first?.kind == .interface)
        #expect(command.parameters.first?.isRequired == true)
        #expect(command.parameters.first?.formatHint == "interface-name")
        #expect(command.vendorScope?.declaredVendors == [.cisco])
        #expect(command.verification == .unverified)
        #expect(command.provenance.source == "Cisco 官方配置指南整理")
        #expect(command.sourceReferences.first?.versionConstraint == "15.x")
        #expect(command.safety.risk == .medium)
        #expect(command.execution == .neverAutoExecute)
    }

    @Test("网络厂商隔离：本厂商 Adapter 在其它厂商上下文返回空")
    func networkVendorIsolation() {
        let huaweiNodes = NetworkCommandRepository.loadCommands(for: .huawei)
        let adapter = NetworkKnowledgeAdapter(vendor: .huawei, commands: huaweiNodes)

        #expect(adapter.entries(context: Self.networkContext(vendor: .cisco,
                                                             environment: .ciscoIOS)).isEmpty)
        #expect(!adapter.entries(context: Self.networkContext(vendor: .huawei,
                                                              environment: .huaweiVRP,
                                                              cliMode: .userView)).isEmpty)
    }

    @Test("网络模式门委托既有 isVisible：unknown 模式下仅模式无关条目可见")
    func networkModeGateDelegated() {
        let nodes = [
            NetworkCommandNode(name: "version", summary: "版本", vendor: .cisco,
                               allowedModes: [], risk: .readOnly, verified: false,
                               knowledgeSource: "test"),
            NetworkCommandNode(name: "configure", summary: "进入配置", vendor: .cisco,
                               allowedModes: [.privilegedView],
                               modeTransition: NetworkModeTransition(type: .enter,
                                                                     targetMode: .globalConfig),
                               risk: .low, verified: false, knowledgeSource: "test"),
        ]
        let adapter = NetworkKnowledgeAdapter(vendor: .cisco, commands: nodes)

        let unknown = adapter.entries(context: Self.networkContext(vendor: .cisco,
                                                                   environment: .ciscoIOS,
                                                                   cliMode: .unknown))
        #expect(unknown.map(\.title) == ["version"])

        let privileged = adapter.entries(context: Self.networkContext(vendor: .cisco,
                                                                      environment: .ciscoIOS,
                                                                      cliMode: .privilegedView))
        #expect(privileged.count == 2)
    }

    @Test("网络子命令路径拼接为完整命令（父与子分别成条）")
    func networkNestedPaths() {
        let child = NetworkCommandNode(name: "version", summary: "版本", vendor: .huawei,
                                       allowedModes: [], risk: .readOnly, verified: false,
                                       knowledgeSource: "test")
        let parent = NetworkCommandNode(name: "display", children: [child], summary: "显示",
                                        vendor: .huawei, allowedModes: [],
                                        risk: .readOnly, verified: false,
                                        knowledgeSource: "test")
        let commands = NetworkKnowledgeAdapter(vendor: .huawei, commands: [parent])
            .entries(context: Self.networkContext(vendor: .huawei, environment: .huaweiVRP))
        #expect(commands.map(\.title).sorted() == ["display", "display version"])
        #expect(commands.allSatisfy { $0.command == $0.title })
    }

    @Test("串库防御：条目厂商与 Adapter 不符时被丢弃")
    func networkCrossVendorNodesDropped() {
        let mixed = [
            NetworkCommandNode(name: "show", summary: "s", vendor: .cisco,
                               risk: .readOnly, verified: false, knowledgeSource: "test"),
            NetworkCommandNode(name: "display", summary: "d", vendor: .huawei,
                               risk: .readOnly, verified: false, knowledgeSource: "test"),
        ]
        let commands = NetworkKnowledgeAdapter(vendor: .cisco, commands: mixed)
            .entries(context: Self.networkContext(vendor: .cisco, environment: .ciscoIOS))
        #expect(commands.map(\.title) == ["show"])
    }

    // MARK: 辅助

    static let vendorEnvironments: [(DeviceVendor, TargetEnvironment)] = [
        (.cisco, .ciscoIOS), (.huawei, .huaweiVRP), (.h3c, .h3cComware), (.ruijie, .ruijieRGOS),
    ]
}
