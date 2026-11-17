import Testing
import Foundation
import AppKit
@testable import SwiftTerm

/// TermFlow fork 渲染层验收：语义着色只作用于默认前景文本，
/// ANSI 显式颜色优先且不被覆盖；属性串路径与 Metal plainRow 路径分别验证。
///
/// 直接驱动 fork 内部渲染入口（@testable），不经过真实 Metal 设备：
/// - buildAttributedStringLocked：CoreText/属性串回退路径
/// - SnapshotTextBuilder.plainRow：Metal 纯 ASCII 快速路径（App 实际默认路径）
@MainActor
struct SemanticRenderIntegrationTests {

    /// 固定 provider：把行内 "ERROR" 标记为洋红（含下划线），其余不识别
    final class ErrorPinkProvider: TerminalSemanticHighlightProvider {
        func semanticSpans(forLine text: String, absoluteRow: Int) -> [TerminalSemanticSpan] {
            let ns = text as NSString
            let range = ns.range(of: "ERROR")
            guard range.location != NSNotFound else { return [] }
            return [TerminalSemanticSpan(range: range, red: 255, green: 20, blue: 147,
                                         underline: true)]
        }
    }

    /// provider 语义色：sRGB (1.0, 20/255, 147/255)
    private static let pink = (red: CGFloat(1.0), green: CGFloat(20.0 / 255.0), blue: CGFloat(147.0 / 255.0))
    /// PlainColor.rgb 打包：红在低字节，然后绿、蓝
    private static let pinkPacked: UInt32 = 255 | UInt32(20) << 8 | UInt32(147) << 16

    private func makeView(provider: (any TerminalSemanticHighlightProvider)?) -> TerminalView {
        let view = TerminalView(
            frame: NSRect(x: 0, y: 0, width: 640, height: 320),
            font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
            options: TerminalOptions.default)
        view.semanticHighlightProvider = provider
        return view
    }

