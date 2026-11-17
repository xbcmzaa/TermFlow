import Testing
import Foundation
@testable import TermFlow

// MARK: - 网络 CLI 引擎（v0.32.0 技术方案 §2.3）
//
// 覆盖测试映射：
//   四厂商 9–15（树走查逐级下降 × 模式）、模式切换统一模型（v3）、
//   unknown 保守（v2）、厂商隔离 16–18、候选来源（knowledge 标注）。

@Suite("网络引擎·树走查")
struct NetworkEngineTreeWalkTests {

    private let huawei = NetworkCLICompletionEngine(vendor: .huawei)
    private let cisco = NetworkCLICompletionEngine(vendor: .cisco)

    private func context(_ line: String, cursor: Int? = nil) -> CommandContext {
        CommandContextParser.parse(line: line, cursorOffset: cursor ?? line.utf16.count)
    }

    @Test("命令位置前缀过滤：dis → display（Huawei）")
    func commandPositionPrefix() {
        let candidates = huawei.suggestions(for: context("dis"), cliMode: .userView)
        #expect(!candidates.isEmpty)
        #expect(candidates.allSatisfy { $0.displayName.hasPrefix("dis") })
        #expect(candidates.contains { $0.displayName == "display" })
    }

    @Test("全等命中排第一：display → exact")
    func exactRanking() {
        let candidates = huawei.suggestions(for: context("display"), cliMode: .userView)
        #expect(candidates.first?.matchKind == .exact)
    }

    @Test("逐级下降：display ver → version（completedTokens 对齐）")
    func descendOneLevel() {
        let candidates = huawei.suggestions(for: context("display ver"), cliMode: .userView)
        #expect(!candidates.isEmpty)
        #expect(candidates.contains { $0.displayName == "version" })
        #expect(!candidates.contains { $0.displayName == "display" },
                "子命令位置不得回退出父命令本身")
    }

    @Test("四层深度走查：show ip interface br → brief（Cisco）")
    func descendFourLevels() {
        let candidates = cisco.suggestions(for: context("show ip interface br"), cliMode: .userView)
        #expect(!candidates.isEmpty)
        #expect(candidates.contains { $0.displayName == "brief" })
        // 候选载荷携带完整命令路径（UI 徽标/详情用）
        let brief = candidates.first { $0.displayName == "brief" }
        #expect(brief?.network?.fullCommandText == "show ip interface brief")
    }

    @Test("树上不存在的命令前缀 → 零候选（宁缺毋错）")
    func unknownCommandEmpty() {
        #expect(huawei.suggestions(for: context("xyz"), cliMode: .userView).isEmpty)
        #expect(huawei.suggestions(for: context("display xyz"), cliMode: .userView).isEmpty)
        #expect(huawei.suggestions(for: context("display version extra"), cliMode: .userView).isEmpty)
    }

    @Test("空白 token 不出候选（至少 1 个有效字符后显示）")
    func emptyTokenNoCandidates() {
        #expect(huawei.suggestions(for: context("display "), cliMode: .userView).isEmpty)
        let empty = CommandContextParser.parse(line: "", cursorOffset: 0)
        #expect(huawei.suggestions(for: empty, cliMode: .userView).isEmpty)
    }

    @Test("候选来源统一标注为 knowledge（§2.5）；载荷 verified=false 如实携带")
    func candidateSourceKnowledge() {
        let candidates = huawei.suggestions(for: context("dis"), cliMode: .userView)
        #expect(candidates.allSatisfy { $0.source == .knowledge })
        #expect(candidates.allSatisfy { $0.network != nil })
        #expect(candidates.allSatisfy { $0.network?.verified == false })
    }

    @Test("填入文本：命令位置为根节点名；子命令位置为子节点名")
    func insertTextSemantics() {
        let root = huawei.suggestions(for: context("dis"), cliMode: .userView)
            .first { $0.displayName == "display" }
        #expect(root?.effectiveInsertText == "display")
        let child = huawei.suggestions(for: context("display ver"), cliMode: .userView)
            .first { $0.displayName == "version" }
        #expect(child?.effectiveInsertText == "version")
    }

    @Test("候选上限：maxCandidates 截断")
    func maxCandidatesLimit() {
        let engine = NetworkCLICompletionEngine(vendor: .huawei, maxCandidates: 2)
        // display c 命中 clock / current-configuration / cpu-usage 等多条——上限截 2
        let withToken = engine.suggestions(for: context("display c"), cliMode: .userView)
        #expect(withToken.count <= 2)
    }
}

