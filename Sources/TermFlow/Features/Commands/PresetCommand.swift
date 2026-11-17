import Foundation

// MARK: - 参数类型（v0.31.0）
//
// 预置命令占位符参数的类型定义。校验采用类型白名单 + 长度限制 + 控制字符拒绝，
// 详见 CommandSanitizer。类型决定白名单正则，不依赖特殊字符黑名单做主防线。

enum ParameterType: String, Codable, CaseIterable, Hashable, Sendable {
    case ip
    case host
    case serviceName
    case path
    case port
    case text

    var label: String {
        switch self {
        case .ip: return "IP 地址"
        case .host: return "主机名"
        case .serviceName: return "服务名"
        case .path: return "路径"
        case .port: return "端口号"
        case .text: return "文本"
        }
    }
}

// MARK: - 参数定义

struct CommandParameter: Hashable, Sendable {
    /// 展示名（如「目标 IP」）
    let name: String
    /// 模板占位符（如 {IP}）
    let placeholder: String
    let type: ParameterType
    let description: String
    let defaultValue: String?
    let isRequired: Bool

    init(name: String,
         placeholder: String,
         type: ParameterType,
         description: String = "",
         defaultValue: String? = nil,
         isRequired: Bool = true) {
        self.name = name
        self.placeholder = placeholder
        self.type = type
        self.description = description
        self.defaultValue = defaultValue
        self.isRequired = isRequired
    }
}

// MARK: - 系统预置命令（v0.31.0）
//
// 代码内置的预置命令：内容随应用版本更新，用户启停/排序状态落 command_preset_state 表。
// - id 为稳定业务 ID（如 linux.posix.uptime），不用随机 UUID；
// - 权限（requiredCLIMode）与风险（risk）是两个独立维度，互不推断；
// - 未实机验证的命令 verified = false，UI 标注「待验证」，不得宣称已通过；
// - isShellSpecific：依赖特定 Shell 语法的命令；Shell 无法识别时被保守过滤。

struct PresetCommand: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let commandTemplate: String
    let description: String
    let category: String
    let protocols: Set<SessionProtocol>
    let environments: Set<TargetEnvironment>
    let vendors: Set<DeviceVendor>
    let risk: CommandRisk
    let outputSensitivity: OutputSensitivity
    let parameters: [CommandParameter]
    /// 所需 CLI 模式（nil = 不限）。展示时经 DeviceVendor.cliModeLabels 映射为厂商语境名称。
    let requiredCLIMode: CLIMode?
    /// 是否依赖 systemd（BusyBox 环境自动过滤）
    let requiresSystemd: Bool
    /// 是否为交互式命令（top 等，展示提示，插入后由用户自行操作）
    let isInteractive: Bool
    /// 是否依赖特定 Shell 语法（Shell 未识别时保守过滤）
    let isShellSpecific: Bool
    /// 是否已在真实设备上验证
    let verified: Bool
    let tags: [String]

    init(id: String,
         name: String,
         commandTemplate: String,
         description: String = "",
         category: String,
         protocols: Set<SessionProtocol>,
         environments: Set<TargetEnvironment>,
         vendors: Set<DeviceVendor>,
         risk: CommandRisk = .readOnly,
         outputSensitivity: OutputSensitivity = .normal,
         parameters: [CommandParameter] = [],
         requiredCLIMode: CLIMode? = nil,
         requiresSystemd: Bool = false,
         isInteractive: Bool = false,
         isShellSpecific: Bool = false,
         verified: Bool = false,
         tags: [String] = []) {
        self.id = id
        self.name = name
        self.commandTemplate = commandTemplate
        self.description = description
        self.category = category
        self.protocols = protocols
        self.environments = environments
        self.vendors = vendors
        self.risk = risk
        self.outputSensitivity = outputSensitivity
        self.parameters = parameters
        self.requiredCLIMode = requiredCLIMode
        self.requiresSystemd = requiresSystemd
        self.isInteractive = isInteractive
        self.isShellSpecific = isShellSpecific
        self.verified = verified
        self.tags = tags
    }

    // MARK: 任务书字段要求的显式表达（推断集中于模型内部，外部只读属性）

    /// 是否需要参数（由参数定义非空推断）
    var requiresParameters: Bool { !parameters.isEmpty }

    /// 是否需要执行前二次确认（由风险等级推断；本阶段首批全部只读，无高风险）
    var requiresConfirmation: Bool { risk.requiresConfirmation }

    /// 参数替换目标的黑防线档位（v0.31.1：Shell 与网络设备 CLI 独立安全处理）。
    /// 按命令声明环境推断运行目标，不按风险/协议推断：
    /// 全部为网络 CLI 环境 → networkCLI；全部为 Linux 环境 → shell；混合/含其他 → mixed（并集最保守）
    var parameterGuardContext: ParameterGuardContext {
        if !environments.isEmpty, environments.allSatisfy({ $0.isNetworkCLI }) {
            return .networkCLI
        }
        if !environments.isEmpty,
           environments.allSatisfy({ $0 == .linuxPosix || $0 == .linuxBusybox }) {
            return .shell
        }
        return .mixed
    }

    // MARK: 上下文匹配

    /// 严格匹配：协议 ∩ 环境 ∩ 厂商 ∩ Shell ∩ systemd。
    /// 未识别环境（generic.terminal）只匹配显式声明 generic.terminal 的命令；
    /// 未识别 Shell 时过滤 isShellSpecific 的命令（保守策略）。
    func matches(_ context: CommandCenterContext) -> Bool {
        guard protocols.contains(context.sessionProtocol) else { return false }

        // 环境匹配：已识别环境 → 该环境条目 + 通用条目；未识别 → 仅通用条目
        if context.environment == .genericTerminal {
            guard environments.contains(.genericTerminal) else { return false }
        } else {
            guard environments.contains(context.environment) else { return false }
        }

        // 厂商匹配：unknown 厂商只显示明确标记 unknown/通用的条目（首批无 → 无条目，保守）
        if context.vendor == .unknown {
            guard vendors.contains(.unknown) else { return false }
        } else {
            guard vendors.contains(context.vendor) else { return false }
        }

        // Shell 保守过滤：Shell 未识别时过滤 shell 专属命令
        if context.shell == .unknown, isShellSpecific { return false }

        // systemd 依赖：只认 PID 1 实测（v0.31.1 修正：不再凭发行版名称推断）；
        // 无实测信号一律不显示；BusyBox 环境额外独立过滤（即使误标也不显示）
        if requiresSystemd {
            guard context.systemdAvailable, context.environment != .linuxBusybox else { return false }
        }

        return true
    }

    /// 直接执行权限边界（v0.31.1：CLI 模式参与可用性判定，不只作详情展示）。
    /// - 无模式要求（requiredCLIMode == nil，如 Linux Shell 命令）→ 允许；
    /// - 当前模式未识别（unknown，终端无提示符检测通道）→ 拒绝（保守策略）；
    /// - 当前模式层级低于命令要求 → 拒绝（用户 EXEC 下不可直接执行特权 EXEC 命令）。
    /// 插入终端（默认语义）不受此限：命令只进输入行，回车前用户自行核对模式。
    func allowsDirectExecution(context: CommandCenterContext) -> Bool {
        guard let required = requiredCLIMode else { return true }
        guard context.currentCLIMode != .unknown else { return false }
        return context.currentCLIMode.level >= required.level
    }

    /// 生成待插入文本：校验并替换全部占位符。校验失败返回 nil，绝不返回半成品。
    /// 参数值只做占位符替换，不做二次 shell 解释；替换后再整体过一遍安全检查。
    func render(arguments: [String: String]) -> String? {
        var result = commandTemplate
        for parameter in parameters {
            guard let raw = arguments[parameter.placeholder] else {
                if parameter.isRequired { return nil }
                continue
            }
            guard let sanitized = CommandSanitizer.sanitize(raw, type: parameter.type,
                                                              target: parameterGuardContext) else {
                return nil
            }
            guard result.contains(parameter.placeholder) else { return nil }
            result = result.replacingOccurrences(of: parameter.placeholder, with: sanitized)
        }
        return CommandSanitizer.finalize(command: result, parameters: parameters)
    }
}

