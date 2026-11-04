import Foundation
import AppKit

/// 终端配色主题（内置 5 套，TermX 同款风格命名）
struct TerminalTheme: Identifiable, Hashable {
    struct RGB: Hashable {
        let r, g, b: UInt8
        init(_ r: UInt8, _ g: UInt8, _ b: UInt8) { self.r = r; self.g = g; self.b = b }
    }

    let id: String
    let name: String
    let background: RGB
    let foreground: RGB
    let cursor: RGB
    /// ANSI 16 色：0-7 普通色，8-15 亮色
    let ansi: [RGB]

    var nsBackgroundColor: NSColor {
        NSColor(red: redf(background.r), green: redf(background.g), blue: redf(background.b), alpha: 1)
    }

    var nsForegroundColor: NSColor {
        NSColor(red: redf(foreground.r), green: redf(foreground.g), blue: redf(foreground.b), alpha: 1)
    }

    var nsCursorColor: NSColor {
        NSColor(red: redf(cursor.r), green: redf(cursor.g), blue: redf(cursor.b), alpha: 1)
    }

    var nsAnsiColors: [NSColor] {
        ansi.map { NSColor(red: redf($0.r), green: redf($0.g), blue: redf($0.b), alpha: 1) }
    }

    private func redf(_ v: UInt8) -> CGFloat { CGFloat(v) / 255 }
}

extension TerminalTheme {
    /// 内置主题
    static let builtins: [TerminalTheme] = [
        xtermDark, dracula, tokyoNight, nord, solarizedLight
    ]

    static func builtin(id: String) -> TerminalTheme {
        builtins.first { $0.id == id } ?? xtermDark
    }

    // MARK: - 各主题配色

    static let xtermDark = TerminalTheme(
        id: "xt-dark",
        name: "XTerm Dark",
        background: RGB(28, 30, 38),
        foreground: RGB(220, 224, 232),
        cursor: RGB(154, 160, 176),
        ansi: [
            RGB(40, 44, 56),   RGB(224, 88, 88),    RGB(120, 200, 120),  RGB(226, 184, 100),
            RGB(104, 158, 224), RGB(180, 130, 220), RGB(100, 190, 200),  RGB(190, 194, 204),
            RGB(110, 116, 132), RGB(240, 120, 120), RGB(150, 226, 150),  RGB(240, 206, 130),
            RGB(130, 180, 240), RGB(210, 170, 250), RGB(130, 220, 230),  RGB(230, 234, 244),
        ]
    )

    static let dracula = TerminalTheme(
        id: "dracula",
        name: "Dracula",
        background: RGB(40, 42, 54),
        foreground: RGB(248, 248, 242),
        cursor: RGB(189, 147, 249),
        ansi: [
            RGB(0, 0, 0),      RGB(255, 85, 85),   RGB(80, 250, 123),   RGB(241, 250, 140),
            RGB(189, 147, 249), RGB(255, 121, 198), RGB(139, 233, 253), RGB(255, 255, 255),
            RGB(98, 114, 164), RGB(255, 110, 110),  RGB(105, 255, 148),  RGB(255, 255, 165),
            RGB(213, 170, 255), RGB(255, 146, 220), RGB(167, 233, 255), RGB(255, 255, 255),
        ]
    )

    static let tokyoNight = TerminalTheme(
        id: "tokyo-night",
        name: "Tokyo Night",
        background: RGB(26, 33, 53),
        foreground: RGB(169, 177, 214),
        cursor: RGB(187, 199, 239),
        ansi: [
            RGB(21, 27, 44),   RGB(247, 118, 118),  RGB(158, 206, 106),  RGB(224, 175, 104),
            RGB(122, 162, 247), RGB(187, 154, 247), RGB(105, 204, 216),  RGB(146, 153, 183),
            RGB(86, 95, 137),  RGB(255, 122, 122),  RGB(176, 224, 124),  RGB(255, 200, 122),
            RGB(150, 180, 255), RGB(220, 170, 255), RGB(130, 220, 232),  RGB(200, 208, 240),
        ]
    )

    static let nord = TerminalTheme(
        id: "nord",
        name: "Nord",
        background: RGB(46, 52, 64),
        foreground: RGB(216, 222, 233),
        cursor: RGB(136, 160, 190),
        ansi: [
            RGB(59, 66, 82),   RGB(191, 97, 106),  RGB(163, 190, 140),  RGB(235, 203, 119),
            RGB(129, 161, 193), RGB(180, 142, 173), RGB(136, 192, 208), RGB(229, 233, 240),
            RGB(76, 86, 106),  RGB(208, 135, 112),  RGB(184, 208, 156),  RGB(255, 220, 148),
            RGB(148, 185, 224), RGB(218, 172, 202), RGB(154, 214, 230),  RGB(236, 239, 244),
        ]
    )

    static let solarizedLight = TerminalTheme(
        id: "solarized-light",
        name: "Solarized Light",
        background: RGB(253, 246, 227),
        foreground: RGB(101, 123, 131),
        cursor: RGB(133, 153, 0),
        ansi: [
            RGB(7, 54, 66),   RGB(220, 50, 47),   RGB(133, 153, 0),    RGB(181, 137, 0),
            RGB(38, 139, 210), RGB(211, 54, 130),  RGB(42, 161, 152),   RGB(238, 232, 213),
            RGB(0, 43, 54),   RGB(203, 75, 22),   RGB(88, 110, 117),   RGB(101, 123, 131),
            RGB(131, 148, 150), RGB(108, 113, 196), RGB(147, 161, 161), RGB(253, 246, 227),
        ]
    )
}
