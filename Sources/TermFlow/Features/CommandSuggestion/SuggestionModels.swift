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

/// 命令来源（v0.32.0：内存标注，不入 JSON/DB——由目录组装层填充，
/// 候选生成时映射为 SuggestionCandidate.source）
enum CommandOrigin: Hashable, Sendable {
    case builtin      // 内置知识库（CommandSpecRepository）
    case custom       // 用户自定义命令
    case history      // 用户历史命令（CommandCompletionStore 使用频次记录）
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
    /// 来源标注（v0.32.0：不参与 Codable——CodingKeys 不含，零 JSON 影响）
    var origin: CommandOrigin?

    var id: String { name }
    var effectiveInsertText: String { insertText ?? name }

    init(name: String, summary: String, summaryEN: String, category: CommandCategory,
         aliases: [String] = [], keywords: [String] = [], insertText: String? = nil,
         requiresRemoteValidation: Bool = false,
         subcommands: [SubcommandSpec]? = nil, options: [OptionSpec]? = nil,
         origin: CommandOrigin? = nil) {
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
        self.origin = origin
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
        origin = nil   // 内存标注：JSON 解码恒 nil，由目录组装层填充
    }
}

// MARK: - 匹配结果（候选 + 高亮区间）

// MARK: - 远程补全候选（P5）

/// 一条远程/本地扩展候选（路径/进程/SSH 主机）
/// 经 SuggestionCandidate.remote 载荷进入同一弹窗管线（高亮/填入/键选全复用）
struct RemoteCandidate: Hashable, Sendable {
    enum Kind: String, Hashable, Sendable {
        case path      // 远程目录/文件（cd / cat / ls …，只读 ls 列出）
        case process   // 远程进程（kill / pkill，ps 只读列出）
        case host      // ssh/scp 目标主机（本地 ~/.ssh/config + known_hosts，零网络）
    }
    let kind: Kind
    /// 展示名（相对当前输入：路径取 basename，目录带尾 /；进程为 “PID 命令名”）
    let displayName: String
    /// 填入文本（路径目录含尾随 /，可直接继续输入；含空格等特殊字符时已 shellquote）
    let insertText: String
    /// 弹窗说明
    let summary: String
}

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

/// 网络设备知识库候选的载荷信息（v0.32.0）
/// 与 RemoteCandidate 同构地经 SuggestionCandidate.network 进入同一弹窗管线。
/// verified / knowledgeSource 是知识条目属性（§2.5），供弹窗「未验证」标注使用。
struct NetworkSuggestionInfo: Hashable, Sendable {
    /// 完整命令路径（从根层到候选节点的拼接，如 "display version"）
    let fullCommandText: String
    /// 知识条目是否经实机核实（首批全部 false，如实展示）
    let verified: Bool
    /// 知识资料来源（与候选来源 source 严格分开，§2.5）
    let knowledgeSource: String
    /// 所属厂商
    let vendor: DeviceVendor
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
    /// P5：非 nil = 远程/本地扩展候选（spec 为合成占位，父命令可能不在知识库）
    let remote: RemoteCandidate?
    /// v0.32.0：非 nil = 网络设备知识库候选（spec 为合成占位）
    let network: NetworkSuggestionInfo?
    /// v0.32.0：候选产生来源（知识库/历史/远程/原生占位；默认知识库，§2.5）
    let source: SuggestionCandidateSource

    var id: String {
        var key = spec.name
        if let subcommand { key += " ▸ \(subcommand.name)" }
        if let option { key += " ▸ \(option.name)" }
        if let remote { key += " ▸ remote(\(remote.kind.rawValue)) \(remote.displayName)" }
        if let network { key += " ▸ network(\(network.vendor.rawValue)) \(network.fullCommandText)" }
        return key
    }

    /// UI 展示名（子命令/参数/远程/网络候选时为其自身名称）
    var displayName: String {
        remote?.displayName ?? subcommand?.name ?? option?.name ?? spec.name
    }
    /// UI 说明
    var displaySummary: String {
        remote?.summary ?? subcommand?.summary ?? option?.summary ?? spec.summary
    }
    /// 填入目标文本（远程填 insertText；子命令/参数填自身名；命令填 insertText；
    /// 网络候选由合成 spec 的 insertText 承载节点名，走末尾分支）
    var effectiveInsertText: String {
        remote?.insertText ?? subcommand?.name ?? option?.name ?? spec.effectiveInsertText
    }
    /// 弹窗分类图标（子命令/参数沿用父命令分类；远程候选按 kind）
    var displayCategory: CommandCategory { spec.category }

