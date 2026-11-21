import Foundation

// MARK: - SSH 空闲自动断开策略（TF-CODE-QUALITY Phase 2）
//
// 决策边界（任务书 §2.2）：
// - **用户活动**：键盘输入、粘贴（都经 TerminalSession.send 进泵）——重置空闲计时。
// - **非用户活动**：服务器持续输出、监控轮询、心跳包、后台自动刷新、传输进度更新
//   （都走 emit / 独立连接）——**不重置**空闲计时。
// - 受保护的前台任务（AI 运维任务进行中 / 待审批）期间暂缓断开，但**不重置**计时：
//   保护解除后若仍超时，下一次评估照常断开。
// - 断开前 warningLeadSeconds 秒给出明确预警；任意用户活动即取消预警。

/// 纯函数决策器：无状态、可单测；TerminalSession 每 5 秒评估一次。
struct IdleDisconnectPolicy: Equatable, Sendable {

    /// 空闲断开阈值（秒；<= 0 = 关闭自动断开）
    let timeoutSeconds: Int
    /// 断开前预警提前量（秒）
    let warningLeadSeconds: Int
    /// 是否存在必须保护的前台任务（进行中 / 待审批）
    let protectedTaskRunning: Bool

    enum Action: Equatable, Sendable {
        /// 继续观察
        case none
        /// 预警：剩余秒数后自动断开
        case warn(remainingSeconds: Int)
        /// 立即安全断开
        case disconnect
    }

    /// - Parameters:
    ///   - lastUserActivity: 最后一次用户活动时刻（send 路径维护）
    ///   - now: 本次评估时刻
    func evaluate(lastUserActivity: Date, now: Date) -> Action {
        guard timeoutSeconds > 0 else { return .none }
        if protectedTaskRunning { return .none }
        let idle = now.timeIntervalSince(lastUserActivity)
        guard idle >= Double(timeoutSeconds) else {
            if warningLeadSeconds > 0 {
                let remaining = timeoutSeconds - Int(idle)
                if remaining <= warningLeadSeconds {
                    return .warn(remainingSeconds: max(remaining, 1))
                }
            }
            return .none
        }
        return .disconnect
    }
}
