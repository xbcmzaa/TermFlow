import SwiftUI
import AppKit
import SwiftTerm

// MARK: - 预览卡片（统一内边距与描边，避免真实终端贴着圆角边缘）

struct TerminalPreviewCard: View {
    let theme: TerminalTheme
    var height: CGFloat = 320

    var body: some View {
        TerminalThemeLivePreview(theme: theme)
            .frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.black.opacity(0.12))
            )
    }
}

// MARK: - 预览宿主（保证主题背景始终为不透明，避免宿主视图透出系统底色）

@MainActor
final class PreviewHostView: NSView {
    let terminalView: TerminalView
    private var backgroundColor: NSColor

    override var isOpaque: Bool { true }

    init(terminalView: TerminalView, background: NSColor) {
        self.terminalView = terminalView
        self.backgroundColor = background
        super.init(frame: .zero)
        wantsLayer = true
        layer?.isOpaque = true
        layer?.backgroundColor = background.cgColor
        addSubview(terminalView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        terminalView.frame = bounds.insetBy(dx: 5, dy: 5)
    }

    /// 预览只读：不接收鼠标点击/滚动，避免误聚焦后把按键输入到预览。
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        backgroundColor.setFill()
        dirtyRect.fill()
    }

    func updateBackground(_ color: NSColor) {
        backgroundColor = color
        layer?.backgroundColor = color.cgColor
        needsDisplay = true
    }
}

// MARK: - 真实 SwiftTerm 离线预览（TF-TERMINAL-THEME-02 Phase 2）
//
// 与真实 SSH 终端共用 SwiftTerm TerminalView 与 TerminalThemeRenderer：
// - 不建立 SSH 连接、不启动本地 Shell、不产生任何进程；
// - 预览内容是一段固定的 ANSI 测试文本，直接 feed 给终端解析器；
// - 主题变化只重装颜色并重绘，不重建视图、不重新 feed，避免闪烁与输入丢失；
// - 预览不主动获取键盘焦点，也没有远端 delegate，按键不会发送到任何会话。
//
// 已知限制（如实记录，不伪造）：
// - SwiftTerm 没有独立的“搜索高亮色”；这里用 `findNext` 命中 `search_target`
//   并复用选区颜色，属于真实查找 + 选区渲染，而非独立高亮层；
// - SwiftTerm 的原生选区/光标由独立图层绘制，部分宿主（如 ScrollView）或离屏
//   渲染管线下不会随文字一起被捕获。为保证预览始终能看到这两类颜色，测试内容
//   额外用真实 SGR（38;2/48;2）输出主题光标色与选区色，而不是 SwiftUI 色块。
// - 预览不是活动窗口的 first responder 时，光标由 `caretViewTracksFocus = false`
//   保持可见，颜色与真实终端一致。

