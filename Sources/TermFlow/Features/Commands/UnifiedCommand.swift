import Foundation

// MARK: - 统一命令中心 · 统一模型（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §3.1 / §3.2 / §3.5 / §3.6 / §3.8。
//
// 三条关键设计（原文 §3.2）：
//   ① `presetAttributes` / `shellAttributes` / `networkAttributes` 是**强类型可选子结构**，
//      不是 `Any` 也不是字符串 —— 既保留来源语义，又不需要类型擦除；
//   ② `rawCategory` **只有一处存储**（`CommandSourceReference.rawCategory`），
//      `UnifiedCommand.rawCategory` 是计算属性（取主导来源），不存在第二份存储；
//   ③ 统一层**不实现任何执行行为** —— `availability` / `execution` 只是元数据。

// MARK: - 命令类型

/// 命令类型（只读查询 / 变更 / 交互式）
///
/// **事实等级：投影（inferred）** —— 四类来源都**没有**独立的「命令类型」字段，
/// 本值由来源字段投影得出（见各 Adapter）：
/// - `isInteractive == true`（预置）→ `.interactive`
/// - `risk == .readOnly` → `.readOnlyQuery`，其余 → `.mutation`
///
/// 因此 **不得**把 `kind` 当作安全判定依据 —— 安全判定一律读 `safety.risk`。
enum UnifiedCommandKind: String, Hashable, Sendable {
    case readOnlyQuery
    case mutation
    case interactive

    /// 由风险等级投影（来源无独立类型字段时的唯一保守规则）
    static func projected(from risk: CommandRisk, isInteractive: Bool) -> UnifiedCommandKind {
        if isInteractive { return .interactive }
        return risk == .readOnly ? .readOnlyQuery : .mutation
    }
}

// MARK: - 统一分类

/// 统一分类（与现有 `QuickCommandCategory` 的 14 类**同构**，不新增第 15 类）
///
/// `rawValue` 与 `QuickCommandCategory.rawValue` 逐一相同 ——
/// 映射经 `UnifiedCategoryMapper` 委托既有映射表后按 `rawValue` 转换，
/// **不重写第二套映射规则**（§3.5）。
enum UnifiedCommandCategory: String, CaseIterable, Hashable, Sendable {
    // 虚拟分类
    case all, recent, favorites          // 虚拟分类
    case systemInfo, cpuMemory, diskFiles, network
    case processes, services, users, packages
    case logs, docker, custom

    /// 是否为虚拟分类（不对应具体命令的 `category`）
    var isVirtual: Bool {
        switch self {
        case .all, .recent, .favorites: return true
        default: return false
        }
    }

    /// 展示名（**委托 `QuickCommandCategory.label`**，不复制第二份 14 条文案）
    var label: String {
        QuickCommandCategory(rawValue: rawValue)?.label ?? rawValue
    }
}

// MARK: - 验证状态与出处

/// 验证状态
enum VerificationStatus: String, Hashable, Sendable {
    /// 未在真实设备核实（现有 83 预置 + 81 网络节点的 `verified` 全为 false）
    case unverified
    /// 已实机核实
    case verified
}

/// 资料出处
struct CommandProvenance: Hashable, Sendable {
    /// 出处文本（网络知识库的 `knowledge_source` 等）
    let source: String?
    /// 官方文档链接（当前全部为空，不编造）
    let documentationURL: String?

    init(source: String? = nil, documentationURL: String? = nil) {
        self.source = source
        self.documentationURL = documentationURL
    }

    static let unspecified = CommandProvenance()
}

// MARK: - 来源引用

