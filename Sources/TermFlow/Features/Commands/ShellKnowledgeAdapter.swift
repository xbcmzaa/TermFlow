import Foundation

// MARK: - Shell 命令知识库 Adapter（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §4.2.3 / §8.3 / §8.4。
//
// 数据来源：**调用方传入快照**。生产路径的唯一来源是 `ShellCandidateCatalog`
// （5 个 JSON：core / linux / network / devops / security，全进程只解析一次）。
// **只读快照**：Adapter 不触碰 Repository、不加缓存、**不留默认参数**
// —— 曾经的 `init(specs: = CommandSpecRepository.loadBuiltins())` 已删除（B3-B / ADR-028）：
// 那个默认值等价于「任何调用方都能绕过统一命令中心」，属任务书 §6.4 禁止的隐蔽旧路径。
//
// 红线：
//   - 不修改 `CommandSpecRepository` / `CommandSpec` / 任何知识库 JSON；
//   - **不**把 `subcommands` 压入参数数组，**不**把 `requiresValue == false` 反推成必填；
//   - 不参与厂商过滤（来源层面无厂商概念）。

/// Shell 命令知识库来源适配器
struct ShellKnowledgeAdapter: CommandSourceAdapter {

    let kind: CommandSourceKind = .shellKnowledge

    /// 知识库条目快照
    let specs: [CommandSpec]

    /// 显式传入条目快照（**无默认值**：生产路径必须经 `ShellCandidateCatalog`）
    init(specs: [CommandSpec]) {
        self.specs = specs
    }

    /// 读取条目。
    ///
    /// Shell 知识库**没有**厂商维度、模式维度，也没有协议 / 环境字段
    /// （`CommandSpec` 无这些属性），因此**不做**上下文过滤：
    /// 是否在某类会话里展示，由**消费者**通过 `CommandQuery.sourceKinds` 收敛
    /// —— 统一层不引入统一的厂商 / 协议过滤（ADR-016）。
    ///
    /// `requiresRemoteValidation` 原样保留为标记（由消费者决定如何提示）。
    func entries(context: CommandCenterContext) -> [UnifiedCommand] {
        specs.map { makeCommand(from: $0) }
    }

    /// 目录条目（B4）：Shell 知识库本就不做上下文过滤，与 `entries(context:)` 结果一致。
    func catalogEntries() -> [UnifiedCommand] {
        specs.map { makeCommand(from: $0) }
    }

    // MARK: 字段映射

    private func makeCommand(from spec: CommandSpec) -> UnifiedCommand {
        // `CommandSpec` **无 risk 字段** → `.readOnly`（不推断为更危险，架构 §4.2.3）
        let safety = CommandSafety(risk: .readOnly, outputSensitivity: .normal)
        let execution = CommandExecutionPolicy.derived(from: .readOnly)

        let category = UnifiedCategoryMapper.map(category: spec.category.rawValue,
                                                tags: [],
                                                source: .shellKnowledge)
        // 仅 `requiresValue == true` 的选项进入参数；开关型选项留在 `shellAttributes.options`
        let parameters = (spec.options ?? [])
            .filter(\.requiresValue)
            .map { UnifiedCommandParameter.from($0) }
        let shellAttributes = ShellAttributes(options: spec.options ?? [],
                                             subcommands: spec.subcommands ?? [],
                                             aliases: spec.aliases,
                                             keywords: spec.keywords,
                                             insertText: spec.insertText,
                                             summaryEN: spec.summaryEN)
        // 别名与关键词进入标签：让「搜别名也能搜到」在统一层成立
        let tags = Self.searchTags(for: spec)

        let reference = CommandSourceReference(
            source: .shellKnowledge,
            originalID: spec.name,
            originalCommand: spec.effectiveInsertText,
            rawCategory: spec.category.rawValue,
            parameters: parameters,
            safety: safety,
            // 来源**无** risk 字段 → `nil`（不得用兜底的 `.readOnly` 冒充「已标注只读」）
            declaredRisk: nil,
            execution: execution,
            // 无 verified 字段 → false（**不推断**）
            verified: false,
            versionConstraint: nil,
            vendorScope: .notApplicable,
            presetAttributes: nil,
            shellAttributes: shellAttributes,
            networkAttributes: nil
        )

        return UnifiedCommand(
            id: CommandID.shellKnowledge(spec.name),
            source: .shellKnowledge,
            sourceReferences: [reference],
            kind: .readOnlyQuery,
            title: spec.name,
            command: spec.effectiveInsertText,
            summary: spec.summary.isEmpty ? nil : spec.summary,
            category: category,
            tags: tags,
            platformScope: nil,
            vendorScope: .notApplicable,
            parameters: parameters,
            safety: safety,
            availability: .insertAllowed,
            execution: execution,
            verification: .unverified,
            provenance: .unspecified,
            requiresRemoteValidation: spec.requiresRemoteValidation,
            presetAttributes: nil,
            shellAttributes: shellAttributes,
            networkAttributes: nil
        )
    }

