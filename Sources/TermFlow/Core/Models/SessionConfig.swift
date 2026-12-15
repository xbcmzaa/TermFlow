import Foundation

/// 会话协议（v0.26.0：SSH / Telnet / 串口 / RDP / VNC）
enum SessionProtocol: String, Codable, CaseIterable, Hashable, Sendable {
    case ssh, telnet, serial, rdp, vnc

    var label: String {
        switch self {
        case .ssh: return "SSH"
        case .telnet: return "Telnet"
        case .serial: return "串口"
        case .rdp: return "RDP"
        case .vnc: return "VNC"
        }
    }

    /// 默认端口（串口无端口）
    var defaultPort: Int? {
        switch self {
        case .ssh: return 22
        case .telnet: return 23
        case .rdp: return 3389
        case .vnc: return 5900
        case .serial: return nil
        }
    }
}

/// 协议专属参数（v0.26.0；SSH 不使用，保留跳板/主题等既有字段）
/// RDP 本地共享目录（多目录，TF-RDP-RDPDR-02）。
/// - `id` 是跨次编辑稳定的 shareID（配置/测试按它识别同一共享）；
/// - `shareName` 是用户可见名，持久化前会清洗并在会话内大小写不敏感去重；
/// - 注册状态/设备 ID 是运行时信息，不落配置（连接时由 C 层按 1000+序号分配）。
/// 只读由 IronRDP 的 Rust 文件操作层强制拦截写/删/改/锁。
struct RDPDriveShare: Codable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var shareName: String
    var path: String
    /// 每个共享目录独立只读（旧配置缺省为 false）。
    var readOnly: Bool = false

    init(id: UUID = UUID(), shareName: String, path: String, readOnly: Bool = false) {
        self.id = id
        self.shareName = shareName
        self.path = path
        self.readOnly = readOnly
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        shareName = try container.decode(String.self, forKey: .shareName)
        path = try container.decode(String.self, forKey: .path)
        readOnly = try container.decodeIfPresent(Bool.self, forKey: .readOnly) ?? false
    }

    private enum CodingKeys: String, CodingKey {
        case id, shareName, path, readOnly
    }
}

struct ProtocolSettings: Codable, Hashable, Sendable {
    // Telnet / 串口 终端
    var terminalEncoding: String = "UTF-8"
    var terminalType: String = "xterm-256color"
    /// Telnet / 串口 / RDP / VNC 建连超时（毫秒，默认 10000）
    var connectTimeoutMs: Int = 10_000

    // 串口
    var serialPath: String = ""
    var baudRate: Int = 115200
    var dataBits: Int = 8
    var stopBits: Int = 1
    /// none / even / odd / mark / space
    var parity: String = "none"
    /// none / software / hardware
    var flowControl: String = "none"

    // RDP
    var domain: String = ""
    /// auto / 1280x720 / 1920x1080 / 2560x1440 / 3840x2160
    var resolution: String = "auto"
    var colorDepth: Int = 32
    var gateway: String = ""
    /// 本地驱动器映射（TF-NETCATTY-01）：用户显式选择的单个目录；nil = 不映射。
    /// 仅为兼容旧配置保留；新配置写入 `rdpDriveShares`。
    var rdpDrivePath: String? = nil
    /// 多共享目录（TF-RDP-RDPDR-02）；nil/空时回退旧 rdpDrivePath。
    /// 必须是 Optional：ProtocolSettings 使用合成 Codable，非可选字段缺失键会解码失败，
    /// 旧版本配置（无此键）将无法打开。空数组统一归一化为 nil。
    var rdpDriveShares: [RDPDriveShare]? = nil
    /// 旧版单共享目录只读（TF-IRONRDP-EGFX-01 Phase 5）；仅为兼容旧配置保留。
    /// 编辑器会把旧值迁移进 `RDPDriveShare.readOnly`，新配置不再写入该字段。
    var rdpDriveReadOnly: Bool? = nil

    // VNC
    /// fit（适应窗口）/ sharp（清晰优先）/ actual（原始大小，1:1 物理像素 + 滚动）；旧值 cover 视为 fit
    var displayMode: String = "fit"
    /// 动态分辨率策略（v0.35.0）：auto（匹配窗口/全屏） / original / fixed:1920x1080
    var vncResolutionPolicy: String = "original"
    /// high / balanced / low
    var quality: String = "balanced"
    var viewOnly: Bool = false
    var shared: Bool = true
    /// 剪贴板同步（Netcatty 默认开启）。nil = 旧配置未设置 → 按开启处理。
    /// 必须是 Optional：ProtocolSettings 使用合成 Codable，缺失键会让旧配置解码失败。
    var vncClipboardSync: Bool? = nil
    /// 持续更新推送（RFB -313 Continuous Updates）。nil / false = 关闭，回退客户端逐帧拉取
    /// （与 Netcatty 的 autoUpdate 模型一致，避免服务端持续推送造成卡顿）。
    var vncContinuousUpdates: Bool? = nil

