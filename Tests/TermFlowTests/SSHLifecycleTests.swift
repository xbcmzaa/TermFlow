import Testing
import Foundation
@testable import TermFlow

// MARK: - SSH 连接生命周期（TF-CODE-QUALITY Phase 2）
//
// 分三层测试：
// 1. IdleDisconnectPolicy 纯函数（用户活动 vs 服务器输出 vs 受保护任务）；
// 2. TerminalSession 空闲评估集成（DEBUG 钩子注入时钟与相位）；
// 3. 重连上限 / 用户停止重连（真实连接路径：127.0.0.1:1 立即拒绝，退避真实计时）。
@Suite(.serialized)
@MainActor
struct SSHLifecycleTests {

    // MARK: A. IdleDisconnectPolicy 纯函数

    private func policy(timeout: Int = 60,
                        lead: Int = 30,
                        protected: Bool = false) -> IdleDisconnectPolicy {
        IdleDisconnectPolicy(timeoutSeconds: timeout,
                             warningLeadSeconds: lead,
                             protectedTaskRunning: protected)
    }

    @Test("关闭（0 分钟）时永不评估断开")
    func disabledPolicyNeverDisconnects() {
        let p = policy(timeout: 0)
        #expect(p.evaluate(lastUserActivity: Date(timeIntervalSinceNow: -3_600), now: Date()) == .none)
    }

    @Test("刚有用户活动：不预警不断开")
    func freshActivityKeepsQuiet() {
        let p = policy()
        #expect(p.evaluate(lastUserActivity: Date(timeIntervalSinceNow: -10), now: Date()) == .none)
    }

    @Test("进入预警窗口：给出剩余秒数")
    func warningWindowEmitsRemaining() {
        let p = policy(timeout: 60, lead: 30)
        let action = p.evaluate(lastUserActivity: Date(timeIntervalSinceNow: -40), now: Date())
        guard case .warn(let remaining) = action else {
            Issue.record("应进入预警，实际 \(action)")
            return
        }
        #expect(remaining <= 30 && remaining > 0)
    }

    @Test("空闲达到阈值：断开")
    func thresholdReachedDisconnects() {
        let p = policy(timeout: 60)
        #expect(p.evaluate(lastUserActivity: Date(timeIntervalSinceNow: -61), now: Date()) == .disconnect)
    }

