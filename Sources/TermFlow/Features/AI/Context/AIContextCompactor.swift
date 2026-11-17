import Foundation

// MARK: - 对话上下文压缩（Phase 12-C）
//
// 分四层管理模型输入：
//   1. 当前对话：最近若干条完整消息（始终保留）；
//   2. 任务摘要：由 AIOpsCoordinator 依据真实任务记录生成，单独注入，不参与压缩；
//   3. 对话长期摘要：较早消息的本地提取（原文仍是唯一事实来源，摘要只用于省 token）；
//   4. 原始历史：完整保存在 ai_message，从不删除。
//
// 关键约束：
// - 摘要是「提取」而不是「改写」，不做推测，不改变任务/授权/安全状态；
// - 当前任务、等待审批、未核对的未知变更都通过任务摘要注入，不会被压缩丢弃；
// - 压缩只影响本次请求的模型输入，不修改数据库中的原始消息。

/// 一次请求的上下文统计（供「上下文」面板展示，不参与执行判定）
struct AIContextUsage: Equatable, Sendable {
    let budgetTokens: Int
    /// 本次实际发送的历史 token 估算（不含系统提示与当前任务摘要）
    let usedTokens: Int
    let recentMessageCount: Int
    let coveredMessageCount: Int
    let compressed: Bool
    let summaryCharacters: Int
    let hasTaskDigest: Bool
    let updatedAt: Date
}

struct AIContextPlan: Equatable, Sendable {
    /// 发送给模型的历史消息（最近窗口完整消息）
    let messages: [AIChatMessage]
    /// 本次使用的长期摘要（可能为空）
    let summary: String
    /// 摘要覆盖的较早消息条数（从对话开头算起）
    let coveredMessageCount: Int
    let usage: AIContextUsage
}

enum AIContextCompactor {

    /// 近期窗口占比：总预算的 60% 留给最近的完整消息
    static let recentWindowRatio = 0.6
    /// 触发摘要更新：历史总量超过预算的 70%
    static let triggerRatio = 0.7
    /// 至少保留的最近消息条数（保证当前任务上下文不丢）
    static let minimumRecentMessages = 4
    /// 摘要字符上限占比（相对 token 预算）
    static let summaryCharacterRatio = 0.35

    static func estimateTokens(_ text: String) -> Int {
        max(text.count, text.utf8.count / 4)
    }

    static func plan(messages: [AIConversationMessage],
                     existingSummary: String,
                     existingCovered: Int,
                     budget: Int,
                     taskDigest: String?) -> AIContextPlan {
        let budget = max(512, budget)
        let totalTokens = messages.reduce(0) { $0 + estimateTokens($1.content) }
        let recentBudget = Int(Double(budget) * recentWindowRatio)

        // 1) 从最新消息向前保留完整消息
        var kept: [AIConversationMessage] = []
        var recentTokens = 0
        for message in messages.reversed() {
            let tokens = estimateTokens(message.content)
            if !kept.isEmpty,
               usedRecent(recentTokens, tokens, recentBudget),
               kept.count >= minimumRecentMessages {
                break
            }
            kept.insert(message, at: 0)
            recentTokens += tokens
        }

        let olderCount = max(0, messages.count - kept.count)
        var summary = existingSummary
        var covered = min(existingCovered, olderCount)

        // 2) 超过触发阈值时，把新落到「较早」区间的消息提取进摘要
        let needsCompression = totalTokens > Int(Double(budget) * triggerRatio)
        if needsCompression, olderCount > covered {
            let characterLimit = max(600, Int(Double(budget) * summaryCharacterRatio))
            let newlyCovered = Array(messages[covered..<olderCount])
            summary = merge(existing: existingSummary,
                            adding: newlyCovered,
                            allOlder: Array(messages.prefix(olderCount)),
                            characterLimit: characterLimit)
            covered = olderCount
        }

        let digest = taskDigest ?? ""
        let usedTokens = recentTokens
            + estimateTokens(summary)
            + estimateTokens(digest)
        let usage = AIContextUsage(
            budgetTokens: budget,
            usedTokens: usedTokens,
            recentMessageCount: kept.count,
            coveredMessageCount: covered,
            compressed: covered > 0,
            summaryCharacters: summary.count,
            hasTaskDigest: !digest.isEmpty,
            updatedAt: Date()
        )
        return AIContextPlan(
            messages: kept.map { AIChatMessage(role: $0.role, content: $0.content) },
            summary: summary,
            coveredMessageCount: covered,
            usage: usage
        )
    }

    // MARK: 摘要提取

    /// 把新覆盖的消息追加到既有摘要；超出字符上限时从最早条目开始丢弃，
    /// 但始终保留「最初目标」一行，避免长期目标被挤掉。
    static func merge(existing: String,
                      adding messages: [AIConversationMessage],
                      allOlder: [AIConversationMessage],
                      characterLimit: Int) -> String {
        let origin = allOlder.first(where: { $0.role == .user })
            .map { "最初目标：\(condensed($0.content, limit: 90))" } ?? ""
        var lines = lines(from: existing)
        if lines.first?.hasPrefix("最初目标：") == true { lines.removeFirst() }
        lines.append(contentsOf: messages.compactMap(line(for:)))

        var budget = max(200, characterLimit - origin.count - 1)
        var kept: [String] = []
        for line in lines.reversed() {
            if line.count > budget, !kept.isEmpty { break }
            kept.insert(line, at: 0)
            budget -= line.count + 1
        }
        var result = ([origin].filter { !$0.isEmpty } + kept).joined(separator: "\n")
        if result.count > characterLimit {
            result = String(result.suffix(characterLimit))
        }
        return result
    }

    /// 单条消息提取：用户保留目标原话，助手保留章节标题 + 首句结论
    static func line(for message: AIConversationMessage) -> String? {
        let text = message.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        switch message.role {
        case .user:
            return "用户：\(condensed(text, limit: 90))"
        case .assistant:
            return "助手：\(condensed(text, limit: 140))"
        case .system:
            return nil
        }
    }

    private static func lines(from summary: String) -> [String] {
        summary.components(separatedBy: "\n").filter { !$0.isEmpty }
    }

    private static func usedRecent(_ used: Int, _ next: Int, _ budget: Int) -> Bool {
        used + next > budget
    }

    /// 压缩空白并截断：只用于摘要，不改变原始消息
    static func condensed(_ text: String, limit: Int) -> String {
        var value = text
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        while value.contains("  ") {
            value = value.replacingOccurrences(of: "  ", with: " ")
        }
        value = value.trimmingCharacters(in: .whitespaces)
        if value.count <= limit { return value }
        return String(value.prefix(limit)) + "…"
    }
}