    // 文件传输备用连接（P8-G）
    /// VNC/RDP 自身不具备可用的文件通道时，用户显式指定的 SSH/SFTP 配置。
    /// nil = 未配置：**不自动按主机名匹配**，避免连到"看起来像"的另一台机器。
    var fileFallbackSessionID: UUID? = nil

    // 命令中心（v0.31.0；全部可选，旧 JSON 无此字段 → nil，完全兼容）
    /// 手动指定设备环境（TargetEnvironment rawValue，如 network.cisco-ios / desktop.windows）；
    /// nil = 自动识别（SSH 依据 osName），识别不出按未识别保守过滤
    var commandEnvironment: String? = nil
    /// 手动指定设备厂商（DeviceVendor rawValue）；nil = 不指定
    var commandVendor: String? = nil
    /// 手动指定 Shell 类型（ShellType rawValue）；nil = 未识别，快捷栏保守过滤 Shell 专属命令。
    /// 监控采集实测到 $SHELL 时自动填充（不覆盖手动指定）
    var commandShell: String? = nil
    /// init 系统（v0.31.1）：监控采集实测 PID 1 进程名（如 "systemd"）自动填充，
    /// 或用户手动指定；nil = 未探测（systemd 依赖命令被保守过滤，不凭发行版名称推断）
    var commandInit: String? = nil

    /// 目标操作系统（TargetPlatform rawValue）；nil = 未指定（按协议/自动识别推断）
    var targetPlatform: String? = nil

    // 终端补全（v0.32.0 Phase B 补充审计）
    /// 串口实时补全手动启用开关（默认 false = 禁用）。
    /// 串口半双工输入/输出可能发生不可分离混叠、9600 慢回显尚未实机验证——
    /// 按验收要求默认禁用网络设备实时补全；true = 用户明确启用（实验性）。
    /// Telnet 不走此开关（全双工回显经 Phase A 十类场景验证，默认启用）。
    var serialCommandSuggestionEnabled: Bool? = nil
}

/// 目标操作系统（TF-NETCATTY-02）
///
/// 与 Netcatty 的 `osOverride` 类似：用户显式声明被控/登录端是什么系统，
/// 用于会话 logo、VNC 桌面动作集合与命令环境推断；对传输性能没有影响。
enum TargetPlatform: String, Codable, CaseIterable, Hashable, Sendable {
    case auto
    case macos
    case windows
    case linux
    case unix
    case network

    var label: String {
        switch self {
        case .auto: return "自动识别"
        case .macos: return "macOS"
        case .windows: return "Windows"
        case .linux: return "Linux"
        case .unix: return "Unix / BSD"
        case .network: return "网络设备"
        }
    }

    /// 会话 logo（SF Symbol）
    var symbol: String {
        switch self {
        case .auto: return "questionmark.circle"
        case .macos: return "apple.logo"
        case .windows: return "pc"
        case .linux: return "terminal"
        case .unix: return "terminal.fill"
        case .network: return "network"
        }
    }

    /// 对应的桌面环境（VNC 动作集合）
    var desktopEnvironment: TargetEnvironment? {
        switch self {
        case .macos: return .macosDesktop
        case .windows: return .windowsDesktop
        case .linux: return .linuxDesktop
        default: return nil
        }
    }

    /// 对应的命令环境（SSH 命令中心/补全过滤；无法确定时返回 nil）
    var commandEnvironment: TargetEnvironment? {
        switch self {
        case .macos: return .macosDesktop
        case .windows: return .windowsDesktop
        case .linux: return .linuxPosix
        default: return nil
        }
    }
}

/// 认证方式
enum AuthMethod: String, Codable, CaseIterable, Hashable {
    case password
    case key

    var label: String {
        switch self {
        case .password: return "密码"
        case .key: return "私钥"
        }
    }
}

/// 代理使用模式（TF-OPS-01）。
/// - `direct`：明确直连，不使用代理；
/// - `profile`：使用 `proxyProfileID` 指向的代理配置。
/// 旧配置没有该字段 → 解码为 `direct`；空代理配置不得等同于继承。
enum ProxyMode: String, Codable, CaseIterable, Hashable, Sendable {
    case direct
    case profile

