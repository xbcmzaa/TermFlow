import Foundation

// MARK: - 网络设备命令知识条目（v0.32.0 技术方案 §2.4）
//
// 四厂商（Cisco IOS / Huawei VRP / H3C Comware / Ruijie RGOS）各自独立 JSON、
// 独立维护、不合并。树形结构：根层为一级命令（display/show/system-view…），
// children 为子命令层（display → version / interface …）。
//
// 模式相关字段只有两个（v3 统一数据模型，§2.3.2）：
//   - allowedModes：命令允许出现的「当前模式」集合；空数组 = 模式无关；
//   - modeTransition：可选嵌套对象，普通命令为 null；仅模式切换命令携带
//     {type: enter/exit, targetMode}。**targetMode 不参与候选显示过滤**——
//     userView 下 enable（目标 privilegedView）必须可见。
//   不存在独立的 targetMode / modeTransitionType 字段（解码测试断言旧字段不存在）。
//
// verified 与 knowledgeSource 严格分开（v3 §2.5）：
//   - verified：条目是否经真实设备/可信官方渠道实机核实（首批全部 false）；
//   - knowledgeSource：知识条目的资料出处（字符串），与候选产生机制无关。

// MARK: 模式切换（v3：统一嵌套对象）

/// 模式切换类型
enum NetworkModeTransitionType: String, Codable, Hashable, Sendable {
    case enter   // 进入目标模式（enable / system-view / configure terminal）
    case exit    // 退回（end / return / exit / quit）
}

/// 模式切换描述（v3 统一模型：唯一承载 targetMode 的位置）
///
/// targetMode 语义：
///   - enter：切换后的目标模式（确定值，如 enable → privilegedView）；
///   - exit：退回目标；逐层退出（Cisco exit / Huawei quit）目标不定时为 nil。
struct NetworkModeTransition: Codable, Hashable, Sendable {
    let type: NetworkModeTransitionType
    let targetMode: CLIMode?

    init(type: NetworkModeTransitionType, targetMode: CLIMode?) {
        self.type = type
        self.targetMode = targetMode
    }

    enum CodingKeys: String, CodingKey {
        case type, targetMode
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decode(NetworkModeTransitionType.self, forKey: .type)
        // targetMode 缺省 = 逐层退出（目标不定）；"unknown" 字符串不合法（进入/退回目标
        // 必须是具体模式），解码失败按 nil 处理（宁缺毋错）
        if let raw = try c.decodeIfPresent(String.self, forKey: .targetMode),
           let mode = CLIMode(rawValue: raw), mode != .unknown {
            targetMode = mode
        } else {
            targetMode = nil
        }
    }
}

// MARK: 参数模型（技术方案 §2.4.2）

/// 网络命令参数声明（仅声明与提示，不做实况枚举——实况由设备原生 `?` 提供）
struct NetworkCommandParameter: Codable, Hashable, Sendable {
    /// 参数名（如 interface / ip）
    let name: String
    /// 参数类型（interface / ip-address / string / number / duration 等自由标注）
    let type: String
    /// 中文说明（弹窗提示）
    let summary: String
    /// 必填属性
    let required: Bool
    /// 枚举值（本阶段为静态合法值；null = 无枚举）
    let enumValues: [String]?
    /// 合法格式标注（如 ip-address / interface-name / duration-seconds）
    let format: String?
    /// 仅结构占位（值为 reserved）：本阶段不实现远程接口枚举，后续扩展时
    /// 改为实况取值，不改结构
    let remoteEnumeration: String?

    enum CodingKeys: String, CodingKey {
        case name, type, summary, required
        case enumValues, format, remoteEnumeration
    }

    init(name: String, type: String, summary: String, required: Bool,
         enumValues: [String]? = nil, format: String? = nil,
         remoteEnumeration: String? = nil) {
        self.name = name
        self.type = type
        self.summary = summary
        self.required = required
        self.enumValues = enumValues
        self.format = format
        self.remoteEnumeration = remoteEnumeration
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        type = try c.decode(String.self, forKey: .type)
        summary = try c.decode(String.self, forKey: .summary)
        required = try c.decodeIfPresent(Bool.self, forKey: .required) ?? false
        enumValues = try c.decodeIfPresent([String].self, forKey: .enumValues)
        format = try c.decodeIfPresent(String.self, forKey: .format)
        remoteEnumeration = try c.decodeIfPresent(String.self, forKey: .remoteEnumeration)
    }
}

// MARK: 知识条目