    /// 检索标签（B3-B）：别名 + 关键词 + **参数投影**。
    ///
    /// 为什么需要参数投影：面板搜索读 `QuickCommandItem.searchableText`
    /// （`name + detail + content + category + tags`），读不到 `shellAttributes.options`。
    /// 用户会按「怎么列出隐藏文件」「-p 端口」找命令，这些字只在参数表里。
    /// 这里只补**检索投影**，`shellAttributes.options` 仍是唯一事实源。
    ///
    /// 三条约束（与 B2 网络 `searchTags` 同法）：
    /// 1. 参数项一律带「参数：」前缀 —— 与 `QuickCommandCategory.map(category:tags:)`
    ///    判定的标签键（`docker` / `容器` / `日志` / `用户` / `包管理` …）**绝不相等**；
    /// 2. 不参与展示、不参与去重（去重键 = 归一命令 + 厂商分量）；
    /// 3. 开关型选项（`requiresValue == false`）同样投影 —— 它们不在 `parameters` 里，
    ///    但恰恰是用户最常搜的（`-l` / `-a` / `--help`）。
    private static func searchTags(for spec: CommandSpec) -> [String] {
        var tags = spec.aliases + spec.keywords
        for option in spec.options ?? [] {
            let summary = option.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            tags.append(summary.isEmpty ? "参数：" + option.name
                                        : "参数：" + option.name + " " + summary)
        }
        for subcommand in spec.subcommands ?? [] {
            let summary = subcommand.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            tags.append(summary.isEmpty ? "子命令：" + subcommand.name
                                        : "子命令：" + subcommand.name + " " + summary)
        }
        return deduplicated(tags)
    }

    /// 去重但保留首次出现顺序（别名与关键词可能重叠）
    private static func deduplicated(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}

// MARK: - 反向映射（B3-B / ADR-028）

/// `UnifiedCommand` → `CommandSpec`
///
/// ## 为什么需要它
///
/// B3-B 要求「补全候选的数据入口是统一查询服务」，而**匹配 / 评分 / 排序算法必须保持原样**
/// （任务书 3.2、5.3）。两者同时成立的方式只有一种：统一层供数 → 还原成引擎原有的输入类型。
/// 因此本映射是**迁移的接缝**，不是第二套模型。
///
/// ## 无损性（逐字段对照 `ShellKnowledgeAdapter.makeCommand(from:)`）
///
/// | `CommandSpec` 字段 | 反向来源 | 是否无损 |
/// |---|---|---|
/// | `name` | `sourceReferences[shell].originalID`（正向 `title` 同源同值） | ✅ |
/// | `summary` | `summary ?? ""`（正向空串 → nil） | ✅ |
/// | `summaryEN` | `shellAttributes.summaryEN`（正向不落 `UnifiedCommand` 主字段，专属属性保留） | ✅ |
/// | `category` | `sourceReferences[shell].rawCategory`（**原始字符串**，不经统一分类枚举） | ✅ |
/// | `aliases` / `keywords` / `insertText` | `shellAttributes` 原样 | ✅ |
/// | `requiresRemoteValidation` | `UnifiedCommand.requiresRemoteValidation` | ✅ |
/// | `options` / `subcommands` | `shellAttributes` 原样 | ✅ 结构等价（见下） |
/// | `origin` | **不还原**（`nil`） | 说明：`origin` 是补全层内存标注，不进 JSON、不属于知识数据；`CommandCompletionStore` 组装目录时统一标 `.builtin`，与迁移前一致 |
///
/// **唯一的归一化**：`options` / `subcommands` 为空数组时还原为 `nil`。
/// 正向映射把 `nil` 与 `[]` 都存成 `[]`（`spec.options ?? []`），二者在补全语义上
/// **完全等价** —— `CommandMatcher` 与引擎一律写 `spec.options ?? []`，
/// 全仓库没有任何 `options == nil` 判定（已 grep 核实）。故该差异不可观测。
///
/// 返回 `nil` = 不是 Shell 知识库条目（缺 `shellAttributes` 或来源引用），
/// **不做兜底猜测**（不构造半条命令）。
extension CommandSpec {

    /// 从统一模型还原知识库条目（`nil` = 该条目不是 Shell 知识库来源）
    static func shellKnowledge(from command: UnifiedCommand) -> CommandSpec? {
        guard command.source == .shellKnowledge,
              let attributes = command.shellAttributes,
              let reference = command.sourceReferences.first(where: { $0.source == .shellKnowledge })
        else { return nil }

        return CommandSpec(
            name: reference.originalID,
            summary: command.summary ?? "",
            summaryEN: attributes.summaryEN,
            // 分类走**来源原始字符串**：统一分类是投影值，反向解码会引入语义差
            category: CommandCategory(rawValue: reference.rawCategory ?? "") ?? .basic,
            aliases: attributes.aliases,
            keywords: attributes.keywords,
            insertText: attributes.insertText,
            requiresRemoteValidation: command.requiresRemoteValidation,
            subcommands: attributes.subcommands.isEmpty ? nil : attributes.subcommands,
            options: attributes.options.isEmpty ? nil : attributes.options
        )
    }
}