struct TerminalThemeLivePreview: NSViewRepresentable {
    let theme: TerminalTheme
    /// 是否用 SwiftTerm 查找命中一个词，展示搜索/选区效果
    var showsSearchSelection: Bool = true

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> PreviewHostView {
        let settings = TerminalSettings.shared
        var options = TerminalOptions.default
        options.cols = 96
        options.rows = 18
        options.scrollback = 20
        options.cursorStyle = .steadyBlock
        let view = TerminalView(frame: .zero, font: settings.font, options: options)
        view.font = settings.font
        view.lineSpacing = 1.0
        view.caretViewTracksFocus = false
        view.notifyUpdateChanges = true
        view.wantsLayer = true
        view.layer?.backgroundColor = theme.nsBackgroundColor.cgColor
        TerminalThemeRenderer.install(theme, into: view)
        let host = PreviewHostView(terminalView: view, background: theme.nsBackgroundColor)
        context.coordinator.view = view
        // 立即 feed 保证内容先渲染；SwiftTerm 在尺寸变化时会清除选区，
        // 因此首帧布局完成后再执行一次真实查找，恢复选区/搜索匹配。
        context.coordinator.feedPreview(into: view, theme: theme)
        context.coordinator.scheduleSelection(in: view, enabled: showsSearchSelection)
        // 首次布局完成后再安装一次颜色：部分宿主（如 ScrollView）会在首帧重建
        // 图层，确保背景/光标/选区颜色不残留系统默认值。
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak view, weak host] in
            guard let view, let host else { return }
            TerminalThemeRenderer.install(theme, into: view)
            view.layer?.backgroundColor = theme.nsBackgroundColor.cgColor
            host.updateBackground(theme.nsBackgroundColor)
            view.requestRedraw()
        }
        return host
    }

    func updateNSView(_ host: PreviewHostView, context: Context) {
        let view = host.terminalView
        let settings = TerminalSettings.shared
        let fontChanged = view.font.fontName != settings.font.fontName
            || view.font.pointSize != settings.font.pointSize
        if fontChanged {
            view.font = settings.font
        }
        TerminalThemeRenderer.install(theme, into: view)
        view.layer?.backgroundColor = theme.nsBackgroundColor.cgColor
        host.updateBackground(theme.nsBackgroundColor)
        view.requestRedraw()
        if !context.coordinator.hasFed {
            context.coordinator.feedPreview(into: view, theme: theme)
        }
        context.coordinator.scheduleSelection(in: view, enabled: showsSearchSelection)
    }

    static func dismantleNSView(_ host: PreviewHostView, coordinator: Coordinator) {
        coordinator.view = nil
    }

    @MainActor
    final class Coordinator {
        weak var view: TerminalView?
        private(set) var hasFed = false

        /// 布局完成后再执行 findNext，避免首次 resize 清空选区
        func scheduleSelection(in view: TerminalView, enabled: Bool) {
            guard enabled else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak view] in
                guard let view else { return }
                view.findNext(Self.searchTarget, scrollToResult: false)
                view.requestRedraw()
            }
        }

        func feedPreview(into view: TerminalView,
                         theme: TerminalTheme) {
            guard !hasFed else { return }
            hasFed = true
            view.feed(text: Self.previewContent(theme: theme))
        }

        static let searchTarget = "search_target"

        /// 固定 ANSI 测试内容：样式、16 色、256 色、True Color、提示符/路径/参数、
        /// 成功/警告/错误、搜索命中/选区。
        static func previewContent(theme: TerminalTheme) -> String {
            let esc = "\u{1B}"
            func fg(_ code: Int) -> String { "\(esc)[\(code)m" }
            func bg256(_ code: Int) -> String { "\(esc)[48;5;\(code)m" }
            func fg256(_ code: Int) -> String { "\(esc)[38;5;\(code)m" }
            func trueBG(_ r: Int, _ g: Int, _ b: Int) -> String { "\(esc)[48;2;\(r);\(g);\(b)m" }
            func trueFG(_ r: Int, _ g: Int, _ b: Int) -> String { "\(esc)[38;2;\(r);\(g);\(b)m" }
            let reset = "\(esc)[0m"
            let block = "  "

            var lines: [String] = []
            lines.append("TermFlow 真实终端主题预览  \(esc)[1mBold\(reset)  \(esc)[3mItalic\(reset)  \(esc)[4mUnderline\(reset)")
            lines.append("\(fg(32))user@termflow\(reset):\(fg(34))~/projects/termflow\(reset)$ \(fg(33))git status --short\(reset)")
            lines.append("\(fg(36))INFO\(reset)  service started on \(fg(35))10.0.0.12\(reset)  pid=\(fg(33))12500\(reset)")
            lines.append("\(fg(33))WARN\(reset)  disk usage 92% on \(fg(34))/var/lib/docker\(reset)")
            lines.append("\(fg(31))ERROR\(reset) connect \(fg(34))https://api.example.com/health\(reset) timed out")
            lines.append("\(fg(32))OK\(reset)    deploy finished, exit code 0")

            // ANSI 16 色（背景块 + 前景编号）
            var ansiLine = "ANSI 16: "
            for index in 0..<16 {
                ansiLine += "\(esc)[48;5;\(index)m\(fg(index >= 8 ? 0 : 15))\(String(format: "%02d", index))\(reset) "
            }
            lines.append(ansiLine)

            // ANSI 256：216 色立方体采样 + 24 级灰阶
            var cube = "256 立方: "
            let samples = [16, 22, 28, 34, 40, 46, 82, 118, 154, 190, 196, 202, 208, 214, 220, 226]
            for code in samples { cube += "\(bg256(code))\(block)\(reset)" }
            cube += "  \(fg256(196))color 196\(reset)"
            lines.append(cube)

            var gray = "256 灰阶: "
            for code in 232..<256 { gray += "\(bg256(code))\(block)\(reset)" }
            gray += "  \(fg256(244))gray 244\(reset)"
            lines.append(gray)

            // 24-bit True Color：背景渐变 + 前景 True Color 文本
            var trueLine = "24-bit:  "
            let gradient = stride(from: 0, through: 255, by: 17).map { $0 }
            for value in gradient {
                trueLine += "\(trueBG(value, 255 - value, 128))\(block)\(reset)"
            }
            trueLine += "  \(trueFG(255, 100, 50))TrueColor Text\(reset)"
            lines.append(trueLine)

            // 光标 / 选区颜色：用真实 SGR 输出展示主题配色（不是 SwiftUI 色块）
            let cursor = theme.cursor
            let cursorText = theme.resolvedCursorText
            lines.append("光标色: \(trueFG(Int(cursorText.r), Int(cursorText.g), Int(cursorText.b)))\(trueBG(Int(cursor.r), Int(cursor.g), Int(cursor.b)))  ▌  \(reset)  ← 主题光标色（真实终端 SGR）")

            let sel = theme.selection
            let selFg = theme.resolvedSelectionForeground
            lines.append("选区色: \(trueFG(Int(selFg.r), Int(selFg.g), Int(selFg.b)))\(trueBG(Int(sel.r), Int(sel.g), Int(sel.b)))  selected text  \(reset)  ← 主题选区色（真实终端 SGR）")

            lines.append("搜索命中: \(Self.searchTarget)  ← SwiftTerm 查找命中，叠加选区颜色")
            lines.append("")
            lines.append("\(fg(32))user@termflow\(reset):\(fg(34))~/projects/termflow\(reset)$ ")
            return lines.joined(separator: "\r\n")
        }
    }
}
