import Foundation

// MARK: - 候选来源统一模型（v0.32.0 技术方案 §2.5）
//
// 候选来源（SuggestionCandidate.source）描述「候选如何产生」——
// 与知识资料来源（NetworkCommandNode.knowledgeSource，知识条目的资料出处）
// 是两个完全独立的维度，不得混用：
//   - source 是运行时机制标注（弹窗徽标、来源过滤）；
//   - knowledgeSource 是静态知识出处标注（如「Cisco 官方配置指南整理」）。
//
// 本阶段四值；native 已由 TF-COMPLETION-02 的受控 Shell 原生桥产生（命令名候选）。

/// 一条补全候选的产生来源
enum SuggestionCandidateSource: String, Codable, Hashable, Sendable {
    /// 知识库候选（Shell 内置 JSON / 自定义命令 / 网络设备 JSON）
    case knowledge
    /// 用户历史命令（CommandCompletionStore 使用频次记录）
    case history
    /// 远程只读查询候选（P5：路径 / 进程 / SSH 主机）
    case remote
    /// Shell 原生补全回传（TF-COMPLETION-02：bash compgen / zsh commands）
    case native

    /// 弹窗徽标文案（UI 标注用；Phase 4 渲染）
    var label: String {
        switch self {
        case .knowledge: return "知识库"
        case .history: return "历史"
        case .remote: return "远程"
        case .native: return "原生"
        }
    }
}
