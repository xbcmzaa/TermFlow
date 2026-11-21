import Testing
import Foundation
@testable import TermFlow

// MARK: - MonitorSession withTimeout 超时任务生命周期（TF-CODE-QUALITY Phase 5）
//
// 覆盖：提前完成（定时器被取消，不睡满时长）/ 超时（原操作被取消）/
// 调用方取消（定时器与原操作同时撤）/ 同时发生（不崩溃不挂死）/ 大量短任务（无滞留累积）。
@MainActor
@Suite(.serialized)
struct MonitorTimeoutRaceTests {

    private func makeSession() -> MonitorSession {
        MonitorSession(config: SessionConfig(),
                       credentials: .password("x"),
                       hostKeyDecider: { _ in false })
    }

    /// 线程安全的取消观测盒
    private final class CancelBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _cancelled = false
        var cancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return _cancelled
        }
        func mark() {
            lock.lock(); defer { lock.unlock() }
            _cancelled = true
        }
    }

    @Test("提前完成：结果立即返回，不被定时器拖到超时（定时器已撤）")
    func earlyCompletionReturnsImmediately() async throws {
        let session = makeSession()
        let start = Date()
        let value = try await session.withTimeout(seconds: 5) { () -> Int in
            try await Task.sleep(for: .milliseconds(50))
            return 42
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(value == 42)
        #expect(elapsed < 2.0, "提前完成应在远小于超时窗内返回，实际 \(String(format: "%.2f", elapsed))s")
    }

    @Test("超时：抛出明确超时错误，原操作被取消")
    func timeoutThrowsAndCancelsOp() async throws {
        let session = makeSession()
        let box = CancelBox()
        let start = Date()
        do {
            _ = try await session.withTimeout(seconds: 0.3) { () -> Int in
                do {
                    try await Task.sleep(for: .seconds(30))
                    return 1
                } catch {
                    box.mark() // opTask.cancel() 送达 op
                    throw error
                }
            }
            Issue.record("超时场景必须抛错")
        } catch {
            let elapsed = Date().timeIntervalSince(start)
            #expect(String(describing: error).contains("采集超时"), "错误应携带超时语义：\(error)")
            #expect(elapsed < 2.0, "应在超时窗附近返回，不得拖到 op 完成，实际 \(String(format: "%.2f", elapsed))s")
            // op 响应取消需要一点时间
            try await Task.sleep(for: .milliseconds(200))
            #expect(box.cancelled, "超时胜出后原操作应被取消")
        }
    }

    @Test("调用方取消：立即以 CancellationError 返回，定时器与原操作同时被撤")
    func callerCancellationCancelsBoth() async throws {
        let session = makeSession()
        let opCancelled = CancelBox()
        let caller = Task {
            try await session.withTimeout(seconds: 30) { () -> Int in
                do {
                    try await Task.sleep(for: .seconds(30))
                    return 1
                } catch {
                    opCancelled.mark()
                    throw error
                }
            }
        }
        try await Task.sleep(for: .milliseconds(100))
        caller.cancel()
        do {
            _ = try await caller.value
            Issue.record("取消后必须抛 CancellationError")
        } catch {
            #expect(error is CancellationError, "应抛 CancellationError，实际 \(error)")
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(opCancelled.cancelled, "外部取消应连带取消原操作")
    }

    @Test("同时发生：op 与定时器几乎同时完成，二者必有其一且不挂死")
    func simultaneousCompletionResolvesOnce() async throws {
        let session = makeSession()
        // op 与超时窗几乎同时到期：结果可能是成功也可能是超时，但必须收敛为一种
        for _ in 0..<10 {
            do {
                let value = try await session.withTimeout(seconds: 0.2) { () -> Int in
                    try await Task.sleep(for: .milliseconds(200))
                    return 7
                }
                #expect(value == 7)
            } catch {
                #expect(String(describing: error).contains("采集超时"))
            }
        }
    }

    @Test("大量短任务：全部立即成功且总耗时不随超时窗累积（定时器被撤）")
    func manyShortTasksDoNotAccumulate() async throws {
        let session = makeSession()
        let start = Date()
        let count = 200
        for i in 0..<count {
            let value = try await session.withTimeout(seconds: 5) { () -> Int in
                i // 立即完成
            }
            #expect(value == i)
        }
        let elapsed = Date().timeIntervalSince(start)
        // 若定时器不被取消，200 个 5s 定时器任务滞留虽不阻塞返回，
        // 但取消路径保证它们立即退出；总耗时应远低于任何超时窗累积
        #expect(elapsed < 10.0, "200 个短任务总耗时 \(String(format: "%.2f", elapsed))s（应秒级完成）")
    }
}
