import SwiftUI

// MARK: - 高亮只读代码预览（TF-SFTP-REDESIGN-01 Phase 4）
//
// 复用项目里已有的等宽字体与调色板，不引入第三方高亮库：
//  - 词法分析在 `Features/Files/CodeHighlight.swift`（纯函数，可单测）；
//  - 这里只负责把 token 区间映射成 AttributedString 的颜色；
//  - 只在文本变化时重算一次（`@State` 缓存），滚动/悬停不重复分词。

struct HighlightedCodeView: View {
    let text: String
    let language: FileLanguage?

    @State private var rendered = AttributedString()

    var body: some View {
        Text(rendered)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(TermFlowPalette.textPrimary)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .task(id: renderKey) {
                rendered = Self.render(text: text, language: language)
            }
    }

    /// 便宜的变化指纹：长度 + 语言 + 首尾片段。避免每次滚动都比较整段文本。
    private var renderKey: String {
        let head = text.prefix(48)
        let tail = text.suffix(48)
        return "\(language?.rawValue ?? "plain")|\(text.count)|\(head)|\(tail)"
    }

    static func render(text: String, language: FileLanguage?) -> AttributedString {
        var attributed = AttributedString(text)
        guard let language else { return attributed }
        let tokens = CodeHighlighter.tokens(in: text, language: language)
        guard !tokens.isEmpty else { return attributed }
        for token in tokens {
            guard let range = Range(token.range, in: attributed) else { continue }
            attributed[range].foregroundColor = color(for: token.kind)
        }
        return attributed
    }

    private static func color(for kind: CodeHighlightKind) -> Color {
        switch kind {
        case .keyword: return TermFlowPalette.accent
        case .string: return TermFlowPalette.chartGreen
        case .comment: return TermFlowPalette.textTertiary
        case .number: return TermFlowPalette.chartYellow
        }
    }
}
