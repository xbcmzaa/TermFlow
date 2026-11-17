import Testing
import Foundation
@testable import TermFlow

// MARK: - 网络设备知识库（v0.32.0 技术方案 §2.4）
//
// 覆盖测试映射：四厂商独立加载与健全性、verified 如实标注、knowledgeSource
// 资料来源、v3 统一模式切换模型解析（无旧字段）、参数模型（v2）。

@Suite("网络知识库·加载与健全性")
struct NetworkKnowledgeBaseTests {

    private let allVendors: [DeviceVendor] = [.cisco, .huawei, .h3c, .ruijie]

    @Test("四厂商知识库独立加载：非空、厂商字段一致、数据健全")
    func loadAllVendors() {
        for vendor in allVendors {
            let commands = NetworkCommandRepository.loadCommands(for: vendor)
            #expect(!commands.isEmpty, "\(vendor.label) 知识库不应为空")
            let problems = NetworkCommandRepository.invalidEntries(commands)
            #expect(problems.isEmpty, "\(vendor.label) 数据问题：\(problems)")
        }
    }

    @Test("厂商隔离：各文件只含本厂商条目（跨库零串扰）")
    func vendorIsolation() {
        for vendor in allVendors {
            let commands = NetworkCommandRepository.loadCommands(for: vendor)
            // 全树（含后代）厂商字段必须一致
            func assertVendor(_ nodes: [NetworkCommandNode]) {
                for node in nodes {
                    #expect(node.vendor == vendor,
                            "\(vendor.label) 库中出现异厂商条目：\(node.name)")
                    assertVendor(node.children)
                }
            }
            assertVendor(commands)
        }
    }

    @Test("verified 全部如实标注为未验证（红线：未实机核实不得标 true）")
    func allEntriesUnverified() {
        for vendor in allVendors {
            let commands = NetworkCommandRepository.loadCommands(for: vendor)
            func assertUnverified(_ nodes: [NetworkCommandNode]) {
                for node in nodes {
                    #expect(!node.verified,
                            "\(vendor.label) 条目 \(node.name) 未经实机核实却标 verified=true")
                    assertUnverified(node.children)
                }
            }
            assertUnverified(commands)
        }
    }

    @Test("knowledgeSource 资料来源非空（与候选来源严格分开的静态标注）")
    func knowledgeSourcePresent() {
        let huawei = NetworkCommandRepository.loadCommands(for: .huawei)
        #expect(huawei.allSatisfy { !$0.knowledgeSource.isEmpty })
        // 抽样：资料来源描述「整理（未实机核实）」性质
        let display = huawei.first { $0.name == "display" }
        #expect(display?.knowledgeSource.contains("华为") == true)
        #expect(display?.knowledgeSource.contains("未实机核实") == true)
    }

    @Test("条目规模下限（四厂商均有可走查的查询树与模式切换命令）")
    func knowledgeBaseScale() {
        for vendor in allVendors {
            let commands = NetworkCommandRepository.loadCommands(for: vendor)
            let total = NetworkCommandRepository.totalNodeCount(commands)
            #expect(total >= 15, "\(vendor.label) 全树仅 \(total) 条，低于首批下限")
        }
        // Cisco 有四层深度样本（show ip interface brief）
        let cisco = NetworkCommandRepository.loadCommands(for: .cisco)
        let show = cisco.first { $0.name == "show" }
        let ip = show?.children.first { $0.name == "ip" }
        let interface = ip?.children.first { $0.name == "interface" }
        #expect(interface?.children.first { $0.name == "brief" } != nil,
                "Cisco 库应含 show ip interface brief 四层样本")
    }

    @Test("未知厂商返回空树（不猜测、零候选）")
    func unknownVendorEmpty() {
        #expect(NetworkCommandRepository.loadCommands(for: .unknown).isEmpty)
        #expect(NetworkCommandRepository.loadCommands(for: .linux).isEmpty)
    }
}

@Suite("网络知识库·模式切换统一模型（v3）")
struct NetworkModeTransitionModelTests {

    private func load(_ vendor: DeviceVendor, _ path: [String]) throws -> NetworkCommandNode {
        let commands = NetworkCommandRepository.loadCommands(for: vendor)
        var layer = commands
        var node: NetworkCommandNode?
        for token in path {
            node = layer.first { $0.name == token }
            #expect(node != nil, "\(vendor.label) 库缺节点：\(path.joined(separator: " "))")
            layer = node?.children ?? []
        }
        return try #require(node)
    }

    @Test("enable（Cisco）：userView 可见 + enter → privilegedView")
    func ciscoEnable() throws {
        let enable = try load(.cisco, ["enable"])
        #expect(enable.allowedModes == [.userView])
        let transition = try #require(enable.modeTransition)
        #expect(transition.type == .enter)
        #expect(transition.targetMode == .privilegedView)
    }

    @Test("普通命令 modeTransition 为 null（display version 等）")
    func plainCommandsNullTransition() throws {
        let version = try load(.huawei, ["display", "version"])
        #expect(version.modeTransition == nil)
        let display = try load(.huawei, ["display"])
        #expect(display.modeTransition == nil)
    }

    @Test("configure terminal（Cisco）：userView 不可见（allowedModes=privilegedView）+ enter → globalConfig")
    func ciscoConfigureTerminal() throws {
        let terminal = try load(.cisco, ["configure", "terminal"])
        #expect(terminal.allowedModes == [.privilegedView])
        let transition = try #require(terminal.modeTransition)
        #expect(transition.type == .enter)
        #expect(transition.targetMode == .globalConfig)
    }

