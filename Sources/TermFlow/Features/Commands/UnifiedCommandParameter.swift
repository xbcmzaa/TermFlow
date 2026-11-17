import Foundation

// MARK: - 统一命令中心 · 参数模型与来源专属属性（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §3.6.1 / §8.2 / §8.3 / §8.4。
//
// 设计要点：
//   - 统一参数是**只读视图**：不驱动任何填写流程，不回写任何来源（Q-5 未决，本阶段不接 UI）；
//   - `isRequired` 是**三态**：`nil` = 来源未表达必填性，**不得推断**；
//   - Shell 的 `options` / `subcommands` 独立保留在 `ShellAttributes`，**不压入参数数组**；
//   - 三类来源专属属性**互斥**：每条来源引用最多一个非 nil。

// MARK: - 参数类型

/// 统一参数类型（跨来源归一的**展示/校验提示**维度，不承载来源专属格式）
enum CommandParameterKind: String, Hashable, Sendable {
    case text
    case ipAddress
    case host
    case serviceName
    case path
    case port
    /// 厂商接口名（具体格式见 `UnifiedCommandParameter.formatHint`）
    case interface
    /// Shell 选项的值（来自 `OptionSpec.requiresValue == true`）
    case optionValue
    /// 枚举值（来源给出 `enumValues` 时）
    case enumValue
}

// MARK: - 统一参数

/// 统一命令参数（协议式；来源专属格式信息原样保留，不压平）
struct UnifiedCommandParameter: Hashable, Sendable {
    /// 参数名（机器标识）
    let name: String
    /// 展示名
    let displayName: String
    /// 参数说明
    let summary: String?
    /// 模板占位符（仅预置命令有，如 `{IP}`）
    let placeholder: String?
    /// 参数类型
    let kind: CommandParameterKind
    /// **是否必填：三态**
    /// - `true`  = 来源明确声明必填
    /// - `false` = 来源明确声明可选
    /// - `nil`   = **来源未表达必填性**（Shell 知识库），**不得推断**
    let isRequired: Bool?
    /// 默认值
    let defaultValue: String?
    /// 枚举候选值（当前全空，保留槽位）
    let allowedValues: [String]?
    /// 格式提示（厂商专属，如 `GigabitEthernet0/0/1`）—— **不可压平**
    let formatHint: String?
    /// 远端枚举策略原始值（预留：当前全为 `"reserved"`，无实际枚举行为）
    let remoteEnumeration: String?

    init(name: String,
         displayName: String,
         summary: String? = nil,
         placeholder: String? = nil,
         kind: CommandParameterKind = .text,
         isRequired: Bool?,
         defaultValue: String? = nil,
         allowedValues: [String]? = nil,
         formatHint: String? = nil,
         remoteEnumeration: String? = nil) {
        self.name = name
        self.displayName = displayName
        self.summary = summary
        self.placeholder = placeholder
        self.kind = kind
        self.isRequired = isRequired
        self.defaultValue = defaultValue
        self.allowedValues = allowedValues
        self.formatHint = formatHint
        self.remoteEnumeration = remoteEnumeration
    }
}

// MARK: - 远端枚举策略（类型化视图，不新增第二份存储）

/// 远端枚举策略。
///
/// 来源字段 `NetworkCommandParameter.remoteEnumeration` 是**自由字符串**（当前全为 `"reserved"`），
/// 本枚举只做**类型化读取**，不改变存储、不新增第二份字段。
enum RemoteEnumerationPolicy: String, Hashable, Sendable {
    /// 结构占位：本阶段不实现远程接口枚举
    case reserved
    /// 已实现远端枚举（当前无任何来源声明）
    case supported
    /// 来源不表达
    case none
}

extension UnifiedCommandParameter {
    /// 远端枚举策略的类型化视图（`remoteEnumeration` 为 nil 或未知取值 → `.none`，**不猜测**）
    var remoteEnumerationPolicy: RemoteEnumerationPolicy {
        guard let remoteEnumeration,
              let policy = RemoteEnumerationPolicy(rawValue: remoteEnumeration) else {
            return .none
        }
        return policy
    }
}

// MARK: - 来源专属属性

/// 系统预置命令专属属性（字段严格对应 `PresetCommand` 的既有字段，不发明字段）
struct PresetAttributes: Hashable, Sendable {
    /// 执行所需的最低 CLI 模式（nil = 不限）
    let requiredCLIMode: CLIMode?
    /// 是否依赖 systemd（BusyBox 环境由既有 `matches` 过滤）
    let requiresSystemd: Bool
    /// 是否为交互式命令（top 等）
    let isInteractive: Bool
    /// 是否依赖特定 Shell 语法（Shell 未识别时由既有 `matches` 过滤）
    let isShellSpecific: Bool
}

/// 网络设备知识库专属属性（字段严格对应 `NetworkCommandNode` 的既有字段）
struct NetworkAttributes: Hashable, Sendable {
    /// 命令可见的当前模式集合（**空数组 = 模式无关**）
    let allowedModes: [CLIMode]
    /// 模式切换描述（普通命令为 nil；`targetMode` 不参与显示过滤）
    let modeTransition: NetworkModeTransition?
    /// 适用平台标注（自由文本，如 `"IOS / IOS XE"`）
    let platform: String?
    /// 软件版本范围（自由文本；不确定为空）
    let softwareRange: String?
}

