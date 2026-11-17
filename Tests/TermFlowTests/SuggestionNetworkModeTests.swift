import Testing
import Foundation
import AppKit
import SwiftTerm
@testable import TermFlow

// MARK: - Phase 3：引擎协议与分派 + 网络键盘分支（v0.32.0 §2.3.1 / §2.2）
//
// 覆盖测试映射：
//   Tab/? 直通（v2）+ 键盘接管条件（v3）——决策矩阵纯函数全覆盖 +
//   控制器接线（attach 分派 / handleKeyDown 断言）；
//   协议识别 19–21 分派表（CompletionEngineRouter）；
//   Shell 包装转发零变化。

@Suite("网络键盘·决策矩阵（v3 §2.3.1 显式规则）")
struct NetworkKeyboardPolicyTests {

    private let tab = 48, up = 126, down = 125, esc = 53, enter = 36
    private let questionKey = 39   // / 与 ? 同键（? = shift+/）

    @Test("Tab 任何状态恒直通设备——含弹窗可见且有候选时")
    func tabAlwaysPassthrough() {
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: tab,
                                               isARepeat: false) == .passthrough)
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: tab,
                                               isARepeat: true) == .passthrough)
        #expect(NetworkKeyboardPolicy.decision(popupVisible: false, hasCandidates: false,
                                               modifiersEmpty: true, keyCode: tab,
                                               isARepeat: false) == .passthrough)
    }

    @Test("? 恒直通（shift+/ 修饰键非空 → 一切组合直通；设备原生帮助不被占用）")
    func questionAlwaysPassthrough() {
        // ? 的真实形态：shift 按下 → modifiersEmpty = false
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: true,
                                               modifiersEmpty: false, keyCode: questionKey,
                                               isARepeat: false) == .passthrough)
        // Ctrl/Alt 组合同样直通
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: true,
                                               modifiersEmpty: false, keyCode: up,
                                               isARepeat: false) == .passthrough)
    }

    @Test("↑↓ 仅弹窗可见且有候选时接管；无候选或弹窗关闭时直通（保留设备原生命令历史）")
    func arrowsConditional() {
        // 弹窗可见有候选 → 接管
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: up,
                                               isARepeat: false) == .consume)
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: down,
                                               isARepeat: false) == .consume)
        // 长按节流
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: up,
                                               isARepeat: true) == .repeatConsume)
        // 弹窗关闭 → 直通（设备历史导航）
        #expect(NetworkKeyboardPolicy.decision(popupVisible: false, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: up,
                                               isARepeat: false) == .passthrough)
        // 无候选 → 直通
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: false,
                                               modifiersEmpty: true, keyCode: down,
                                               isARepeat: false) == .passthrough)
    }

    @Test("Enter 仅弹窗激活时接受候选（consume→调用方填入不发送）；否则直通设备")
    func enterConditional() {
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: enter,
                                               isARepeat: false) == .consume)
        #expect(NetworkKeyboardPolicy.decision(popupVisible: false, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: enter,
                                               isARepeat: false) == .passthrough)
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: false,
                                               modifiersEmpty: true, keyCode: enter,
                                               isARepeat: false) == .passthrough)
    }

    @Test("Esc 仅弹窗激活时接管（关闭+同 token 抑制）；其余一切按键直通")
    func escAndOthers() {
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: esc,
                                               isARepeat: false) == .consume)
        #expect(NetworkKeyboardPolicy.decision(popupVisible: false, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: esc,
                                               isARepeat: false) == .passthrough)
        // 字母/空格等一切其他键直通（输入归设备回显）
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: 0,
                                               isARepeat: false) == .passthrough)
        #expect(NetworkKeyboardPolicy.decision(popupVisible: true, hasCandidates: true,
                                               modifiersEmpty: true, keyCode: 49,
                                               isARepeat: false) == .passthrough)
    }
}

