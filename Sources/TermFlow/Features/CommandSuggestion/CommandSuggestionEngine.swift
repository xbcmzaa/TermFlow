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

    init(specs: [CommandSpec], maxCandidates: Int = 10) {
        self.catalog = specs
        self.maxCandidates = max(1, maxCandidates)
    }

    /// 便捷构造：命令库来自**统一查询服务**（B3-B / ADR-028）
    ///
    /// 迁移前后 `catalog` 的内容逐项相同（同一份 106 条 JSON），但取数路径变了：
    /// 不再是 `CommandSpecRepository.loadBuiltins()`，而是
    /// `ShellCandidateCatalog`（JSON → Shell Adapter → 索引 → 统一查询 → 反向映射）。
    /// 引擎**不再直接引用** `CommandSpecRepository`。
    static func builtins(maxCandidates: Int = 10) -> CommandSuggestionEngine {
        CommandSuggestionEngine(specs: ShellCandidateCatalog.shared.specs(),
                                maxCandidates: maxCandidates)
    }

    /// 全局共享实例（知识库只加载一次；P5 远程命令列表会在此之上合并）
    static let shared = CommandSuggestionEngine.builtins()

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

    /// 按上下文分派候选（P4：命令 / 子命令 / 参数三级；P5 扩展远程路径）
    func suggestions(for context: CommandContext,
                     maxCount: Int? = nil,
                     catalog: [CommandSpec]? = nil,
                     ranking: CommandRanking = .none) -> [SuggestionCandidate] {
        let limit = maxCount ?? maxCandidates
        let specs = catalog ?? self.catalog

        // 命令名位置（首 token）
        if context.isAtCommandPosition {
            return CommandMatcher.candidates(for: context.leadingToken,
                                             in: specs, maxCount: limit, ranking: ranking)
        }
        guard let commandName = context.completedTokens.first,
              let spec = specs.first(where: { $0.name == commandName }) else {
            return []
        }
        let token = context.leadingToken

        // 第二 token = 子命令位置（docker ▸ ps / git ▸ status）
        if context.completedTokens.count == 1, !token.hasPrefix("-") {
            let subs = spec.subcommands ?? []
            let matches = CommandMatcher.subcommandCandidates(for: token, in: subs,
                                                              parent: spec, maxCount: limit)
            if !matches.isEmpty { return matches }
            // 无子命令知识或未命中：继续看参数（兼具参数语义的命令仍可用）
        }

        // 参数位置（"-" 开头；子命令上下文合并父命令与子命令的参数表）
        if token.hasPrefix("-") {
            var options = spec.options ?? []
            if context.completedTokens.count >= 2, let subs = spec.subcommands,
               let active = subs.first(where: { $0.name == context.completedTokens[1] }),
               let subOptions = active.options {
                options = subOptions + options.filter { opt in
                    !subOptions.contains(where: { $0.name == opt.name })
                }
            }
            return CommandMatcher.optionCandidates(for: token, in: options,
                                                   parent: spec, maxCount: limit)
        }
        return []
    }
}
