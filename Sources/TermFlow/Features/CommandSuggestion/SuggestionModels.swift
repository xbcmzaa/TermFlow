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

/// 参数值类型（P2/P5 生成器用；P1 仅声明结构；TF-COMPLETION-02 扩充）
enum CompletionValueType: String, Codable, Hashable, Sendable {
    case file
    case directory
    case process
    case host
    case container
    case service
    case custom
    // TF-COMPLETION-02：选项/位置参数值类型
    case number
    case boolean
    case username
    case port
    case branch
    case enumeration
    case image
    case remote        // 远端主机名（known_hosts / ssh config）

    /// 未知值降级为 custom：知识库新增类型不得让旧客户端解码失败
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = CompletionValueType(rawValue: raw) ?? .custom
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }

    /// 展示用类型名
    var label: String {
        switch self {
        case .file: return "文件"
        case .directory: return "目录"
        case .process: return "进程"
        case .host: return "主机"
        case .container: return "容器"
        case .service: return "服务"
        case .custom: return "候选值"
        case .number: return "数字"
        case .boolean: return "布尔值"
        case .username: return "用户名"
        case .port: return "端口"
        case .branch: return "Git 分支"
        case .enumeration: return "枚举值"
        case .image: return "镜像"
        case .remote: return "远程主机"
        }
    }

    /// 是否由远程只读查询提供
    var isRemoteDynamic: Bool {
        switch self {
        case .file, .directory, .process, .host, .container, .service,
             .username, .branch, .image, .remote:
            return true
        case .custom, .number, .boolean, .port, .enumeration:
            return false
        }
    }
}

/// 选项枚举值（如 curl -X GET / --color=auto）
struct OptionValueSpec: Codable, Hashable, Sendable {
    let value: String
    let summary: String

    init(value: String, summary: String) {
        self.value = value
        self.summary = summary
    }
}

/// 选项（P2 参数补全数据；P1 知识库可为空）
///
/// TF-COMPLETION-02：新增可组合/可重复/互斥/依赖/枚举值/示例/来源字段，
/// 全部带缺省值，旧 JSON 无需改写即可解码。
struct OptionSpec: Codable, Hashable, Sendable {
    let name: String          // 如 "-l" / "--all"
    let summary: String       // 中文说明
    let requiresValue: Bool
    let valueType: CompletionValueType?
    /// 短选项是否允许出现在组合中（nil = 短选项默认 true，长选项默认 false）
    let combinable: Bool?
    /// 是否允许重复出现（nil = 不允许；如 curl -H 可重复需显式声明）
    let repeatable: Bool?
    /// 互斥选项（出现其中任意一个时不再提示本选项）
    let mutuallyExclusive: [String]?
    /// 依赖选项（仅当这些选项都已出现时才提示本选项）
    let requiresOptions: [String]?
    /// 枚举候选值（valueType == .enumeration / .boolean 时使用）
    let values: [OptionValueSpec]?
    /// 典型示例（弹窗说明/文档用）
    let examples: [String]?
    /// 知识来源标注（可选；不参与候选来源 source）
    let source: String?

    /// 短选项组合判定
    var isCombinable: Bool {
        if let combinable { return combinable }
        return name.hasPrefix("-") && !name.hasPrefix("--")
    }

    var isRepeatable: Bool { repeatable ?? false }

    /// 复制并替换说明（候选展示用，例如附带组合示例）
    func withSummary(_ newSummary: String) -> OptionSpec {
        OptionSpec(name: name, summary: newSummary, requiresValue: requiresValue,
                   valueType: valueType, combinable: combinable, repeatable: repeatable,
                   mutuallyExclusive: mutuallyExclusive, requiresOptions: requiresOptions,
                   values: values, examples: examples, source: source)
    }

    /// 短选项字符（"-n" → "n"；长选项/非法 → nil）
    var shortFlag: Character? {
        guard name.hasPrefix("-"), !name.hasPrefix("--"), name.count == 2 else { return nil }
        return name.last
    }

    var isLongOption: Bool { name.hasPrefix("--") }

    enum CodingKeys: String, CodingKey {
        case name, summary, requiresValue, valueType, combinable, repeatable
        case mutuallyExclusive, requiresOptions, values, examples, source
    }

    /// 任务书字段名 `takesValue`（与 requiresValue 同义，仅解码兼容）
    private enum LegacyKeys: String, CodingKey { case takesValue }

