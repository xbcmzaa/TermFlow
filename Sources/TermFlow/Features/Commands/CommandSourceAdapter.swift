import Foundation

// MARK: - 统一命令中心 · 来源适配层协议与查询契约（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §4.1 / §4.3 / §7。
//
// 本文件只定义**契约**：来源标识、Adapter 协议、查询条件、查询服务协议。
// **不含任何执行行为** —— 统一层不实现执行，也不改变任何既有执行路径。

// MARK: - 来源标识

/// 命令来源类型（四类既有数据；不新增来源）
enum CommandSourceKind: String, CaseIterable, Hashable, Sendable {
    /// 用户自定义命令（`Snippet` / `SnippetStore`，SQLite `snippet` 表）
    case userSnippet
    /// 系统预置命令（`PresetCommand` / `PresetCommandLibrary`，代码内置）
    case systemPreset
    /// 网络设备知识库（`NetworkCommandNode`，四厂商独立 JSON）
    case vendorKnowledge
    /// Shell 命令知识库（`CommandSpec`，5 个 JSON）
    case shellKnowledge

    /// 去重优先级：**值越小越优先**。
    ///
    /// 用户自定义 > 系统预置 > 厂商知识库 > Shell 知识库（架构 §4.7）。
    var dedupPriority: Int {
        switch self {
        case .userSnippet: return 0
        case .systemPreset: return 1
        case .vendorKnowledge: return 2
        case .shellKnowledge: return 3
        }
    }

    var label: String {
        switch self {
        case .userSnippet: return "自定义"
        case .systemPreset: return "内置"
        case .vendorKnowledge: return "厂商知识库"
        case .shellKnowledge: return "命令知识库"
        }
    }
}

// MARK: - 命令 ID 规则（架构 §7）

/// 命令 ID 的唯一构造入口。
///
/// **现有两个前缀一字不改**（`preset:` / `snippet:`）——
/// 改前缀会让用户的收藏与最近使用**全部失效**（`QuickCommandStateStore` 存的是完整 ID 字符串）。
enum CommandID {

    static let snippetPrefix = "snippet:"
    static let presetPrefix = "preset:"
    static let shellKnowledgePrefix = "knowledge:shell:"
    static let vendorKnowledgePrefix = "knowledge:vendor:"

    static func snippet(_ id: UUID) -> String {
        snippetPrefix + id.uuidString
    }

    static func preset(_ businessID: String) -> String {
        presetPrefix + businessID
    }

    static func shellKnowledge(_ name: String) -> String {
        shellKnowledgePrefix + name
    }

    static func vendorKnowledge(vendor: DeviceVendor, path: String) -> String {
        "\(vendorKnowledgePrefix)\(vendor.rawValue):\(path)"
    }

    /// 从统一 ID 反查来源（nil = 不是四类来源中的任何一个）
    ///
    /// 用于 `byID` 的可追溯性与 Phase B 的面板跳转；**不改动任何既有 ID**。
    static func sourceKind(of id: String) -> CommandSourceKind? {
        if id.hasPrefix(snippetPrefix) { return .userSnippet }
        if id.hasPrefix(presetPrefix) { return .systemPreset }
        if id.hasPrefix(shellKnowledgePrefix) { return .shellKnowledge }
        if id.hasPrefix(vendorKnowledgePrefix) { return .vendorKnowledge }
        return nil
    }

    /// 去掉统一前缀后的本地 ID（无法识别前缀时原样返回）
    static func localID(of id: String) -> String {
        for prefix in [snippetPrefix, presetPrefix, shellKnowledgePrefix] where id.hasPrefix(prefix) {
            return String(id.dropFirst(prefix.count))
        }
        if id.hasPrefix(vendorKnowledgePrefix) {
            // knowledge:vendor:<vendor>:<path> → <path>
            let rest = String(id.dropFirst(vendorKnowledgePrefix.count))
            guard let separator = rest.firstIndex(of: ":") else { return rest }
            return String(rest[rest.index(after: separator)...])
        }
        return id
    }
}

// MARK: - Adapter 协议

/// 来源适配器：把某个来源的原始条目映射为统一模型。
///
/// 两条约束（Phase A 红线）：
/// 1. **只做字段映射，不做规则复制** —— 上下文过滤一律委托来源既有实现
///    （`Snippet.isVisible(in:)` / `PresetCommandLibrary.visible(in:isEnabled:)` /
///    `NetworkCommandNode.isVisible(in:)`）；
/// 2. **不得产出 `.autoExecuteAllowed`** —— 执行策略一律经
///    `CommandExecutionPolicy.derived(from:)` 派生（由 `Scripts/guard-auto-execution-grant.sh` 守卫）。
///
/// 实现均为**纯值类型**：数据由调用方以值快照传入（主线程读取 Store，Adapter 不再触碰 Store），
/// 因此天然 `Sendable`，可安全用于后台索引构建。
protocol CommandSourceAdapter: Sendable {
    /// 来源类型
    var kind: CommandSourceKind { get }
    /// 读取条目（可按上下文过滤）
    func entries(context: CommandCenterContext) -> [UnifiedCommand]