/// 网络命令知识节点（树形；一级命令为根层，子命令在 children）
struct NetworkCommandNode: Codable, Hashable, Identifiable, Sendable {
    /// 节点名（单层，如 "display" / "version"；完整命令由路径拼接）
    let name: String
    /// 子命令层（display → version …）
    let children: [NetworkCommandNode]
    /// 中文说明（弹窗主描述）
    let summary: String
    /// 英文说明
    let summaryEN: String
    /// 所属厂商（条目自校验：与文件归属一致，防串库）
    let vendor: DeviceVendor
    /// 适用平台标注（如 "IOS / IOS XE"；自由文本）
    let platform: String?
    /// 软件版本范围标注（自由文本；不确定为空）
    let softwareRange: String?
    /// 允许出现的当前模式集合；空 = 模式无关（§2.3.2）
    let allowedModes: [CLIMode]
    /// 模式切换（可选嵌套对象；普通命令 null。targetMode 不参与显示过滤）
    let modeTransition: NetworkModeTransition?
    /// 参数声明（仅提示与合法性标注，不做实况枚举）
    let parameters: [NetworkCommandParameter]
    /// 命令分类（网络知识库统一 network 分类）
    let category: CommandCategory
    /// 风险等级（首批全只读查询 + 模式切换导航）
    let risk: CommandRisk
    /// 是否经真实设备/可信官方渠道实机核实（首批全部 false，如实标注）
    let verified: Bool
    /// 知识资料来源（与候选来源 SuggestionCandidate.source 严格分开，§2.5）
    let knowledgeSource: String

    var id: String { name }

    // MARK: 编解码（缺省兼容：手写 JSON 不必全字段）

    enum CodingKeys: String, CodingKey {
        case name, children, summary, vendor, platform, allowedModes
        case summaryEN = "summary_en"
        case softwareRange = "software_range"
        case modeTransition = "mode_transition"
        case parameters, category, risk, verified
        case knowledgeSource = "knowledge_source"
    }

    init(name: String, children: [NetworkCommandNode] = [],
         summary: String, summaryEN: String = "",
         vendor: DeviceVendor, platform: String? = nil, softwareRange: String? = nil,
         allowedModes: [CLIMode] = [], modeTransition: NetworkModeTransition? = nil,
         parameters: [NetworkCommandParameter] = [],
         category: CommandCategory = .network, risk: CommandRisk = .readOnly,
         verified: Bool, knowledgeSource: String) {
        self.name = name
        self.children = children
        self.summary = summary
        self.summaryEN = summaryEN
        self.vendor = vendor
        self.platform = platform
        self.softwareRange = softwareRange
        self.allowedModes = allowedModes
        self.modeTransition = modeTransition
        self.parameters = parameters
        self.category = category
        self.risk = risk
        self.verified = verified
        self.knowledgeSource = knowledgeSource
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        children = try c.decodeIfPresent([NetworkCommandNode].self, forKey: .children) ?? []
        summary = try c.decode(String.self, forKey: .summary)
        summaryEN = try c.decodeIfPresent(String.self, forKey: .summaryEN) ?? ""
        vendor = try c.decode(DeviceVendor.self, forKey: .vendor)
        platform = try c.decodeIfPresent(String.self, forKey: .platform)
        softwareRange = try c.decodeIfPresent(String.self, forKey: .softwareRange)
        allowedModes = try c.decodeIfPresent([CLIMode].self, forKey: .allowedModes) ?? []
        modeTransition = try c.decodeIfPresent(NetworkModeTransition.self, forKey: .modeTransition)
        parameters = try c.decodeIfPresent([NetworkCommandParameter].self, forKey: .parameters) ?? []
        category = try c.decodeIfPresent(CommandCategory.self, forKey: .category) ?? .network
        risk = try c.decodeIfPresent(CommandRisk.self, forKey: .risk) ?? .readOnly
        verified = try c.decodeIfPresent(Bool.self, forKey: .verified) ?? false
        knowledgeSource = try c.decode(String.self, forKey: .knowledgeSource)
    }

    // MARK: 模式门（§2.3.2 候选过滤规则）

    /// 当前模式下该节点是否可作为候选出现（纯函数，可测）。
    /// 规则：
    ///   1. allowedModes 为空 = 模式无关 → 任何模式可见；
    ///   2. cliMode ∈ allowedModes → 可见（targetMode 不参与过滤）；
    ///   3. cliMode == unknown（未确认）→ 仅模式无关条目可见；
    ///      模式切换命令（modeTransition != nil）在 unknown 下一律不可见（保守）。
    func isVisible(in cliMode: CLIMode) -> Bool {
        if cliMode == .unknown {
            return allowedModes.isEmpty && modeTransition == nil
        }
        return allowedModes.isEmpty || allowedModes.contains(cliMode)
    }
}
