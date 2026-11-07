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

    /// 便捷构造：加载内置知识库
    static func builtins(maxCandidates: Int = 10) -> CommandSuggestionEngine {
        CommandSuggestionEngine(specs: CommandSpecRepository.loadBuiltins(),
                                maxCandidates: maxCandidates)
    }

    /// 全局共享实例（知识库只加载一次；P5 远程命令列表会在此之上合并）
    static let shared = CommandSuggestionEngine.builtins()

    /// 命令位置的候选（输入 token → 命令名列表）
    /// 空白 token 不出候选（“至少 1 个有效字符后显示”，任务书 8.3）
    func commandSuggestions(for token: String) -> [SuggestionCandidate] {
        CommandMatcher.candidates(for: token, in: catalog, maxCount: maxCandidates)
    }

    /// 按上下文出候选（P1：仅命令名位置；后续阶段在此分派子命令/参数/路径）
    func suggestions(for context: CommandContext) -> [SuggestionCandidate] {
        guard context.isAtCommandPosition else { return [] }
        return commandSuggestions(for: context.leadingToken)
    }
}
