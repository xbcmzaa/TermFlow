import Foundation

// MARK: - 补全引擎（P1：本地命令候选）
//
// 职责边界（任务书 7.1）：
//   Engine 统一协调——P1 只做「命令位置的本地知识库匹配」；
//   P2 接子命令/参数（CommandSpec.subcommands/options）；
//   P5 接远程路径/命令存在性（CompletionProvider + CompletionCache，独立 channel）。
//
// 线程与性能（任务书 9.1）：
//   纯函数、零 IO——MainActor 调用安全，73 条全量匹配远低于 20ms 预算；
//   无状态结构体，可测试、可并发共享。

struct CommandSuggestionEngine {

    /// 命令知识库（不可变，构造后共享；控制器按设置的 maxSuggestions 查询）
    let catalog: [CommandSpec]
    /// 候选上限（设置项 Maximum Suggestions，默认 10）
    let maxCandidates: Int
    /// 参数知识库（TF-COMPLETION-02；默认进程级只读实例）
    let knowledge: CommandArgumentKnowledge

    init(specs: [CommandSpec], maxCandidates: Int = 10,
         knowledge: CommandArgumentKnowledge = .empty) {
        self.catalog = specs
        self.maxCandidates = max(1, maxCandidates)
        self.knowledge = knowledge
    }

    /// 便捷构造：命令库来自**统一查询服务**（B3-B / ADR-028）
    ///
    /// 迁移前后 `catalog` 的内容逐项相同（同一份 106 条 JSON），但取数路径变了：
    /// 不再是 `CommandSpecRepository.loadBuiltins()`，而是
    /// `ShellCandidateCatalog`（JSON → Shell Adapter → 索引 → 统一查询 → 反向映射）。
    /// 引擎**不再直接引用** `CommandSpecRepository`。
    ///
    /// - note: 默认不加载参数知识库（`CommandArgumentKnowledge.empty`），
    ///   以保证 B3-B 迁移基线与既有知识库回归的等价性；
    ///   生产实例 `CommandSuggestionEngine.shared` 显式加载 TF-COMPLETION-02 参数知识库。
    static func builtins(maxCandidates: Int = 10) -> CommandSuggestionEngine {
        CommandSuggestionEngine(specs: ShellCandidateCatalog.shared.specs(),
                                maxCandidates: maxCandidates,
                                knowledge: .empty)
    }

    /// 全局共享实例（生产链路：命令知识库 + TF-COMPLETION-02 参数知识库）
    static let shared = CommandSuggestionEngine(
        specs: ShellCandidateCatalog.shared.specs(),
        maxCandidates: 10,
        knowledge: .shared
    )

    /// 命令位置的候选（输入 token → 命令名列表）
    /// 空白 token 不出候选（“至少 1 个有效字符后显示”，任务书 8.3）
    /// - Parameters:
    ///   - catalog: 覆盖命令库（补全管理页启停/自定义/历史命令合并后的实时库）
    ///   - ranking: 置顶/频次权重（用户管理结果）
    func commandSuggestions(for token: String,
                            catalog: [CommandSpec]? = nil,
                            ranking: CommandRanking = .none) -> [SuggestionCandidate] {
        CommandMatcher.candidates(for: token, in: catalog ?? self.catalog,
                                  maxCount: maxCandidates, ranking: ranking)
    }

    /// 当前光标是否处在“已有静态枚举值”的选项/位置参数值上。
    /// 控制器用它在空 token 时放行（`curl -X ` / `netstat -A `），
    /// 同时保持“命令/普通参数至少 1 字符”的既有策略。
    func hasStaticValueCandidates(for context: CommandContext,
                                  catalog: [CommandSpec]? = nil) -> Bool {
        guard let commandName = context.completedTokens.first else { return false }
        let specs = catalog ?? self.catalog
        let baseSpec = specs.first(where: { $0.name == commandName })
        guard let analysis = CommandLineAnalyzer.analyze(context,
                                                         baseSpec: baseSpec,
                                                         knowledge: knowledge) else { return false }
        switch analysis.role {
        case .optionValue(let value):
            let choices = value.option.values
                ?? CommandMatcher.defaultValueChoices(for: value.option.valueType)
            return !choices.isEmpty
        case .positional:
            return !analysis.valueChoices.isEmpty
        default:
            return false
        }
    }

    /// 按上下文分派候选（命令 / 子命令 / 短选项组合 / 长选项 / 选项值 / 位置参数）
    func suggestions(for context: CommandContext,
                     maxCount: Int? = nil,
                     catalog: [CommandSpec]? = nil,
                     ranking: CommandRanking = .none) -> [SuggestionCandidate] {
        let limit = maxCount ?? maxCandidates
        let specs = catalog ?? self.catalog

        // 命令名位置（首 token）
        if context.isAtCommandPosition {
            let existing = Set(specs.map(\.name))
            let supplemental = knowledge.supplementalSpecs(excluding: existing)
            return CommandMatcher.candidates(for: context.leadingToken,
                                             in: specs + supplemental,
                                             maxCount: limit, ranking: ranking)
        }
        guard let commandName = context.completedTokens.first else { return [] }
        let baseSpec = specs.first(where: { $0.name == commandName })
        guard let analysis = CommandLineAnalyzer.analyze(context,
                                                         baseSpec: baseSpec,
                                                         knowledge: knowledge) else { return [] }
        let parent = analysis.signature.spec
        let token = context.leadingToken

        switch analysis.role {
        case .subcommand:
            let matches = CommandMatcher.subcommandCandidates(for: token,
                                                              in: analysis.signature.subcommands,
                                                              parent: parent, maxCount: limit)
            return matches

        case .shortCluster(let cluster):
            return CommandMatcher.shortOptionCandidates(cluster: cluster,
                                                        options: analysis.options,
                                                        usedOptions: analysis.usedOptions,
                                                        parent: parent,
                                                        maxCount: limit)

        case .longOption(let parsed):
            return CommandMatcher.longOptionCandidates(parsed: parsed,
                                                       options: analysis.options,
                                                       usedOptions: analysis.usedOptions,
                                                       parent: parent,
                                                       maxCount: limit)

        case .optionValue(let valueContext):
            return CommandMatcher.valueCandidates(option: valueContext.option,
                                                  valuePrefix: valueContext.valuePrefix,
                                                  attachedPrefix: valueContext.attachedPrefix,
                                                  parent: parent,
                                                  maxCount: limit)

        case .positional(let index, let argument):
            guard let argument,
                  let values = argument.values ?? CommandLineAnalysis
                    .argument(at: index, in: analysis.positionalArguments)?.values,
                  !values.isEmpty else { return [] }
            return CommandMatcher.positionalValueCandidates(argument: argument,
                                                            values: values,
                                                            valuePrefix: token,
                                                            parent: parent,
                                                            maxCount: limit)

        case .none:
            return []
        }
    }
}
