import Foundation

// MARK: - 工具执行入口协议
//
// AIAssistantStore 只依赖协议：没有执行器时仍保持 Phase 6 的普通对话与上下文注入行为。
// 生产实现为 AIOpsCoordinator；测试可注入假执行器验证消息状态机。

@MainActor
protocol AITaskRunning: AnyObject {
    /// 当前对话是否具备进入工具执行的条件：
    /// 访问模式允许变更 + Provider/模型支持工具调用 + 目标服务器绑定已确认。
    func canHandleTools(conversationID: UUID,
                        provider: AIProviderConfig,
                        model: AIModelConfig,
                        mode: AIApprovalMode) -> Bool

    /// 最近一次 canHandleTools 判定失败的原因（nil = 未失败或无信息）
    var lastToolBlockedReason: String? { get }

    /// 运行工具循环。返回最终回答的流式事件；任务进度通过协调器发布。
    func run(conversationID: UUID,
             assistantMessageID: UUID?,
             generationID: UUID?,
             provider: AIProviderConfig,
             model: AIModelConfig,
             userText: String,
             history: [AIChatMessage],
             mode: AIApprovalMode,
             contextPayload: AIContextPayload?) -> AsyncThrowingStream<AIStreamEvent, Error>
}

extension AITaskRunning {
    /// 假执行器（测试）无需提供细节原因
    var lastToolBlockedReason: String? { nil }

    /// 兼容旧调用点：不携带消息归属（新代码应显式传 assistantMessageID/generationID）。
    func run(conversationID: UUID,
             provider: AIProviderConfig,
             model: AIModelConfig,
             userText: String,
             history: [AIChatMessage],
             mode: AIApprovalMode,
             contextPayload: AIContextPayload?) -> AsyncThrowingStream<AIStreamEvent, Error> {
        run(conversationID: conversationID,
            assistantMessageID: nil,
            generationID: nil,
            provider: provider,
            model: model,
            userText: userText,
            history: history,
            mode: mode,
            contextPayload: contextPayload)
    }
}