// MARK: - 自定义命令的适用范围（Snippet 增量字段，v0.31.0）
//
// 旧命令三列全空 → 视为旧命令：只在 SSH 快捷栏展示、点击即发送，行为不变；
// 新命令填写协议后按 CommandContext 过滤，可扩散到 Telnet/Serial。

extension Snippet {
    /// 适用协议（空 = 旧命令，仅 SSH）
    var appliesToProtocols: Set<SessionProtocol> {
        Set((protocolsRaw ?? "").split(separator: ",").compactMap {
            SessionProtocol(rawValue: String($0))
        })
    }

    /// 适用环境（空 = 不限，快捷栏不做环境过滤，仅协议过滤）
    var appliesToEnvironments: Set<TargetEnvironment> {
        Set((environmentsRaw ?? "").split(separator: ",").compactMap {
            TargetEnvironment(rawValue: String($0))
        })
    }

    var appliesToVendors: Set<DeviceVendor> {
        Set((vendorsRaw ?? "").split(separator: ",").compactMap {
            DeviceVendor(rawValue: String($0))
        })
    }

    /// 是否为升级前创建的旧命令（无适用范围标注）
    var isLegacyCommand: Bool {
        (protocolsRaw ?? "").isEmpty && (environmentsRaw ?? "").isEmpty && (vendorsRaw ?? "").isEmpty
    }

    /// 快捷栏可见性：旧命令仅 SSH；新命令按上下文协议/环境过滤
    func isVisible(in context: CommandCenterContext) -> Bool {
        if isLegacyCommand {
            return context.sessionProtocol == .ssh
        }
        guard !appliesToProtocols.isEmpty else { return false }
        guard appliesToProtocols.contains(context.sessionProtocol) else { return false }
        let envs = appliesToEnvironments
        if !envs.isEmpty {
            if context.environment == .genericTerminal {
                return false
            }
            guard envs.contains(context.environment) else { return false }
        }
        let vendors = appliesToVendors
        if !vendors.isEmpty {
            guard vendors.contains(context.vendor) else { return false }
        }
        return true
    }
}

// MARK: - 复制为自定义命令（B4 收敛）

extension PresetCommand {
    /// 复制为用户自定义命令（**只构造**，不写库 —— 写库由调用方 `SnippetStore.upsert` 完成）
    ///
    /// 三个消费点（命令中心 / 快捷命令面板 / Telnet·串口快捷栏）共用这一份实现 ——
    /// B4 之前是三份逐字相同的拷贝，改一处漏两处是必然的。
    ///
    /// 字段映射与旧实现逐字一致（**一个字段都没改**）：
    /// 适用范围按 rawValue 排序后逗号拼接；风险与敏感度按枚举原值写入。
    func makeCustomSnippet() -> Snippet {
        Snippet(
            name: name,
            content: commandTemplate,
            note: description,
            category: category,
            showInQuickBar: true,
            protocolsRaw: protocols.map(\.rawValue).sorted().joined(separator: ","),
            environmentsRaw: environments.map(\.rawValue).sorted().joined(separator: ","),
            vendorsRaw: vendors.map(\.rawValue).sorted().joined(separator: ","),
            riskRaw: risk.rawValue,
            outputSensitivityRaw: outputSensitivity.rawValue
        )
    }
}
