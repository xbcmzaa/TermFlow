import Foundation

// MARK: - 命令中心基础类型（v0.31.0）
//
// 跨协议、跨厂商快捷命令中心的核心维度类型：
// - TargetEnvironment：设备环境（Linux 发行版 / BusyBox / 各网络设备 OS / 桌面 / 通用终端）
// - DeviceVendor：设备厂商（Huawei 与 H3C 各自独立维护，不合并）
// - ShellType：Shell 类型（无法可靠识别时保守过滤 shell 专属命令）
// - CLIMode：CLI 模式（与风险等级相互独立，厂商模式映射展示）
// - CommandRisk / OutputSensitivity：风险与输出敏感两级独立标注
// - CommandCenterContext：一次连接的命令上下文，快捷栏按此过滤
//   （与命令补全的输入行解析 CommandContext 是不同类型，互不干扰）

// MARK: 设备环境

enum TargetEnvironment: String, Codable, CaseIterable, Hashable, Sendable {
    case linuxPosix = "linux.posix"
    case linuxBusybox = "linux.busybox"
    case ciscoIOS = "network.cisco-ios"
    case huaweiVRP = "network.huawei-vrp"
    case h3cComware = "network.h3c-comware"
    case ruijieRGOS = "network.ruijie-rgos"
    case windowsDesktop = "desktop.windows"
    case macosDesktop = "desktop.macos"
    case linuxDesktop = "desktop.linux"
    case unknownDesktop = "desktop.unknown"
    case genericTerminal = "generic.terminal"

    var label: String {
        switch self {
        case .linuxPosix: return "Linux（完整发行版）"
        case .linuxBusybox: return "Linux（BusyBox 精简）"
        case .ciscoIOS: return "Cisco IOS / IOS XE"
        case .huaweiVRP: return "Huawei VRP"
        case .h3cComware: return "H3C Comware"
        case .ruijieRGOS: return "Ruijie RGOS"
        case .windowsDesktop: return "Windows 桌面"
        case .macosDesktop: return "macOS 桌面"
        case .linuxDesktop: return "Linux 桌面"
        case .unknownDesktop: return "未识别桌面"
        case .genericTerminal: return "通用终端"
        }
    }

    /// 桌面类环境（VNC 动作栏使用）
    var isDesktop: Bool {
        switch self {
        case .windowsDesktop, .macosDesktop, .linuxDesktop, .unknownDesktop: return true
        default: return false
        }
    }

    /// 网络设备 CLI 环境
    var isNetworkCLI: Bool {
        switch self {
        case .ciscoIOS, .huaweiVRP, .h3cComware, .ruijieRGOS: return true
        default: return false
        }
    }
}

// MARK: 设备厂商

enum DeviceVendor: String, Codable, CaseIterable, Hashable, Sendable {
    case linux
    case cisco
    case huawei
    case h3c
    case ruijie
    case unknown

    var label: String {
        switch self {
        case .linux: return "Linux"
        case .cisco: return "Cisco"
        case .huawei: return "Huawei"
        case .h3c: return "H3C"
        case .ruijie: return "Ruijie"
        case .unknown: return "未识别"
        }
    }

    /// 厂商 → 统一 CLI 模式在该厂商语境下的显示名（模式映射）。
    /// Cisco 与 Ruijie 同构（user EXEC / privileged EXEC / 全局配置 / 接口配置）；
    /// Huawei 与 H3C 同构（用户视图 / 系统视图 / 接口视图）。两组之间不互借命名。
    var cliModeLabels: [CLIMode: String] {
        switch self {
        case .cisco, .ruijie:
            return [
                .userView: "用户 EXEC（> 提示符）",
                .privilegedView: "特权 EXEC（# 提示符）",
                .globalConfig: "全局配置模式（config）",
                .interfaceConfig: "接口配置模式（config-if）",
                .systemView: "",
                .unknown: "",
            ]
        case .huawei, .h3c:
            return [
                .userView: "用户视图（<主机名> 提示符）",
                .privilegedView: "用户视图（需更高等级账号）",
                .systemView: "系统视图（[主机名] 提示符）",
                .globalConfig: "系统视图（[主机名] 提示符）",
                .interfaceConfig: "接口视图",
                .unknown: "",
            ]
        default:
            return [:]
        }
    }
}

// MARK: Shell 类型

enum ShellType: String, Codable, CaseIterable, Hashable, Sendable {
    case bash
    case zsh
    case sh
    case dash
    case ash
    case fish
    case unknown

    var label: String {
        switch self {
        case .bash: return "bash"
        case .zsh: return "zsh"
        case .sh: return "sh"
        case .dash: return "dash"
        case .ash: return "ash（BusyBox）"
        case .fish: return "fish"
        case .unknown: return "未识别"
        }
    }
}

// MARK: CLI 模式

enum CLIMode: String, Codable, CaseIterable, Hashable, Sendable {
    case userView
    case privilegedView
    case systemView
    case globalConfig
    case interfaceConfig
    case unknown