@Suite("网络引擎·allowedModes 门与模式切换（v3 统一模型）")
struct NetworkEngineModeGateTests {

    private let cisco = NetworkCLICompletionEngine(vendor: .cisco)
    private let huawei = NetworkCLICompletionEngine(vendor: .huawei)

    private func context(_ line: String) -> CommandContext {
        CommandContextParser.parse(line: line, cursorOffset: line.utf16.count)
    }

    @Test("userView 下 configure 不可见；privilegedView 可见（模式确认变化候选切换）")
    func configureVisibilityByMode() {
        let inUser = cisco.suggestions(for: context("con"), cliMode: .userView)
        #expect(!inUser.contains { $0.displayName.hasPrefix("configure") },
                "userView 下不得出现 configure")
        let inPrivileged = cisco.suggestions(for: context("con"), cliMode: .privilegedView)
        #expect(inPrivileged.contains { $0.displayName == "configure" })
    }

    @Test("targetMode 不参与过滤：userView 下 enable 必须可见（目标 privilegedView 不拦）")
    func enableVisibleInUserView() {
        let candidates = cisco.suggestions(for: context("en"), cliMode: .userView)
        #expect(candidates.contains { $0.displayName == "enable" },
                "enable 的 allowedModes=[userView]，目标模式不得参与显示过滤")
    }

    @Test("Huawei system-view 在 userView 可见；systemView 下不可见（allowedModes=[userView]）")
    func huaweiSystemViewChain() {
        let userView = huawei.suggestions(for: context("sys"), cliMode: .userView)
        #expect(userView.contains { $0.displayName == "system-view" })
        // 模式确认变化后候选自动切换：进入 systemView，system-view 不再出现
        let rootInSystem = huawei.suggestions(for: context("sys"), cliMode: .systemView)
        #expect(!rootInSystem.contains { $0.displayName == "system-view" },
                "systemView 下 system-view（allowedModes=[userView]）不可见")
    }

    @Test("configure terminal（子层）在 userView 不出现：中间层可对齐但叶层受 allowedModes 门拦截")
    func configureTerminalInUserView() {
        // 手打越权命令前缀：completedTokens=[configure] 可以下降，但 terminal 被 allowedModes 拦截
        let candidates = cisco.suggestions(for: context("configure ter"), cliMode: .userView)
        #expect(candidates.isEmpty,
                "userView 下手打 configure ter 也不得给出 terminal 候选")
        let inPrivileged = cisco.suggestions(for: context("configure ter"), cliMode: .privilegedView)
        #expect(inPrivileged.contains { $0.displayName == "terminal" })
    }

    @Test("exit 在任何已确认模式可见（allowedModes 空）；end 仅配置模式可见")
    func exitEndVisibility() {
        for mode in [CLIMode.userView, .privilegedView, .globalConfig, .interfaceConfig] {
            let candidates = cisco.suggestions(for: context("exi"), cliMode: mode)
            #expect(candidates.contains { $0.displayName == "exit" },
                    "\(mode) 下 exit 应可见（模式无关条目）")
        }
        let endInUser = cisco.suggestions(for: context("end"), cliMode: .userView)
        #expect(!endInUser.contains { $0.displayName == "end" },
                "end 的 allowedModes=[globalConfig, interfaceConfig]，userView 不可见")
        for mode in [CLIMode.globalConfig, .interfaceConfig] {
            let candidates = cisco.suggestions(for: context("end"), cliMode: mode)
            #expect(candidates.contains { $0.displayName == "end" },
                    "\(mode) 下 end 应可见（深层模式可见）")
        }
    }

    @Test("unknown 保守：仅模式无关条目可见，模式切换命令零显示")
    func unknownConservative() {
        // Cisco：unknown 下 enable（模式切换）与 exit（modeTransition≠nil）零显示；
        // show（allowedModes=[] 且 modeTransition=null）可见
        let ciscoE = cisco.suggestions(for: context("e"), cliMode: .unknown)
        #expect(!ciscoE.contains { $0.displayName == "enable" },
                "unknown 下模式切换命令零显示")
        let ciscoExi = cisco.suggestions(for: context("exi"), cliMode: .unknown)
        #expect(!ciscoExi.contains { $0.displayName == "exit" },
                "exit 带 modeTransition，unknown 下同样零显示")
        let ciscoSho = cisco.suggestions(for: context("sho"), cliMode: .unknown)
        #expect(ciscoSho.contains { $0.displayName == "show" },
                "show 模式无关（allowedModes=[] 且 modeTransition=null），unknown 下可见")

        // Huawei：display 模式无关可见；system-view（模式切换）不可见
        let huaweiD = huawei.suggestions(for: context("d"), cliMode: .unknown)
        #expect(huaweiD.contains { $0.displayName == "display" })
        let huaweiS = huawei.suggestions(for: context("s"), cliMode: .unknown)
        #expect(!huaweiS.contains { $0.displayName == "system-view" })

        // 子层同理：unknown 下 display version 可见、display this（带 allowedModes）不可见
        let version = huawei.suggestions(for: context("display t"), cliMode: .unknown)
        #expect(!version.contains { $0.displayName == "this" },
                "this 的 allowedModes=[interfaceConfig, systemView]，unknown 下不可见")
    }
}

