import Foundation

// MARK: - 快捷命令面板展示模型 / 适配层（v0.36.0）
//
// 面板 UI 只依赖这里的 QuickCommandItem，不直接依赖 SnippetStore / snippet 表 / 补全知识库。
// 来源适配有两个入口（B1-C 后）：
//   - 已连接上下文：`items(from:)`（统一查询结果 → 面板条目，唯一映射点）
//   - 上下文不可用：`makeSnippetItems(snippets:context:)`（回退通路，只出自定义命令）
// 本适配层不修改任何既有模型、不迁移任何数据。

/// 命令来源（对应任务书 §9.3 的来源标识预留，不新增无关字段）
enum QuickCommandSource: String, Sendable {
    case system      // 系统内置预置命令（PresetCommand）
    case custom      // 用户自定义命令（Snippet）
    case vendor      // 厂商知识库（网络设备，B2 起接入面板）
    case shellKnowledge  // Shell 命令知识库（CommandSpec；B3-B 起搜索态并入面板）

    var label: String {
        switch self {
        case .system: return "内置"
        case .custom: return "自定义"
        case .vendor: return "厂商知识库"
        case .shellKnowledge: return "命令知识库"
        }
    }
}

/// 面板列表项：值类型快照，与任何 Store / 表解耦
struct QuickCommandItem: Identifiable, Hashable, Sendable {
    /// 稳定 ID：preset:<业务ID> / snippet:<UUID>
    let id: String
    let name: String
    /// 简短描述（PresetCommand.description / Snippet.note）
    let detail: String
    /// 命令内容预览（未渲染参数时含 {PARAM} 占位符）
    let content: String
    let category: QuickCommandCategory
    let tags: [String]
    let source: QuickCommandSource
    /// 适用平台 / 环境标签（如 linux.posix、cisco.ios）
    let platformLabel: String?
    let vendorLabel: String?
    /// CLI 模式要求（仅网络知识库条目有值；`nil` = 该来源无模式维度）
    ///
    /// B3-D：面板行必须显示它 —— 四厂商共 30 条命令文本与预置重名，
    /// 只靠厂商无法解释「为什么这条在用户视图可见、那条不可见」。
    var modeLabel: String? = nil
    let riskLabel: String?
    let isSensitive: Bool
    let requiresParameters: Bool
    /// 内置命令的 verified；自定义命令视为 true（无"待验证"语义）
    let verified: Bool

    var sourceLabel: String { source.label }

    var searchableText: String {
        [name, detail, content, category.label, tags.joined(separator: " ")]
            .joined(separator: " ")
    }

    /// 从 ID 反查 PresetCommand 的稳定业务 ID（nil = 非预置项）
    var presetID: String? {
        guard id.hasPrefix("preset:") else { return nil }
        return String(id.dropFirst("preset:".count))
    }

    /// 从 ID 反查 Snippet UUID 字符串（nil = 非自定义项）
    var snippetID: String? {
        guard id.hasPrefix("snippet:") else { return nil }
        return String(id.dropFirst("snippet:".count))
    }

    /// 是否为厂商知识库条目（B2）。**只看 ID 前缀**，与 `CommandID` 同一来源，不看文本内容。
    var isVendorKnowledge: Bool {
        id.hasPrefix(CommandID.vendorKnowledgePrefix)
    }

    /// 厂商知识库条目的命令路径（如 `show ip interface brief`；nil = 非厂商知识库项）
    var vendorKnowledgePath: String? {
        guard isVendorKnowledge else { return nil }
        return CommandID.localID(of: id)
    }

    /// 是否为 Shell 知识库条目（B3-B）。同样**只看 ID 前缀**，不看文本内容。
    var isShellKnowledge: Bool {
        id.hasPrefix(CommandID.shellKnowledgePrefix)
    }

    /// 是否为知识库条目（厂商 / Shell 任一）。
    ///
    /// 两类知识库在面板里共享**同一条**「只插入、可看详情、不直接执行」的待遇，
    /// 但来源标签与详情内容仍然分开（不得合并展示）。
    var isKnowledgeEntry: Bool { isVendorKnowledge || isShellKnowledge }
}