    var label: String {
        switch self {
        case .userView: return "用户视图 / 用户 EXEC"
        case .privilegedView: return "特权 EXEC"
        case .systemView: return "系统视图"
        case .globalConfig: return "全局配置模式"
        case .interfaceConfig: return "接口配置模式"
        case .unknown: return "不限"
        }
    }

    /// 模式层级（用于权限判定：当前模式 level ≥ 命令要求 level 才可直接执行）。
    /// userView < privilegedView ≈ systemView < globalConfig < interfaceConfig；
    /// privilegedView 与 systemView 是不同厂商体系对同一层级的命名，等级相同。
    var level: Int {
        switch self {
        case .userView: return 0
        case .privilegedView: return 1
        case .systemView: return 1
        case .globalConfig: return 2
        case .interfaceConfig: return 3
        case .unknown: return -1
        }
    }
}

// MARK: 风险等级

enum CommandRisk: String, Codable, CaseIterable, Hashable, Sendable {
    case readOnly
    case low
    case medium
    case high

    var label: String {
        switch self {
        case .readOnly: return "只读"
        case .low: return "低风险"
        case .medium: return "中风险"
        case .high: return "高风险"
        }
    }

    /// 是否执行前需要二次确认。高风险必须确认；只读/低/中不需要。
    /// 注意：这是「风险」维度；CLI 执行权限（requiredCLIMode）是独立维度，两者不互相推断。
    var requiresConfirmation: Bool { self == .high }
}

// MARK: 输出敏感性

enum OutputSensitivity: String, Codable, CaseIterable, Hashable, Sendable {
    case normal
    case sensitive

    var label: String {
        self == .sensitive ? "敏感输出" : "普通输出"
    }

    /// 详情页与执行前提示文案（不猜测数据，只做风险告知）
    var warningText: String? {
        self == .sensitive
            ? "该命令输出可能包含账号、密码、密钥、SNMP 团体字等敏感配置，请注意展示环境与留存安全。"
            : nil
    }
}

// MARK: 识别来源

enum DetectionSource: String, Codable, Hashable, Sendable {
    case automatic
    case manual
    case none

    var label: String {
        switch self {
        case .automatic: return "自动识别"
        case .manual: return "手动指定"
        case .none: return "未识别"
        }
    }
}

// MARK: 命令上下文

/// 一次连接对应的命令中心上下文：快捷栏严格按此过滤，绝不把预置命令扩散到不匹配的连接。
struct CommandCenterContext: Equatable, Hashable, Sendable {
    var sessionProtocol: SessionProtocol
    var environment: TargetEnvironment
    var vendor: DeviceVendor
    var shell: ShellType
    var platform: String?
    var softwareVersion: String?
    var sessionID: UUID?
    var isConnected: Bool
    var detectionSource: DetectionSource
    /// 当前会话的 CLI 模式（v0.31.1：参与直接执行权限判定）。
    ///
    /// **只有两处会写非 unknown 值**（B3-C / ADR-023）：
    /// `ObservedCLIModeStore.apply(to:sessionID:)` —— 来自提示符被动检测器的**已确认**结果。
    /// `resolve` 自身仍恒 `.unknown`（如实：解析阶段没有任何模式证据）。
    /// unknown 时带模式要求的命令一律不提供直接执行（保守策略），插入终端不受限。
    var currentCLIMode: CLIMode
    /// `currentCLIMode` 是否来自**已确认的观察**（提示符跨代次稳定匹配）。
    ///
    /// 这是事实等级（`CommandFactLevels.cliMode`）的唯一判据：
    /// - `true` + 非 unknown → `.observed` → **允许**确定性过滤（B2 的 G-6 由此解除）；
    /// - `false` → `.unknown` → 只可用于搜索 / 排序 / 辅助提示，**不得**过滤命令。
    ///
    /// 为什么必须显式标记而不是「非 unknown 即 observed」：
    /// 将来若出现「手动指定模式」或「设备探测模式」，它们的可信度来源不同（observed / probed），
    /// 用值本身判断会让三者混成一个等级。
    var cliModeObserved: Bool
    /// systemd 可用（PID 1 实测探测，经监控采集回写 commandInit；
    /// 未探测到 = false，systemd 依赖命令被保守过滤，不凭发行版名称推断）
    var systemdAvailable: Bool

    init(sessionProtocol: SessionProtocol,
         environment: TargetEnvironment,
         vendor: DeviceVendor,
         shell: ShellType = .unknown,
         platform: String? = nil,
         softwareVersion: String? = nil,
         sessionID: UUID? = nil,
         isConnected: Bool = false,
         detectionSource: DetectionSource = .none,
         currentCLIMode: CLIMode = .unknown,
         cliModeObserved: Bool = false,
         systemdAvailable: Bool = false) {
        self.sessionProtocol = sessionProtocol
        self.environment = environment
        self.vendor = vendor
        self.shell = shell
        self.platform = platform
        self.softwareVersion = softwareVersion
        self.sessionID = sessionID
        self.isConnected = isConnected
        self.detectionSource = detectionSource
        self.currentCLIMode = currentCLIMode
        self.cliModeObserved = cliModeObserved
        self.systemdAvailable = systemdAvailable
    }

