import AppKit
import SwiftTerm

// MARK: - 主题渲染安装器（真实终端与离线预览共用）
//
// 真实 SSH 终端（RealTerminalSurface）与设置页的 SwiftTerm 预览必须走
// 同一套颜色安装流程，避免“预览和终端不一致”。这里只安装颜色相关属性；
// 字体、行距、语义高亮等由各自宿主补充。

@MainActor
enum TerminalThemeRenderer {

    /// 把主题的 ANSI 16 色、背景/前景、光标、选区安装到 SwiftTerm 视图。
    /// SwiftTerm 会以这 16 色为基准推导 256 色；True Color（38;2/48;2）
    /// 由 SGR 直接处理，不受主题影响。
    static func install(_ theme: TerminalTheme, into view: TerminalView) {
        view.installColors(theme.ansi.map {
            SwiftTerm.Color(red8: UInt16($0.r),
                            green8: UInt16($0.g),
                            blue8: UInt16($0.b))
        })
        view.nativeBackgroundColor = theme.nsBackgroundColor
        view.nativeForegroundColor = theme.nsForegroundColor
        view.caretColor = theme.nsCursorColor
        view.caretTextColor = theme.nsCursorTextColor
        view.selectedTextBackgroundColor = theme.nsSelectionColor
        view.selectedTextForegroundColor = theme.nsSelectionForegroundColor
    }
}
