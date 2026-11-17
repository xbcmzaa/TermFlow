import Testing
import Foundation
import AppKit
@testable import SwiftTerm
@testable import TermFlow

/// 语义交互层验收：fork 命中测试（termFlowHitTest）、语义右键菜单、
/// 复制动作、大输出渲染性能冒烟（真实桥 + 500 行不重复日志）
@MainActor
struct SemanticInteractionTests {

    private let allCategories: Set<HighlightCategory> = Set(HighlightCategory.allCases)

    private func makeView() -> TermFlowTerminalView {
        TermFlowTerminalView(frame: NSRect(x: 0, y: 0, width: 640, height: 320),
                             font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                             options: TerminalOptions.default)
    }

    /// (col, row) → 视图内坐标（与 calculateMouseHitLocked 的行几何一致：
    /// col = x/cellW，row = (frame.height - y)/cellH）
    private func point(for col: Int, row: Int, in view: TerminalView) -> CGPoint {
        let cell = view.cellDimension ?? CGSize(width: 7.2, height: 14.4)
        return CGPoint(x: (CGFloat(col) + 0.5) * cell.width,
                       y: view.frame.height - (CGFloat(row) + 0.5) * cell.height)
    }

    // MARK: - fork 命中测试

    @Test func hitTestReturnsRowTextAndOffset() {
        let view = makeView()
        view.feed(text: "ERROR plain 10.20.30.40\r\n")

        // 命中 "10.20.30.40" 首列（col 12）
        let ipHit = view.termFlowHitTest(at: point(for: 12, row: 0, in: view))
        #expect(ipHit != nil)
        guard let ipHit else { return }
        let lineText = ipHit.lineText as NSString
        #expect(lineText.range(of: "ERROR plain 10.20.30.40").location == 0)
        #expect(ipHit.utf16Offset == 12)

        // 命中行首 "ERROR"（col 0）
        let errHit = view.termFlowHitTest(at: point(for: 0, row: 0, in: view))
        #expect(errHit?.utf16Offset == 0)

        // 命中行尾空白格：文本一致、偏移在合法范围
        let tailHit = view.termFlowHitTest(at: point(for: 60, row: 0, in: view))
        #expect(tailHit != nil)
        #expect(tailHit!.utf16Offset == 60)
        #expect(tailHit!.lineText == ipHit.lineText)
    }

    @Test func hitTestReturnsNilForWideCharacterRows() {
        let view = makeView()
        view.feed(text: "中文混排 ERROR log\r\n")
        #expect(view.termFlowHitTest(at: point(for: 8, row: 0, in: view)) == nil)
    }

    // MARK: - 语义右键菜单

    @Test func contextMenuOffersURLActions() {
        let view = makeView()
        view.feed(text: "download from https://example.com/a.tar.gz now\r\n")
        // "download from " = 14 字符，URL 起始 col 14
        let menu = view.buildContextMenu(at: point(for: 17, row: 0, in: view),
                                         enabled: allCategories)
        let titles = menu.items.map(\.title)
        #expect(titles.contains("打开链接"))
        #expect(titles.contains("复制链接 \"https://example.com/a.tar.gz\""))

        let openItem = menu.items.first { $0.title == "打开链接" }
        #expect(openItem?.representedObject as? String == "https://example.com/a.tar.gz")
    }

    @Test func contextMenuOffersIPCopy() {
        let view = makeView()
        view.feed(text: "connect to 10.20.30.40 failed\r\n")
        // "connect to " = 11 字符，IP 起始 col 11
        let menu = view.buildContextMenu(at: point(for: 13, row: 0, in: view),
                                         enabled: allCategories)
        let titles = menu.items.map(\.title)
        #expect(titles.contains("复制 IP \"10.20.30.40\""))
    }

    @Test func contextMenuFallsBackToStandardItems() {
        let view = makeView()
        view.feed(text: "hello world nothing here\r\n")
        let menu = view.buildContextMenu(at: point(for: 3, row: 0, in: view),
                                         enabled: allCategories)
        let titles = menu.items.map(\.title)
        // 无选区时标准项只有 粘贴 / 全选；未命中语义则无语义项
        #expect(titles.contains("粘贴"))
        #expect(titles.contains("全选"))
        #expect(!titles.contains("复制"))
        #expect(!titles.contains { $0.contains("链接") || $0.contains("IP") })
    }

    @Test func contextMenuRespectsDisabledCategories() {
        let view = makeView()
        view.feed(text: "download from https://example.com/a.tar.gz now\r\n")
        let menu = view.buildContextMenu(at: point(for: 17, row: 0, in: view),
                                         enabled: [])
        let titles = menu.items.map(\.title)
        #expect(!titles.contains("打开链接"))
        #expect(!titles.contains { $0.hasPrefix("复制链接") })
        #expect(titles.contains("粘贴"))
    }

    // MARK: - 复制动作（真实写入系统剪贴板）

    @Test func copyActionWritesFragmentToPasteboard() {
        let view = makeView()
        view.feed(text: "connect to 10.20.30.40 failed\r\n")
        let menu = view.buildContextMenu(at: point(for: 13, row: 0, in: view),
                                         enabled: allCategories)
        guard let item = menu.items.first(where: { $0.title.hasPrefix("复制 IP") }),
              let action = item.action else {
            Issue.record("缺少复制 IP 菜单项")
            return
        }
        _ = view.perform(action, with: item)
        #expect(NSPasteboard.general.string(forType: .string) == "10.20.30.40")
    }

    // MARK: - 渲染性能冒烟（真实桥 + 500 行不重复日志 → 整屏 attributed + plain 双路径）

    @Test func largeOutputRenderPerformanceSmoke() {
        let suite = "perf-bridge-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let settings = TerminalSettings(defaults: defaults)
        let theme = TerminalTheme.builtin(id: TerminalTheme.termFlowDark.id)
        let bridge = SemanticHighlightBridge(settings: settings, theme: theme)

        let view = makeView()
        view.semanticHighlightProvider = bridge
        // 500 行互不重复：每行都要走一次完整识别（缓存未命中最坏情况）
        for i in 0..<500 {
            view.feed(text: "2026-11-05 10:23:45 ERROR host-\(i) 10.20.\(i % 256).40 "
                + "https://example.com/file-\(i) /var/log/app-\(i).log\r\n")
        }

        guard let term = view.terminal else {
            Issue.record("terminal 不可用")
            return
        }
        let context = SnapshotRenderContext(viewState: FrameViewState(view: view),
                                            style: .empty,
                                            ansiColors: term.ansiColors,
                                            cols: term.cols)
        let top = term.displayBuffer.yDisp
        let rowCount = term.rows

        term.terminalLock.lock()
        defer { term.terminalLock.unlock() }
        let start = Date()
        for row in top..<(top + rowCount) {
            guard row < term.displayBuffer.lines.count else { break }
            let line = term.displayBuffer.lines[row]
            let snapshotRow = TerminalSnapshot.Row(source: line, borrowing: true)
            _ = view.textBuilder.buildAttributedString(row: snapshotRow, absoluteRow: row,
                                                       context: context)
            _ = view.textBuilder.plainRow(row: snapshotRow, absoluteRow: row, context: context)
        }
        let elapsed = Date().timeIntervalSince(start)

        // 宽松阈值防抖动：一屏（含识别缓存未命中）双路径构建应在毫秒级，
        // 超过 2 秒视为性能劣化
        #expect(elapsed < 2.0)
    }
}
