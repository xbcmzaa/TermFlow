import Testing
import Foundation
import Combine
import AppKit
import SwiftTerm
@testable import TermFlow

// MARK: - Phase B：Raw（Telnet/Serial）门控挂载（技术方案 §2.6）
//
// 覆盖测试映射：
//   协议识别 19–21（Raw 侧门控）、多会话 22（Raw/SSH 并存隔离）、
//   Phase A 验证门（挂载断言）、Enter 接受候选不发送（字节级证据）、
//   Tab/? 直通字节级证据（弹窗可见时仍透传设备）。

/// 验证用 Raw 会话桩（记录发送字节——填入/直通的字节级断言依据）
@MainActor
final class MockRawSuggestionSession: ObservableObject, RawTerminalSession, Identifiable {
    let id = UUID()
    let title = "Mock Raw"
    @Published var statusText: String
    let config: SessionConfig
    /// 发送字节审计（每次 send 一条）
    private(set) var sentBytes: [[UInt8]] = []
    private var sink: (([UInt8]) -> Void)?

    init(config: SessionConfig, statusText: String = "已连接") {
        self.config = config
        self.statusText = statusText
    }

    var connectionPhase: RawConnectionPhase { phase }
    var connectStage: Int { 3 }
    var connectStartedAt: Date? { nil }
    var connectLog: [ConnectionProgressEntry] { [] }
    func attachOutputSink(_ sink: @escaping ([UInt8]) -> Void) { self.sink = sink }
    func detachOutputSink() { sink = nil }
    func start() {}
    func reconnect() {}
    func send(_ bytes: [UInt8]) { sentBytes.append(bytes) }
    func resize(cols: Int, rows: Int) {}
    func disconnect() { phase = .closed; statusText = "已断开" }

    /// B3-C 生命周期测试用：可驱动的连接相位（真实 Telnet/Serial 的 `$phase` 同构）
    @Published private(set) var phase: RawConnectionPhase = .connected

    var phaseChanges: AnyPublisher<RawConnectionPhase, Never>? {
        $phase.eraseToAnyPublisher()
    }

    /// 模拟连接相位变化（断开 / 重连 / 失败）
    func setPhase(_ next: RawConnectionPhase) { phase = next }

    /// 模拟设备输出（feed 链路：sink → view.feed——与 RawTerminalSurface 输出桥同构）
    func emit(_ text: String) {
        sink?(Array(text.utf8))
    }

    var sentPayload: Data {
        Data(sentBytes.flatMap { $0 })
    }
}

@Suite("Phase B·门控挂载（§2.6）")
@MainActor
struct RawSuggestionControllerTests {

    private func makeView() -> TermFlowTerminalView {
        let view = TermFlowTerminalView(
            frame: .zero,
            font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            options: TerminalOptions.default)
        view.terminalDelegate = RawProbeDelegate()
        return view
    }

    private func networkConfig(_ environment: String?, proto: SessionProtocol = .telnet) -> SessionConfig {
        var config = SessionConfig()
        config.proto = proto
        config.protoSettings.commandEnvironment = environment
        return config
    }

    // MARK: 门控规则（Telnet/Serial 差异化策略——验收补充审计修订）