enum QuickCommandCatalog {

    /// **回退通路（B1-C 保留）**：只从自定义命令组装面板列表。
    ///
    /// 使用场景仅限「上下文不可用」：
    /// - `context == nil`（RDP / 文件页 / 无打开标签）→ **不做任何上下文过滤**；
    /// - `context != nil` 但**未连接** → 只做 `Snippet.isVisible(in:)` 的既有三道门。
    ///
    /// 已连接上下文一律走统一查询（`QuickCommandPanelModel.items`），
    /// 预置命令的组装权已完全移交 `PresetCommandAdapter`（B1-C 清理）。
    ///
    /// - Parameter snippets: 已经过滤 `showInQuickBar` 的自定义命令（由调用方负责）
    static func makeSnippetItems(snippets: [Snippet],
                                 context: CommandCenterContext?) -> [QuickCommandItem] {
        var items: [QuickCommandItem] = []

        for snippet in snippets {
            if let context, !snippet.isVisible(in: context) { continue }
            let platforms = snippet.appliesToEnvironments.map(\.rawValue).sorted()
            items.append(QuickCommandItem(
                id: "snippet:\(snippet.id.uuidString)",
                name: snippet.name,
                detail: snippet.note,
                content: snippet.content,
                category: QuickCommandCategory.map(category: snippet.category, tags: []) ?? .custom,
                tags: [],
                source: .custom,
                platformLabel: platforms.isEmpty ? nil : platforms.joined(separator: "/"),
                vendorLabel: snippet.appliesToVendors.first?.rawValue,
                // B3-F：非法风险标注显示为「标注无效」，不静默等同于「未标注」
                riskLabel: snippet.riskAssessment.isInvalid ? "标注无效" : snippet.risk?.label,
                isSensitive: snippet.outputSensitivity == .sensitive,
                requiresParameters: false,
                verified: true
            ))
        }

        return items
    }

    /// 分类 + 搜索的单一过滤入口（面板 UI 与测试共用，逻辑不散落在视图里）
    static func filter(items: [QuickCommandItem],
                       category: QuickCommandCategory,
                       searchText: String,
                       favoriteIDs: Set<String>,
                       recentIDs: [String]) -> [QuickCommandItem] {
        var result: [QuickCommandItem]
        switch category {
        case .all:
            result = items
        case .recent:
            result = recentIDs.compactMap { id in items.first { $0.id == id } }
        case .favorites:
            result = items.filter { favoriteIDs.contains($0.id) }
        case .custom:
            result = items.filter { $0.source == .custom }
        default:
            result = items.filter { $0.category == category }
        }

        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !keyword.isEmpty {
            result = result.filter { $0.searchableText.localizedStandardContains(keyword) }
        }
        return result
    }
}

// MARK: - 统一命令 → 面板条目（Phase B / B1-A）
//
// 本扩展是「统一层 → 面板展示模型」的**唯一转换点**（B1-B 起由面板实际使用）。
// 旧的双来源组装实现已在 B1-C 删除；其**逐行冻结副本**保留在测试目标
// （`Tests/TermFlowTests/LegacyPanelReference.swift`），仅作为等价性比对的独立参照。
//
// 三条展示规则直接来自 D3（保持面板现有语义），每一条都对应一个真实回归风险：
//
// ┌ 规则 ────────────────────────────────────────────────────────────────────────┐
// │ ① 分类：用**面板自己的**映射表，不直接用 `UnifiedCommand.category`。          │
// │    统一层 G8 把「运维 / 部署 / 监控 / 网络」细分到了具体分类；直译会让所有     │
// │    自定义命令（默认分类「运维」）从「自定义」跳到「系统信息」。               │
// │ ② 风险徽标：读 `rawRisk`（来源是否**显式标注**），不读 `safety.risk`。        │
// │    后者对未标注一律兜底 `.readOnly`；直译会让所有未标注的自定义命令出现      │
// │    「只读」徽标（「复制为自定义命令」会把预置的只读风险写进新命令，            │
// │    因此「显式只读」在真实数据里确实存在，不能与「未标注」合并）。             │
// │ ③ 验证状态：自定义命令恒 `true`，其余用 `verification`。                      │
// │    统一层对 Snippet 恒 `.unverified`（来源无该字段），直译会让全部自定义      │
// │    命令出现「待验证」——这与用户认知冲突（面板注释：自定义命令无待验证语义）。 │
// └──────────────────────────────────────────────────────────────────────────────┘
//
// 本层**不排序、不去重、不过滤**：输入顺序即输出顺序，条目数量由查询层决定。
// 排序（D2：保持现状插入序）由 `preservesSourceOrder` 在查询层实现，不在此处。

