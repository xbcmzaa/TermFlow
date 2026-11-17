import Foundation

// MARK: - 网络 CLI 补全引擎（v0.32.0 技术方案 §2.3）
//
// 职责：命令树走查（completedTokens 逐级下降）+ allowedModes 门（§2.3.2）+ 叶层前缀过滤。
// 纯函数、零 IO、无状态——MainActor 调用安全，全内存树查找远低于性能预算。
//
// 模式门规则（§2.3.2，节点侧 NetworkCommandNode.isVisible）：
//   - allowedModes 为空 = 模式无关，任何模式可见；
//   - cliMode ∈ allowedModes → 可见（targetMode 不参与显示过滤：
//     userView 下 enable 必须可见）；
//   - cliMode == unknown（未确认）→ 仅模式无关条目可见，
//     模式切换命令（modeTransition != nil）一律不可见（保守策略）。
//
// 中间层节点不过滤：completedTokens 匹配只做名字对齐（用户已输入的事实优先），
// 模式拦截发生在候选输出层——手打越权命令的前缀也不会成为候选。
//
// 匹配语义与设备原生体验对齐：仅前缀/全等，不做模糊（避免噪声）。

struct NetworkCLICompletionEngine: CommandCompletionEngine {

    /// 该厂商的知识树根层（构造后不可变；vendor 与树归属一致由 Repository 保证）
    let roots: [NetworkCommandNode]
    let vendor: DeviceVendor
    /// 知识条目的资料来源（文件级标注；候选载荷携带，UI 未验证徽标用）
    let knowledgeSource: String
    /// 候选上限（与 Shell 引擎同参）
    let maxCandidates: Int

    init(vendor: DeviceVendor,
         commands: [NetworkCommandNode]? = nil,
         maxCandidates: Int = 10,
         bundle: Bundle = .module) {
        self.vendor = vendor
        let tree = commands ?? NetworkCommandRepository.loadCommands(for: vendor, bundle: bundle)
        self.roots = tree
        self.knowledgeSource = tree.first?.knowledgeSource
            ?? NetworkCommandRepository.vendorFileNames[vendor].map { "\($0)（未实机核实）" } ?? ""
        self.maxCandidates = max(1, maxCandidates)
    }

    // MARK: CommandCompletionEngine 协议落位

    var isNetworkCLI: Bool { true }

    /// 协议入口：消费 profile.cliMode；catalog/ranking 为 Shell 引擎参数，网络引擎忽略
    func suggestions(for context: CommandContext,
                     profile: CompletionDeviceProfile?,
                     maxCount: Int,
                     catalog: [CommandSpec],
                     ranking: CommandRanking) -> [SuggestionCandidate] {
        suggestions(for: context, cliMode: profile?.cliMode ?? .unknown)
    }

    // MARK: - 查询入口

    /// 按上下文与当前 CLI 模式产出候选。
    /// - Parameters:
    ///   - context: 输入行解析结果（复用 CommandContextParser，协议无关）
    ///   - cliMode: 检测器确认的当前模式（unknown = 未确认，走保守策略）
    func suggestions(for context: CommandContext, cliMode: CLIMode) -> [SuggestionCandidate] {
        let token = context.leadingToken
        // 空白 token 不出候选（「至少 1 个有效字符后显示」，任务书 §8.3 同策略）
        guard !token.isEmpty else { return [] }

        // 命令位置（首 token）：根层前缀过滤
        if context.isAtCommandPosition {
            return candidates(from: roots, token: token, cliMode: cliMode,
                              path: [])
        }

        // 子命令位置：completedTokens 逐级下降（名字精确对齐）
        var layer = roots
        var consumedPath: [String] = []
        for consumed in context.completedTokens {
            guard let node = layer.first(where: { $0.name == consumed }) else {
                return []   // 树上不存在该前缀 → 零候选（宁缺毋错）
            }
            consumedPath.append(node.name)
            layer = node.children
        }
        return candidates(from: layer, token: token, cliMode: cliMode,
                          path: consumedPath)
    }

    // MARK: - 叶层前缀过滤 + 模式门

    private func candidates(from layer: [NetworkCommandNode],
                            token: String,
                            cliMode: CLIMode,
                            path: [String]) -> [SuggestionCandidate] {
        let matched = layer.filter { node in
            (node.name == token || node.name.hasPrefix(token))
                && node.isVisible(in: cliMode)
        }

        return matched
            .sorted { lhs, rhs in
                // 全等 > 前缀；同级名称短优先；再字典序稳定
                let le = lhs.name == token
                let re = rhs.name == token
                if le != re { return le }
                if lhs.name.count != rhs.name.count { return lhs.name.count < rhs.name.count }
                return lhs.name < rhs.name
            }
            .prefix(maxCandidates)
            .map { node in
                let fullPath = (path + [node.name]).joined(separator: " ")
                return SuggestionCandidate.makeNetwork(
                    nodeName: node.name,
                    fullCommandText: fullPath,
                    summary: node.summary,
                    token: token,
                    vendor: vendor,
                    verified: node.verified,
                    knowledgeSource: node.knowledgeSource
                )
            }
    }
}