/// 单条来源引用：完整保留该来源自己的身份与元数据。
///
/// 去重把「同一命令的多个来源」折叠成一条展示项时，**不得**丢弃被折叠来源的信息。
/// 本结构承载「去重后仍可追溯的十项」：原始 ID / 原始命令 / 来源类型 / 原始分类 /
/// 参数 / 安全信息 / 执行策略 / 验证与版本约束 / 厂商声明 / 来源专属属性。
struct CommandSourceReference: Hashable, Sendable {
    /// 来源类型
    let source: CommandSourceKind
    /// 原始 ID（不带统一前缀，如 `linux.posix.uptime` / UUID 字符串 / 命令名 / 节点路径）
    let originalID: String
    /// 原始命令文本（该来源自己的写法）
    let originalCommand: String
    /// 来源原始分类（可追溯；来源各自不同，**不改写**）
    let rawCategory: String?
    /// 该来源**自己**的参数（不与其它来源混合）
    let parameters: [UnifiedCommandParameter]
    /// 该来源**自己**的安全信息
    let safety: CommandSafety
    /// 该来源**显式标注**的风险等级（`nil` = 来源未标注，例如旧 Snippet 的 `riskRaw` 为空）
    ///
    /// 与 `safety.risk` 的区别（**不得混用**）：
    /// - `safety.risk` 是**保守兜底后的生效值**（未标注一律按 `.readOnly`），供安全判定使用；
    /// - 本字段保留「来源是否真的标注过」，仅供展示层决定是否出现风险徽标
    ///   （面板现状：未标注 → 无徽标；显式 `.readOnly` → 显示「只读」，二者不可合并）。
    ///
    /// **不参与任何安全判定** —— 判定一律读 `safety.risk`（兜底值），
    /// 避免把「未标注」解释成「已确认只读」。
    let declaredRisk: CommandRisk?
    /// 该来源**自己**的执行策略
    let execution: CommandExecutionPolicy
    /// 该来源**自己**的验证状态（预置 / 网络节点的 `verified`）
    let verified: Bool
    /// 该来源**自己**的版本约束（网络知识库 `software_range`，当前全空）
    let versionConstraint: String?
    /// 该来源**自己**的厂商声明（**逐来源保真**，ADR-010 / ADR-018）
    let vendorScope: VendorScope?

    // ── 来源专属属性（互斥：最多一个非 nil）──
    /// 该来源自己的预置专属属性（仅 `.systemPreset` 非 nil）
    let presetAttributes: PresetAttributes?
    /// 该来源自己的 Shell 专属属性（仅 `.shellKnowledge` 非 nil）
    let shellAttributes: ShellAttributes?
    /// 该来源自己的厂商专属属性（仅 `.vendorKnowledge` 非 nil）
    let networkAttributes: NetworkAttributes?

    /// 引用身份键：用于去重合并时判定「是否同一条引用」
    var identity: ReferenceIdentity {
        ReferenceIdentity(source: source, originalID: originalID)
    }

    /// 引用身份（来源 + 原始 ID）
    struct ReferenceIdentity: Hashable, Sendable {
        let source: CommandSourceKind
        let originalID: String
    }
}

// MARK: - 统一命令

/// 统一命令（只读展示 + 查询模型；**不含任何执行行为**）
struct UnifiedCommand: Identifiable, Hashable, Sendable {
    // ── 身份 ──
    /// 全局唯一 ID（规则见架构 §7；去重后取**主导来源**的 ID）
    let id: String
    /// 主导来源（去重优先级最高者）
    let source: CommandSourceKind
    /// 全部来源引用（**含被折叠的低优先级来源**，主导来源在首位）
    let sourceReferences: [CommandSourceReference]

    // ── 展示 ──
    /// 命令类型（投影值，非独立事实；见 `UnifiedCommandKind` 说明）
    let kind: UnifiedCommandKind
    /// 展示名
    let title: String
    /// 命令内容 / 模板（可能含 `{PARAM}` 占位符）
    let command: String
    /// 简短说明
    let summary: String?
    /// 统一分类
    let category: UnifiedCommandCategory
    /// 标签
    let tags: [String]

    // ── 适用范围 ──
    /// 适用协议 / 操作系统环境（nil = 不限）
    let platformScope: PlatformScope?
    /// 适用厂商（**描述性元数据，非过滤机制**；`isGeneric` 为显式通用标记）
    let vendorScope: VendorScope?

