import XCTest
import RoyalVNCKit
@testable import TermFlow

// MARK: - 命令中心测试 4：VNC 桌面动作与 Telnet/串口快捷栏发送语义
//（任务书测试 13、16、19 + §6 VNC 按键成对/本地快捷键不误触）

/// 便捷构造（与既有测试同款）
private extension SessionConfig {
    init(host: String) {
        self.init()
        self.host = host
    }
}

/// 记录按键序列的 Mock 发送器（VNCKeySender 可注入抽象，供单测使用）
private final class MockKeySender: VNCKeySender, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    private(set) var fullScreenToggleCount = 0

    var events: [String] {
        lock.lock(); defer { lock.unlock() }
        return storage
    }

    func keyDown(_ key: VNCActionKey) {
        lock.lock(); defer { lock.unlock() }
        storage.append("down:\(key.rawValue)")
    }

    func keyUp(_ key: VNCActionKey) {
        lock.lock(); defer { lock.unlock() }
        storage.append("up:\(key.rawValue)")
    }

    func toggleFullScreen() {
        lock.lock(); defer { lock.unlock() }
        fullScreenToggleCount += 1
    }
}

// MARK: VNC 画面自适应与桌面环境选择（v0.33.1）

@MainActor
final class VNCWorkspacePresentationTests: XCTestCase {

    func testFitModeFillsViewportAndKeepsAspect() {
        let rect = VNCFramebufferDisplayMath.contentRect(
            mode: .fit,
            framebufferSize: CGSize(width: 1920, height: 1080),
            viewportSize: CGSize(width: 1000, height: 700),
            backingScale: 2
        )
        XCTAssertEqual(rect.width, 1000, accuracy: 0.01, "fit：宽度铺满（允许缩小）")
        XCTAssertEqual(rect.height, 562.5, accuracy: 0.01, "fit：保持 16:9，不裁切")
        XCTAssertEqual(rect.minY, (700 - 562.5) / 2, accuracy: 0.01, "fit：垂直居中留边")
    }

    func testLegacyCoverModeNormalizesToFit() {
        XCTAssertEqual(VNCDisplayScaleMode.normalized("cover"), .fit,
                       "旧配置 cover 归一化为适应窗口，不再做裁切填满")
        XCTAssertEqual(VNCDisplayScaleMode.normalized("bogus"), .fit)
        XCTAssertEqual(VNCDisplayScaleMode.normalized("sharp"), .sharp)
        XCTAssertEqual(VNCDisplayScaleMode.normalized("actual"), .actual)
    }

    func testActualModeUsesOneRemotePixelPerPhysicalPixel() {
        let documentSize = VNCFramebufferDisplayMath.documentSize(
            mode: .actual,
            framebufferSize: CGSize(width: 1280, height: 720),
            backingScale: 2
        )
        XCTAssertEqual(documentSize, CGSize(width: 640, height: 360),
                       "actual：Retina 2x 下 1 远端像素 = 1 物理像素 = 0.5 点")
    }

    func testDesktopEnvironmentSelectionIsPersistedAndFiltersActions() {
        var config = SessionConfig(host: "vnc-host")
        config.proto = .vnc
        let model = VNCWindowModel(config: config, password: "")
        XCTAssertEqual(model.desktopEnvironment, .unknownDesktop)

        var persisted: String?
        model.onEnvironmentChange = { persisted = $0 }
        model.setDesktopEnvironment(.linuxDesktop)

        XCTAssertEqual(model.desktopEnvironment, .linuxDesktop)
        XCTAssertEqual(persisted, "desktop.linux")
        let ids = Set(VNCDesktopActionLibrary.visible(in: model.desktopEnvironment).map(\.id))
        XCTAssertTrue(ids.contains("vnc.ctrl-alt-f1"), "选择 Linux 后应出现虚拟终端动作")
    }

