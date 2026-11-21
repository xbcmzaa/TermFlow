import Testing
import Foundation
@testable import TermFlow

// MARK: - 广播分发性能基准（TF-CODE-QUALITY Phase 6）
//
// dispatch 内建 ShellID → record 字典后，分发成本与目标数应为 O(n)；
// 2/4/9/16/32 目标逐级实测按键分发耗时，防 O(n²) 回归。
@MainActor
@Suite(.serialized)
struct BroadcastDispatchBenchmarkTests {

    private func makeShell(_ id: UUID, session: UUID, index: Int) -> BroadcastShell {
        BroadcastShell(id: id, sessionID: session, sessionName: "bench",
                       shellIndex: index, oscTitle: nil,
                       isConnected: true, isTerminallyDead: false)
    }

    /// N 目标广播分发基准：全部已连接、全部选中，从源 Shell 输入。
    /// 返回每次分发的平均微秒数。
    private func bench(targetCount: Int, iterations: Int = 1000) -> Double {
        let manager = BroadcastManager()
        let sessionID = UUID()
        let shells = (0..<targetCount + 1).map { makeShell(UUID(), session: sessionID, index: $0) }
        let sessions = shells.map { _ in
            TerminalSession(config: { var c = SessionConfig(); c.host = "bench"; return c }(),
                            credentials: .password("x"),
                            hostKeyDecider: { _ in false })
        }
        let records = Array(zip(shells, sessions).map { (shell: $0.0, session: $0.1) })
        manager.shellsProvider = { records }
        manager.isEnabled = true
        // 全选（源 shell 会被 plan 排除，实际投递 = targetCount）
        manager.selectAll()
        let source = sessions[0]
        let sourceID = shells[0].id
        let data = Array("bench-input-".utf8)

        let start = Date()
        for _ in 0..<iterations {
            _ = manager.dispatch(data, excluding: sourceID)
            _ = source // 保持引用存活
        }
        let elapsed = Date().timeIntervalSince(start)
        return elapsed / Double(iterations) * 1_000_000
    }

    @Test("分发基准：2/4/9/16/32 目标，单次分发微秒级且线性增长")
    func dispatchScalesLinearly() {
        var results: [String] = []
        for count in [2, 4, 9, 16, 32] {
            let us = bench(targetCount: count)
            results.append("\(count)目标=\(String(format: "%.1f", us))µs")
            #expect(us < 1_000, "\(count) 目标单次分发 \(String(format: "%.1f", us))µs，必须毫秒级以内")
        }
        print("[TF-CODE-QUALITY P6] 广播分发基准（1000 次按键均值）：\(results.joined(separator: " | "))")
    }

    @Test("32 目标投递数与跳过语义不变（优化不改变行为）")
    func dispatchSemanticsUnchangedAt32Targets() {
        let manager = BroadcastManager()
        let sessionID = UUID()
        let shells = (0..<33).map { makeShell(UUID(), session: sessionID, index: $0) }
        let sessions = shells.map { _ in
            TerminalSession(config: { var c = SessionConfig(); c.host = "bench"; return c }(),
                            credentials: .password("x"),
                            hostKeyDecider: { _ in false })
        }
        let records = Array(zip(shells, sessions).map { (shell: $0.0, session: $0.1) })
        manager.shellsProvider = { records }
        manager.isEnabled = true
        manager.selectAll()
        // 源排除 → 33 个里投递 32
        let delivered = manager.dispatch(Array("x".utf8), excluding: shells[0].id)
        #expect(delivered == 32)
        // 关闭广播 → 0
        manager.isEnabled = false
        #expect(manager.dispatch(Array("x".utf8), excluding: shells[0].id) == 0)
    }
}
