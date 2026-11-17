import Testing
import Foundation
import SwiftTerm
@testable import TermFlow

/// 终端颜色与语义高亮：ANSI SGR 解析、主题色板、识别规则边界
@MainActor
struct TerminalColorTests {

    // MARK: - ANSI 渲染（SwiftTerm 解析层）

    private final class NullDelegate: TerminalDelegate {
        func showCursor(source: Terminal) {}
        func hideCursor(source: Terminal) {}
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
        func sizeChanged(source: Terminal) {}
    }

    private func terminal() -> Terminal {
        Terminal(delegate: NullDelegate(), options: TerminalOptions(cols: 80, rows: 4))
    }

    private func fg(_ t: Terminal, col: Int, row: Int = 0) -> Attribute.Color? {
        t.getCharData(col: col, row: row)?.attribute.fg
    }

    @Test func ANSI16色与重置() {
        let t = terminal()
        t.feed(text: "\u{1B}[31mR\u{1B}[32mG\u{1B}[34mB\u{1B}[0mX")
        #expect(fg(t, col: 0) == .ansi256(code: 1))
        #expect(fg(t, col: 1) == .ansi256(code: 2))
        #expect(fg(t, col: 2) == .ansi256(code: 4))
        #expect(fg(t, col: 3) == .defaultColor)
    }

    @Test func ANSI256色() {
        let t = terminal()
        t.feed(text: "\u{1B}[38;5;196mX")
        #expect(fg(t, col: 0) == .ansi256(code: 196))
    }

    @Test func TrueColor24位() {
        let t = terminal()
        t.feed(text: "\u{1B}[38;2;255;100;50mX")
        #expect(fg(t, col: 0) == .trueColor(red: 255, green: 100, blue: 50))
    }

    @Test func 样式属性粗体斜体下划线() {
        let t = terminal()
        t.feed(text: "\u{1B}[1;4mX")
        let attrs = t.getCharData(col: 0, row: 0)?.attribute.style
        #expect(attrs?.contains(.bold) == true)
        #expect(attrs?.contains(.underline) == true)
    }

    @Test func 背景色与重置() {
        let t = terminal()
        t.feed(text: "\u{1B}[44mX\u{1B}[0mY")
        #expect(t.getCharData(col: 0, row: 0)?.attribute.bg == .ansi256(code: 4))
        #expect(t.getCharData(col: 1, row: 0)?.attribute.bg == .defaultColor)
    }

    // MARK: - 主题

    @Test func 内置主题完整且对比度合理() {
        #expect(TerminalTheme.builtins.count >= 8)
        for theme in TerminalTheme.builtins {
            #expect(theme.ansi.count == 16, "\(theme.name) ANSI 必须 16 色")
            #expect(theme.foregroundContrast >= 3.0, "\(theme.name) 前景/背景对比度过低")
        }
        let names = Set(TerminalTheme.builtins.map(\.name))
        #expect(names.isSuperset(of: [
            "TermFlow Dark", "Dracula", "Nord", "Solarized Dark",
            "Solarized Light", "One Dark", "GitHub Dark", "Monokai",
        ]))
    }

    @Test func 自定义色板覆盖主题() {
        var palette = TerminalPaletteOverride(theme: TerminalTheme.termFlowDark)
        palette.background = TerminalTheme.RGB(1, 2, 3)
        palette.ansi[1] = TerminalTheme.RGB(9, 8, 7)
        let merged = TerminalTheme.termFlowDark.applying(palette)
        #expect(merged.background == TerminalTheme.RGB(1, 2, 3))
        #expect(merged.ansi[1] == TerminalTheme.RGB(9, 8, 7))
        #expect(merged.ansi[2] == TerminalTheme.termFlowDark.ansi[2])
    }

    // MARK: - 语义识别

    private func categories(_ text: String, enabled: Set<HighlightCategory> = Set(HighlightCategory.allCases)) -> [HighlightCategory] {
        SemanticHighlighter.spans(in: text, enabled: enabled)
            .map(\.category)
    }

    @Test func 识别IPv4() {
        #expect(categories("connect 192.168.1.10:22").contains(.ip))
        #expect(!categories("version 1.2.3.4 build").contains(.ip))
        #expect(!categories("v1.2.3.4").contains(.ip))
    }

    @Test func 识别URL并去掉尾部标点() {
        let text = "see https://example.com/a?b=1, next"
        let spans = SemanticHighlighter.spans(in: text, enabled: [.url])
        #expect(spans.count == 1)
        if let span = spans.first {
            let url = (text as NSString).substring(with: span.range)
            #expect(url == "https://example.com/a?b=1")
        }
    }

    @Test func 识别路径() {
        #expect(categories("open /var/log/nginx/access.log").contains(.path))
        #expect(categories("cd ~/Documents/project").contains(.path))
        // URL 内的路径不重复标记
        let spans = SemanticHighlighter.spans(in: "https://example.com/var/log", enabled: [.url, .path])
        #expect(spans.count == 1)
        #expect(spans.first?.category == .url)
    }

    @Test func 识别错误警告成功() {
        let text = "ERROR failed WARNING retry SUCCESS done"
        let all = categories(text)
        #expect(all.contains(.error))
        #expect(all.contains(.warning))
        #expect(all.contains(.success))
        // 小写普通单词不误判
        #expect(!categories("an error occurred").contains(.error))
    }

    @Test func 识别时间戳与哈希() {
        #expect(categories("2026-11-05 12:00:00").contains(.timestamp))
        #expect(categories("commit a1b2c3d4e5").contains(.hash))
        #expect(!categories("port 1234567").contains(.hash))
        // 时间不被 IPv6 误判
        #expect(!categories("at 12:00:00").contains(.ip))
    }

    @Test func 关闭类别不再识别() {
        #expect(categories("192.168.1.10", enabled: []).isEmpty)
        #expect(!categories("192.168.1.10", enabled: [.url]).contains(.ip))
    }

    @Test func 跨行独立处理() {
        let line1 = "192.168.1.10"
        let line2 = "ERROR"
        #expect(SemanticHighlighter.spans(in: line1, enabled: [.ip]).count == 1)
        #expect(SemanticHighlighter.spans(in: line2, enabled: [.error]).count == 1)
    }
}