    func testClearingDesktopEnvironmentPersistsNil() {
        var config = SessionConfig(host: "vnc-host")
        config.proto = .vnc
        config.protoSettings.commandEnvironment = "desktop.windows"
        let model = VNCWindowModel(config: config, password: "")
        XCTAssertEqual(model.desktopEnvironment, .windowsDesktop)

        var persisted: String? = "unset"
        model.onEnvironmentChange = { persisted = $0 }
        model.setDesktopEnvironment(.unknownDesktop)
        XCTAssertNil(persisted, "选择未识别应清除配置中的手动环境")
    }

    func testDesktopNameInference() {
        XCTAssertEqual(VNCWindowModel.inferEnvironment(fromDesktopName: "Windows 10 Pro 19045"),
                       .windowsDesktop)
        XCTAssertEqual(VNCWindowModel.inferEnvironment(fromDesktopName: "Ubuntu 22.04.3 LTS"),
                       .linuxDesktop)
        XCTAssertEqual(VNCWindowModel.inferEnvironment(fromDesktopName: "macOS Sonoma"),
                       .macosDesktop)
        XCTAssertEqual(VNCWindowModel.inferEnvironment(fromDesktopName: "x11"),
                       .linuxDesktop)
        XCTAssertEqual(VNCWindowModel.inferEnvironment(fromDesktopName: "raspberrypi"),
                       nil, "普通主机名不得猜测为桌面环境")
        XCTAssertEqual(VNCWindowModel.inferEnvironment(fromDesktopName: "TigerVNC"),
                       nil, "泛化 VNC 名称不得猜测")
    }