    init(name: String, summary: String, requiresValue: Bool,
         valueType: CompletionValueType? = nil,
         combinable: Bool? = nil, repeatable: Bool? = nil,
         mutuallyExclusive: [String]? = nil, requiresOptions: [String]? = nil,
         values: [OptionValueSpec]? = nil, examples: [String]? = nil,
         source: String? = nil) {
        self.name = name
        self.summary = summary
        self.requiresValue = requiresValue
        self.valueType = valueType
        self.combinable = combinable
        self.repeatable = repeatable
        self.mutuallyExclusive = mutuallyExclusive
        self.requiresOptions = requiresOptions
        self.values = values
        self.examples = examples
        self.source = source
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        summary = try c.decodeIfPresent(String.self, forKey: .summary) ?? ""
        let requires = try c.decodeIfPresent(Bool.self, forKey: .requiresValue)
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        let takes = try legacy.decodeIfPresent(Bool.self, forKey: .takesValue)
        requiresValue = requires ?? takes ?? false
        valueType = try c.decodeIfPresent(CompletionValueType.self, forKey: .valueType)
        combinable = try c.decodeIfPresent(Bool.self, forKey: .combinable)
        repeatable = try c.decodeIfPresent(Bool.self, forKey: .repeatable)
        mutuallyExclusive = try c.decodeIfPresent([String].self, forKey: .mutuallyExclusive)
        requiresOptions = try c.decodeIfPresent([String].self, forKey: .requiresOptions)
        values = try c.decodeIfPresent([OptionValueSpec].self, forKey: .values)
        examples = try c.decodeIfPresent([String].self, forKey: .examples)
        source = try c.decodeIfPresent(String.self, forKey: .source)
    }
}

/// 位置参数（TF-COMPLETION-02：命令/子命令的第 N 个非选项参数）
struct PositionalArgumentSpec: Codable, Hashable, Sendable {
    let name: String
    let summary: String
    let valueType: CompletionValueType
    /// 是否可重复接收（如 cp 的多个源文件）
    let repeatable: Bool?
    /// 枚举候选值
    let values: [OptionValueSpec]?

    init(name: String, summary: String, valueType: CompletionValueType,
         repeatable: Bool? = nil, values: [OptionValueSpec]? = nil) {
        self.name = name
        self.summary = summary
        self.valueType = valueType
        self.repeatable = repeatable
        self.values = values
    }

    var isRepeatable: Bool { repeatable ?? false }
}

/// 子命令（P2；如 git 的 status/checkout）
struct SubcommandSpec: Codable, Hashable, Sendable {
    let name: String
    let summary: String
    let options: [OptionSpec]?
    /// TF-COMPLETION-02：该子命令的位置参数（systemctl restart <service>）
    let arguments: [PositionalArgumentSpec]?

    init(name: String, summary: String, options: [OptionSpec]? = nil,
         arguments: [PositionalArgumentSpec]? = nil) {
        self.name = name
        self.summary = summary
        self.options = options
        self.arguments = arguments
    }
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

/// 一条远程/本地扩展候选（路径/进程/SSH 主机/服务/容器/镜像/分支/用户）
/// 经 SuggestionCandidate.remote 载荷进入同一弹窗管线（高亮/填入/键选全复用）
struct RemoteCandidate: Hashable, Sendable {
    enum Kind: String, Hashable, Sendable {
        case path      // 远程目录/文件（cd / cat / ls …，只读 ls 列出）
        case process   // 远程进程（kill / pkill，ps 只读列出）
        case host      // ssh/scp 目标主机（本地 ~/.ssh/config + known_hosts，零网络）
        // TF-COMPLETION-02：位置/选项值的动态候选
        case service   // systemd / service 服务名
        case container // docker/podman 容器名或 ID
        case image     // docker/podman 镜像
        case branch    // git 分支
        case user      // 用户名
        case port      // 常见端口（本地静态）
        case command   // Shell 原生命令名（compgen / zsh commands）
    }
    let kind: Kind
    /// 展示名（相对当前输入：路径取 basename，目录带尾 /；进程为 “PID 命令名”）
    let displayName: String
    /// 填入文本（路径目录含尾随 /，可直接继续输入；含空格等特殊字符时已 shellquote）
    let insertText: String
    /// 弹窗说明
    let summary: String
}

/// 参数值候选载荷（TF-COMPLETION-02）
/// 与 remote 载荷分离：值候选可能来自本地枚举/静态端口，也可能来自远程动态查询。
struct ArgumentValueSuggestion: Hashable, Sendable {
    /// 候选值（展示基准）
    let value: String
    /// 中文说明
    let summary: String
    /// 值类型（决定图标/来源展示）
    let valueType: CompletionValueType
    /// 所属选项（nil = 位置参数）
    let optionName: String?
    /// 来源标注（TermFlow 知识库 / Shell 原生 / 远程动态）
    let sourceLabel: String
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
    /// TF-COMPLETION-02：非 nil = 选项/位置参数值候选
    let argumentValue: ArgumentValueSuggestion?
    /// TF-COMPLETION-02：覆盖插入文本（短选项组合 -n + -t → -nt）
    let insertTextOverride: String?
    /// v0.32.0：候选产生来源（知识库/历史/远程/原生；默认知识库，§2.5）
    let source: SuggestionCandidateSource