@Suite("引擎分派·路由表（§2.2）")
struct CompletionEngineRouterTests {

    @Test("网络环境 → 网络引擎（四厂商）")
    func networkRoutes() {
        for (env, vendor) in [("network.cisco-ios", DeviceVendor.cisco),
                              ("network.huawei-vrp", .huawei),
                              ("network.h3c-comware", .h3c),
                              ("network.ruijie-rgos", .ruijie)] {
            var config = SessionConfig()
            config.protoSettings.commandEnvironment = env
            let profile = CompletionDeviceProfile.resolve(for: config, isConnected: true)
            #expect(CompletionEngineRouter.route(profile: profile) == .network(vendor),
                    "\(env) 应分派 \(vendor) 网络引擎")
        }
    }

    @Test("SSH Linux / SSH 未识别 → Shell 引擎（现有行为零变化）")
    func sshRoutes() {
        var linux = SessionConfig()
        linux.osName = "Ubuntu 22.04"
        linux.proto = .ssh
        #expect(CompletionEngineRouter.route(
            profile: CompletionDeviceProfile.resolve(for: linux, isConnected: true)) == .shell)

        var unidentified = SessionConfig()
        unidentified.proto = .ssh
        #expect(CompletionEngineRouter.route(
            profile: CompletionDeviceProfile.resolve(for: unidentified, isConnected: true)) == .shell)
    }

    @Test("未识别环境的 Telnet/Serial → 仅历史候选（knowledge 类零下发，不猜设备类型）")
    func rawHistoryOnly() {
        var telnet = SessionConfig()
        telnet.proto = .telnet
        #expect(CompletionEngineRouter.route(
            profile: CompletionDeviceProfile.resolve(for: telnet, isConnected: true)) == .historyOnly)

        var serial = SessionConfig()
        serial.proto = .serial
        #expect(CompletionEngineRouter.route(
            profile: CompletionDeviceProfile.resolve(for: serial, isConnected: true)) == .historyOnly)
    }

    @Test("VNC/RDP → 无引擎（nil）")
    func desktopNil() {
        var vnc = SessionConfig()
        vnc.proto = .vnc
        #expect(CompletionEngineRouter.route(
            profile: CompletionDeviceProfile.resolve(for: vnc, isConnected: true)) == nil)
        var rdp = SessionConfig()
        rdp.proto = .rdp
        #expect(CompletionEngineRouter.route(
            profile: CompletionDeviceProfile.resolve(for: rdp, isConnected: true)) == nil)
    }
}

@Suite("引擎协议·Shell 包装与网络指纹")
struct EngineProtocolTests {