    func testImmersiveFullScreenEntersAndRestores() {
        _ = NSApplication.shared
        var config = SessionConfig(host: "vnc-host")
        config.proto = .vnc
        let model = VNCWindowModel(config: config, password: "")

        let host = VNCDisplayHostView(container: model.displayContainer)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        model.toggleFullScreenHandler = {
            VNCFullScreenController.shared.toggle(model: model)
        }
        model.toggleFullScreenHandler?()
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))

        XCTAssertTrue(VNCFullScreenController.shared.isActive(model))
        XCTAssertTrue(NSApp.windows.contains {
            $0.styleMask.contains(.borderless) && $0.isVisible
        }, "沉浸式全屏应创建无边框窗口")

        VNCFullScreenController.shared.exit()
        XCTAssertFalse(VNCFullScreenController.shared.isActive(model))
        window.close()
    }

    func testContainerNormalizesLegacyModeWithoutRecursion() {
        let container = VNCDisplayContainer(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        container.displayMode = "cover"
        XCTAssertEqual(container.displayMode, "fit", "旧值 cover 归一化为 fit，且不产生递归")

        container.displayMode = "sharp"
        XCTAssertEqual(container.displayMode, "sharp")

        container.displayMode = "actual"
        XCTAssertEqual(container.displayMode, "actual")
    }

    func testDisplayScaleModeUpdatesContainerAndPersists() {
        var config = SessionConfig(host: "vnc-host")
        config.proto = .vnc
        let model = VNCWindowModel(config: config, password: "")
        XCTAssertEqual(model.displayScaleMode, "fit")

        var persisted: String?
        model.onDisplayScaleChange = { persisted = $0 }
        model.setDisplayScaleMode("sharp")

        XCTAssertEqual(model.displayScaleMode, "sharp")
        XCTAssertEqual(model.displayContainer.displayMode, "sharp")
        XCTAssertEqual(model.displayModeLabel, "清晰优先")
        XCTAssertEqual(persisted, "sharp")

        // 旧值 cover 归一化为 fit（持久化也写归一化后的值）
        model.setDisplayScaleMode("cover")
        XCTAssertEqual(model.displayScaleMode, "fit")
        XCTAssertEqual(persisted, "fit")

        model.setDisplayScaleMode("bogus")
        XCTAssertEqual(model.displayScaleMode, "fit", "非法模式不得生效")
    }

    // 画质运行时切换（Netcatty 工具栏）：持久化新档位；未建连的会话不得自行发起连接
    func testQualitySwitchingPersistsWithoutStartingConnection() {
        var config = SessionConfig(host: "vnc-host")
        config.proto = .vnc
        config.protoSettings.quality = "bogus"
        let model = VNCWindowModel(config: config, password: "")
        XCTAssertEqual(model.quality, "balanced", "未知画质归一化为均衡")

        var persisted: String?
        model.onQualityChange = { persisted = $0 }
        model.setQuality("low")

        XCTAssertEqual(model.quality, "low")
        XCTAssertEqual(model.qualityLabel, "低带宽")
        XCTAssertEqual(persisted, "low")
        XCTAssertEqual(model.phase, .connecting, "未建连的会话切画质不应自动连接")
    }

    func testClipboardSyncDefaultsOnAndHonorsExplicitOff() {
        var config = SessionConfig(host: "vnc-host")
        config.proto = .vnc
        XCTAssertTrue(VNCWindowModel(config: config, password: "").isClipboardSyncEnabled,
                      "旧配置无该字段时默认开启剪贴板同步（与 Netcatty 默认一致）")
        config.protoSettings.vncClipboardSync = false
        XCTAssertFalse(VNCWindowModel(config: config, password: "").isClipboardSyncEnabled)
    }

    // TF-VNC-PERF-01：持续更新推送默认开启（服务端声明才生效，不支持时自动回退）
    func testContinuousUpdatesDefaultsOnAndHonorsExplicitOff() {
        var config = SessionConfig(host: "vnc-host")
        config.proto = .vnc
        XCTAssertTrue(VNCWindowModel(config: config, password: "").isContinuousUpdatesPreferred,
                      "默认优先服务端推送，减少逐帧请求的往返延迟；服务端未声明时自动回退")
        config.protoSettings.vncContinuousUpdates = false
        XCTAssertFalse(VNCWindowModel(config: config, password: "").isContinuousUpdatesPreferred)
    }

    // 库新增的画质参数可被 app 传入并原样保存在 Settings 上
    func testSettingsCarriesTightQualityKnobs() {
        let settings = VNCConnection.Settings(
            isDebugLoggingEnabled: false,
            hostname: "vnc-host",
            port: 5900,
            isShared: true,
            isScalingEnabled: true,
            useDisplayLink: false,
            inputMode: .forwardKeyboardShortcutsIfNotInUseLocally,
            isClipboardRedirectionEnabled: true,
            colorDepth: .depth24Bit,
            frameEncodings: [.tight],
            jpegQuality: 9,
            compressionLevel: 2,
            isContinuousUpdatesEnabled: false
        )
        XCTAssertEqual(settings.jpegQuality, 9)
        XCTAssertEqual(settings.compressionLevel, 2)
        XCTAssertFalse(settings.isContinuousUpdatesEnabled)
    }

    // 自动重连只针对网络类中断；认证/协议错误重试只会重复失败
    func testTransientNetworkFailureClassification() {
        XCTAssertTrue(VNCWindowModel.isTransientNetworkFailure("Connection refused"))
        XCTAssertTrue(VNCWindowModel.isTransientNetworkFailure("Connection timed out"))
        XCTAssertTrue(VNCWindowModel.isTransientNetworkFailure("Network connection was lost"))
        XCTAssertFalse(VNCWindowModel.isTransientNetworkFailure("Authentication failed"))
        XCTAssertFalse(VNCWindowModel.isTransientNetworkFailure("Unsupported security type"))
        XCTAssertFalse(VNCWindowModel.isTransientNetworkFailure("Invalid password"))
    }

    func testAutoReconnectCancelClearsNotice() {
        var config = SessionConfig(host: "vnc-host")
        config.proto = .vnc
        let model = VNCWindowModel(config: config, password: "")
        model.cancelAutoReconnect()
        XCTAssertNil(model.autoReconnectNotice)
        XCTAssertFalse(model.canTakeScreenshot, "未连接时不可截图")
    }
}

// MARK: VNC 桌面动作库：按环境过滤

final class VNCDesktopActionLibraryTests: XCTestCase {

