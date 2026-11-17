import Foundation

// MARK: - 快捷命令面板展示模型 / 适配层（v0.36.0）
//
// 面板 UI 只依赖这里的 QuickCommandItem，不直接依赖 SnippetStore / snippet 表 / 补全知识库。
// 未来统一命令中心接入时，只需在 makeItems 增加新的来源适配，UI 无需重写。
// 本适配层不修改任何既有模型、不迁移任何数据。

/// 命令来源（对应任务书 §9.3 的来源标识预留，不新增无关字段）
enum QuickCommandSource: String, Sendable {
    case system      // 系统内置预置命令（PresetCommand）
    case custom      // 用户自定义命令（Snippet）
    case vendor      // 厂商知识库（预留，当前未接入面板）

    var label: String {
        switch self {
        case .system: return "内置"
        case .custom: return "自定义"
        case .vendor: return "厂商知识库"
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
}

enum QuickCommandCatalog {

    /// 从两个既有数据源组装面板列表。
    /// - snippets: 已经过滤 showInQuickBar 的自定义命令（由调用方负责）
    /// - presets: 已经过上下文匹配与启停过滤的预置命令（PresetCommandLibrary.visible）
    static func makeItems(snippets: [Snippet],
                          presets: [PresetCommand],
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
                riskLabel: snippet.risk?.label,
                isSensitive: snippet.outputSensitivity == .sensitive,
                requiresParameters: false,
                verified: true
            ))
        }

        for preset in presets {
            let platforms = preset.environments.map(\.rawValue).sorted()
            let vendorLabel: String?
            if preset.vendors.isEmpty {
                vendorLabel = nil
            } else if preset.vendors.count == 1 {
                vendorLabel = preset.vendors.first?.rawValue
            } else {
                vendorLabel = "多厂商"
            }
            items.append(QuickCommandItem(
                id: "preset:\(preset.id)",
                name: preset.name,
                detail: preset.description,
                content: preset.commandTemplate,
                category: QuickCommandCategory.map(category: preset.category, tags: preset.tags)
                    ?? .systemInfo,
                tags: preset.tags,
                source: .system,
                platformLabel: platforms.isEmpty ? nil : platforms.joined(separator: "/"),
                vendorLabel: vendorLabel,
                riskLabel: preset.risk.label,
                isSensitive: preset.outputSensitivity == .sensitive,
                requiresParameters: preset.requiresParameters,
                verified: preset.verified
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
// 本扩展是「统一层 → 面板展示模型」的**唯一转换点**。
// B1-A 只建立映射，**不接任何调用方**：面板仍走 `makeItems`，四个来源数据一字未改，
// 查询服务不会被触发，命令执行路径零接触。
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
// 排序（D2：保持现状插入序）属 B1-B 的 `preservesSourceOrder`，不在此实现。

extension QuickCommandCatalog {

    /// 把统一查询结果映射为面板条目。
    ///
    /// - Parameter commands: 查询层已经过滤 / 去重后的结果（顺序保持原样）
    /// - Returns: 与输入等长、同序的面板条目
    ///
    /// 字段对应关系（逐字段见 `makeItem(from:)`）与现有 `makeItems` **逐字段等价**，
    /// 由 `QuickCommandCatalogUnifiedTests` 用「同一份数据两条路径产出相同 `QuickCommandItem`」锁定。
    static func items(from commands: [UnifiedCommand]) -> [QuickCommandItem] {
        commands.map { makeItem(from: $0) }
    }

    // MARK: 单条映射

    private static func makeItem(from command: UnifiedCommand) -> QuickCommandItem {
        QuickCommandItem(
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
            // 未标注 → nil（无徽标）；显式标注 → 该等级文案（含显式 `.readOnly` → 「只读」）
            riskLabel: command.rawRisk?.label,
            isSensitive: command.safety.outputSensitivity == .sensitive,
            // 预置：`parameters` 非空 ⇔ `PresetCommand.requiresParameters`
            // 自定义：Adapter 恒给空数组 ⇔ 面板恒 false（严格一致）
            requiresParameters: !command.parameters.isEmpty,
            verified: panelVerified(for: command)
        )
    }

    // MARK: 规则 ① 分类

    /// 面板分类：**委托面板自己的映射表**（与 `makeItems` 同一条表达式，规则零复制）。
    ///
    /// 不使用 `command.category`：统一层的 G8 细分是给统一层消费者用的，
    /// 面板侧沿用现状，避免自定义命令离开「自定义」分类。
    /// （若未来决定采纳 G8 细分，只需改这一处 + 一次快照核对。）
    static func panelCategory(for command: UnifiedCommand) -> QuickCommandCategory {
        if let mapped = QuickCommandCategory.map(category: command.rawCategory ?? "",
                                                 tags: command.tags) {
            return mapped
        }
        // 兜底与 `makeItems` 一致：自定义 → .custom，预置 → .systemInfo。
        // 知识库两类在 B1 不使用；这里给出保守值，B2 接入前须复核（计划 §3.4-①）。
        switch command.source {
        case .userSnippet: return .custom
        case .systemPreset: return .systemInfo
        case .vendorKnowledge: return .network
        case .shellKnowledge: return .custom
        }
    }

    // MARK: 规则 ② 平台 / 厂商标签

    /// 平台标签：**只取环境维度**（`makeItems` 现状即如此，协议不参与标签）。
    ///
    /// 若改成「协议 + 环境」拼接，仅有协议限制的命令会凭空多出一个标签 —— 属可见变化。
    private static func platformLabel(from scope: PlatformScope?) -> String? {
        let environments = (scope?.environments ?? []).map(\.rawValue).sorted()
        guard !environments.isEmpty else { return nil }
        return environments.joined(separator: "/")
    }

    /// 厂商标签（两种来源规则不同，**不得合并**）：
    /// - 自定义：取声明集合首元素（`makeItems` 现状；用户只选一个时就是它）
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

    // MARK: 规则 ③ 来源 / 验证状态

    /// 来源枚举映射。
    ///
    /// - Note: `QuickCommandSource` 目前**没有** Shell 知识库 case（计划 §3.4-①）。
    ///   B1 的查询固定 `[.userSnippet, .systemPreset]`，不会遇到 `.shellKnowledge`；
    ///   B2 接入前必须新增 `.shellKnowledge` case，**不得**用 `.vendor` 长期代替。
    private static func panelSource(for source: CommandSourceKind) -> QuickCommandSource {
        switch source {
        case .userSnippet: return .custom
        case .systemPreset: return .system
        case .vendorKnowledge, .shellKnowledge: return .vendor
        }
    }

    /// 验证状态：自定义命令**恒 true**（面板语义：无「待验证」概念），其余跟随来源。
    private static func panelVerified(for command: UnifiedCommand) -> Bool {
        if command.source == .userSnippet { return true }
        return command.verification == .verified
    }
}