extension QuickCommandCatalog {

    /// 把统一查询结果映射为面板条目。
    ///
    /// - Parameter commands: 查询层已经过滤 / 去重后的结果（顺序保持原样）
    /// - Returns: 与输入等长、同序的面板条目
    ///
    /// 字段对应关系（逐字段见 `makeItem(from:)`）与旧面板组装**逐字段等价**，
    /// 由 `QuickCommandCatalogUnifiedTests` / `QuickCommandPanelQueryTests` 用
    /// 「同一份数据两条路径产出相同 `QuickCommandItem`」对冻结基线 `LegacyPanelReference` 锁定。
    static func items(from commands: [UnifiedCommand]) -> [QuickCommandItem] {
        commands.map { makeItem(from: $0) }
    }

    // MARK: 单条映射

    private static func makeItem(from command: UnifiedCommand) -> QuickCommandItem {
        // B3-F：判定「声明了风险但值非法」。判据是**组合**而非新字段：
        // `declaredRisk == nil`（来源没声明过任何合法等级）+ `safety.risk == .high`
        // （Adapter 只对「非法声明」兜底成 high，未标注/合法值都不会是 high）。
        // 不新增存储字段 —— 非法值本身仍原样留在 `Snippet.riskRaw` 里。
        let declaredRiskInvalid = isDeclaredRiskInvalid(command)
        return QuickCommandItem(
            // ID 直接沿用统一 ID：`snippet:<UUID>` / `preset:<ID>` 前缀一字未改，
            // 收藏与最近使用（存的是完整 ID 字符串）因此不会失效。
            id: command.id,
            name: command.title,
            // 来源侧空说明在 Adapter 里已归一为 nil，这里补回面板的 ""（`note` / `description` 原始形态）
            detail: command.summary ?? "",
            content: command.command,
            category: panelCategory(for: command),
            tags: command.tags,
            source: panelSource(for: command.source),
            platformLabel: platformLabel(from: command.platformScope),
            vendorLabel: vendorLabel(for: command.source,
                                     vendors: command.vendorScope?.declaredVendors ?? []),
            // B3-D：网络知识库条目的模式要求（模式无关 / 用户视图 / 系统视图 …）
            modeLabel: modeLabel(for: command.networkAttributes),
            // 未标注 → nil（无徽标）；显式标注 → 该等级文案（含显式 `.readOnly` → 「只读」）
            // B3-F：来源声明了但读不懂 → 「标注无效」（不冒充未标注，也不冒充某个等级）
            riskLabel: declaredRiskInvalid ? "标注无效" : command.rawRisk?.label,
            isSensitive: command.safety.outputSensitivity == .sensitive,
            // 预置：`parameters` 非空 ⇔ `PresetCommand.requiresParameters`
            // 自定义：Adapter 恒给空数组 ⇔ 面板恒 false（严格一致）
            requiresParameters: !command.parameters.isEmpty,
            verified: panelVerified(for: command)
        )
    }

    /// 主导来源是否「声明了风险但值非法」（B3-F；非法值在 Adapter 层已按 `.high` 兜底）
    private static func isDeclaredRiskInvalid(_ command: UnifiedCommand) -> Bool {
        command.source == .userSnippet && command.sourceReferences.first?.declaredRisk == nil
            && command.safety.risk == .high
    }

    // MARK: 规则 ① 分类