    func testUniversalActionsShownForUnknownDesktop() {
        let actions = VNCDesktopActionLibrary.visible(in: .unknownDesktop)
        XCTAssertEqual(Set(actions.map(\.id)), ["vnc.fullscreen", "vnc.alt-tab", "vnc.escape"],
                       "未识别桌面只显示跨平台通用动作（保守过滤，不猜系统）")
    }

    func testWindowsDesktopAddsCtrlAltDelOnly() {
        let ids = Set(VNCDesktopActionLibrary.visible(in: .windowsDesktop).map(\.id))
        XCTAssertEqual(ids, ["vnc.fullscreen", "vnc.ctrl-alt-del", "vnc.alt-tab", "vnc.escape",
                              "vnc.super", "vnc.alt-f4", "vnc.print-screen"])
        XCTAssertFalse(ids.contains("vnc.ctrl-alt-f1"), "VT 切换不在 Windows 语境展示")
        XCTAssertFalse(ids.contains("vnc.cmd-space"), "Cmd+Space 是远端 macOS 的语义")
    }

    func testLinuxDesktopAddsVirtualTerminalSwitches() {
        let ids = Set(VNCDesktopActionLibrary.visible(in: .linuxDesktop).map(\.id))
        XCTAssertEqual(ids, ["vnc.fullscreen", "vnc.alt-tab", "vnc.escape",
                              "vnc.super", "vnc.alt-f4", "vnc.print-screen",
                              "vnc.ctrl-alt-f1", "vnc.ctrl-alt-f2", "vnc.ctrl-alt-f3",
                              "vnc.ctrl-alt-f4", "vnc.ctrl-alt-f5", "vnc.ctrl-alt-f6",
                              "vnc.ctrl-alt-f7"])
        XCTAssertFalse(ids.contains("vnc.ctrl-alt-del"),
                       "Ctrl+Alt+Del 在 Linux 桌面无一致语义，不在 Linux 环境展示")
    }

    func testMacOSDesktopShowsUniversalAndSpotlight() {
        let ids = Set(VNCDesktopActionLibrary.visible(in: .macosDesktop).map(\.id))
        XCTAssertEqual(ids, ["vnc.fullscreen", "vnc.alt-tab", "vnc.escape", "vnc.cmd-space"],
                       "Ctrl+Alt+Del 与 VT 切换在 macOS 无对应语义，只补远端 Spotlight")
    }

    func testNonDesktopEnvironmentShowsNoActions() {
        XCTAssertTrue(VNCDesktopActionLibrary.visible(in: .linuxPosix).isEmpty,
                     "终端环境不显示桌面动作（Shell 命令与桌面动作严格分离）")
        XCTAssertTrue(VNCDesktopActionLibrary.visible(in: .genericTerminal).isEmpty)
    }

    // VNC 不使用 Shell 命令库（任务书测试 13 的另一面）
    func testActionLibraryContainsNoShellCommands() {
        for action in VNCDesktopActionLibrary.all {
            switch action.kind {
            case .toggleFullScreen:
                break
            case .keyChord(let keys):
                XCTAssertFalse(keys.isEmpty, "按键动作必须有键序列")
                XCTAssertLessThanOrEqual(keys.count, 4)
            }
            XCTAssertFalse(action.detail.contains("$"), "桌面动作不得伪装成 Shell 命令")
        }
    }
}

// MARK: VNC 动作执行器：成对发送、顺序正确、全屏不发送按键

final class VNCActionExecutorTests: XCTestCase {

    func testKeyChordSendsPairedDownAndReversedUp() {
        let sender = MockKeySender()
        let ctrlAltDel = VNCDesktopActionLibrary.all.first { $0.id == "vnc.ctrl-alt-del" }!
        VNCActionExecutor.perform(ctrlAltDel, sender: sender) {}

        XCTAssertEqual(sender.events, [
            "down:control", "down:option", "down:delete",
            "up:delete", "up:option", "up:control",
        ], "组合键按顺序按下、逆序释放，修饰键不粘连")
        XCTAssertEqual(sender.fullScreenToggleCount, 0)
    }