    var id: String {
        var key = spec.name
        if let subcommand { key += " ▸ \(subcommand.name)" }
        if let option { key += " ▸ \(option.name)" }
        if let remote { key += " ▸ remote(\(remote.kind.rawValue)) \(remote.displayName)" }
        if let network { key += " ▸ network(\(network.vendor.rawValue)) \(network.fullCommandText)" }
        if let argumentValue {
            key += " ▸ value(\(argumentValue.optionName ?? "-")) \(argumentValue.value)"
        }
        if let insertTextOverride { key += " ▸ insert(\(insertTextOverride))" }
        return key
    }

    /// UI 展示名（值候选 → 值；子命令/参数/远程/网络候选时为其自身名称）
    var displayName: String {
        argumentValue?.value ?? remote?.displayName ?? subcommand?.name
            ?? option?.name ?? spec.name
    }
    /// UI 说明
    var displaySummary: String {
        argumentValue?.summary ?? remote?.summary ?? subcommand?.summary
            ?? option?.summary ?? spec.summary
    }
    /// 填入目标文本（覆盖文本优先；值候选 → 值；远程填 insertText；子命令/参数填自身名）
    var effectiveInsertText: String {
        insertTextOverride ?? argumentValue?.value ?? remote?.insertText
            ?? subcommand?.name ?? option?.name ?? spec.effectiveInsertText
    }
    /// 弹窗分类图标（子命令/参数沿用父命令分类；远程候选按 kind）
    var displayCategory: CommandCategory { spec.category }

    /// 弹窗分类图标（值候选按值类型；远程候选按 kind；其余沿用父命令分类图标）
    var displayIcon: String {
        if let argumentValue {
            switch argumentValue.valueType {
            case .file, .image: return "doc"
            case .directory: return "folder"
            case .process: return "cpu"
            case .host, .remote: return "network"
            case .container: return "shippingbox"
            case .service: return "gearshape.2"
            case .username: return "person"
            case .port: return "number"
            case .branch: return "arrow.triangle.branch"
            case .number: return "number"
            case .boolean: return "switch.2"
            case .enumeration, .custom: return "list.bullet"
            }
        }
        if let remote {
            switch remote.kind {
            case .path: return "folder"
            case .process: return "cpu"
            case .host: return "network"
            case .service: return "gearshape.2"
            case .container: return "shippingbox"
            case .image: return "square.stack.3d.up"
            case .branch: return "arrow.triangle.branch"
            case .user: return "person"
            case .port: return "number"
            case .command: return "terminal"
            }
        }
        if source == .native { return "terminal" }
        return spec.category.icon
    }

    /// 弹窗分类标签（区分命令/子命令/短选项/长选项/参数值/远程动态）
    var displayCategoryLabel: String {
        if let argumentValue {
            return argumentValue.optionName == nil ? "参数值" : "选项值"
        }
        if let remote {
            switch remote.kind {
            case .path: return "远程路径"
            case .process: return "进程"
            case .host: return "SSH 主机"
            case .service: return "服务"
            case .container: return "容器"
            case .image: return "镜像"
            case .branch: return "Git 分支"
            case .user: return "用户"
            case .port: return "端口"
            case .command: return "Shell 原生"
            }
        }
        if source == .native { return "Shell 原生" }
        if option != nil {
            return option?.isLongOption == true ? "长选项" : "短选项"
        }
        if subcommand != nil { return "子命令" }
        return spec.category.label
    }

    init(spec: CommandSpec, matchKind: MatchKind,
         highlightRanges: [Range<Int>], matchedAlias: String? = nil,
         subcommand: SubcommandSpec? = nil, option: OptionSpec? = nil,
         remote: RemoteCandidate? = nil, network: NetworkSuggestionInfo? = nil,
         argumentValue: ArgumentValueSuggestion? = nil,
         insertTextOverride: String? = nil,
         source: SuggestionCandidateSource = .knowledge) {
        self.spec = spec
        self.matchKind = matchKind
        self.highlightRanges = highlightRanges
        self.matchedAlias = matchedAlias
        self.subcommand = subcommand
        self.option = option
        self.remote = remote
        self.network = network
        self.argumentValue = argumentValue
        self.insertTextOverride = insertTextOverride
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
                           token: String, parentCommand: String?,
                           source: SuggestionCandidateSource = .remote) -> SuggestionCandidate {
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
                                   source: source)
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