    @Test("ShellCompletionEngine 包装转发：既有引擎行为零变化（命令/子命令/参数分派）")
    func shellWrapperForwards() {
        let specs = [CommandSpec(name: "docker", summary: "容器", summaryEN: "docker",
                                 category: .devops,
                                 subcommands: [SubcommandSpec(name: "ps", summary: "列出容器", options: nil)])]
        let shell = ShellCompletionEngine(engine: CommandSuggestionEngine(specs: specs,
                                                                          maxCandidates: 10))
        #expect(shell.isNetworkCLI == false)
        // 命令位置（catalog 即引擎同一目录——包装转发语义与控制器生产调用一致）
        let cmdContext = CommandContextParser.parse(line: "doc", cursorOffset: 3)
        let cmd = shell.suggestions(for: cmdContext, profile: nil, maxCount: 10,
                                    catalog: specs, ranking: .none)
        #expect(cmd.contains { $0.displayName == "docker" })
        // 子命令位置
        let subContext = CommandContextParser.parse(line: "docker p", cursorOffset: 8)
        let sub = shell.suggestions(for: subContext, profile: nil, maxCount: 10,
                                    catalog: specs, ranking: .none)
        #expect(sub.contains { $0.displayName == "ps" })
        // 空白 token 不出（既有行为）
        let empty = CommandContextParser.parse(line: "docker ", cursorOffset: 7)
        #expect(shell.suggestions(for: empty, profile: nil, maxCount: 10,
                                  catalog: specs, ranking: .none).isEmpty)
    }

    @Test("网络引擎协议入口：profile.cliMode 驱动（unknown 保守与确认模式行为一致）")
    func networkProtocolEntry() {
        let engine = NetworkCLICompletionEngine(vendor: .cisco)
        #expect(engine.isNetworkCLI == true)
        let context = CommandContextParser.parse(line: "en", cursorOffset: 2)
        var profile = CompletionDeviceProfile.resolve(for: {
            var config = SessionConfig()
            config.protoSettings.commandEnvironment = "network.cisco-ios"
            return config
        }(), isConnected: true)!
        // unknown（未确认）→ enable 零显示
        #expect(engine.suggestions(for: context, profile: profile, maxCount: 10,
                                   catalog: [], ranking: .none).isEmpty)
        // userView 确认 → enable 可见
        profile.cliMode = .userView
        let suggestions = engine.suggestions(for: context, profile: profile, maxCount: 10,
                                             catalog: [], ranking: .none)
        #expect(suggestions.contains { $0.displayName == "enable" })
        // network 候选 source 标注（§2.5）
        #expect(suggestions.allSatisfy { $0.source == .knowledge })
    }

    @Test("网络指纹：cliMode 变化必变（模式确认变化后同一输入必须重查）")
    func networkFingerprintChangesWithMode() {
        let context = CommandContextParser.parse(line: "dis", cursorOffset: 3)
        let base = SuggestionController.networkFingerprint(
            context: context, mode: .heuristic, cliMode: .userView,
            dismissedToken: nil, suggestionEnabled: true, minChars: 1, maxSuggestions: 10)
        let afterModeSwitch = SuggestionController.networkFingerprint(
            context: context, mode: .heuristic, cliMode: .privilegedView,
            dismissedToken: nil, suggestionEnabled: true, minChars: 1, maxSuggestions: 10)
        #expect(base != afterModeSwitch, "模式变化必须改变指纹（候选集自动切换依据）")
        let same = SuggestionController.networkFingerprint(
            context: context, mode: .heuristic, cliMode: .userView,
            dismissedToken: nil, suggestionEnabled: true, minChars: 1, maxSuggestions: 10)
        #expect(base == same, "同状态指纹稳定（输出高峰短路依据）")
    }
}

@Suite("控制器·网络模式接线（attach 分派 + 键盘矩阵）")
@MainActor
struct SuggestionControllerNetworkModeTests {

    /// 空实现委托（TerminalView 初始化需要；与 InputContextBridgeTests 同模式）
    private final class NullViewDelegate: TerminalViewDelegate {
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func send(source: TerminalView, data: ArraySlice<UInt8>) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func clipboardRead(source: TerminalView) -> Data? { nil }
        func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
        func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }
        func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
        func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
        func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    private func makeView() -> TermFlowTerminalView {
        let view = TermFlowTerminalView(frame: .zero,
                                        font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                                        options: TerminalOptions.default)
        view.terminalDelegate = NullViewDelegate()
        return view
    }

    private func makeSession(environment: String?) -> TerminalSession {
        var config = SessionConfig()
        if let environment { config.protoSettings.commandEnvironment = environment }
        return TerminalSession(config: config,
                               credentials: .password("test"),
                               hostKeyDecider: { _ in false })
    }