    // ── 语义 ──
    /// 参数定义（**只读视图**，来源语义经 Adapter 显式归一）
    let parameters: [UnifiedCommandParameter]
    /// 安全信息（**仅**风险与输出敏感度）
    let safety: CommandSafety
    /// 展示 / 插入可用性
    let availability: CommandAvailabilityPolicy
    /// 执行策略（统一层只给元数据，**不实现执行**）
    let execution: CommandExecutionPolicy
    /// 验证状态（未实机核实 = `.unverified`）
    let verification: VerificationStatus
    /// 资料出处
    let provenance: CommandProvenance
    /// 是否需要远端环境验证（Shell 知识库独有字段的落地）
    let requiresRemoteValidation: Bool

    // ── 来源专属属性（不压平）──
    /// 系统预置命令专属
    let presetAttributes: PresetAttributes?
    /// Shell 知识库专属
    let shellAttributes: ShellAttributes?
    /// 厂商知识库专属
    let networkAttributes: NetworkAttributes?

    init(id: String,
         source: CommandSourceKind,
         sourceReferences: [CommandSourceReference],
         kind: UnifiedCommandKind,
         title: String,
         command: String,
         summary: String? = nil,
         category: UnifiedCommandCategory,
         tags: [String] = [],
         platformScope: PlatformScope? = nil,
         vendorScope: VendorScope? = nil,
         parameters: [UnifiedCommandParameter] = [],
         safety: CommandSafety,
         availability: CommandAvailabilityPolicy = .insertAllowed,
         execution: CommandExecutionPolicy,
         verification: VerificationStatus = .unverified,
         provenance: CommandProvenance = .unspecified,
         requiresRemoteValidation: Bool = false,
         presetAttributes: PresetAttributes? = nil,
         shellAttributes: ShellAttributes? = nil,
         networkAttributes: NetworkAttributes? = nil) {
        self.id = id
        self.source = source
        self.sourceReferences = sourceReferences
        self.kind = kind
        self.title = title
        self.command = command
        self.summary = summary
        self.category = category
        self.tags = tags
        self.platformScope = platformScope
        self.vendorScope = vendorScope
        self.parameters = parameters
        self.safety = safety
        self.availability = availability
        self.execution = execution
        self.verification = verification
        self.provenance = provenance
        self.requiresRemoteValidation = requiresRemoteValidation
        self.presetAttributes = presetAttributes
        self.shellAttributes = shellAttributes
        self.networkAttributes = networkAttributes
    }

    // MARK: 派生读取

    /// 主导来源的原始分类（**投影自 `sourceReferences`**，非独立存储）
    var rawCategory: String? { sourceReferences.first?.rawCategory }

    /// 主导来源**显式标注**的风险（`nil` = 未标注；**仅用于展示**，安全判定读 `safety.risk`）
    var rawRisk: CommandRisk? { sourceReferences.first?.declaredRisk }

    /// 是否被多个来源共同提供（去重折叠后 `sourceReferences.count > 1`）
    var hasMultipleSources: Bool { sourceReferences.count > 1 }

    /// 参与搜索的文本（**与现有面板 `QuickCommandItem.searchableText` 同构**，
    /// 保证 Phase B 接入时搜索观感一致）
    var searchableText: String {
        [title, summary ?? "", command, category.label, tags.joined(separator: " ")]
            .joined(separator: " ")
    }
}

// MARK: - 三个类型级判定（架构 §3.4 / ADR-008）

extension UnifiedCommand {

    /// ① 可否插入终端
    var permitsInsertion: Bool { availability.permitsInsertion }

    /// ② 程序发起执行时是否必须先经用户确认。
    ///
    /// **用「或」连接** —— `execution` 取任何值都解除不了风险确认义务。
    /// 这是 ADR-008 子规则①的类型级保障：不得把「不是自动执行」
    /// 解释成「不需要风险确认」。
    var requiresUserConfirmation: Bool {
        execution.requiresUserConfirmation || safety.requiresConfirmation
    }

    /// ③ 可否**自动**执行（**必要条件**，非充分条件）。
    ///
    /// 消费者必须再与自己的来源专属门禁、自身权限门禁**取合取**（架构 §3.4 安全合取规则）。
    /// Phase A 的 `AutoExecutionGrant` 无任何实例 → 本值恒为 `false`（编译期保证）。
    var permitsAutomaticExecution: Bool {
        guard availability != .displayOnly, !safety.requiresConfirmation else { return false }
        return execution.permitsAutomaticExecution
    }
}
