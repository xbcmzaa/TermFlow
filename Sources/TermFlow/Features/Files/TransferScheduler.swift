import Foundation

// MARK: - 传输调度器（TF-FMTS）
//
// 职责（见 ADR-009）：
//  - 全局有界并发（默认 3，可配 1…6）；
//  - 同一目标路径串行（避免两个任务并发写同一文件）；
//  - FIFO 公平性：按入队顺序放行。
//
// 实现取舍：使用 60ms 轮询而非 continuation 队列。
// 理由：`acquire` 可能被 Task 取消（用户立即取消排队任务），continuation 方案
// 在取消路径上容易泄漏挂起者；轮询实现无泄漏风险，且任务数量级为几十，开销可忽略。
// 放行延迟上限 60ms，对文件传输无感知影响。

actor TransferScheduler {

    private struct Waiter {
        let jobID: UUID
        let targetKey: String
        let sequence: UInt64
    }

    private var maxConcurrent: Int
    private var active: [UUID: String] = [:]      // jobID -> targetKey
    private var waiting: [Waiter] = []
    private var nextSequence: UInt64 = 0

    init(maxConcurrent: Int = 3) {
        self.maxConcurrent = max(1, min(maxConcurrent, 8))
    }

    /// 排队并等待放行。返回 false 表示等待期间被取消（调用方应清理并退出）。
    func acquire(jobID: UUID, targetKey: String) async -> Bool {
        nextSequence += 1
        let waiter = Waiter(jobID: jobID, targetKey: targetKey, sequence: nextSequence)
        waiting.append(waiter)

        while true {
            if Task.isCancelled {
                waiting.removeAll { $0.jobID == jobID }
                return false
            }
            if let index = waiting.firstIndex(where: { $0.jobID == jobID }),
               canStart(waiting[index]) {
                waiting.remove(at: index)
                active[jobID] = targetKey
                return true
            }
            try? await Task.sleep(for: .milliseconds(60))
        }
    }

    /// 释放许可（任务结束/失败/取消都必须调用）
    func release(jobID: UUID) {
        active[jobID] = nil
    }

    /// 调度器视角的运行数（诊断/测试用）
    func activeCount() -> Int { active.count }

    func waitingCount() -> Int { waiting.count }

    /// 运行期调整并发（设置页修改后生效，不中断已运行任务）
    func setMaxConcurrent(_ value: Int) {
        maxConcurrent = max(1, min(value, 8))
    }

    /// 当前并发上限（诊断/测试用）
    func currentMaxConcurrent() -> Int { maxConcurrent }

    // MARK: - 放行判定

    private func canStart(_ waiter: Waiter) -> Bool {
        guard active.count < maxConcurrent else { return false }
        // 同目标串行：已有任务占用同一目标路径则等待
        guard !active.values.contains(waiter.targetKey) else { return false }
        // 严格 FIFO：只允许队首（队首若因目标冲突等待，后续任务一并等待，
        // 以公平性换取“不会让大目录任务永远插不上队”）
        return waiting.first?.jobID == waiter.jobID
    }
}
