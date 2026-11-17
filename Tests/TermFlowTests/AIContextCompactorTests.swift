import Testing
import Foundation
@testable import TermFlow

// Phase 12-C：上下文压缩（只影响模型输入，不删改原始消息）
struct AIContextCompactorTests {

    private func message(_ role: AIChatRole, _ text: String) -> AIConversationMessage {
        AIConversationMessage(role: role, content: text)
    }

    @Test("未超过触发阈值时不做压缩")
    func smallHistoryIsUntouched() {
        let messages = [
            message(.user, "帮我检查磁盘"),
            message(.assistant, "磁盘使用率 45%，正常。")
        ]
        let plan = AIContextCompactor.plan(messages: messages,
                                           existingSummary: "",
                                           existingCovered: 0,
                                           budget: 8_000,
                                           taskDigest: nil)
        #expect(plan.messages.count == 2)
        #expect(plan.summary.isEmpty)
        #expect(plan.usage.compressed == false)
        #expect(plan.coveredMessageCount == 0)
    }

    @Test("超长历史：保留最近消息，较早消息进入摘要")
    func longHistoryIsCompressed() {
        var messages: [AIConversationMessage] = []
        for index in 0..<40 {
            messages.append(message(.user, "第 \(index) 轮：请继续检查服务器负载与进程情况。"))
            messages.append(message(.assistant, "## 核心结论\n第 \(index) 轮检查完成，负载 \(index)%。"))
        }
        let plan = AIContextCompactor.plan(messages: messages,
                                           existingSummary: "",
                                           existingCovered: 0,
                                           budget: 512,
                                           taskDigest: nil)
        #expect(plan.messages.count >= AIContextCompactor.minimumRecentMessages)
        #expect(plan.messages.count < messages.count)
        #expect(plan.usage.compressed)
        #expect(plan.coveredMessageCount == messages.count - plan.messages.count)
        #expect(plan.summary.isEmpty == false)
        // 摘要必须包含最初目标，避免长期目标被挤掉
        #expect(plan.summary.contains("最初目标"))
        // 原始消息不被修改
        #expect(messages.count == 80)
    }

    @Test("已摘要部分不重复追加")
    func existingSummaryIsNotDuplicated() {
        let messages = [message(.user, "目标：检查 nginx")]
            + (0..<20).map { message(.assistant, String(repeating: "详细分析内容。", count: 20) + "\($0)") }
        let first = AIContextCompactor.plan(messages: messages,
                                            existingSummary: "",
                                            existingCovered: 0,
                                            budget: 512,
                                            taskDigest: nil)
        let second = AIContextCompactor.plan(messages: messages,
                                             existingSummary: first.summary,
                                             existingCovered: first.coveredMessageCount,
                                             budget: 512,
                                             taskDigest: nil)
        #expect(second.summary.count >= first.summary.count)
        #expect(second.coveredMessageCount == first.coveredMessageCount)
    }

    @Test("任务摘要单独计入并标记存在")
    func taskDigestIsTracked() {
        let digest = "[任务记录摘要]\n- 任务：检查 nginx｜状态：执行成功"
        let plan = AIContextCompactor.plan(messages: [message(.user, "继续")],
                                           existingSummary: "",
                                           existingCovered: 0,
                                           budget: 8_000,
                                           taskDigest: digest)
        #expect(plan.usage.hasTaskDigest)
        #expect(plan.usage.usedTokens >= AIContextCompactor.estimateTokens(digest))
    }

    @Test("最近消息至少保留最小条数，保证当前任务上下文不丢")
    func recentMinimumIsRespected() {
        let messages = (0..<10).map { message(.assistant, String(repeating: "很长的历史结论。", count: 50) + "\($0)") }
        let plan = AIContextCompactor.plan(messages: messages,
                                           existingSummary: "",
                                           existingCovered: 0,
                                           budget: 512,
                                           taskDigest: nil)
        #expect(plan.messages.count >= AIContextCompactor.minimumRecentMessages)
    }
}
