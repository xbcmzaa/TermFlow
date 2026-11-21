import Testing
import AppKit
import SwiftTerm
@testable import TermFlow

/// 多视图输出吞吐基准（TF-SSH-MULTIVIEW §10.5）
///
/// 只打印数据、不做阈值断言：VT 解析耗时随机器差异大，写死阈值只会制造假红。
/// 口径：4 块 TerminalView 各喂 1000 段 × 1KB（≈4MB 总输出），统计纯解析 + 换行重排耗时。
/// 真机 4 路并发输出的端到端数据需真实服务器，见验收文档「未验证项」。
@Suite(.serialized)
@MainActor
struct MultiviewPerformanceTests {

    @Test("吞吐基准：4 块 TerminalView 各 1MB 输出")
    func fourPaneThroughput() {
        _ = NSApplication.shared
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let views = (0..<4).map { _ in
            TermFlowTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 480),
                                 font: font, options: .default)
        }
        // 1KB 一行（带 CRLF，逼出换行与滚动）
        let line = String(repeating: "a", count: 1000) + "\r\n"
        let chunk = Array(line.utf8)
        let rounds = 1000

        let start = Date()
        for view in views {
            for _ in 0..<rounds {
                view.feed(byteArray: chunk[...])
            }
        }
        let elapsed = Date().timeIntervalSince(start)
        let totalBytes = views.count * rounds * chunk.count
        let mb = Double(totalBytes) / 1_048_576
        let perMB = elapsed / max(mb, 0.0001)

        print(String(format: "[multiview-perf] panes=4 bytes=%.2fMB elapsed=%.3fs throughput=%.1fMB/s perMB=%.3fs",
                     mb, elapsed, mb / max(elapsed, 0.0001), perMB))
        #expect(totalBytes > 0)
    }

    /// 单块 vs 四块对比：确认耗时随块数线性增长（没有共享状态导致的 N² 退化）
    @Test("吞吐基准：单块 vs 四块，确认线性")
    func singleVersusFourPanes() {
        _ = NSApplication.shared
        let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let line = String(repeating: "b", count: 500) + "\r\n"
        let chunk = Array(line.utf8)
        let rounds = 600

        func measure(panes: Int) -> TimeInterval {
            let views = (0..<panes).map { _ in
                TermFlowTerminalView(frame: NSRect(x: 0, y: 0, width: 600, height: 400),
                                     font: font, options: .default)
            }
            let start = Date()
            for view in views {
                for _ in 0..<rounds { view.feed(byteArray: chunk[...]) }
            }
            return Date().timeIntervalSince(start)
        }

        let one = measure(panes: 1)
        let four = measure(panes: 4)
        print(String(format: "[multiview-perf] 1 pane=%.3fs 4 panes=%.3fs ratio=%.2f（线性应≈4）",
                     one, four, four / max(one, 0.0001)))
        #expect(one > 0 && four > 0)
    }
}