/// Shell 知识库专属属性（保留原始结构与语义）
///
/// `OptionSpec` / `SubcommandSpec` 是**既有代码类型**（`Features/CommandSuggestion/SuggestionModels.swift`），
/// 统一层**只读引用**，不重新定义、不改其语义。
struct ShellAttributes: Hashable, Sendable {
    /// 原始选项定义（**完整保留** `requiresValue` / `valueType`，不压平）
    let options: [OptionSpec]
    /// 子命令（**独立保留**，不压入参数数组）
    let subcommands: [SubcommandSpec]
    /// 别名
    let aliases: [String]
    /// 搜索关键词
    let keywords: [String]
    /// 默认插入文本（nil = 插入 name）
    let insertText: String?
    /// 英文说明（**B3-B 新增**）
    ///
    /// 为什么必须留在来源专属属性里：`UnifiedCommand.summary` 只承载中文说明，
    /// 而补全弹窗对英文界面显示 `spec.summaryEN`。B3-B 把补全候选的数据入口
    /// 迁到统一层后，若这里不保留，反向映射会**静默丢掉一个用户可见字段**。
    /// 106 条知识库均提供 `summary_en`，故恒非空（缺失时为 `""`，不编造）。
    let summaryEN: String
}

// MARK: - 来源参数的显式归一（三个映射函数，逐条对应 §8.3）

extension UnifiedCommandParameter {

    /// 预置参数映射：`CommandParameter` → `UnifiedCommandParameter`。
    ///
    /// `isRequired` **显式读** `parameter.isRequired`（其默认 true 由 `CommandParameter` 提供，
    /// 但 Adapter 仍显式传值，**不依赖统一层默认**）。
    static func from(_ parameter: CommandParameter) -> UnifiedCommandParameter {
        UnifiedCommandParameter(
            name: parameter.placeholder,
            displayName: parameter.name,
            summary: parameter.description.isEmpty ? nil : parameter.description,
            placeholder: parameter.placeholder,
            kind: kind(from: parameter.type),
            isRequired: parameter.isRequired,
            defaultValue: parameter.defaultValue,
            allowedValues: nil,
            formatHint: nil,
            remoteEnumeration: nil
        )
    }

    /// 网络参数映射：`NetworkCommandParameter` → `UnifiedCommandParameter`。
    ///
    /// - `type` 是**自由标注**，按 `format` 归类；未识别一律 `.text`（**不猜测**）；
    /// - `isRequired` **显式读** `parameter.required`（其默认 false 由解码器 `?? false` 提供）；
    /// - `format` → `formatHint` **原样保留**；`remoteEnumeration` **原样保留**。
    static func from(_ parameter: NetworkCommandParameter) -> UnifiedCommandParameter {
        let allowed = parameter.enumValues.flatMap { $0.isEmpty ? nil : $0 }
        return UnifiedCommandParameter(
            name: parameter.name,
            displayName: parameter.name,
            summary: parameter.summary.isEmpty ? nil : parameter.summary,
            placeholder: nil,
            kind: kind(format: parameter.format, type: parameter.type, hasEnum: allowed != nil),
            isRequired: parameter.required,
            defaultValue: nil,
            allowedValues: allowed,
            formatHint: parameter.format,
            remoteEnumeration: parameter.remoteEnumeration
        )
    }

    /// Shell 选项映射：**仅** `requiresValue == true` 的项参与。
    ///
    /// `isRequired` 恒为 `nil` —— Shell 知识库**不表达必填性**，**不得推断**。
    /// 特别注意：**不得**用 `requiresValue == false` 反推必填性
    /// （那是「选项不需要带值」，与必填完全无关）。
    static func from(_ option: OptionSpec) -> UnifiedCommandParameter {
        UnifiedCommandParameter(
            name: option.name,
            displayName: option.name,
            summary: option.summary.isEmpty ? nil : option.summary,
            placeholder: nil,
            kind: .optionValue,
            isRequired: nil,
            defaultValue: nil,
            allowedValues: nil,
            formatHint: option.valueType?.rawValue,
            remoteEnumeration: nil
        )
    }

    // MARK: 类型归类

    /// 预置 `ParameterType` → 统一类型（六个 case 一一对应，无兜底猜测）
    private static func kind(from type: ParameterType) -> CommandParameterKind {
        switch type {
        case .ip: return .ipAddress
        case .host: return .host
        case .serviceName: return .serviceName
        case .path: return .path
        case .port: return .port
        case .text: return .text
        }
    }

    /// 网络自由格式 → 统一类型。
    ///
    /// 归类依据**优先 `format`**（合法格式标注），其次 `type`；
    /// 两者都未识别时退回 `.text` —— **不猜测**更细的类型。
    private static func kind(format: String?, type: String, hasEnum: Bool) -> CommandParameterKind {
        if hasEnum { return .enumValue }
        switch (format ?? "").lowercased() {
        case "ip-address", "ipv4-address", "ipv6-address", "ip":
            return .ipAddress
        case "interface-name", "interface":
            return .interface
        case "port", "port-number":
            return .port
        case "hostname", "host":
            return .host
        case "duration-seconds", "duration", "number", "integer", "string":
            return .text
        default:
            break
        }
        switch type.lowercased() {
        case "ip-address", "ip", "ipv4", "ipv6":
            return .ipAddress
        case "interface":
            return .interface
        case "number", "duration", "integer":
            return .text
        case "string", "text":
            return .text
        default:
            return .text
        }
    }
}