    private func keyEvent(_ keyCode: Int, characters: String,
                           modifiers: NSEvent.ModifierFlags = []) -> NSEvent? {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: 0, windowNumber: 0, context: nil,
                         characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: UInt16(keyCode))
    }

    private func networkCandidates() -> [SuggestionCandidate] {
        [SuggestionCandidate.makeNetwork(nodeName: "display", fullCommandText: "display",
                                          summary: "查看设备状态", token: "dis",
                                          vendor: .huawei, verified: false,
                                          knowledgeSource: "华为产品文档整理（未实机核实）")]
    }

    @Test("attach 分派：网络环境会话进入网络模式；普通 SSH 会话保持 Shell 模式")
    func attachDispatch() {
        // 网络环境（Cisco IOS）→ isNetworkMode
        let networkController = SuggestionController(engine: .shared)
        networkController.attach(view: makeView(),
                                 session: makeSession(environment: "network.cisco-ios"))
        #expect(networkController.isNetworkMode == true,
                "network.cisco-ios 会话应分派网络引擎")

        // 普通 SSH（无环境指定）→ Shell 模式零变化
        let shellController = SuggestionController(engine: .shared)
        shellController.attach(view: makeView(), session: makeSession(environment: nil))
        #expect(shellController.isNetworkMode == false,
                "普通 SSH 会话不得误入网络模式")
    }

    @Test("键盘矩阵：候选可见时 Tab 与 ? 直通（false=不拦截）；↑↓/Esc 接管")
    func keyboardMatrix() throws {
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: makeView(),
                         session: makeSession(environment: "network.huawei-vrp"))
        controller.debugPresent(candidates: networkCandidates(), anchor: .zero, flippedUp: false)
        #expect(controller.isVisible)

        // Tab：弹窗可见且有候选仍恒直通设备
        let tab = try #require(keyEvent(48, characters: "\t"))
        #expect(controller.handleKeyDown(tab) == false,
                "网络模式下 Tab 必须直通设备（返回 false = 不拦截）")

        // ?（shift+/）：修饰组合恒直通
        let question = try #require(keyEvent(39, characters: "?", modifiers: [.shift]))
        #expect(controller.handleKeyDown(question) == false,
                "网络模式下 ? 必须直通设备（设备原生帮助不被占用）")

        // ↑↓：弹窗可见有候选 → 接管（true）且选中移动
        let up = try #require(keyEvent(126, characters: "\u{1b}[A".description))
        #expect(controller.handleKeyDown(up) == true)
        #expect(controller.selectedIndex == 0,
                "单候选环形回绕：↑ 后仍在首项（或回绕至末项）")
        let down = try #require(keyEvent(125, characters: "\u{1b}[B".description))
        #expect(controller.handleKeyDown(down) == true)

        // Esc：接管关闭（isVisible → false）
        let esc = try #require(keyEvent(53, characters: "\u{1b}"))
        #expect(controller.handleKeyDown(esc) == true)
        #expect(controller.isVisible == false)
    }

    @Test("弹窗关闭/无候选时 ↑↓ 直通（保留设备原生命令历史导航）")
    func arrowsPassthroughWhenHidden() throws {
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: makeView(),
                         session: makeSession(environment: "network.huawei-vrp"))
        // 弹窗从未呈现（无候选）：↑↓ 必须直通设备
        let up = try #require(keyEvent(126, characters: "\u{1b}[A".description))
        #expect(controller.handleKeyDown(up) == false,
                "弹窗关闭时 ↑ 必须直通（设备原生命令历史）")
        let down = try #require(keyEvent(125, characters: "\u{1b}[B".description))
        #expect(controller.handleKeyDown(down) == false)
        // Tab 同样直通
        let tab = try #require(keyEvent(48, characters: "\t"))
        #expect(controller.handleKeyDown(tab) == false)
    }

    @Test("网络候选填入语义：Enter 接管仅当弹窗激活（决策矩阵集成路径）")
    func enterConsumedOnlyWhenVisible() throws {
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: makeView(),
                         session: makeSession(environment: "network.cisco-ios"))
        // 弹窗未激活：Enter 直通设备
        let enterHidden = try #require(keyEvent(36, characters: "\r"))
        #expect(controller.handleKeyDown(enterHidden) == false,
                "弹窗关闭时 Enter 必须直通设备（执行语义归设备）")
    }
}
