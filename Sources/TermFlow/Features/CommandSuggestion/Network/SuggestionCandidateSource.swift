import Foundation

// MARK: - 候选来源统一模型（v0.32.0 技术方案 §2.5）
//
// 候选来源（SuggestionCandidate.source）描述「候选如何产生」——
// 与知识资料来源（NetworkCommandNode.knowledgeSource，知识条目的资料出处）
// 是两个完全独立的维度，不得混用：
//   - source 是运行时机制标注（弹窗徽标、来源过滤）；
//   - knowledgeSource 是静态知识出处标注（如「Cisco 官方配置指南整理」）。
//
// 本阶段四值；native 仅枚举占位，零实现零出现（设备原生命令回传属后续阶段）。

/// 一条补全候选的产生来源
enum SuggestionCandidateSource: String, Codable, Hashable, Sendable {
    /// 知识库候选（Shell 内置 JSON / 自定义命令 / 网络设备 JSON）
    case knowledge
    /// 用户历史命令（CommandCompletionStore 使用频次记录）
    case history
    /// 远程只读查询候选（P5：路径 / 进程 / SSH 主机）
    case remote
    /// 设备原生命令回传（占位：本阶段不实现，引擎不产生该来源候选）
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