    var label: String {
        switch self {
        case .direct: return "直连"
        case .profile: return "代理"
        }
    }
}

/// 端口转发规则（SSH -L 本地转发；存 SessionConfig，v0.7.0）
struct ForwardRule: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id = UUID()
    /// 本地监听端口（127.0.0.1）
    var localPort: Int
    /// 远端目标主机（从 SSH 服务器视角访问）
    var remoteHost: String
    /// 远端目标端口
    var remotePort: Int
}

/// 一个 SSH 会话的配置（SQLite session 表，密码/口令存钥匙串）
struct SessionConfig: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    /// 协议类型（v0.26.0；旧数据无此字段 → SSH）
    var proto: SessionProtocol = .ssh
    var name: String = ""
    var host: String = ""
    var port: Int = 22
    // 新建不预填用户名（v0.18.1：预置 root 让人分不清"该填还是要改"）；旧数据解码回退仍为 root
    var username: String = ""
    var auth: AuthMethod = .password
    /// 私钥文件路径（auth == .key 时有效），支持 ~ 展开
    var keyPath: String = "~/.ssh/id_ed25519"
    /// TF-OPS-01：稳定 Identity 引用。nil = 继续使用旧 auth/keyPath/SecretStore(sessionID) 路径。
    var identityID: UUID? = nil
    /// TF-OPS-01：代理模式；旧配置解码为 direct。
    var proxyMode: ProxyMode = .direct
    /// TF-OPS-01：Proxy Profile 引用；proxyMode == .profile 时有效。
    var proxyProfileID: UUID? = nil
    /// TF-OPS-01：RDP 独立凭据引用；nil = 旧 RDP 登录流程。不得复用 SSH Identity。
    var rdpCredentialID: UUID? = nil
    /// 分组名（空 = 未分组）
    var group: String = ""
    /// 稳定分组标识（v0.28.123，schema v19）：策略按此绑定，不按分组名绑定
    var groupID: String = ""
    var lastUsed: Date?
    /// 收藏（v0.4.0；旧 JSON 无此字段 → 解码时默认 false）
    var isFavorite: Bool = false
    /// 端口转发规则（v0.7.0；旧数据无此字段 → 解码时默认空）
    var forwards: [ForwardRule] = []
    /// 跳板会话 ID（v0.7.0；连接经该会话跳转，nil = 直连；旧数据无此字段 → 解码时默认 nil）
    var jumpSessionID: UUID? = nil
    /// 该服务器专用终端主题（空 = 跟随全局；v0.15.0）
    var themeID: String = ""
    /// 备注（v0.25.0：会话列表提示与编辑器说明）
    var note: String = ""
    /// 登录后执行命令（v0.25.0：普通 SSH 新终端就绪后执行一次，自动重连不执行）
    var loginCommand: String = ""
    /// SSH 建连超时（秒，v0.25.0；默认 30，范围 3–300）
    var connectTimeoutSeconds: Int = 30
    /// 协议专属参数（v0.26.0；JSON 落库）
    var protoSettings: ProtocolSettings = ProtocolSettings()
    /// 主机规格缓存（v0.28.2：最近一次监控采集回写；未连接过 = nil，表格如实显示「—」）
    var cpuCores: Int?
    var memTotalBytes: UInt64?
    var hostSpecAt: Date?
    /// 操作系统名（v0.28.5：监控采集的 /etc/os-release PRETTY_NAME 回写；
    /// 表格名称列按此展示对应 OS 图标；未连接过 = nil）
    var osName: String?

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, username, auth, keyPath, group, groupID, lastUsed, isFavorite, forwards, jumpSessionID, themeID
        case note, loginCommand, connectTimeoutSeconds, proto, protoSettings
        case cpuCores, memTotalBytes, hostSpecAt, osName
        case identityID, proxyMode, proxyProfileID, rdpCredentialID
    }

    /// 默认构造（自定义 init(from:) 会抑制默认构造器，须显式补回）
    init() {}

    /// 自定义解码：新字段 decodeIfPresent，保证 v0.3.x 的 sessions.json 可导入
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        port = try c.decodeIfPresent(Int.self, forKey: .port) ?? 22
        username = try c.decodeIfPresent(String.self, forKey: .username) ?? "root"
        auth = try c.decodeIfPresent(AuthMethod.self, forKey: .auth) ?? .password
        keyPath = try c.decodeIfPresent(String.self, forKey: .keyPath) ?? ""
        identityID = try c.decodeIfPresent(UUID.self, forKey: .identityID)
        proxyMode = try c.decodeIfPresent(ProxyMode.self, forKey: .proxyMode) ?? .direct
        proxyProfileID = try c.decodeIfPresent(UUID.self, forKey: .proxyProfileID)
        rdpCredentialID = try c.decodeIfPresent(UUID.self, forKey: .rdpCredentialID)
        group = try c.decodeIfPresent(String.self, forKey: .group) ?? ""
        groupID = try c.decodeIfPresent(String.self, forKey: .groupID) ?? ""
        lastUsed = try c.decodeIfPresent(Date.self, forKey: .lastUsed)
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        forwards = try c.decodeIfPresent([ForwardRule].self, forKey: .forwards) ?? []
        jumpSessionID = try c.decodeIfPresent(UUID.self, forKey: .jumpSessionID) ?? nil
        themeID = try c.decodeIfPresent(String.self, forKey: .themeID) ?? ""
        note = try c.decodeIfPresent(String.self, forKey: .note) ?? ""
        loginCommand = try c.decodeIfPresent(String.self, forKey: .loginCommand) ?? ""
        connectTimeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .connectTimeoutSeconds) ?? 30
        proto = try c.decodeIfPresent(SessionProtocol.self, forKey: .proto) ?? .ssh
        protoSettings = try c.decodeIfPresent(ProtocolSettings.self, forKey: .protoSettings) ?? ProtocolSettings()
        cpuCores = try c.decodeIfPresent(Int.self, forKey: .cpuCores)
        memTotalBytes = try c.decodeIfPresent(UInt64.self, forKey: .memTotalBytes)
        hostSpecAt = try c.decodeIfPresent(Date.self, forKey: .hostSpecAt)
        osName = try c.decodeIfPresent(String.self, forKey: .osName)
    }

    var displayName: String {
        if !name.isEmpty { return name }
        switch proto {
        case .ssh: return "\(username)@\(host)"
        case .telnet, .rdp, .vnc:
            return host.isEmpty ? "\(proto.label) 会话" : host
        case .serial:
            return protoSettings.serialPath.isEmpty ? "串口会话" : protoSettings.serialPath
        }
    }

    var endpoint: String {
        switch proto {
        case .serial:
            return protoSettings.serialPath
        default:
            return port == (proto.defaultPort ?? 22) ? host : "\(host):\(port)"
        }
    }

    // MARK: 目标系统（TF-NETCATTY-02）

    /// 解析后的目标系统：显式指定优先，否则按协议/已有桌面环境推断。
    var targetPlatform: TargetPlatform {
        if let raw = protoSettings.targetPlatform,
           let explicit = TargetPlatform(rawValue: raw) {
            return explicit
        }

        switch proto {
        case .rdp:
            return .windows
        case .vnc:
            if let raw = protoSettings.commandEnvironment,
               let environment = TargetEnvironment(rawValue: raw) {
                switch environment {
                case .macosDesktop: return .macos
                case .windowsDesktop: return .windows
                case .linuxDesktop: return .linux
                default: break
                }
            }
            return .auto
        case .ssh, .telnet, .serial:
            return .auto
        }
    }

    /// 会话 / 标签 logo：显式目标系统优先，否则保持各协议默认图标。
    var sessionIconSymbol: String {
        let platform = targetPlatform
        if platform != .auto { return platform.symbol }

        switch proto {
        case .ssh: return "terminal"
        case .rdp: return "display"
        case .vnc: return "rectangle.on.rectangle"
        case .telnet: return "network"
        case .serial: return "cable.connector"
        }
    }

    /// 连接面板行摘要（Phase 2 新工作台）：user@endpoint · 认证方式
    var authSummary: String {
        switch proto {
        case .ssh:
            let base = "\(username)@\(endpoint)"
            return auth == .password ? base : "\(base) · \(auth.label)"
        case .telnet:
            let base = username.isEmpty ? endpoint : "\(username)@\(endpoint)"
            return "Telnet · \(base)"
        case .rdp:
            let base = username.isEmpty ? endpoint : "\(username)@\(endpoint)"
            return "RDP · \(base)"
        case .vnc:
            let displayMode: String
            switch protoSettings.displayMode {
            case "actual": displayMode = "原始大小"
            case "sharp": displayMode = "清晰优先"
            default: displayMode = "适应窗口"
            }
            return "VNC · \(endpoint) · \(displayMode)"
        case .serial:
            return "串口 · \(protoSettings.baudRate) bps"
        }
    }

    static func == (lhs: SessionConfig, rhs: SessionConfig) -> Bool {
        lhs.id == rhs.id
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}