    /// 弹窗分类图标（远程候选按 kind 专属图标；其余沿用父命令分类图标）
    var displayIcon: String {
        if let remote {
            switch remote.kind {
            case .path: return "folder"
            case .process: return "cpu"
            case .host: return "network"
            }
        }
        return spec.category.icon
    }

    /// 弹窗分类标签（远程候选按 kind 标注，避免合成占位 spec 的「基础命令」误标）
    var displayCategoryLabel: String {
        if let remote {
            switch remote.kind {
            case .path: return "远程路径"
            case .process: return "进程"
            case .host: return "SSH 主机"
            }
        }
        return spec.category.label
    }

    init(spec: CommandSpec, matchKind: MatchKind,
         highlightRanges: [Range<Int>], matchedAlias: String? = nil,
         subcommand: SubcommandSpec? = nil, option: OptionSpec? = nil,
         remote: RemoteCandidate? = nil, network: NetworkSuggestionInfo? = nil,
         source: SuggestionCandidateSource = .knowledge) {
        self.spec = spec
        self.matchKind = matchKind
        self.highlightRanges = highlightRanges
        self.matchedAlias = matchedAlias
        self.subcommand = subcommand
        self.option = option
        self.remote = remote
        self.network = network
        self.source = source
    }

    /// 候选行尾来源徽标文案（v0.32.0 §2.5；nil = 不显示徽标）
    /// 网络知识库候选：verified=false 如实展示「知识库·未验证」（不冒充已验证）；
    /// 历史候选：展示「历史」；Shell 内置/自定义/远程候选不另加徽标
    ///（分类标签「基础命令/远程路径…」已表达，避免视觉噪声）
    var sourceBadgeLabel: String? {
        if let network {
            return network.verified ? "知识库" : "知识库·未验证"
        }
        if source == .history { return "历史" }
        return nil
    }

    /// P5：远程/本地扩展候选便捷构造
    /// - Parameters:
    ///   - token: 用户当前正在输入的 token（用于前缀高亮区间计算）
    ///   - parentCommand: 父命令名（仅用于弹窗分类图标沿父命令；不在知识库时合成占位 spec）
    static func makeRemote(_ candidate: RemoteCandidate,
                           token: String, parentCommand: String?) -> SuggestionCandidate {
        let parentSpec = CommandSpec(name: parentCommand ?? "",
                                     summary: candidate.summary,
                                     summaryEN: "", category: .basic)
        let display = candidate.displayName
        // 高亮：token（去 dirname 后的 basename 段）与 displayName 的公共前缀
        let tokenTail = token.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? token
        let common = zip(tokenTail.unicodeScalars, display.unicodeScalars).prefix { $0 == $1 }.count
        return SuggestionCandidate(spec: parentSpec,
                                   matchKind: common >= display.utf16.count && !display.isEmpty ? .exact : .prefix,
                                   highlightRanges: common > 0 ? [0..<common] : [],
                                   remote: candidate,
                                   source: .remote)
    }

    /// v0.32.0：网络知识库候选便捷构造（Phase 4 徽标渲染前的通用管线）。
    /// displayName 与插入文本均为「当前层节点名」（与 Shell 子命令候选同构）；
    /// fullCommandText（完整命令路径）仅作载荷信息，供 UI 徽标/详情展示。
    static func makeNetwork(nodeName: String,
                            fullCommandText: String,
                            summary: String,
                            token: String,
                            vendor: DeviceVendor,
                            verified: Bool,
                            knowledgeSource: String) -> SuggestionCandidate {
        let spec = CommandSpec(name: nodeName,
                               summary: summary,
                               summaryEN: "",
                               category: .network,
                               insertText: nodeName,
                               requiresRemoteValidation: false)
        let common = min(token.utf16.count, nodeName.utf16.count)
        let highlight: [Range<Int>] = common > 0 ? [0..<common] : []
        let info = NetworkSuggestionInfo(fullCommandText: fullCommandText,
                                         verified: verified,
                                         knowledgeSource: knowledgeSource,
                                         vendor: vendor)
        return SuggestionCandidate(spec: spec,
                                   matchKind: nodeName == token ? .exact : .prefix,
                                   highlightRanges: highlight,
                                   network: info,
                                   source: .knowledge)
    }
}
