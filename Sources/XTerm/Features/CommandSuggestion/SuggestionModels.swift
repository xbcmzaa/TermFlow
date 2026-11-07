import Foundation

// MARK: - 命令补全数据模型（P1 命令级 + P2 扩展占位）
//
// 设计依据：任务书 4.2 的 Completion Spec 结构与 Fig 的 spec 理念——
// 知识库纯数据驱动（JSON 资源），引擎只认结构不认具体命令；
// P2（子命令/参数补全）在同结构上扩 subcommands/options，不改加载与匹配管线。

/// 命令分类（图标随分类统一渲染，避免 73 条逐个维护图标）
enum CommandCategory: String, Codable, CaseIterable, Hashable, Sendable {
    case basic      // 基础命令
    case system     // 系统信息
    case network    // 网络命令
    case service    // 服务管理
    case devops     // 开发和容器

    var label: String {
        switch self {
        case .basic: return "基础命令"
        case .system: return "系统信息"
        case .network: return "网络命令"
        case .service: return "服务管理"
        case .devops: return "开发和容器"
        }
    }

    /// SF Symbol（弹窗类别标识用）
    var icon: String {
        switch self {
        case .basic: return "terminal"
        case .system: return "cpu"
        case .network: return "network"
        case .service: return "gearshape.2"
        case .devops: return "shippingbox"
        }
    }
}

/// 参数值类型（P2/P5 生成器用；P1 仅声明结构）
enum CompletionValueType: String, Codable, Hashable, Sendable {
    case file
    case directory
    case process
    case host
    case container
    case service
    case custom
}

/// 选项（P2 参数补全数据；P1 知识库可为空）
struct OptionSpec: Codable, Hashable, Sendable {
    let name: String          // 如 "-l" / "--all"
    let summary: String       // 中文说明
    let requiresValue: Bool
    let valueType: CompletionValueType?
}

/// 子命令（P2；如 git 的 status/checkout）
struct SubcommandSpec: Codable, Hashable, Sendable {
    let name: String
    let summary: String
    let options: [OptionSpec]?
}

/// 知识库命令条目（任务书 3.1 字段全集）
struct CommandSpec: Codable, Hashable, Identifiable, Sendable {
    let name: String
    /// 中文说明（弹窗主描述）
    let summary: String
    /// 英文说明
    let summaryEN: String
    let category: CommandCategory
    let aliases: [String]
    /// 搜索关键词（中英皆可，关键词搜索用）
    let keywords: [String]
    /// 默认插入文本；nil = 插入 name
    let insertText: String?
    /// 是否需要远程环境验证（P5：在真实服务器确认命令存在后才展示）
    let requiresRemoteValidation: Bool
    let subcommands: [SubcommandSpec]?
    let options: [OptionSpec]?

    var id: String { name }
    var effectiveInsertText: String { insertText ?? name }

    init(name: String, summary: String, summaryEN: String, category: CommandCategory,
         aliases: [String] = [], keywords: [String] = [], insertText: String? = nil,
         requiresRemoteValidation: Bool = false,
         subcommands: [SubcommandSpec]? = nil, options: [OptionSpec]? = nil) {
        self.name = name
        self.summary = summary
        self.summaryEN = summaryEN
        self.category = category
        self.aliases = aliases
        self.keywords = keywords
        self.insertText = insertText
        self.requiresRemoteValidation = requiresRemoteValidation
        self.subcommands = subcommands
        self.options = options
    }

    // MARK: Codable（summaryEN/aliases 等缺省兼容：手写 JSON 不必全字段）

    enum CodingKeys: String, CodingKey {
        case name, summary, summaryEN = "summary_en", category, aliases,
             keywords, insertText = "insert_text",
             requiresRemoteValidation = "requires_remote_validation",
             subcommands, options
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        summary = try c.decode(String.self, forKey: .summary)
        summaryEN = try c.decodeIfPresent(String.self, forKey: .summaryEN) ?? ""
        category = try c.decodeIfPresent(CommandCategory.self, forKey: .category) ?? .basic
        aliases = try c.decodeIfPresent([String].self, forKey: .aliases) ?? []
        keywords = try c.decodeIfPresent([String].self, forKey: .keywords) ?? []
        insertText = try c.decodeIfPresent(String.self, forKey: .insertText)
        requiresRemoteValidation = try c.decodeIfPresent(Bool.self, forKey: .requiresRemoteValidation) ?? false
        subcommands = try c.decodeIfPresent([SubcommandSpec].self, forKey: .subcommands)
        options = try c.decodeIfPresent([OptionSpec].self, forKey: .options)
    }
}

// MARK: - 匹配结果（候选 + 高亮区间）

/// 匹配方式（值越小排序越靠前）
enum MatchKind: Int, Comparable, Hashable, Sendable {
    case exact = 0        // 名称全等
    case prefix = 1       // 名称前缀
    case aliasPrefix = 2 // 别名前缀
    case fuzzy = 3        // 名称子序列（模糊）
    case aliasFuzzy = 4   // 别名子序列
    case keyword = 5      // 关键词包含（中文搜索）

    static func < (lhs: MatchKind, rhs: MatchKind) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// 一条候选：spec + 匹配类型 + 名称内需高亮的区间（UTF-16 偏移，UI 直接转 NSRange）
///
/// P4 扩展：同一结构承载三种候选——命令 / 子命令 / 参数。
/// 高亮区间与 displayName 基准随载荷切换（子命令命中高亮子命令名）。
struct SuggestionCandidate: Identifiable, Hashable, Sendable {
    let spec: CommandSpec
    let matchKind: MatchKind
    /// displayName 中高亮区间集合（UTF-16 偏移，闭开区间 [lower, upper)）
    let highlightRanges: [Range<Int>]
    /// 命中的别名（别名匹配时非 nil，UI 可标注）
    let matchedAlias: String?
    /// P4：非 nil = 子命令候选（spec 为其父命令）
    let subcommand: SubcommandSpec?
    /// P4：非 nil = 参数候选（spec 为其父命令）
    let option: OptionSpec?

    var id: String {
        var key = spec.name
        if let subcommand { key += " ▸ \(subcommand.name)" }
        if let option { key += " ▸ \(option.name)" }
        return key
    }

    /// UI 展示名（子命令/参数候选时为其自身名称）
    var displayName: String { subcommand?.name ?? option?.name ?? spec.name }
    /// UI 说明
    var displaySummary: String {
        subcommand?.summary ?? option?.summary ?? spec.summary
    }
    /// 填入目标文本（子命令/参数填自身名；命令填 insertText）
    var effectiveInsertText: String {
        subcommand?.name ?? option?.name ?? spec.effectiveInsertText
    }
    /// 弹窗分类图标（子命令/参数沿用父命令分类）
    var displayCategory: CommandCategory { spec.category }

    init(spec: CommandSpec, matchKind: MatchKind,
         highlightRanges: [Range<Int>], matchedAlias: String? = nil,
         subcommand: SubcommandSpec? = nil, option: OptionSpec? = nil) {
        self.spec = spec
        self.matchKind = matchKind
        self.highlightRanges = highlightRanges
        self.matchedAlias = matchedAlias
        self.subcommand = subcommand
        self.option = option
    }
}