@Suite("网络引擎·厂商隔离（16–18）")
struct NetworkEngineVendorIsolationTests {

    private let cisco = NetworkCLICompletionEngine(vendor: .cisco)
    private let huawei = NetworkCLICompletionEngine(vendor: .huawei)
    private let h3c = NetworkCLICompletionEngine(vendor: .h3c)
    private let ruijie = NetworkCLICompletionEngine(vendor: .ruijie)

    private func context(_ line: String) -> CommandContext {
        CommandContextParser.parse(line: line, cursorOffset: line.utf16.count)
    }

    @Test("Cisco 引擎不出 display（Huawei/H3C 系命令）；Huawei 引擎不出 show（Cisco/Ruijie 系）")
    func crossVendorCommandFamilies() {
        #expect(cisco.suggestions(for: context("dis"), cliMode: .userView).isEmpty,
                "Cisco 库无 display 族——零候选")
        #expect(huawei.suggestions(for: context("sho"), cliMode: .userView).isEmpty,
                "Huawei 库无 show 族——零候选")
        #expect(h3c.suggestions(for: context("sho"), cliMode: .userView).isEmpty)
    }

    @Test("Huawei 不出 H3C 候选：lldp 子命令命名独立（neighbor vs neighbor-information）")
    func huaweiH3cIsolation() {
        let huaweiLldp = huawei.suggestions(for: context("display lldp ne"), cliMode: .userView)
        #expect(huaweiLldp.contains { $0.displayName == "neighbor" })
        #expect(!huaweiLldp.contains { $0.displayName == "neighbor-information" })

        let h3cLldp = h3c.suggestions(for: context("display lldp ne"), cliMode: .userView)
        #expect(h3cLldp.contains { $0.displayName == "neighbor-information" })
        #expect(!h3cLldp.contains { $0.displayName == "neighbor" })
    }

    @Test("H3C 不出 Cisco 候选：diagnostic-information 为 H3C 独有")
    func h3cCiscoIsolation() {
        let h3cDiag = h3c.suggestions(for: context("display di"), cliMode: .userView)
        #expect(h3cDiag.contains { $0.displayName == "diagnostic-information" })
        let huaweiDiag = huawei.suggestions(for: context("display di"), cliMode: .userView)
        #expect(!huaweiDiag.contains { $0.displayName == "diagnostic-information" })
    }

    @Test("Ruijie 精简树独立维护：有 show cpu（RGOS 命名）而无 cdp/inventory（不复制 Cisco）")
    func ruijieIndependence() {
        let ruijieCpu = ruijie.suggestions(for: context("show c"), cliMode: .userView)
        #expect(ruijieCpu.contains { $0.displayName == "cpu" })
        #expect(!ruijieCpu.contains { $0.displayName == "cdp" },
                "Ruijie 精简树不得复制 Cisco 的 cdp")
        let ruijieRoute = ruijie.suggestions(for: context("show ip r"), cliMode: .userView)
        #expect(ruijieRoute.contains { $0.displayName == "route" })
        let ciscoRoute = cisco.suggestions(for: context("show ip r"), cliMode: .userView)
        #expect(ciscoRoute.contains { $0.displayName == "route" },
                "Cisco ip route 同名属正常（命令语义事实），但树各自维护")
    }

    @Test("候选载荷的厂商归属一致（隔离从数据源头保证）")
    func payloadVendorConsistency() {
        let huaweiCandidates = huawei.suggestions(for: context("dis"), cliMode: .userView)
        #expect(huaweiCandidates.allSatisfy { $0.network?.vendor == .huawei })
        let h3cCandidates = h3c.suggestions(for: context("dis"), cliMode: .userView)
        #expect(h3cCandidates.allSatisfy { $0.network?.vendor == .h3c })
    }
}