    func testSingleKeyActionPaired() {
        let sender = MockKeySender()
        let escape = VNCDesktopActionLibrary.all.first { $0.id == "vnc.escape" }!
        VNCActionExecutor.perform(escape, sender: sender) {}
        XCTAssertEqual(sender.events, ["down:escape", "up:escape"])
    }

    // 全屏走窗口 API（客户端行为），不向远端发送任何按键——本地快捷键语义不混入
    func testFullScreenActionSendsNoKeysAndUsesWindowAPI() {
        let sender = MockKeySender()
        let fullScreen = VNCDesktopActionLibrary.all.first { $0.id == "vnc.fullscreen" }!
        VNCActionExecutor.perform(fullScreen, sender: sender) {
            sender.toggleFullScreen()
        }
        XCTAssertTrue(sender.events.isEmpty, "全屏是客户端窗口行为，不产生远端按键")
        XCTAssertEqual(sender.fullScreenToggleCount, 1, "全屏动作调用窗口 API 且仅一次")
    }

    // 执行器只通过 VNCKeySender 抽象发键：不触碰本地 NSEvent，
    // 因而不存在「点击动作栏按钮误触本地快捷键」的通路（本地快捷键走 VNCConnection 的
    // forwardKeyboardShortcutsIfNotInUseLocally 输入模式，与动作栏互不影响）。
    func testExecutorUsesOnlySenderAbstraction() {
        let sender = MockKeySender()
        let altTab = VNCDesktopActionLibrary.all.first { $0.id == "vnc.alt-tab" }!
        VNCActionExecutor.perform(altTab, sender: sender) { XCTFail("Alt+Tab 不是全屏动作") }
        XCTAssertEqual(sender.events, ["down:option", "down:tab", "up:tab", "up:option"])
    }

    // VNCActionKey → VNCKeyCode 映射完备（执行层映射，不遗漏动作键）
    func testKeyCodeMappingCoversAllActionKeys() {
        for key in VNCActionKey.allCases {
            let code = VNCWindowModel.vncKeyCode(for: key)
            XCTAssertFalse(code.rawValue == 0, "键 \(key.rawValue) 必须映射到有效 VNCKeyCode")
        }
        // PrintScreen 走 X11 XK_Print(0xff61)：RoyalVNCKit 未导出该具名常量
        XCTAssertEqual(VNCWindowModel.vncKeyCode(for: .printScreen).rawValue, 0xFF61)
        XCTAssertEqual(VNCWindowModel.vncKeyCode(for: .space).rawValue, 0x0020)
    }
}

// MARK: Telnet / 串口快捷栏发送语义（断开不发送；预置插入不带换行、自定义带换行）

@MainActor
private final class MockRawSession: ObservableObject, RawTerminalSession {
    nonisolated let id = UUID()
    let title = "mock"
    @Published var statusText = "已连接"
    let config: SessionConfig
    private(set) var sent: [[UInt8]] = []

    init(config: SessionConfig) {
        self.config = config
    }

    var connectionPhase: RawConnectionPhase { .connected }
    var connectStage: Int { 3 }
    var connectStartedAt: Date? { nil }
    var connectLog: [ConnectionProgressEntry] { [] }
    func attachOutputSink(_ sink: @escaping ([UInt8]) -> Void) {}
    func detachOutputSink() {}
    func start() {}
    func reconnect() {}
    func send(_ bytes: [UInt8]) { sent.append(bytes) }
    func resize(cols: Int, rows: Int) {}
    func disconnect() { statusText = "已断开" }
}

@MainActor
final class RawSessionQuickBarBehaviorTests: XCTestCase {

    private var directory: URL!

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("raw-quickbar-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeStore() throws -> SnippetStore {
        SnippetStore(database: try AppDatabase.openDatabase(
            at: directory.appendingPathComponent("termflow.sqlite").path))
    }

    private func makeBar(config: SessionConfig, store: SnippetStore,
                         connected: Bool) -> (RawSessionQuickBar<MockRawSession>, MockRawSession) {
        let session = MockRawSession(config: config)
        if !connected { session.statusText = "已断开" }
        let context = CommandCenterContext.resolve(for: config, isConnected: connected) ?? CommandCenterContext(
            sessionProtocol: config.proto, environment: .genericTerminal, vendor: .unknown,
            sessionID: config.id, isConnected: connected, detectionSource: .none)
        return (RawSessionQuickBar(session: session, store: store, context: context), session)
    }