    /// 面板分类：**委托面板自己的映射表**（与 `makeSnippetItems` 同一条表达式，规则零复制）。
    ///
    /// 不使用 `command.category`：统一层的 G8 细分是给统一层消费者用的，
    /// 面板侧沿用现状，避免自定义命令离开「自定义」分类。
    /// （若未来决定采纳 G8 细分，只需改这一处 + 一次快照核对。）
    static func panelCategory(for command: UnifiedCommand) -> QuickCommandCategory {
        if let mapped = QuickCommandCategory.map(category: command.rawCategory ?? "",
                                                 tags: command.tags) {
            return mapped
        }
        // 兜底与 `makeSnippetItems` 一致：自定义 → .custom，预置 → .systemInfo。
        // B2 已核实：网络知识库 `rawCategory` 恒 "network" → 走上面的映射表得到 `.network`（D5），
        // 下方 `.vendorKnowledge` 分支只是防御性兜底（同样给 `.network`）。
        // B3-B 已接入（搜索态）：`rawCategory` 为 Shell 分类原文（basic/system/network/…），
        // 走上面的映射表；兜底 `custom` 只在该分类名无法映射时生效。
        switch command.source {
        case .userSnippet: return .custom
        case .systemPreset: return .systemInfo
        case .vendorKnowledge: return .network
        case .shellKnowledge: return .custom
        }
    }

    // MARK: 规则 ② 平台 / 厂商标签
    /// 平台标签：**只取环境维度**（`makeSnippetItems` 现状即如此，协议不参与标签）。
    ///
    /// 若改成「协议 + 环境」拼接，仅有协议限制的命令会凭空多出一个标签 —— 属可见变化。
    private static func platformLabel(from scope: PlatformScope?) -> String? {
        let environments = (scope?.environments ?? []).map(\.rawValue).sorted()
        guard !environments.isEmpty else { return nil }
        return environments.joined(separator: "/")
    }

    /// 厂商标签（两种来源规则不同，**不得合并**）：
    /// - 自定义：取声明集合首元素（`makeSnippetItems` 现状；用户只选一个时就是它）
    /// - 预置：空 → nil，单个 → 名称，多个 → 「多厂商」
    private static func vendorLabel(for source: CommandSourceKind,
                                    vendors: Set<DeviceVendor>) -> String? {
        switch source {
        case .userSnippet:
            return vendors.first?.rawValue
        default:
            if vendors.isEmpty { return nil }
            if vendors.count == 1 { return vendors.first?.rawValue }
            return "多厂商"
        }
    }

    /// CLI 模式要求标签（B3-D）：只有网络知识库条目有 `networkAttributes`。
    ///
    /// - `nil` → 该来源没有模式维度（自定义 / 预置 / Shell），面板不显示模式标签；
    /// - 空集合 → 「模式无关」（与 `NetworkCommandNode.isVisible(in:)` 同语义，
    ///   不是「未知」，两者**不得**混写）；
    /// - 多模式 → 逐个列出（如「用户视图/系统视图」）。
    private static func modeLabel(for attributes: NetworkAttributes?) -> String? {
        guard let attributes else { return nil }
        let modes = attributes.allowedModes.filter { $0 != .unknown }
        guard !modes.isEmpty else { return "模式无关" }
        return modes.map(\.label).joined(separator: "/")
    }

    // MARK: 规则 ③ 来源 / 验证状态
    /// 来源枚举映射。
    ///
    /// B2 起 `QuickCommandSource` 已按来源拆开：`.vendorKnowledge` → `.vendor`（厂商知识库），
    /// `.shellKnowledge` → `.shellKnowledge`（命令知识库）。两者**不得合并展示** ——
    /// 合并会让用户无法判断命令来自网络设备知识库还是 Shell 知识库。
    /// B3-B 起 Shell 知识库在**搜索态**进入面板（ADR-022），该 case 已有生产数据。
    private static func panelSource(for source: CommandSourceKind) -> QuickCommandSource {
        switch source {
        case .userSnippet: return .custom
        case .systemPreset: return .system
        case .vendorKnowledge: return .vendor
        case .shellKnowledge: return .shellKnowledge
        }
    }

    /// 验证状态：自定义命令**恒 true**（面板语义：无「待验证」概念），其余跟随来源。
    private static func panelVerified(for command: UnifiedCommand) -> Bool {
        if command.source == .userSnippet { return true }
        return command.verification == .verified
    }
}
