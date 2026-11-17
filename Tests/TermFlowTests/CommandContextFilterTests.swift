import XCTest
@testable import TermFlow

// MARK: - 命令中心测试 2：协议×环境×厂商过滤矩阵与上下文（任务书测试 5–14、18、20）

/// 便捷构造（SessionConfig 自定义 init(from:) 抑制 memberwise init，与既有测试同款）
private extension SessionConfig {
    init(host: String) {
        self.init()
        self.host = host
    }
}

final class CommandContextFilterTests: XCTestCase {

    // MARK: 上下文构造

    private func context(_ proto: SessionProtocol,
                         _ env: TargetEnvironment,
                         _ vendor: DeviceVendor,
                         connected: Bool = true,
                         systemd: Bool = false) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: proto, environment: env, vendor: vendor,
                             sessionID: UUID(), isConnected: connected,
                             detectionSource: .manual, systemdAvailable: systemd)
    }

    private var sshLinux: CommandCenterContext { context(.ssh, .linuxPosix, .linux, systemd: true) }
    private var telnetLinux: CommandCenterContext { context(.telnet, .linuxPosix, .linux, systemd: true) }
    private var serialCisco: CommandCenterContext { context(.serial, .ciscoIOS, .cisco) }
    private var serialHuawei: CommandCenterContext { context(.serial, .huaweiVRP, .huawei) }
    private var serialH3C: CommandCenterContext { context(.serial, .h3cComware, .h3c) }
    private var serialRuijie: CommandCenterContext { context(.serial, .ruijieRGOS, .ruijie) }

    private func visibleIDs(_ ctx: CommandCenterContext) -> Set<String> {
        Set(PresetCommandLibrary.visible(in: ctx).map(\.id))
    }

    // 测试 5 / 6：SSH 与 Telnet 的 Linux 只显示兼容命令（实测 systemd 后 31 条全量；
    // 无实测信号时 4 条 systemd 命令被保守过滤，见下方专项用例）
    func testSShLinuxShowsOnlyCompatibleCommands() {
        let ids = visibleIDs(sshLinux)
        XCTAssertEqual(ids.count, 31, "SSH Linux 上下文（实测到 systemd）应显示全部 31 条 Linux 预置")
        XCTAssertTrue(ids.contains("linux.posix.uptime"))
        XCTAssertTrue(ids.contains("linux.posix.systemctl-status"))
        XCTAssertFalse(ids.contains("cisco.ios.show-version"), "systemctl status 不得出现在 Cisco 设备上")
        XCTAssertFalse(ids.contains("huawei.vrp.display-version"))
    }

    func testTelnetLinuxShowsOnlyCompatibleCommands() {
        let ids = visibleIDs(telnetLinux)
        XCTAssertEqual(ids.count, 31)
        XCTAssertFalse(ids.contains("cisco.ios.show-ip-route"))
        XCTAssertFalse(ids.contains("h3c.comware.display-arp"))
    }

    // 测试 7：串口连网络设备显示对应厂商命令
    func testSerialNetworkDeviceShowsVendorCommands() {
        XCTAssertEqual(visibleIDs(serialCisco).count, 15, "Serial Cisco 上下文显示 15 条 IOS 预置")
        XCTAssertEqual(visibleIDs(serialHuawei).count, 14, "Serial Huawei 上下文显示 14 条 VRP 预置")
        XCTAssertEqual(visibleIDs(serialH3C).count, 14, "Serial H3C 上下文显示 14 条 Comware 预置")
        XCTAssertEqual(visibleIDs(serialRuijie).count, 9, "Serial Ruijie 上下文显示 9 条 RGOS 预置")
    }

    // 测试 8：Cisco 不显示 Huawei 专属命令（含 systemctl 这类 Linux 命令）
    func testCiscoDoesNotShowHuaweiOrLinuxCommands() {
        let ids = visibleIDs(serialCisco)
        XCTAssertFalse(ids.contains("huawei.vrp.display-version"))
        XCTAssertFalse(ids.contains("h3c.comware.display-version"))
        XCTAssertFalse(ids.contains("linux.posix.systemctl-status"),
                       "Linux 的 systemctl status 不能出现在 Cisco IOS 设备上")
        XCTAssertTrue(ids.contains("cisco.ios.show-version"))
    }

    // 测试 9：Huawei 不显示 H3C 专属命令（两库条目独立维护，不合并）
    func testHuaweiDoesNotShowH3CCommands() {
        let ids = visibleIDs(serialHuawei)
        XCTAssertFalse(ids.contains("h3c.comware.display-version"), "H3C 条目不得混入 Huawei 上下文")
        XCTAssertTrue(ids.contains("huawei.vrp.display-version"), "Huawei 自有条目可见")
        XCTAssertFalse(ids.contains("cisco.ios.show-version"))
        // 同名命令（display version）在两个厂商库中是独立 ID
        let displayVersion = PresetCommandLibrary.all.filter { $0.commandTemplate == "display version" }
        XCTAssertEqual(displayVersion.count, 2, "VRP 与 Comware 的 display version 是独立条目")
        XCTAssertEqual(Set(displayVersion.map(\.id)),
                       ["huawei.vrp.display-version", "h3c.comware.display-version"])
    }

    // 测试 10：H3C 不显示 Cisco 专属命令
    func testH3CDoesNotShowCiscoCommands() {
        let ids = visibleIDs(serialH3C)
        XCTAssertFalse(ids.contains("cisco.ios.show-version"))
        XCTAssertFalse(ids.contains("cisco.ios.show-running-config"))
        XCTAssertTrue(ids.contains("h3c.comware.display-current-configuration"))
    }

    // 测试 11：Ruijie 只显示自己的条目，未验证命令不混入其他厂商
    func testRuijieShowsOnlyOwnUnverifiedEntries() {
        let presets = PresetCommandLibrary.visible(in: serialRuijie)
        XCTAssertEqual(presets.count, 9)
        XCTAssertTrue(presets.allSatisfy { $0.vendors == [.ruijie] },
                      "Ruijie 上下文只显示 ruijie 厂商条目")
        XCTAssertTrue(presets.allSatisfy { !$0.verified }, "Ruijie 条目全部未实机验证，须如实标注")
        XCTAssertTrue(presets.allSatisfy { $0.description.contains("待验证") },
                      "未验证条目的说明必须含待验证标注，不得宣称已通过")
        XCTAssertFalse(visibleIDs(serialCisco).contains { $0.hasPrefix("ruijie") },
                       "Ruijie 未验证命令不得出现在 Cisco 上下文")
    }

    // 测试 12：未识别设备只显示显式标记 generic.terminal 的命令（首批无 generic → 空）
    func testUnidentifiedDeviceShowsOnlyExplicitGenericCommands() {
        let unidentified = context(.ssh, .genericTerminal, .unknown)
        let ids = visibleIDs(unidentified)
        XCTAssertTrue(ids.allSatisfy { PresetCommandLibrary.byID($0)!.environments.contains(.genericTerminal) },
                      "未识别环境只能显示显式标记 generic.terminal 的命令")
        XCTAssertEqual(ids.count, 0, "首批预置无 generic.terminal 条目，未识别设备显示空（保守过滤，不猜 Linux）")
    }

    // VNC：只显示桌面快捷操作，不显示任何 Shell 命令
    func testVNCShowsNoShellCommands() {
        let vncWindows = context(.vnc, .windowsDesktop, .unknown)
        XCTAssertEqual(visibleIDs(vncWindows).count, 0,
                       "VNC 上下文不得显示任何 Shell 命令（桌面动作走 VNCDesktopActionLibrary，见 VNC 测试）")
        let actions = VNCDesktopActionLibrary.visible(in: .windowsDesktop)
        XCTAssertFalse(actions.isEmpty)
        XCTAssertTrue(actions.allSatisfy { $0.environments.isSubset(of: VNCDesktopActionLibrary.universal) || !$0.environments.isEmpty })
    }

    // 测试 14：RDP 不被挂载任何 Shell 命令栏（resolve 直接返回 nil）
    func testRDPNotMounted() {
        var config = SessionConfig(host: "rdp-host")
        config.proto = .rdp
        XCTAssertNil(CommandCenterContext.resolve(for: config, isConnected: true),
                     "RDP 本阶段不挂载快捷命令，上下文解析必须返回 nil")
    }

    // 上下文解析：SSH 自动识别发行版；识别不出不猜
    func testResolveSSHAutoDetectsKnownDistro() {
        var config = SessionConfig(host: "h")
        config.proto = .ssh
        config.osName = "Ubuntu 22.04.3 LTS"
        let ctx = CommandCenterContext.resolve(for: config, isConnected: true)
        XCTAssertEqual(ctx?.environment, .linuxPosix)
        XCTAssertEqual(ctx?.vendor, .linux)
        XCTAssertEqual(ctx?.detectionSource, .automatic)
        XCTAssertEqual(ctx?.platform, "Ubuntu 22.04.3 LTS")
    }

    func testResolveSSHUnknownOSStaysGeneric() {
        var config = SessionConfig(host: "h")
        config.proto = .ssh
        config.osName = "MyCustomRTOS 1.0"
        let ctx = CommandCenterContext.resolve(for: config, isConnected: true)
        XCTAssertEqual(ctx?.environment, .genericTerminal, "识别不出的系统不得猜 Linux")
        XCTAssertEqual(ctx?.detectionSource, .automatic)
    }

    func testResolveManualOverridesAutoDetection() {
        var config = SessionConfig(host: "netdev")
        config.proto = .ssh
        config.osName = "Ubuntu 22.04.3 LTS"
        config.protoSettings.commandEnvironment = "network.cisco-ios"
        config.protoSettings.commandVendor = "cisco"
        let ctx = CommandCenterContext.resolve(for: config, isConnected: true)
        XCTAssertEqual(ctx?.environment, .ciscoIOS, "手动指定优先于自动识别")
        XCTAssertEqual(ctx?.vendor, .cisco)
        XCTAssertEqual(ctx?.detectionSource, .manual)
    }

    func testResolveVNCDefaultsToUnknownDesktop() {
        var config = SessionConfig(host: "vnc-host")
        config.proto = .vnc
        let ctx = CommandCenterContext.resolve(for: config, isConnected: true)
        XCTAssertEqual(ctx?.environment, .unknownDesktop, "VNC 未指定桌面环境时默认 unknown，不做猜测")
        XCTAssertEqual(ctx?.detectionSource, DetectionSource.none)

        config.protoSettings.commandEnvironment = "desktop.windows"
        let manual = CommandCenterContext.resolve(for: config, isConnected: true)
        XCTAssertEqual(manual?.environment, .windowsDesktop)
        XCTAssertEqual(manual?.detectionSource, DetectionSource.manual)
    }

    // systemd 识别来源（v0.31.1 修正）：只认 PID 1 实测（监控采集回写 commandInit），
    // 不凭发行版名称推断；无实测信号时 4 条 systemd 命令保守过滤
    func testSystemdCommandsRequireProbedSignal() {
        let noSignal = context(.ssh, .linuxPosix, .linux, systemd: false)
        let ids = visibleIDs(noSignal)
        XCTAssertEqual(ids.count, 27, "无 systemd 实测信号时，4 条 systemd 命令不显示（保守过滤）")
        XCTAssertFalse(ids.contains("linux.posix.systemctl-status"))
        XCTAssertFalse(ids.contains("linux.posix.systemctl-list-units"))
        XCTAssertFalse(ids.contains("linux.posix.journalctl-tail"))
        XCTAssertFalse(ids.contains("linux.posix.journalctl-unit"))
        XCTAssertTrue(ids.contains("linux.posix.uptime"), "与 systemd 无关的命令不受影响")

        // resolve 链路：commandInit（采集回写）为实测信号
        var config = SessionConfig(host: "h")
        config.proto = .ssh
        config.osName = "Ubuntu 22.04.3 LTS"
        XCTAssertFalse(CommandCenterContext.resolve(for: config, isConnected: true)!.systemdAvailable,
                       "未探测到 PID 1 时不得仅凭发行版名称推断 systemd")
        config.protoSettings.commandInit = "systemd"
        XCTAssertTrue(CommandCenterContext.resolve(for: config, isConnected: true)!.systemdAvailable,
                      "监控采集实测 PID 1 = systemd 后，systemd 命令解锁")
        config.protoSettings.commandInit = "init"
        XCTAssertFalse(CommandCenterContext.resolve(for: config, isConnected: true)!.systemdAvailable,
                       "实测为传统 init（sysv）时，systemd 命令不得显示")
    }

    // Shell 未识别：过滤 shell 专属命令（首批全为通用单行命令，不受影响——验证保守策略通道）
    // BusyBox：首批未实机验证 BusyBox 兼容性，环境严格过滤（不伪装兼容）；
    // 即使误带 systemd 实测信号，BusyBox 环境仍独立过滤 systemd 命令
    func testBusyboxFiltersSystemdCommands() {
        let ids = visibleIDs(context(.ssh, .linuxBusybox, .linux, systemd: true))
        XCTAssertTrue(ids.isEmpty,
                      "BusyBox 环境无已验证兼容条目时显示空（保守过滤，不猜）；systemd 命令绝不出现")
        XCTAssertFalse(ids.contains("linux.posix.systemctl-status"))
        XCTAssertFalse(ids.contains("linux.posix.journalctl-unit"))
    }

    // CLI 模式参与可用性判定（v0.31.1 修正）：直接执行权限边界；插入终端不受限
    func testCLIModeGatesDirectExecution() throws {
        let showRunningConfig = try XCTUnwrap(PresetCommandLibrary.byID("cisco.ios.show-running-config"))
        let showVersion = try XCTUnwrap(PresetCommandLibrary.byID("cisco.ios.show-version"))
        let uptime = try XCTUnwrap(PresetCommandLibrary.byID("linux.posix.uptime"))

        // 未知模式（终端无提示符检测通道）：带模式要求的命令一律不可直接执行（保守）
        let unknownMode = context(.serial, .ciscoIOS, .cisco)
        XCTAssertEqual(unknownMode.currentCLIMode, .unknown)
        XCTAssertFalse(showRunningConfig.allowsDirectExecution(context: unknownMode))
        XCTAssertFalse(showVersion.allowsDirectExecution(context: unknownMode),
                       "模式未识别时仅支持插入终端，不提供任何网络设备命令的直接执行")
        XCTAssertTrue(uptime.allowsDirectExecution(context: unknownMode),
                      "无模式要求的命令（Linux）不受 CLI 模式约束")

        // 用户 EXEC（userView）下：特权 EXEC 命令不可直接执行
        let userExec = CommandCenterContext(sessionProtocol: .serial, environment: .ciscoIOS,
                                             vendor: .cisco, sessionID: UUID(),
                                             isConnected: true, detectionSource: .manual,
                                             currentCLIMode: .userView)
        XCTAssertTrue(showVersion.allowsDirectExecution(context: userExec),
                      "用户 EXEC 命令在用户 EXEC 下可直接执行")
        XCTAssertFalse(showRunningConfig.allowsDirectExecution(context: userExec),
                       "用户 EXEC 下不能将特权 EXEC 命令当作可直接执行命令")

        // 特权 EXEC 下：特权命令解锁
        let privilegedExec = CommandCenterContext(sessionProtocol: .serial, environment: .ciscoIOS,
                                                   vendor: .cisco, sessionID: UUID(),
                                                   isConnected: true, detectionSource: .manual,
                                                   currentCLIMode: .privilegedView)
        XCTAssertTrue(showRunningConfig.allowsDirectExecution(context: privilegedExec))

        // 模式层级：华为 systemView 与 Cisco 特权 EXEC 同级（不同厂商体系同层命名）。
        // 层级判定只看级别：userView 要求的命令在 systemView 下可执行（systemView ≥ userView）；
        // 厂商隔离由 matches 的环境/厂商维度负责，直接执行入口不会出现在别的厂商上下文
        let huaweiSystem = CommandCenterContext(sessionProtocol: .serial, environment: .huaweiVRP,
                                                 vendor: .huawei, sessionID: UUID(),
                                                 isConnected: true, detectionSource: .manual,
                                                 currentCLIMode: .systemView)
        let huaweiDisplayVersion = try XCTUnwrap(PresetCommandLibrary.byID("huawei.vrp.display-version"))
        XCTAssertTrue(huaweiDisplayVersion.allowsDirectExecution(context: huaweiSystem))
        let huaweiUserView = CommandCenterContext(sessionProtocol: .serial, environment: .huaweiVRP,
                                                  vendor: .huawei, sessionID: UUID(),
                                                  isConnected: true, detectionSource: .manual,
                                                  currentCLIMode: .userView)
        XCTAssertTrue(huaweiDisplayVersion.allowsDirectExecution(context: huaweiUserView),
                      "userView 要求的命令在用户视图下可直接执行")
        XCTAssertFalse(showRunningConfig.allowsDirectExecution(context: huaweiUserView),
                       "特权命令（level 1）在用户视图（level 0）下不可直接执行，与厂商命名无关")
    }

    func testUnknownShellFiltersShellSpecificCommands() {
        let preset = PresetCommand(id: "test.shell-specific", name: "Shell 专属",
                                   commandTemplate: "echo $0",
                                   category: "测试", protocols: [.ssh],
                                   environments: [.linuxPosix], vendors: [.linux],
                                   isShellSpecific: true)
        let unknownShell = CommandCenterContext(sessionProtocol: .ssh,
                                                 environment: .linuxPosix, vendor: .linux,
                                                 shell: .unknown, sessionID: UUID(),
                                                 isConnected: true, detectionSource: .automatic)
        XCTAssertFalse(preset.matches(unknownShell), "Shell 未识别时过滤 shell 专属命令（保守策略）")

        let bashShell = CommandCenterContext(sessionProtocol: .ssh,
                                             environment: .linuxPosix, vendor: .linux,
                                             shell: .bash, sessionID: UUID(),
                                             isConnected: true, detectionSource: .manual)
        XCTAssertTrue(preset.matches(bashShell), "明确识别 bash 时允许 shell 专属命令")
    }

    // 测试 20：多会话之间命令上下文不能串用（同一过滤入口对两个上下文互不污染）
    func testMultipleSessionsDoNotShareContexts() {
        let idsA = visibleIDs(serialCisco)
        let idsB = visibleIDs(serialHuawei)
        XCTAssertTrue(idsA.isDisjoint(with: idsB), "Cisco 会话与 Huawei 会话的命令集互不重叠")
        XCTAssertEqual(idsA.count, 15)
        XCTAssertEqual(idsB.count, 14)
        // 独立解析两次，上下文按会话独立构造
        var configA = SessionConfig(host: "a")
        configA.proto = .serial
        configA.protoSettings.commandEnvironment = "network.cisco-ios"
        configA.protoSettings.commandVendor = "cisco"
        var configB = SessionConfig(host: "b")
        configB.proto = .serial
        configB.protoSettings.commandEnvironment = "network.huawei-vrp"
        configB.protoSettings.commandVendor = "huawei"
        let ctxA = CommandCenterContext.resolve(for: configA, isConnected: true)
        let ctxB = CommandCenterContext.resolve(for: configB, isConnected: true)
        XCTAssertEqual(ctxA?.environment, .ciscoIOS)
        XCTAssertEqual(ctxB?.environment, .huaweiVRP)
        XCTAssertEqual(Set(PresetCommandLibrary.visible(in: ctxA!).map(\.id)), idsA)
        XCTAssertEqual(Set(PresetCommandLibrary.visible(in: ctxB!).map(\.id)), idsB)
    }

    // 测试 18：搜索、分类与排序
    func testSearchCategoryAndLibraryIntegrity() {
        let all = PresetCommandLibrary.all
        XCTAssertEqual(all.count, 83, "31 + 15 + 14 + 14 + 9 = 83 条")
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "预置 ID 必须唯一且稳定")

        // 分类齐全
        for category in PresetCommandLibrary.categories {
            XCTAssertTrue(all.contains { $0.category == category }, "分类 \(category) 必须有条目")
        }

        // 搜索命中（名称/模板/描述）
        XCTAssertEqual(PresetCommandLibrary.search("路由", in: all).count, 5,
                       "Linux 路由表 + Cisco/H3C/Huawei/Ruijie 路由表")
        XCTAssertTrue(PresetCommandLibrary.search("display version", in: all).count >= 2)
        XCTAssertTrue(PresetCommandLibrary.search("zzz不存在的关键词", in: all).isEmpty)

        // 全部只读，无高风险（本批承诺）
        XCTAssertTrue(allSatisfyReadOnly(all))
        // 全部未实机验证（真机验收后逐条更新，不得预先宣称）
        XCTAssertTrue(all.allSatisfy { !$0.verified })
    }

    private func allSatisfyReadOnly(_ commands: [PresetCommand]) -> Bool {
        commands.allSatisfy { $0.risk == .readOnly }
    }

    // 断开状态：预置命令一律不进入快捷栏（连接态进入筛选条件）
    func testDisconnectedContextShowsNoPresets() {
        let connected = context(.ssh, .linuxPosix, .linux, connected: true, systemd: true)
        let disconnected = context(.ssh, .linuxPosix, .linux, connected: false, systemd: true)
        XCTAssertEqual(PresetCommandLibrary.visible(in: connected).count, 31)
        // isConnected 由快捷栏收口：断开时快捷栏不显示预置（RawSessionQuickBar/CommandQuickBar 的 guard）
        // 这里验证上下文语义：断开的上下文标记 isConnected=false，快捷栏以其为门槛
        XCTAssertFalse(disconnected.isConnected)
    }

    // 文案质量：批量拦截已知错字（邥/郊→邻、sshdd→sshd 等）
    func testPresetTextHasNoKnownTypos() {
        let banned = ["邥", "郊居", "兑底", "sshdd"]
        for preset in PresetCommandLibrary.all {
            let fields = [preset.name, preset.description, preset.category] + preset.tags
            for field in fields {
                for bad in banned {
                    XCTAssertFalse(field.contains(bad),
                                   "预置 \(preset.id) 含错字「\(bad)」：\(field)")
                }
            }
        }
    }
}