    private func ciscoSerialConfig() -> SessionConfig {
        var config = SessionConfig(host: "cisco-sw")
        config.proto = .serial
        config.protoSettings.commandEnvironment = "network.cisco-ios"
        config.protoSettings.commandVendor = "cisco"
        return config
    }

    // 测试 19：断开后不能继续向已失效会话发送命令
    func testDisconnectedSessionReceivesNothing() throws {
        let store = try makeStore()
        var custom = Snippet()
        custom.name = "自定义"
        custom.content = "show clock"
        custom.showInQuickBar = true
        custom.protocolsRaw = "serial"
        custom.vendorsRaw = "cisco"
        _ = store.upsert(custom)

        let (bar, session) = makeBar(config: ciscoSerialConfig(), store: store, connected: false)
        XCTAssertTrue(bar.presets.isEmpty, "断开后预置命令不进入快捷栏")

        // 断开时点击自定义命令与预置命令都不发送
        bar.run(custom)
        let preset = try XCTUnwrap(PresetCommandLibrary.byID("cisco.ios.show-clock"))
        bar.insertPreset(preset)
        bar.executeDirect(preset)
        XCTAssertTrue(session.sent.isEmpty, "断开的会话不得收到任何命令字节")
    }

    // 已连接：预置命令「插入终端」语义（不追加换行，用户回车执行）
    func testConnectedInsertSendsWithoutNewline() throws {
        let store = try makeStore()
        let (bar, session) = makeBar(config: ciscoSerialConfig(), store: store, connected: true)

        let preset = try XCTUnwrap(PresetCommandLibrary.byID("cisco.ios.show-version"))
        bar.insertPreset(preset)
        XCTAssertEqual(session.sent.count, 1)
        XCTAssertEqual(String(decoding: session.sent[0], as: UTF8.self), "show version",
                       "插入终端不带换行（回车执行）")

        // 网络设备命令不混入 Linux 命令
        XCTAssertFalse(bar.presets.contains { $0.id.hasPrefix("linux.") })
        XCTAssertEqual(bar.presets.count, 15)
    }

    // CLI 模式直接执行守卫（v0.31.1）：resolve 出的上下文 currentCLIMode 恒 unknown（无提示符检测），
    // 网络设备命令一律不提供直接执行（executeDirect 静默拒绝）；插入终端不受限
    func testDirectExecutionGatedByCLIMode() throws {
        let store = try makeStore()
        let (bar, session) = makeBar(config: ciscoSerialConfig(), store: store, connected: true)

        let showVersion = try XCTUnwrap(PresetCommandLibrary.byID("cisco.ios.show-version"))
        // 模式未识别（unknown）：直接执行被拒（不发送字节）
        bar.executeDirect(showVersion)
        XCTAssertTrue(session.sent.isEmpty,
                      "CLI 模式未识别时，带模式要求的命令不得直接执行（保守策略）")

        // 插入终端不受模式限制（用户回车前自行核对模式）
        bar.insertPreset(showVersion)
        XCTAssertEqual(session.sent.count, 1)
        XCTAssertEqual(String(decoding: session.sent[0], as: UTF8.self), "show version")

        // Linux 命令（无模式要求）不受影响：在 SSH/串口通用语义下可直接执行
        let (linuxBar, linuxSession) = makeBar(config: {
            var config = SessionConfig(host: "linux-host")
            config.proto = .telnet
            config.protoSettings.commandEnvironment = "linux.posix"
            config.protoSettings.commandVendor = "linux"
            return config
        }(), store: store, connected: true)
        let uptime = try XCTUnwrap(PresetCommandLibrary.byID("linux.posix.uptime"))
        linuxBar.executeDirect(uptime)
        XCTAssertEqual(linuxSession.sent.count, 1, "无模式要求的命令可直接执行")
    }

