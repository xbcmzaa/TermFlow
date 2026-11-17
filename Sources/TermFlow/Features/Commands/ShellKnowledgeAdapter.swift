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
        let tags = Self.deduplicated(spec.aliases + spec.keywords)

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

    /// 去重但保留首次出现顺序（别名与关键词可能重叠）
    private static func deduplicated(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