    @Test("system-view（Huawei）：userView 可见 + enter → systemView")
    func huaweiSystemView() throws {
        let systemView = try load(.huawei, ["system-view"])
        #expect(systemView.allowedModes == [.userView])
        let transition = try #require(systemView.modeTransition)
        #expect(transition.type == .enter)
        #expect(transition.targetMode == .systemView)
    }

    @Test("exit 逐层退回：targetMode 为 nil（类型 exit，目标不定）")
    func exitTransitionTargetNil() throws {
        let exit = try load(.cisco, ["exit"])
        let transition = try #require(exit.modeTransition)
        #expect(transition.type == .exit)
        #expect(transition.targetMode == nil)
        let quit = try load(.huawei, ["quit"])
        #expect(quit.modeTransition?.type == .exit)
        #expect(quit.modeTransition?.targetMode == nil)
    }

    @Test("end/return 目标模式明确（privilegedView / userView）")
    func endReturnTargets() throws {
        let end = try load(.cisco, ["end"])
        #expect(end.modeTransition?.targetMode == .privilegedView)
        let `return` = try load(.huawei, ["return"])
        #expect(`return`.modeTransition?.targetMode == .userView)
    }

    @Test("统一模型：编码往返仅含 type/targetMode，无独立 targetMode/modeTransitionType 顶层字段")
    func noLegacyFieldsInEncoding() throws {
        let data = try JSONEncoder().encode(NetworkModeTransition(type: .enter, targetMode: .privilegedView))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let keys = try #require(object).keys
        #expect(keys.contains("type"))
        #expect(keys.contains("targetMode"))
        #expect(!keys.contains("modeTransitionType"), "不得存在独立 modeTransitionType 字段")
    }

    @Test("源 JSON 物理上不含旧字段名（modeTransitionType / mode_transition_type）")
    func sourceJSONHasNoLegacyFieldNames() throws {
        for (_, fileName) in NetworkCommandRepository.vendorFileNames {
            let url = try #require(Bundle.module.url(forResource: fileName, withExtension: "json"))
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(!text.contains("modeTransitionType"), "\(fileName) 含旧字段 modeTransitionType")
            #expect(!text.contains("mode_transition_type"), "\(fileName) 含旧字段 mode_transition_type")
            // 嵌套结构与取值形态由解码测试强验证（本套件其余用例 +
            // NetworkModeTransitionModelTests）；物理检查只防旧字段名混入
        }
    }

    @Test("目标模式为 unknown 字符串时按 nil 处理（进入/退回目标必须是具体模式）")
    func unknownTargetRejected() throws {
        let json = """
        {"type": "exit", "targetMode": "unknown"}
        """
        let transition = try JSONDecoder().decode(NetworkModeTransition.self, from: Data(json.utf8))
        #expect(transition.type == .exit)
        #expect(transition.targetMode == nil)
    }
}

@Suite("网络知识库·参数模型（v2）")
struct NetworkParameterModelTests {

    @Test("display interface（Huawei）：required 参数 + interface-name 格式 + remoteEnumeration 占位")
    func huaweiInterfaceParameter() throws {
        let commands = NetworkCommandRepository.loadCommands(for: .huawei)
        let display = commands.first { $0.name == "display" }
        let interface = try #require(display?.children.first { $0.name == "interface" })
        let parameter = try #require(interface.parameters.first)
        #expect(parameter.name == "interface")
        #expect(parameter.type == "interface")
        #expect(parameter.required)
        #expect(parameter.format == "interface-name")
        #expect(parameter.enumValues == nil)
        // remoteEnumeration 仅结构占位（reserved），本阶段不实现远程枚举
        #expect(parameter.remoteEnumeration == "reserved")
    }

    @Test("ping（Huawei）：ip-address 参数格式")
    func huaweiPingParameter() throws {
        let commands = NetworkCommandRepository.loadCommands(for: .huawei)
        let ping = try #require(commands.first { $0.name == "ping" })
        let parameter = try #require(ping.parameters.first { $0.name == "ip" })
        #expect(parameter.format == "ip-address")
        #expect(parameter.required)
    }

    @Test("参数缺省字段兼容（required 省略按 false）")
    func decodeTolerant() throws {
        let json = """
        {"name": "demo", "type": "string", "summary": "演示参数"}
        """
        let parameter = try JSONDecoder().decode(NetworkCommandParameter.self, from: Data(json.utf8))
        #expect(!parameter.required)
        #expect(parameter.enumValues == nil)
        #expect(parameter.format == nil)
        #expect(parameter.remoteEnumeration == nil)
    }

    @Test("节点缺省字段兼容（children/allowedModes/parameters 省略不崩）")
    func nodeDecodeTolerant() throws {
        let json = """
        {"name": "demo", "summary": "演示", "vendor": "cisco", "knowledge_source": "演示来源"}
        """
        let node = try JSONDecoder().decode(NetworkCommandNode.self, from: Data(json.utf8))
        #expect(node.children.isEmpty)
        #expect(node.allowedModes.isEmpty)
        #expect(node.parameters.isEmpty)
        #expect(node.modeTransition == nil)
        #expect(!node.verified)
        #expect(node.risk == .readOnly)
    }
}