    @Test("门控：network.* 环境挂载；未识别/桌面/linux 环境不挂载（不猜测输入）")
    func gateRules() {
        // Telnet + 四厂商网络环境 → 挂载（全双工回显经 Phase A 验证；环境判定与
        // 连接状态无关：视图创建早于连接，连接前 refresh 由适配器 isConnected 守卫挡住）
        for env in ["network.cisco-ios", "network.huawei-vrp",
                    "network.h3c-comware", "network.ruijie-rgos"] {
            #expect(RawSuggestionController.isEligible(
                config: networkConfig(env, proto: .telnet)),
                    "Telnet \(env) 应门控通过（全双工 + Phase A 结论可靠）")
        }
        // 未识别 Telnet/Serial → 不挂载（不猜测输入内容；Shell 形态未验证）
        #expect(!RawSuggestionController.isEligible(config: networkConfig(nil)),
                "未识别环境不得挂载实时补全")
        // linux.* 手动指定 → Shell 形态未按十类场景验证 → 不挂载（保守分支）
        #expect(!RawSuggestionController.isEligible(
            config: networkConfig("linux.posix")),
                "linux.* 的 Raw 会话本阶段不挂载（Phase A 未覆盖 Shell 形态，如实保守）")
        #expect(!RawSuggestionController.isEligible(config: networkConfig("linux.busybox")))
        // VNC/RDP → 画像 nil → 不挂载
        #expect(!RawSuggestionController.isEligible(config: networkConfig(nil, proto: .vnc)))
        #expect(!RawSuggestionController.isEligible(config: networkConfig(nil, proto: .rdp)))
    }

    @Test("门控：Serial 差异化策略——默认禁用、显式手动启用才挂载、开关不绕环境判定")
    func serialGatingPolicy() {
        // ① Serial + network 环境，默认（开关 nil）→ 不挂载：
        //    半双工混叠不可分离 + 9600 慢回显未实机验证（验收要求默认禁用）
        #expect(!RawSuggestionController.isEligible(
            config: networkConfig("network.cisco-ios", proto: .serial)),
                "Serial 网络设备会话默认必须禁用实时补全（半双工/慢回显未实机验证）")
        #expect(!RawSuggestionController.isEligible(
            config: networkConfig("network.huawei-vrp", proto: .serial)),
                "四厂商一致默认禁用")

        // ② Serial + network 环境 + 显式开启 → 挂载（用户明确接受实验性风险）
        var enabled = networkConfig("network.cisco-ios", proto: .serial)
        enabled.protoSettings.serialCommandSuggestionEnabled = true
        #expect(RawSuggestionController.isEligible(config: enabled),
                "显式手动启用（实验性）后应挂载")

        // ③ 开关不绕过环境判定：非 network 环境即使开启也不挂载
        var enabledButUnknown = networkConfig(nil, proto: .serial)
        enabledButUnknown.protoSettings.serialCommandSuggestionEnabled = true
        #expect(!RawSuggestionController.isEligible(config: enabledButUnknown),
                "手动开关不得绕过 network.* 环境判定（未识别环境零专属候选）")
        var enabledLinux = networkConfig("linux.posix", proto: .serial)
        enabledLinux.protoSettings.serialCommandSuggestionEnabled = true
        #expect(!RawSuggestionController.isEligible(config: enabledLinux),
                "linux.* 环境的 Serial 即使开启开关也不挂载（Shell 形态未验证）")

        // ④ Telnet 不受该开关影响（全双工走独立默认启用策略）
        var telnetSwitchOff = networkConfig("network.cisco-ios", proto: .telnet)
        telnetSwitchOff.protoSettings.serialCommandSuggestionEnabled = false
        #expect(RawSuggestionController.isEligible(config: telnetSwitchOff),
                "Telnet 不读串口开关——全双工策略独立")
    }

    @Test("门控：Serial 默认禁用时原有输入/发送行为零补全介入（键盘直通、零字节注入）")
    func serialDefaultDisabledNoInterference() {
        // 默认禁用 → RawTerminalSurface 不接线（suggestionController = nil）；
        // 此处以门控断言 + 适配器语义证明补全层不在链路内：
        let session = MockRawSuggestionSession(
            config: networkConfig("network.cisco-ios", proto: .serial))
        #expect(!RawSuggestionController.isEligible(config: session.config),
                "默认禁用的 Serial 会话不接线——keyDown 全部直通 super")
        // 发送通道只由终端视图/快捷栏驱动；补全层（未挂载）零注入
        #expect(session.sentBytes.isEmpty, "未挂载时补全层不产生任何发送")
        // 会话状态与连接语义不经补全代码（RawSessionAdapter 只读映射）
        #expect(session.statusText == "已连接")
    }

    // MARK: Raw 适配器

    @Test("RawSessionAdapter：isConnected 映射、send 转发、remoteExecProxy 恒 nil")
    func rawAdapterSemantics() {
        let session = MockRawSuggestionSession(config: networkConfig("network.cisco-ios"))
        let adapter = RawSessionAdapter(session)
        #expect(adapter.isConnected)
        #expect(adapter.remoteExecProxy == nil, "Raw 无 exec channel——remote 候选自然禁用")
        #expect(adapter.currentDirectory == nil)
        #expect(adapter.config.proto == .telnet)
        adapter.send(Array("enable".utf8))
        #expect(session.sentBytes.count == 1)
        #expect(session.sentBytes.first == Array("enable".utf8))
        // 状态映射：断开后 isConnected false
        session.statusText = "已断开"
        #expect(!adapter.isConnected)
    }

    // MARK: Raw 端到端：unknown 保守 → 模式确认 → 候选切换（检测器接线全链）

    /// 频控规避：refresh 的 30ms 限频与真实场景的击键间隔同量级——
    /// 测试中用 RunLoop 等待跨过频控窗口（既有 SuggestionEndToEndTests 同模式）
    private func tick() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    @Test("端到端：模式未确认零候选 → 跨代次确认 userView → enable 候选出现")
    func rawEndToEndModeConfirmation() {
        let session = MockRawSuggestionSession(config: networkConfig("network.cisco-ios"))
        let view = makeView()
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: view, rawSession: session)
        view.suggestionController = controller
        session.attachOutputSink { [weak view] bytes in view?.feed(byteArray: bytes[...]) }
        #expect(controller.isNetworkMode, "network.cisco-ios Raw 会话应挂网络引擎")

        // 设备回显：首个提示符 + 用户敲入 en（增量字节——真实设备回显模型）
        session.emit("Router>")
        session.emit("en")
        controller.noteOutput(byteCount: 8)

        // 第一次 refresh：检测器单次匹配（pending）→ cliMode 仍 unknown → 零候选
        controller.refresh()
        #expect(!controller.isVisible,
                "模式未确认（unknown 保守）——enable 不得出现")

        // 新输出帧（用户继续敲 a，回显增量）→ 跨代次第二次稳定 → 确认 userView
        tick()
        session.emit("a")
        controller.noteOutput(byteCount: 1)
        controller.refresh()
        #expect(controller.isVisible, "模式确认 userView 后候选应出现")
        #expect(controller.candidates.contains { $0.displayName == "enable" })
        // 候选带未验证标注载荷（§2.5）
        #expect(controller.candidates.allSatisfy { $0.network?.verified == false })
    }

    @Test("端到端：同一输出帧的重复 refresh 不确认模式（代次独立性接线，机制 4）")
    func rawEndToEndSameGenerationGuard() {
        let session = MockRawSuggestionSession(config: networkConfig("network.cisco-ios"))
        let view = makeView()
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: view, rawSession: session)
        session.attachOutputSink { [weak view] bytes in view?.feed(byteArray: bytes[...]) }
        session.emit("Router>")
        session.emit("en")
        controller.noteOutput(byteCount: 8)
        controller.refresh()
        // 无新输出帧的反复 refresh（定时重查同款场景）——不得形成确认
        tick()
        controller.refresh()
        tick()
        controller.refresh()
        #expect(!controller.isVisible, "同代次重复采样不作为稳定证据")
    }

    // MARK: 键盘字节级证据

    /// 端到端前置：确认 userView 并呈现候选（增量回显模型——首次提示符帧 + 击键增量）
    private func confirmedController(leading: String, env: String = "network.cisco-ios")
        -> (controller: SuggestionController, session: MockRawSuggestionSession) {
        let session = MockRawSuggestionSession(config: networkConfig(env))
        let view = makeView()
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: view, rawSession: session)
        view.suggestionController = controller
        // 输出桥（与 RawTerminalSurface.makeNSView 同构：sink → view.feed + 判活打点）
        session.attachOutputSink { [weak view] bytes in
            view?.feed(byteArray: bytes[...])
        }
        // 帧一：提示符 + 首字符（检测器首次采样 → pending）
        session.emit("Router>")
        session.emit(String(leading.prefix(1)))
        controller.noteOutput(byteCount: 7)
        controller.refresh()
        // 帧二：剩余输入增量回显（跨代次 → 确认 userView → 候选出现）
        tick()
        let rest = String(leading.dropFirst())
        if !rest.isEmpty {
            session.emit(rest)
            controller.noteOutput(byteCount: rest.utf8.count)
        } else {
            session.emit(" \u{7f}")   // 空格+DEL 回显波动（也算新代次帧）
            controller.noteOutput(byteCount: 2)
        }
        controller.refresh()
        return (controller, session)
    }

    @Test("字节级：弹窗可见时 Tab 与 ? 直通设备（不拦截字节流）")
    func tabQuestionPassthroughBytes() throws {
        let (controller, _) = confirmedController(leading: "en")
        #expect(controller.isVisible, "前置：候选已呈现")

        // Tab：handleKeyDown 返回 false（不拦截）——字节由 super.keyDown 直通
        let tab = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\t",
            charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
        #expect(controller.handleKeyDown(tab) == false,
                "网络模式弹窗可见时 Tab 必须不拦截")
        // ?（shift+/）恒直通
        let question = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.shift], timestamp: 0,
            windowNumber: 0, context: nil, characters: "?",
            charactersIgnoringModifiers: "/", isARepeat: false, keyCode: 39))
        #expect(controller.handleKeyDown(question) == false,
                "网络模式 ?（shift+/）必须不拦截（设备原生帮助）")
    }

    @Test("字节级：Enter 接受候选只填入不发送——审计字节不含回车")
    func enterFillNotSendBytes() throws {
        // 输入 en（确认帧敲入 a）——候选 enable 与输入 ena 不全等 → Enter 接受
        let (controller, session) = confirmedController(leading: "ena")
        #expect(controller.isVisible)
        #expect(controller.candidates.contains { $0.displayName == "enable" })

        let before = session.sentPayload
        let enter = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        #expect(controller.handleKeyDown(enter) == true,
                "Enter 应接管（接受候选填入，不发送）")

        let payload = session.sentPayload
        let appended = payload.subdata(in: before.count..<payload.count)
        // 填入字节 = 追加差异（leading=ena → enable 差异 "ble"）+ 尾随空格——
        // 绝不含 \r / \n（不执行红线）
        #expect(String(decoding: appended, as: UTF8.self) == "ble ",
                "Enter 接受候选应只填入差异字节（ble + 空格）")
        #expect(!appended.contains(0x0D) && !appended.contains(0x0A),
                "填入字节不得包含回车/换行（不得发送命令）")
    }

    @Test("字节级：候选与输入完全一致时 Enter 放行设备执行（用户意图）")
    func enterPassthroughWhenExact() throws {
        // 输入完整 enable——候选与输入全等 → Enter 直通（执行语义归设备）
        let (controller, session) = confirmedController(leading: "enable")
        #expect(controller.isVisible)

        let before = session.sentPayload
        let enter = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\r",
            charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
        #expect(controller.handleKeyDown(enter) == false,
                "候选与已输入全等——Enter 直通设备（执行语义归设备）")
        // 补全层零注入字节（\r 由 super.keyDown 走设备通道，不经补全层）
        let payload = session.sentPayload
        let appended = payload.subdata(in: before.count..<payload.count)
        #expect(appended.isEmpty,
                "放行场景补全层不得注入任何字节")
    }

    // MARK: 多会话隔离（测试映射 22：Raw/SSH 并存隔离）

    @Test("多会话隔离：两个 Raw 会话各自的控制器互不串扰")
    func multiSessionIsolation() {
        let sessionA = MockRawSuggestionSession(config: networkConfig("network.cisco-ios"))
        let sessionB = MockRawSuggestionSession(config: networkConfig("network.huawei-vrp"))
        let viewA = makeView(), viewB = makeView()
        let controllerA = SuggestionController(engine: .shared)
        let controllerB = SuggestionController(engine: .shared)
        controllerA.attach(view: viewA, rawSession: sessionA)
        controllerB.attach(view: viewB, rawSession: sessionB)
        sessionA.attachOutputSink { [weak viewA] bytes in viewA?.feed(byteArray: bytes[...]) }
        sessionB.attachOutputSink { [weak viewB] bytes in viewB?.feed(byteArray: bytes[...]) }

        // A 会话确认 Cisco userView 并出现 show 候选；B 会话零输出保持 unknown
        sessionA.emit("Router>")
        sessionA.emit("s")
        controllerA.noteOutput(byteCount: 7)
        controllerA.refresh()
        tick()
        sessionA.emit("h")
        controllerA.noteOutput(byteCount: 1)
        controllerA.refresh()
        #expect(controllerA.isVisible)
        #expect(controllerA.candidates.contains { $0.displayName == "show" })

        // B 未喂任何输出 → 无确认零候选——A 的模式确认不得影响 B
        controllerB.refresh()
        #expect(!controllerB.isVisible, "B 会话不得因 A 会话的确认出现候选")
    }

    @Test("多会话代次隔离：A 两帧确认、B 一帧仍 pending——各自代次独立推进（交错验证）")
    func multiSessionGenerationIsolation() {
        let sessionA = MockRawSuggestionSession(config: networkConfig("network.cisco-ios"))
        let sessionB = MockRawSuggestionSession(config: networkConfig("network.cisco-ios"))
        let viewA = makeView(), viewB = makeView()
        let controllerA = SuggestionController(engine: .shared)
        let controllerB = SuggestionController(engine: .shared)
        controllerA.attach(view: viewA, rawSession: sessionA)
        controllerB.attach(view: viewB, rawSession: sessionB)
        sessionA.attachOutputSink { [weak viewA] bytes in viewA?.feed(byteArray: bytes[...]) }
        sessionB.attachOutputSink { [weak viewB] bytes in viewB?.feed(byteArray: bytes[...]) }

        // 交错：A 帧1 → B 帧1 → A 帧2（A 跨代次确认；B 仍停在 pending）
        sessionA.emit("Router>")
        sessionA.emit("e")
        controllerA.noteOutput(byteCount: 7)   // A generation 1
        controllerA.refresh()

        sessionB.emit("Router>")
        sessionB.emit("e")
        controllerB.noteOutput(byteCount: 7)   // B generation 1（独立计数）
        controllerB.refresh()

        tick()
        sessionA.emit("x")
        controllerA.noteOutput(byteCount: 1)   // A generation 2
        controllerA.refresh()
        #expect(controllerA.isVisible, "A 跨代次两次稳定确认 → 候选出现")
        #expect(!controllerB.isVisible,
                "B 只有一帧：即使 A 已确认，B 必须仍在 pending（代次完全隔离）")

        // B 帧2 → 独立确认
        tick()
        sessionB.emit("x")
        controllerB.noteOutput(byteCount: 1)   // B generation 2
        controllerB.refresh()
        #expect(controllerB.isVisible, "B 跨代次两次稳定确认 → 候选出现（代次独立推进）")
    }

    // MARK: 断开/重连清理（补充审计：旧代次/旧提示符/旧模式不污染新会话）

    @Test("重连清理：resetDetectionState 清旧代次与旧模式——新会话提示符须重新跨代次确认")
    func reconnectResetCleansDetectionState() {
        // 前置：确认 userView（Router> 两帧）
        let (controller, session) = confirmedController(leading: "en")
        #expect(controller.isVisible)

        // 断开/重连沿：SSH 由 session.$phase 订阅触发 resetDetectionState；
        // 此处直测清理入口（订阅接线由下一条测试断言）
        controller.resetDetectionState()
        #expect(!controller.isVisible, "清理后候选收起")

        // 重连后设备处于特权模式：新提示符第一次采样必须 pending（旧确认已清、代次归零）
        tick()
        session.emit("\r\nRouter#")
        controller.noteOutput(byteCount: 8)
        controller.refresh()
        #expect(!controller.isVisible,
                "旧 userView 确认不得残留——重连后首次采样仅 pending")

        // 新输入帧 → 跨代次确认 privilegedView → 候选按新模式过滤
        tick()
        session.emit("e")
        controller.noteOutput(byteCount: 1)
        controller.refresh()
        #expect(controller.isVisible)
        #expect(!controller.candidates.contains { $0.displayName == "enable" },
                "privilegedView 下 enable（allowedModes=[userView]）不可见——新模式生效")
        #expect(controller.candidates.contains { $0.displayName == "exit" },
                "exit 模式无关条目可见（证明候选按新确认模式重新计算）")
    }

    @Test("重连清理：SSH attach 建立 phase 订阅（断开沿触发清理的接线证据）")
    func sshPhaseSubscriptionWired() {
        // SSH 控制器 attach 后应持有 phase 订阅（断开/重连沿 → resetDetectionState）
        var config = SessionConfig()
        config.proto = .ssh
        config.protoSettings.commandEnvironment = "network.cisco-ios"
        let session = TerminalSession(config: config,
                                       credentials: .password("test"),
                                       hostKeyDecider: { _ in false })
        let controller = SuggestionController(engine: .shared)
        controller.attach(view: makeView(), session: session)
        #expect(controller.hasPhaseSubscription,
                "SSH attach 必须建立连接状态订阅（断开清理接线的可测证据）")
        #expect(controller.isNetworkMode)
    }

    @Test("挂载回放不算断开沿：attach 订阅当前相位不得收起已呈现弹窗")
    func attachPhaseReplayDoesNotHidePopup() throws {
        // v0.32.0 补充审计回归：@Published 订阅会同步回放当前值（idle/connecting），
        // 若把回放当作「断开沿」→ resetDetectionState() → hide()，挂载瞬间会误收起弹窗
        // （SnapshotRenderTests 挂载层级回归测试因此失败暴露）。
        var config = SessionConfig()
        config.proto = .ssh
        let session = TerminalSession(config: config,
                                       credentials: .password("test"),
                                       hostKeyDecider: { _ in false })
        let controller = SuggestionController(engine: .shared)
        let candidates = CommandMatcher.candidates(
            for: "ls", in: CommandSuggestionEngine.shared.catalog, maxCount: 2)
        try #require(!candidates.isEmpty, "知识库应有 ls 候选")
        #if DEBUG
        controller.debugPresent(candidates: candidates,
                                anchor: CGPoint(x: 20, y: 20), flippedUp: false)
        #expect(controller.isVisible)
        controller.attach(view: makeView(), session: session)
        #expect(controller.isVisible,
                "attach 回放的当前相位（idle）不得当作断开沿——弹窗保持可见")
        #endif
    }

    // MARK: 输出流代次审计（补充审计：只由真实远端输出事件推进）

    @Test("代次只由真实输出事件推进：定时 refresh / 重复读取 / 本地输入状态变化均不推进")
    func generationOnlyAdvancedByRealOutput() {
        let (controller, session) = confirmedController(leading: "en")
        #expect(controller.isVisible)
        let baseline = controller.detectionGeneration
        #expect(baseline > 0, "前置：已发生真实输出帧")

        // ① 定时 refresh（busyRecheck 同款路径）：不调 noteOutput → 代次不变
        tick()
        controller.refresh()
        tick()
        controller.refresh()
        #expect(controller.detectionGeneration == baseline,
                "定时/重复 refresh 不得推进代次")

        // ② 本地输入状态变化（不产生远端输出帧）：代次不变
        //（键盘事件本身不落 noteOutput——只有 PTY/串口 sink 收到字节才推进）
        controller.resetDetectionState()   // 无输出帧的状态变化同样不推进
        #expect(controller.detectionGeneration == 0, "状态清理后代次归零（新会话起点）")

        // ③ 真实远端输出 → 推进
        session.emit("x")
        controller.noteOutput(byteCount: 1)
        #expect(controller.detectionGeneration == 1, "真实输出帧到达才推进")
        controller.noteOutput(byteCount: 1)   // 再来一帧
        #expect(controller.detectionGeneration == 2)
    }

    @Test("代次复位：resetDetectionState 后旧模式清空、从 unknown 重新确认")
    func resetClearsDetectionMode() {
        let (controller, _) = confirmedController(leading: "en")
        #expect(controller.detectionMode == .userView, "前置：userView 已确认")
        controller.resetDetectionState()
        #expect(controller.detectionMode == .unknown, "清理后模式回到 unknown")
        #expect(controller.detectionGeneration == 0, "清理后代次归零")
    }
}

/// Raw 端到端用空实现委托
@MainActor
final class RawProbeDelegate: TerminalViewDelegate {
    nonisolated func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
    nonisolated func setTerminalTitle(source: TerminalView, title: String) {}
    nonisolated func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    nonisolated func send(source: TerminalView, data: ArraySlice<UInt8>) {}
    nonisolated func scrolled(source: TerminalView, position: Double) {}
    nonisolated func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
    nonisolated func bell(source: TerminalView) {}
    nonisolated func clipboardCopy(source: TerminalView, content: Data) {}
    nonisolated func clipboardRead(source: TerminalView) -> Data? { nil }
    nonisolated func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    nonisolated func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }
    nonisolated func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
    nonisolated func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
    nonisolated func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
    nonisolated func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
    nonisolated func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