    /// 拼接一行所有 segment 的属性串（行内按列顺序）
    private func combined(_ info: ViewLineInfo) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for segment in info.segments {
            result.append(segment.attributedString)
        }
        return result
    }

    private func foreground(at index: Int, of string: NSAttributedString) -> NSColor {
        guard let color = string.attribute(.foregroundColor, at: index,
                                           effectiveRange: nil) as? NSColor else {
            Issue.record("缺少 foregroundColor 属性")
            return .textColor
        }
        return color
    }

    private func components(_ color: NSColor) -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        let c = color.usingColorSpace(.deviceRGB) ?? color
        return (c.redComponent, c.greenComponent, c.blueComponent)
    }

    private func isPink(_ color: NSColor) -> Bool {
        let c = components(color)
        return abs(c.red - Self.pink.red) < 0.02
            && abs(c.green - Self.pink.green) < 0.02
            && abs(c.blue - Self.pink.blue) < 0.02
    }

    private func isSameColor(_ a: NSColor, _ b: NSColor) -> Bool {
        let x = components(a), y = components(b)
        return abs(x.red - y.red) < 0.01 && abs(x.green - y.green) < 0.01 && abs(x.blue - y.blue) < 0.01
    }

    private func buildRow(_ view: TerminalView, row: Int) -> ViewLineInfo {
        guard let term = view.terminal else {
            Issue.record("terminal 不可用")
            fatalError("terminal 不可用")
        }
        term.terminalLock.lock()
        defer { term.terminalLock.unlock() }
        return view.buildAttributedStringLocked(row: row,
                                                line: term.displayBuffer.lines[row],
                                                cols: term.cols)
    }

    // MARK: - 属性串路径：默认前景被语义色替换

    @Test func attributedPathRecolorsDefaultForegroundOnly() {
        let view = makeView(provider: ErrorPinkProvider())
        view.feed(text: "ERROR plain 10.20.30.40\r\n")

        let info = buildRow(view, row: 0)
        let line = combined(info)
        let ns = line.string as NSString
        let err = ns.range(of: "ERROR")
        let plainWord = ns.range(of: "plain")
        let ip = ns.range(of: "10.20.30.40")
        #expect(err.location != NSNotFound)
        #expect(plainWord.location != NSNotFound)
        #expect(ip.location != NSNotFound)

        // "ERROR" 命中 provider 语义色 + 下划线
        #expect(isPink(foreground(at: err.location, of: line)))
        #expect(isPink(foreground(at: err.location + 4, of: line)))
        let underline = line.attribute(.underlineStyle, at: err.location,
                                       effectiveRange: nil) as? Int
        #expect(underline == NSUnderlineStyle.single.rawValue)

        // 未识别文本保持默认前景：plain 与 IP 同色且都不是语义色
        let plainColor = foreground(at: plainWord.location, of: line)
        let ipColor = foreground(at: ip.location, of: line)
        #expect(isSameColor(plainColor, ipColor))
        #expect(!isPink(plainColor))
        #expect(!isPink(ipColor))
    }

    @Test func attributedPathKeepsAnsiExplicitColor() {
        let view = makeView(provider: ErrorPinkProvider())
        view.feed(text: "\u{001b}[32mERROR green\u{001b}[0m\r\n")

        let info = buildRow(view, row: 0)
        let line = combined(info)
        let ns = line.string as NSString
        let err = ns.range(of: "ERROR")
        let greenWord = ns.range(of: "green")
        #expect(err.location != NSNotFound)
        #expect(greenWord.location != NSNotFound)

        // ANSI 显式绿色未被语义色覆盖："ERROR" 与 "green" 同为 ANSI 绿
        let errColor = foreground(at: err.location, of: line)
        let greenColor = foreground(at: greenWord.location, of: line)
        #expect(isSameColor(errColor, greenColor))
        #expect(!isPink(errColor))

        // 行尾未着色空单元格也未被污染（仍为默认前景）
        let trailing = foreground(at: ns.length - 1, of: line)
        #expect(!isPink(trailing))
        #expect(!isSameColor(trailing, greenColor))
    }

    @Test func attributedPathWithoutProviderKeepsDefaultColor() {
        let view = makeView(provider: nil)
        view.feed(text: "ERROR plain 10.20.30.40\r\n")

        let info = buildRow(view, row: 0)
        let line = combined(info)
        let ns = line.string as NSString
        let err = ns.range(of: "ERROR")
        #expect(err.location != NSNotFound)
        #expect(!isPink(foreground(at: err.location, of: line)))
    }

    // MARK: - Metal plainRow 路径：App 实际默认渲染路径

    private func plainRow(_ view: TerminalView, row: Int) -> PlainRow? {
        guard let term = view.terminal else {
            Issue.record("terminal 不可用")
            return nil
        }
        term.terminalLock.lock()
        defer { term.terminalLock.unlock() }
        let snapshotRow = TerminalSnapshot.Row(source: term.displayBuffer.lines[row], borrowing: true)
        let context = SnapshotRenderContext(viewState: FrameViewState(view: view),
                                            style: .empty,
                                            ansiColors: term.ansiColors,
                                            cols: term.cols)
        return view.textBuilder.plainRow(row: snapshotRow, absoluteRow: row, context: context)
    }

    private func run(_ plain: PlainRow, covering col: Int) -> PlainRun? {
        plain.runs.first { $0.start <= col && col < $0.end }
    }

    @Test func metalPlainPathRecolorsDefaultForeground() {
        let view = makeView(provider: ErrorPinkProvider())
        view.feed(text: "ERROR plain 10.20.30.40\r\n")

        // 纯 ASCII 行必须走快速路径
        let plain = plainRow(view, row: 0)
        #expect(plain != nil)
        guard let plain else { return }

        // 列 0-4 = "ERROR"：前景为语义 RGB，带下划线，标记 semanticSpan
        guard let errRun = run(plain, covering: 0) else {
            Issue.record("缺少覆盖列 0 的 run")
            return
        }
        guard case .rgb(let packed) = errRun.style.foreground else {
            Issue.record("ERROR run 前景应为语义 RGB")
            return
        }
        #expect(packed == Self.pinkPacked)
        #expect(errRun.semanticSpan != nil)
        #expect(errRun.style.underline != nil)

        // 列 12-22 = "10.20.30.40"：保持默认前景，无语义标记
        guard let ipRun = run(plain, covering: 12) else {
            Issue.record("缺少覆盖列 12 的 run")
            return
        }
        if case .rgb(let packed) = ipRun.style.foreground {
            #expect(packed != Self.pinkPacked)
        }
        #expect(ipRun.semanticSpan == nil)
        #expect(ipRun.style.underline == nil)

        // "ERROR" 与 IP 之间不能被错误合并成同一 run
        #expect(errRun.end <= ipRun.start)
    }

    @Test func metalPlainPathKeepsAnsiExplicitColor() {
        let view = makeView(provider: ErrorPinkProvider())
        view.feed(text: "\u{001b}[32mERROR green\u{001b}[0m\r\n")

        let plain = plainRow(view, row: 0)
        #expect(plain != nil)
        guard let plain else { return }

        guard let errRun = run(plain, covering: 0),
              let greenRun = run(plain, covering: 6) else {
            Issue.record("缺少 ERROR / green run")
            return
        }
        // ANSI 绿色整 run 保持：颜色键一致、且不是语义 RGB
        #expect(errRun.style.foreground.key == greenRun.style.foreground.key)
        if case .rgb(let packed) = errRun.style.foreground {
            #expect(packed != Self.pinkPacked)
        }
        // ANSI run 的形状色（shapeColor）同样未被语义色替换
        if case .rgb(let shape) = errRun.style.shapeColor {
            #expect(shape != Self.pinkPacked)
        }
    }
}