    // MARK: 目录条目（B4）

    /// 目录条目（**不做会话上下文过滤**）
    ///
    /// B4 新增，用途只有一个：**命令中心的「全量命令目录」**——
    /// 让用户在没有绑定任何会话的情况下浏览四类来源的全部命令。
    ///
    /// 与 `entries(context:)` 的关系（**语义边界，不可混淆**）：
    /// - `entries(context:)` = **会话上下文过滤**（面板 / 快捷栏 / 补全 / 快捷命令栏全用它，语义一字未改）；
    /// - `catalogEntries()` = **同一份字段映射**，只**跳过过滤**。
    ///
    /// 三条约束：
    /// 1. 只允许**跳过过滤**，**不得**改写字段映射 —— 目录条目与上下文条目必须字段级一致，
    ///    否则「在目录里看到的详情」与「在面板里看到的详情」会说法不一；
    /// 2. 不得产出 `.autoExecuteAllowed`（同既有约束，仍由守卫脚本把关）；
    /// 3. 「这条命令能否用于当前会话」仍由 `entries(context:)` 判定 ——
    ///    **不得**因为目录里能看见就允许直接使用（任务书 §6.4 各协议独立性）。
    func catalogEntries() -> [UnifiedCommand]
}

// MARK: - 查询条件

/// 查询条件
struct CommandQuery: Sendable {
    /// 关键词（空 = 不按关键词过滤）
    var keyword: String = ""
    /// 统一分类过滤（空 = 不过滤；`.favorites` / `.recent` 视为对应开关）
    var categories: Set<UnifiedCommandCategory> = []
    /// 标签过滤（交集非空即命中；空 = 不过滤）
    var tags: Set<String> = []
    /// 目标环境过滤（nil = 不过滤；**仅作用于 `platformScope`**，不改任何来源的既有过滤）
    var platform: TargetEnvironment?
    /// 厂商。
    ///
    /// **不参与过滤**（ADR-016：统一层不做统一厂商过滤）。
    /// 仅用于排序时的厂商相关性，以及展示层的上下文提示。
    var vendor: DeviceVendor?
    /// 来源过滤（空 = 全部来源）
    var sourceKinds: Set<CommandSourceKind> = []
    /// 仅收藏
    var favoritesOnly: Bool = false
    /// 仅最近使用
    var recentOnly: Bool = false
    /// 是否对结果做**跨来源去重**（ADR-010 / ADR-019）
    ///
    /// - `true`（默认）：同一条命令的多个来源折叠为**一条**（Phase A 行为，既有调用方零改动）
    /// - `false`：各来源**各自作为独立结果出现**（面板保留「自定义命令与其源预置各占一条」）
    ///
    /// **只影响结果投影**：不改变索引内容、来源引用、命令 ID、收藏 / 最近使用状态，
    /// 也不改变去重键与来源优先级（ADR-019 边界 3 / 5 / 6）。
    var deduplicatesResults: Bool = true
    /// 是否**保持来源插入序**（不排序）
    ///
    /// - `false`（默认）：按「收藏 → 最近 → 匹配质量 → 来源优先级 → 标题长度 → 标题 → ID」排序
    /// - `true`：跳过排序，按索引内的来源插入序（自定义在前、预置在后）返回
    ///
    /// **为面板而设**（D2：默认列表顺序沿用现状）。只影响投影顺序，不改变结果集合。
    /// 排序会因收藏 / 最近命中而重排，直译会让面板列表顺序发生变化 —— 属用户可见回归。
    var preservesSourceOrder: Bool = false
    /// 结果上限（nil = 不限）
    var limit: Int?

    init(keyword: String = "",
         categories: Set<UnifiedCommandCategory> = [],
         tags: Set<String> = [],
         platform: TargetEnvironment? = nil,
         vendor: DeviceVendor? = nil,
         sourceKinds: Set<CommandSourceKind> = [],
         favoritesOnly: Bool = false,
         recentOnly: Bool = false,
         limit: Int? = nil,
         deduplicatesResults: Bool = true,
         preservesSourceOrder: Bool = false) {
        self.deduplicatesResults = deduplicatesResults
        self.preservesSourceOrder = preservesSourceOrder
        self.keyword = keyword
        self.categories = categories
        self.tags = tags
        self.platform = platform
        self.vendor = vendor
        self.sourceKinds = sourceKinds
        self.favoritesOnly = favoritesOnly
        self.recentOnly = recentOnly
        self.limit = limit
    }
}

// MARK: - 查询服务协议

/// 查询服务。
///
/// **只接受 `CommandCenterContext`** —— 不引入第二套长期维护的上下文（ADR-014）。
/// 若查询层需要更轻量的参数（如「面板全量浏览」），用 `CommandCenterContext` 的默认值构造。
protocol CommandQueryService: Sendable {
    /// 按条件查询（返回已去重、已排序的结果）
    func query(_ query: CommandQuery, context: CommandCenterContext) -> [UnifiedCommand]
    /// 按统一 ID 精确查找（未去重前的单条；找不到返回 nil）
    func byID(_ id: String, context: CommandCenterContext) -> UnifiedCommand?
}