    @Test("受保护任务期间暂缓断开（且不触发预警）")
    func protectedTaskDefersDisconnect() {
        let p = policy(protected: true)
        #expect(p.evaluate(lastUserActivity: Date(timeIntervalSinceNow: -3_600), now: Date()) == .none,
                "超时也暂缓")
        #expect(p.evaluate(lastUserActivity: Date(timeIntervalSinceNow: -40), now: Date()) == .none,
                "预警窗口内也不预警")
    }

    // MARK: B. TerminalSession 空闲评估集成

    private func makeSession() -> TerminalSession {
        var config = SessionConfig()
        config.name = "空闲机"
        config.host = "127.0.0.1"
        config.port = 1
        config.auth = .key
        config.keyPath = "/nonexistent/id_ed25519"
        return TerminalSession(
            config: config,
            credentials: .keyFile(config.keyPath, passphrase: nil),
            hostKeyDecider: { _ in true }
        )
    }

    @Test("send（用户活动）重置空闲计时；emit（服务器输出）不重置")
    func userActivityVsServerOutput() {
        let session = makeSession()
        let before = Date()
        session.debugSetLastUserActivity(before)
        // 服务器输出：走 emit 路径，不得重置
        session.debugEmitOutput(Array("server output".utf8))
        #expect(session.debugLastUserActivityAt == before, "服务器输出不重置空闲计时")
        // 用户输入：走 send 路径，重置
        session.send(Array("ls\n".utf8))
        #expect(session.debugLastUserActivityAt > before, "用户输入重置空闲计时")
        session.disconnect()
    }

    @Test("空闲超时到达：安全断开并给出明确说明；之后可手动重连")
    func idleTimeoutDisconnects() {
        let session = makeSession()
        session.idleDisconnectMinutesOverride = 1
        session.debugSetPhaseForTest(.connected)
        session.debugSetLastUserActivity(Date(timeIntervalSinceNow: -120))
        session.debugCheckIdleTimeout()
        #expect(session.phase == .closed, "空闲超时应断开")
        #expect(session.idleDisconnectedMessage != nil, "断开必须有明确说明")
        #expect(session.idleWarningMessage == nil)

        // 手动重连可用（userClosed 未置位）
        session.restart()
        #expect(session.idleDisconnectedMessage == nil, "重启清除断开说明")
        session.disconnect()
    }

    @Test("进入预警窗口：显示预警不断开；用户活动立即清除预警")
    func idleWarningShownAndClearedByActivity() {
        let session = makeSession()
        session.idleDisconnectMinutesOverride = 1
        session.debugSetPhaseForTest(.connected)
        session.debugSetLastUserActivity(Date(timeIntervalSinceNow: -40))
        session.debugCheckIdleTimeout()
        #expect(session.phase == .connected, "未到阈值不断开")
        #expect(session.idleWarningMessage != nil, "预警窗口内应有提示")

        session.send(Array("echo\n".utf8))
        #expect(session.idleWarningMessage == nil, "用户活动立即清除预警")
        session.disconnect()
    }

    @Test("受保护任务进行中：暂缓断开")
    func protectedTaskDefersIdleDisconnect() {
        let session = makeSession()
        session.idleDisconnectMinutesOverride = 1
        session.protectedActivityChecker = { true }
        session.debugSetPhaseForTest(.connected)
        session.debugSetLastUserActivity(Date(timeIntervalSinceNow: -3_600))
        session.debugCheckIdleTimeout()
        #expect(session.phase == .connected, "AI 任务进行中不得断开")
        session.disconnect()
    }

    // MARK: C. 重连上限与停止重连（真实连接路径）

    @Test("达到最大重连次数：进入明确失败态，不再无限重试")
    func reconnectCapStopsRetryLoop() async throws {
        let session = makeSession()
        session.maxReconnectAttemptsOverride = 1
        session.start()
        // 127.0.0.1:1 立即拒绝 → attempt 1 → 达上限 → failed
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if case .failed = session.phase { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .failed(let message) = session.phase else {
            Issue.record("应进入失败态，实际 \(session.phase)")
            session.disconnect()
            return
        }
        #expect(message.contains("上限"), "失败原因应说明达到上限：\(message)")
        let failedPhase = session.phase
        try await Task.sleep(for: .milliseconds(800))
        #expect(session.phase == failedPhase, "达到上限后不得继续自动重试")
        session.disconnect()
    }

    @Test("用户停止重连：立即进入失败态且不再自动重试；手动重启可用")
    func stopReconnectingIsFinal() async throws {
        let session = makeSession()
        session.maxReconnectAttemptsOverride = 0  // 不限，确保处于重连循环
        session.start()
        // 等待进入重连相位（第 1 次重试的退避等待期）
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if case .reconnecting = session.phase { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .reconnecting = session.phase else {
            Issue.record("应处于重连中，实际 \(session.phase)")
            session.disconnect()
            return
        }

        session.stopReconnecting()
        let stopDeadline = Date().addingTimeInterval(2)
        while Date() < stopDeadline {
            if case .failed = session.phase { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        guard case .failed(let message) = session.phase else {
            Issue.record("停止后应进入失败态，实际 \(session.phase)")
            session.disconnect()
            return
        }
        #expect(message.contains("停止"), "失败原因应说明是用户停止：\(message)")

        // 不再自动重试：状态保持 failed
        try await Task.sleep(for: .milliseconds(800))
        guard case .failed = session.phase else {
            Issue.record("停止后不得自动重试")
            session.disconnect()
            return
        }

        // 手动重启可用
        session.restart()
        let restartDeadline = Date().addingTimeInterval(3)
        while Date() < restartDeadline {
            if session.phase == .connecting { break }
            if case .reconnecting = session.phase { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(session.phase != .failed("已停止自动重连"), "手动重启清除了停止标记")
        session.disconnect()
    }
}
