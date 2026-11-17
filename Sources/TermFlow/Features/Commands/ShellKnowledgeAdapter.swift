import Foundation

// MARK: - Shell 命令知识库 Adapter（Phase A）
//
// 架构依据：`docs/COMMAND_CENTER_ARCHITECTURE.md` §4.2.3 / §8.3 / §8.4。
//
// 数据来源：`CommandSpecRepository.loadBuiltins()`（5 个 JSON：core / linux / network / devops / security）。
// **只读快照**：JSON 解析由调用方完成（或直接传 `CommandSpecRepository.loadBuiltins()` 的结果），
// Adapter 不触碰 Repository、不加缓存 —— 消除重复解析属 Q-9，须单独评审。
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

    init(specs: [CommandSpec] = CommandSpecRepository.loadBuiltins()) {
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
                                             insertText: spec.insertText)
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