    // MARK: 上下文解析

    /// 由会话配置解析命令上下文（SSH / Telnet / Serial / VNC 通用入口）。
    ///
    /// 解析优先级：手动指定（protoSettings.commandEnvironment / commandVendor / commandShell）
    /// > 自动识别（SSH 的 osName 探测回写）> 未识别（generic.terminal / desktop.unknown，保守过滤）。
    /// VNC 桌面环境不做自动猜测（RFB 协议无法可靠识别桌面 OS），未手动指定即为 unknown；
    /// RDP 本阶段不挂载快捷命令，此函数不为 RDP 产生可用上下文（返回 nil）。
    static func resolve(for config: SessionConfig, isConnected: Bool) -> CommandCenterContext? {
        switch config.proto {
        case .rdp:
            return nil
        case .ssh, .telnet, .serial:
            return resolveTerminal(for: config, isConnected: isConnected)
        case .vnc:
            return resolveDesktop(for: config, isConnected: isConnected)
        }
    }

    private static func resolveTerminal(for config: SessionConfig,
                                        isConnected: Bool) -> CommandCenterContext {
        let manualEnv = config.protoSettings.commandEnvironment
            .flatMap { TargetEnvironment(rawValue: $0) }
        let manualVendor = config.protoSettings.commandVendor
            .flatMap { DeviceVendor(rawValue: $0) }
        let manualShell = config.protoSettings.commandShell
            .flatMap { ShellType(rawValue: $0) }

        let environment: TargetEnvironment
        let vendor: DeviceVendor
        let source: DetectionSource

        if let manualEnv {
            environment = manualEnv
            vendor = manualVendor ?? .unknown
            source = .manual
        } else if config.proto == .ssh, let os = config.osName, !os.isEmpty {
            // SSH：osName 来自监控采集的 /etc/os-release PRETTY_NAME 回写；
            // 仅识别明确的发行版关键词，其余一律不猜（generic.terminal 保守过滤）。
            environment = Self.environmentFromOSName(os) ?? .genericTerminal
            vendor = manualVendor ?? .linux
            source = .automatic
        } else {
            environment = .genericTerminal
            vendor = .unknown
            source = manualVendor != nil ? .manual : .none
        }

        return CommandCenterContext(
            sessionProtocol: config.proto,
            environment: environment,
            vendor: vendor,
            shell: manualShell ?? Self.probedShell(config),
            platform: config.osName,
            softwareVersion: nil,
            sessionID: config.id,
            isConnected: isConnected,
            detectionSource: source,
            currentCLIMode: .unknown,
            systemdAvailable: Self.probedSystemd(config)
        )
    }

    /// systemd 可用性：只认监控采集 PID 1 实测回写的 commandInit（"systemd"）。
    /// 无实测信号一律 false（systemd 依赖命令不显示，保守过滤，不凭发行版名称推断）。
    private static func probedSystemd(_ config: SessionConfig) -> Bool {
        config.protoSettings.commandInit == "systemd"
    }

    /// Shell：监控采集回写的 commandShell（仅在用户未手动指定时生效）
    private static func probedShell(_ config: SessionConfig) -> ShellType {
        config.protoSettings.commandShell.flatMap { ShellType(rawValue: $0) } ?? .unknown
    }

    private static func resolveDesktop(for config: SessionConfig,
                                       isConnected: Bool) -> CommandCenterContext {
        let environment = config.protoSettings.commandEnvironment
            .flatMap { TargetEnvironment(rawValue: $0) }
            ?? .unknownDesktop
        return CommandCenterContext(
            sessionProtocol: .vnc,
            environment: environment,
            vendor: .unknown,
            shell: .unknown,
            platform: nil,
            softwareVersion: nil,
            sessionID: config.id,
            isConnected: isConnected,
            detectionSource: config.protoSettings.commandEnvironment == nil ? .none : .manual
        )
    }

    /// 发行版关键词 → 环境映射。BusyBox/精简系统无 /etc/os-release 或内容特殊，
    /// 识别不出来就不猜，由用户手动指定为 linux.busybox。
    private static func environmentFromOSName(_ osName: String) -> TargetEnvironment? {
        let lower = osName.lowercased()
        let knownDistros = ["ubuntu", "debian", "centos", "rhel", "red hat",
                            "fedora", "rocky", "alma", "almalinux", "opensuse",
                            "sles", "oracle linux", "amazon linux", "arch", "kylin",
                            "统信", "uos", "openeuler", "anolis"]
        guard knownDistros.contains(where: { lower.contains($0) }) else { return nil }
        return .linuxPosix
    }
}