    func testConnectedCustomCommandSendsWithNewline() throws {
        let store = try makeStore()
        var custom = Snippet()
        custom.name = "自定义"
        custom.content = "show clock"
        custom.showInQuickBar = true
        custom.protocolsRaw = "serial"
        custom.vendorsRaw = "cisco"
        _ = store.upsert(custom)

        let (bar, session) = makeBar(config: ciscoSerialConfig(), store: store, connected: true)
        XCTAssertEqual(bar.commands.count, 1)
        bar.run(custom)
        XCTAssertEqual(String(decoding: session.sent[0], as: UTF8.self), "show clock\n")
    }

    // 直接执行：无模式要求的只读命令立即发送；带模式要求的命令在模式未识别时被守卫拒绝；
    // 高风险命令必须经确认且可取消
    func testDirectExecutionRespectsHighRiskConfirmation() throws {
        let store = try makeStore()
        let (bar, session) = makeBar(config: ciscoSerialConfig(), store: store, connected: true)

        // 串口 Cisco 上下文：CLI 模式未识别（unknown），带模式要求的网络设备命令
        // 一律不可直接执行（保守策略）；插入终端不受限
        let showClock = try XCTUnwrap(PresetCommandLibrary.byID("cisco.ios.show-clock"))
        bar.executeDirect(showClock)
        XCTAssertEqual(session.sent.count, 0,
                       "模式未识别时带 requiredCLIMode 的命令不得直接执行")

        // 高风险命令：取消确认则不发送（确认通道经可注入 handler，避免测试卡模态弹窗）
        let highRisk = PresetCommand(id: "test.high-risk", name: "高风险",
                                     commandTemplate: "reload", category: "测试",
                                     protocols: [.serial], environments: [.ciscoIOS],
                                     vendors: [.cisco], risk: .high)
        HighRiskConfirmation.handler = { _, _ in false }
        defer { HighRiskConfirmation.handler = nil }
        bar.executeDirect(highRisk)
        XCTAssertEqual(session.sent.count, 0, "模式守卫先于确认拦截（保持零发送）")

        HighRiskConfirmation.handler = { command, riskLabel in
            XCTAssertEqual(command, "reload")
            XCTAssertEqual(riskLabel, "高风险")
            return true
        }
        bar.executeDirect(highRisk)
        XCTAssertEqual(session.sent.count, 1)
        XCTAssertEqual(String(decoding: session.sent[0], as: UTF8.self), "reload\n",
                       "确认通过后才发送（高风险命令无模式要求，模式守卫放行）")

        // 对照：Linux 命令（无模式要求）只读直接执行不受模式守卫影响
        var linuxConfig = SessionConfig(host: "linux-host")
        linuxConfig.proto = .telnet
        linuxConfig.protoSettings.commandEnvironment = "linux.posix"
        linuxConfig.protoSettings.commandVendor = "linux"
        let (linuxBar, linuxSession) = makeBar(config: linuxConfig, store: store, connected: true)
        let uptime = try XCTUnwrap(PresetCommandLibrary.byID("linux.posix.uptime"))
        linuxBar.executeDirect(uptime)
        XCTAssertEqual(linuxSession.sent.count, 1)
        XCTAssertEqual(String(decoding: linuxSession.sent[0], as: UTF8.self), "uptime\n",
                       "无模式要求的只读命令可直接执行")
    }

    // 带参数命令在断开状态不弹参数面板也不发送
    func testParameterizedCommandRequiresConnection() throws {
        let store = try makeStore()
        var config = SessionConfig(host: "linux-host")
        config.proto = .telnet
        config.protoSettings.commandEnvironment = "linux.posix"
        config.protoSettings.commandVendor = "linux"
        let (bar, session) = makeBar(config: config, store: store, connected: false)

        let ping = try XCTUnwrap(PresetCommandLibrary.byID("linux.posix.ping"))
        bar.insertPreset(ping)
        XCTAssertTrue(session.sent.isEmpty, "断开时带参数命令同样被连接守卫拦截，不发送")
    }
}
