import Foundation
import AppKit

// MARK: - 终端配色主题（v0.15.0 / Phase 13 扩展）
// 每套主题包含完整 ANSI 16 色、前景/背景/光标/光标文字/选区/选区文字；
// 256 色由 SwiftTerm 依据 16 色推导。浅色与深色主题各自独立设计，不做反色生成。
//
// 数据模型同时用于内置主题、用户自定义主题与 .termflowtheme 导入导出，
// 因此声明 Codable，并对新增字段使用容错解码（旧文件缺字段时取默认值）。

struct TerminalTheme: Identifiable, Hashable, Codable {
    enum Appearance: String, Codable, CaseIterable, Sendable {
        case light
        case dark

        var title: String {
            switch self {
            case .light: return "浅色"
            case .dark: return "深色"
            }
        }
    }

    struct RGB: Hashable, Codable, Sendable {
        let r, g, b: UInt8
        init(_ r: UInt8, _ g: UInt8, _ b: UInt8) { self.r = r; self.g = g; self.b = b }

        var hex: String { String(format: "#%02X%02X%02X", r, g, b) }

        /// WCAG 2.2 相对亮度
        var relativeLuminance: Double {
            func channel(_ v: UInt8) -> Double {
                let s = Double(v) / 255
                return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * channel(r) + 0.7152 * channel(g) + 0.0722 * channel(b)
        }

        /// WCAG 2.2 对比度（1:1 – 21:1）
        static func contrast(_ a: RGB, _ b: RGB) -> Double {
            let l1 = a.relativeLuminance
            let l2 = b.relativeLuminance
            let hi = max(l1, l2)
            let lo = min(l1, l2)
            return (hi + 0.05) / (lo + 0.05)
        }
    }

    var id: String
    var name: String
    /// 浅色 / 深色：主题列表分组与自动选择依赖此字段
    var appearance: Appearance = .dark
    var themeDescription: String = ""
    var author: String = "TermFlow"
    var version: String = "1.0"
    var license: String = "TermFlow"
    var source: String = "builtin"
    var isBuiltIn: Bool = true

    var background: RGB
    var foreground: RGB
    var cursor: RGB
    var selection: RGB = RGB(58, 63, 75)
    /// 光标下的文字颜色（nil = 背景色）
    var cursorText: RGB? = nil
    /// 选区文字颜色（nil = 前景色）
    var selectionForeground: RGB? = nil
    /// ANSI 16 色：0-7 普通色，8-15 亮色
    var ansi: [RGB]

    var createdAt: Date = Date(timeIntervalSince1970: 0)
    var updatedAt: Date = Date(timeIntervalSince1970: 0)

    // MARK: Codable（description 使用独立键名，兼容导入导出格式）

    enum CodingKeys: String, CodingKey {
        case id, name, appearance, description, author, version, license, source
        case isBuiltIn, background, foreground, cursor, selection, cursorText
        case selectionForeground, ansiPalette, createdAt, updatedAt
    }

    init(
        id: String,
        name: String,
        appearance: Appearance = .dark,
        themeDescription: String = "",
        author: String = "TermFlow",
        version: String = "1.0",
        license: String = "TermFlow",
        source: String = "builtin",
        isBuiltIn: Bool = true,
        background: RGB,
        foreground: RGB,
        cursor: RGB,
        selection: RGB = RGB(58, 63, 75),
        cursorText: RGB? = nil,
        selectionForeground: RGB? = nil,
        ansi: [RGB],
        createdAt: Date = Date(timeIntervalSince1970: 0),
        updatedAt: Date = Date(timeIntervalSince1970: 0)
    ) {
        self.id = id
        self.name = name
        self.appearance = appearance
        self.themeDescription = themeDescription
        self.author = author
        self.version = version
        self.license = license
        self.source = source
        self.isBuiltIn = isBuiltIn
        self.background = background
        self.foreground = foreground
        self.cursor = cursor
        self.selection = selection
        self.cursorText = cursorText
        self.selectionForeground = selectionForeground
        self.ansi = ansi
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        appearance = try c.decodeIfPresent(Appearance.self, forKey: .appearance) ?? .dark
        themeDescription = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        version = try c.decodeIfPresent(String.self, forKey: .version) ?? "1.0"
        license = try c.decodeIfPresent(String.self, forKey: .license) ?? ""
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? "imported"
        isBuiltIn = try c.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
        background = try c.decode(RGB.self, forKey: .background)
        foreground = try c.decode(RGB.self, forKey: .foreground)
        cursor = try c.decode(RGB.self, forKey: .cursor)
        selection = try c.decodeIfPresent(RGB.self, forKey: .selection) ?? RGB(58, 63, 75)
        cursorText = try c.decodeIfPresent(RGB.self, forKey: .cursorText)
        selectionForeground = try c.decodeIfPresent(RGB.self, forKey: .selectionForeground)
        ansi = try c.decode([RGB].self, forKey: .ansiPalette)
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(timeIntervalSince1970: 0)
        // 导入数据必须提供完整 16 色，否则视为损坏
        guard ansi.count == 16 else {
            throw DecodingError.dataCorruptedError(forKey: .ansiPalette, in: c,
                                                   debugDescription: "ANSI 调色板必须包含 16 色")
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(appearance, forKey: .appearance)
        try c.encode(themeDescription, forKey: .description)
        try c.encode(author, forKey: .author)
        try c.encode(version, forKey: .version)
        try c.encode(license, forKey: .license)
        try c.encode(source, forKey: .source)
        try c.encode(isBuiltIn, forKey: .isBuiltIn)
        try c.encode(background, forKey: .background)
        try c.encode(foreground, forKey: .foreground)
        try c.encode(cursor, forKey: .cursor)
        try c.encode(selection, forKey: .selection)
        try c.encodeIfPresent(cursorText, forKey: .cursorText)
        try c.encodeIfPresent(selectionForeground, forKey: .selectionForeground)
        try c.encode(ansi, forKey: .ansiPalette)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
    }

    // MARK: 颜色

    private func redf(_ v: UInt8) -> CGFloat { CGFloat(v) / 255 }

    func nsColor(_ rgb: RGB) -> NSColor {
        NSColor(srgbRed: redf(rgb.r), green: redf(rgb.g), blue: redf(rgb.b), alpha: 1)
    }

    var nsBackgroundColor: NSColor { nsColor(background) }
    var nsForegroundColor: NSColor { nsColor(foreground) }
    var nsCursorColor: NSColor { nsColor(cursor) }
    var nsCursorTextColor: NSColor { nsColor(cursorText ?? background) }
    var nsSelectionColor: NSColor { nsColor(selection) }
    var nsSelectionForegroundColor: NSColor { nsColor(selectionForeground ?? foreground) }

    var nsAnsiColors: [NSColor] { ansi.map { nsColor($0) } }

    /// 旧字段的兼容读取
    var resolvedCursorText: RGB { cursorText ?? background }
    var resolvedSelectionForeground: RGB { selectionForeground ?? foreground }

    /// 前景/背景对比度（WCAG）
    var foregroundContrast: Double { RGB.contrast(foreground, background) }

    /// 颜色指纹：用于导入时识别“同名同色”的重复主题
    var paletteSignature: String {
        ([appearance.rawValue, background.hex, foreground.hex, cursor.hex,
          selection.hex, cursorText?.hex ?? "-", selectionForeground?.hex ?? "-"]
         + ansi.map(\.hex)).joined(separator: "|")
    }

    /// 复制为新 id 的自定义主题（编辑内置主题时使用）
    func duplicated(id: String, name: String? = nil) -> TerminalTheme {
        var copy = self
        copy.id = id
        copy.name = name ?? "\(self.name) 副本"
        copy.isBuiltIn = false
        copy.source = "custom"
        copy.createdAt = Date()
        copy.updatedAt = Date()
        return copy
    }
}

extension TerminalTheme {
    /// 内置主题（顺序即设置页顺序）：深色 13 套 + 浅色 6 套
    /// 除自研 TermFlow 系列外，参照 Netcatty 的主题清单补齐了常见社区配色。
    static let builtins: [TerminalTheme] = [
        termFlowDark, termFlowMocha, termFlowMidnight,
        dracula, nord, solarizedDark, oneDark, githubDark, monokai,
        catppuccinMocha, gruvboxDark, tokyoNight, tokyoNightStorm,
        rosePine, kanagawa, everforestDark,
        termFlowLight, termFlowLightHighContrast, termFlowPaper, solarizedLight,
        catppuccinLatte, gruvboxLight,
    ]

    static var builtinDarkThemes: [TerminalTheme] { builtins.filter { $0.appearance == .dark } }
    static var builtinLightThemes: [TerminalTheme] { builtins.filter { $0.appearance == .light } }

    static func builtin(id: String) -> TerminalTheme {
        builtins.first { $0.id == id } ?? termFlowDark
    }

    /// 解析主题 id：先内置，再用户自定义；都找不到时回退默认深色
    static func resolve(id: String, custom: [TerminalTheme]) -> TerminalTheme {
        if let builtin = builtins.first(where: { $0.id == id }) { return builtin }
        if let custom = custom.first(where: { $0.id == id }) { return custom }
        return termFlowDark
    }

    /// 旧名兼容（测试/历史代码引用）
    static var defaultDark: TerminalTheme { termFlowDark }

    // MARK: - TermFlow Dark（默认）

    static let termFlowDark = TerminalTheme(
        id: "xt-dark",
        name: "TermFlow Dark",
        appearance: .dark,
        themeDescription: "TermFlow 默认深色主题",
        background: RGB(0x1C, 0x1E, 0x26),
        foreground: RGB(0xDC, 0xE0, 0xE8),
        cursor: RGB(0x9A, 0xA0, 0xB0),
        selection: RGB(0x33, 0x3A, 0x4A),
        ansi: [
            RGB(0x28, 0x2C, 0x38), RGB(0xE0, 0x58, 0x58), RGB(0x78, 0xC8, 0x78), RGB(0xE2, 0xB8, 0x64),
            RGB(0x68, 0x9E, 0xE0), RGB(0xB4, 0x82, 0xDC), RGB(0x64, 0xBE, 0xC8), RGB(0xBE, 0xC2, 0xCC),
            RGB(0x6E, 0x74, 0x84), RGB(0xF0, 0x78, 0x78), RGB(0x96, 0xE2, 0x96), RGB(0xF0, 0xCE, 0x82),
            RGB(0x82, 0xB4, 0xF0), RGB(0xD2, 0xAA, 0xFA), RGB(0x82, 0xDC, 0xE6), RGB(0xE6, 0xEA, 0xF4),
        ]
    )

    // MARK: - TermFlow Mocha（自研深色，向 Catppuccin Mocha 的观感靠拢）

    static let termFlowMocha = TerminalTheme(
        id: "tf-mocha",
        name: "TermFlow Mocha",
        appearance: .dark,
        themeDescription: "柔和紫灰底的深色主题，低饱和高可读",
        background: RGB(0x1E, 0x1E, 0x2E),
        foreground: RGB(0xCD, 0xD6, 0xF4),
        cursor: RGB(0xF5, 0xE0, 0xDC),
        selection: RGB(0x45, 0x47, 0x5F),
        ansi: [
            RGB(0x45, 0x47, 0x5A), RGB(0xF3, 0x8B, 0xA8), RGB(0xA6, 0xE3, 0xA1), RGB(0xF9, 0xE2, 0xAF),
            RGB(0x89, 0xB4, 0xFA), RGB(0xCB, 0xA6, 0xF7), RGB(0x89, 0xDC, 0xEB), RGB(0xBA, 0xC2, 0xDE),
            RGB(0x58, 0x5B, 0x70), RGB(0xF3, 0x8B, 0xA8), RGB(0xA6, 0xE3, 0xA1), RGB(0xF9, 0xE2, 0xAF),
            RGB(0x89, 0xB4, 0xFA), RGB(0xCB, 0xA6, 0xF7), RGB(0x89, 0xDC, 0xEB), RGB(0xA6, 0xAD, 0xC8),
        ]
    )

    // MARK: - TermFlow Midnight（自研高对比深色）

    static let termFlowMidnight = TerminalTheme(
        id: "tf-midnight",
        name: "TermFlow Midnight",
        appearance: .dark,
        themeDescription: "纯黑背景 + 高亮度 ANSI，适合暗光环境",
        background: RGB(0x0B, 0x0D, 0x12),
        foreground: RGB(0xE8, 0xEC, 0xF2),
        cursor: RGB(0x6F, 0xB4, 0xFF),
        selection: RGB(0x25, 0x33, 0x4A),
        ansi: [
            RGB(0x30, 0x36, 0x42), RGB(0xFF, 0x6B, 0x6B), RGB(0x5B, 0xE6, 0x8A), RGB(0xF2, 0xC9, 0x4C),
            RGB(0x5D, 0x9E, 0xFF), RGB(0xC9, 0x8C, 0xFF), RGB(0x4F, 0xD6, 0xE8), RGB(0xC7, 0xCE, 0xDA),
            RGB(0x78, 0x81, 0x90), RGB(0xFF, 0x8E, 0x8E), RGB(0x7D, 0xF2, 0xA6), RGB(0xFF, 0xDD, 0x77),
            RGB(0x8A, 0xBC, 0xFF), RGB(0xDA, 0xAB, 0xFF), RGB(0x7D, 0xE8, 0xF4), RGB(0xF2, 0xF5, 0xFA),
        ]
    )

    // MARK: - Dracula

    static let dracula = TerminalTheme(
        id: "dracula",
        name: "Dracula",
        appearance: .dark,
        themeDescription: "经典 Dracula 配色",
        author: "Dracula Theme",
        license: "MIT",
        background: RGB(0x28, 0x2A, 0x36),
        foreground: RGB(0xF8, 0xF8, 0xF2),
        cursor: RGB(0xBD, 0x93, 0xF9),
        selection: RGB(0x44, 0x47, 0x5A),
        ansi: [
            RGB(0x00, 0x00, 0x00), RGB(0xFF, 0x55, 0x55), RGB(0x50, 0xFA, 0x7B), RGB(0xF1, 0xFA, 0x8C),
            RGB(0xBD, 0x93, 0xF9), RGB(0xFF, 0x79, 0xC6), RGB(0x8B, 0xE9, 0xFD), RGB(0xFF, 0xFF, 0xFF),
            RGB(0x62, 0x72, 0xA4), RGB(0xFF, 0x6E, 0x6E), RGB(0x69, 0xFF, 0x94), RGB(0xFF, 0xFF, 0xA5),
            RGB(0xD5, 0xAA, 0xFF), RGB(0xFF, 0x92, 0xDC), RGB(0xA7, 0xE9, 0xFF), RGB(0xFF, 0xFF, 0xFF),
        ]
    )

    // MARK: - Nord

    static let nord = TerminalTheme(
        id: "nord",
        name: "Nord",
        appearance: .dark,
        themeDescription: "北极蓝灰配色",
        author: "Arctic Ice Studio",
        license: "MIT",
        background: RGB(0x2E, 0x34, 0x40),
        foreground: RGB(0xD8, 0xDE, 0xE9),
        cursor: RGB(0x88, 0xA0, 0xBE),
        selection: RGB(0x43, 0x4C, 0x5E),
        ansi: [
            RGB(0x3B, 0x42, 0x52), RGB(0xBF, 0x61, 0x6A), RGB(0xA3, 0xBE, 0x8C), RGB(0xEB, 0xCB, 0x77),
            RGB(0x81, 0xA1, 0xC1), RGB(0xB4, 0x8E, 0xAD), RGB(0x88, 0xC0, 0xD0), RGB(0xE5, 0xE9, 0xF0),
            RGB(0x4C, 0x56, 0x6A), RGB(0xD0, 0x87, 0x70), RGB(0xB8, 0xD0, 0x9C), RGB(0xFF, 0xDC, 0x94),
            RGB(0x94, 0xB9, 0xE0), RGB(0xDA, 0xAC, 0xCA), RGB(0x9A, 0xD6, 0xE6), RGB(0xEC, 0xEF, 0xF4),
        ]
    )

    // MARK: - Solarized Dark

    static let solarizedDark = TerminalTheme(
        id: "solarized-dark",
        name: "Solarized Dark",
        appearance: .dark,
        themeDescription: "Solarized 深色配色",
        author: "Ethan Schoonover",
        license: "MIT",
        background: RGB(0x00, 0x2B, 0x36),
        foreground: RGB(0x83, 0x94, 0x96),
        cursor: RGB(0x93, 0xA1, 0xA1),
        selection: RGB(0x07, 0x36, 0x42),
        ansi: [
            RGB(0x07, 0x36, 0x42), RGB(0xDC, 0x32, 0x2F), RGB(0x85, 0x99, 0x00), RGB(0xB5, 0x89, 0x00),
            RGB(0x26, 0x8B, 0xD2), RGB(0xD3, 0x36, 0x82), RGB(0x2A, 0xA1, 0x98), RGB(0xEE, 0xE8, 0xD5),
            RGB(0x00, 0x2B, 0x36), RGB(0xCB, 0x4B, 0x16), RGB(0x58, 0x6E, 0x75), RGB(0x65, 0x7B, 0x83),
            RGB(0x83, 0x94, 0x96), RGB(0x6C, 0x71, 0xC4), RGB(0x93, 0xA1, 0xA1), RGB(0xFD, 0xF6, 0xE3),
        ]
    )

    // MARK: - One Dark

    static let oneDark = TerminalTheme(
        id: "one-dark",
        name: "One Dark",
        appearance: .dark,
        themeDescription: "Atom One Dark 风格配色",
        author: "Atom / GitHub",
        license: "MIT",
        background: RGB(0x28, 0x2C, 0x34),
        foreground: RGB(0xAB, 0xB2, 0xBF),
        cursor: RGB(0x52, 0x8B, 0xFF),
        selection: RGB(0x3E, 0x44, 0x51),
        ansi: [
            RGB(0x28, 0x2C, 0x34), RGB(0xE0, 0x6C, 0x75), RGB(0x98, 0xC3, 0x79), RGB(0xE5, 0xC0, 0x7B),
            RGB(0x61, 0xAF, 0xEF), RGB(0xC6, 0x78, 0xDD), RGB(0x56, 0xB6, 0xC2), RGB(0xAB, 0xB2, 0xBF),
            RGB(0x5C, 0x63, 0x70), RGB(0xE0, 0x6C, 0x75), RGB(0x98, 0xC3, 0x79), RGB(0xE5, 0xC0, 0x7B),
            RGB(0x61, 0xAF, 0xEF), RGB(0xC6, 0x78, 0xDD), RGB(0x56, 0xB6, 0xC2), RGB(0xFF, 0xFF, 0xFF),
        ]
    )

    // MARK: - GitHub Dark

    static let githubDark = TerminalTheme(
        id: "github-dark",
        name: "GitHub Dark",
        appearance: .dark,
        themeDescription: "GitHub 深色配色",
        author: "GitHub",
        license: "MIT",
        background: RGB(0x0D, 0x11, 0x17),
        foreground: RGB(0xC9, 0xD1, 0xD9),
        cursor: RGB(0x58, 0xA6, 0xFF),
        selection: RGB(0x26, 0x4F, 0x78),
        ansi: [
            RGB(0x48, 0x4F, 0x58), RGB(0xFF, 0x7B, 0x72), RGB(0x3F, 0xB9, 0x50), RGB(0xD2, 0x99, 0x22),
            RGB(0x58, 0xA6, 0xFF), RGB(0xBC, 0x8C, 0xFF), RGB(0x39, 0xC5, 0xCF), RGB(0xB1, 0xBA, 0xC4),
            RGB(0x6E, 0x76, 0x81), RGB(0xFF, 0xA1, 0x98), RGB(0x56, 0xD3, 0x64), RGB(0xE3, 0xB3, 0x41),
            RGB(0x79, 0xC0, 0xFF), RGB(0xD2, 0xA8, 0xFF), RGB(0x56, 0xD4, 0xDD), RGB(0xF0, 0xF6, 0xFC),
        ]
    )

    // MARK: - Monokai

    static let monokai = TerminalTheme(
        id: "monokai",
        name: "Monokai",
        appearance: .dark,
        themeDescription: "经典 Monokai 配色",
        author: "Wimer Hazenberg",
        license: "MIT",
        background: RGB(0x27, 0x28, 0x22),
        foreground: RGB(0xF8, 0xF8, 0xF2),
        cursor: RGB(0xF8, 0xF8, 0xF0),
        selection: RGB(0x49, 0x48, 0x3E),
        ansi: [
            RGB(0x27, 0x28, 0x22), RGB(0xF9, 0x26, 0x72), RGB(0xA6, 0xE2, 0x2E), RGB(0xF4, 0xBF, 0x75),
            RGB(0x66, 0xD9, 0xEF), RGB(0xAE, 0x81, 0xFF), RGB(0xA1, 0xEF, 0xE4), RGB(0xF8, 0xF8, 0xF2),
            RGB(0x75, 0x71, 0x5E), RGB(0xF9, 0x26, 0x72), RGB(0xA6, 0xE2, 0x2E), RGB(0xF4, 0xBF, 0x75),
            RGB(0x66, 0xD9, 0xEF), RGB(0xAE, 0x81, 0xFF), RGB(0xA1, 0xEF, 0xE4), RGB(0xF9, 0xF8, 0xF5),
        ]
    )

    // MARK: - TermFlow Light（自研，浅色下的完整色板设计）

    static let termFlowLight = TerminalTheme(
        id: "tf-light",
        name: "TermFlow Light",
        appearance: .light,
        themeDescription: "TermFlow 默认浅色主题，重新匹配对比度与 ANSI 明度",
        background: RGB(0xFA, 0xFB, 0xFD),
        foreground: RGB(0x2B, 0x31, 0x3C),
        cursor: RGB(0x2F, 0x6F, 0xD6),
        selection: RGB(0xCF, 0xE2, 0xFF),
        selectionForeground: RGB(0x18, 0x22, 0x30),
        ansi: [
            RGB(0x24, 0x29, 0x33), RGB(0xB4, 0x25, 0x2B), RGB(0x1B, 0x6E, 0x38), RGB(0x8A, 0x5A, 0x00),
            RGB(0x1D, 0x5D, 0xB8), RGB(0x83, 0x2A, 0x92), RGB(0x0B, 0x69, 0x74), RGB(0x5C, 0x65, 0x73),
            RGB(0x6B, 0x74, 0x82), RGB(0xC9, 0x3A, 0x3A), RGB(0x22, 0x7A, 0x3F), RGB(0x9A, 0x66, 0x00),
            RGB(0x22, 0x6A, 0xC8), RGB(0x8E, 0x36, 0x9E), RGB(0x10, 0x76, 0x82), RGB(0x3C, 0x44, 0x51),
        ]
    )

    // MARK: - TermFlow Light High Contrast（自研高对比浅色）

    static let termFlowLightHighContrast = TerminalTheme(
        id: "tf-light-hc",
        name: "TermFlow Light High Contrast",
        appearance: .light,
        themeDescription: "纯白背景 + 更深 ANSI，适合强光环境",
        background: RGB(0xFF, 0xFF, 0xFF),
        foreground: RGB(0x14, 0x18, 0x1F),
        cursor: RGB(0x00, 0x4F, 0xC8),
        selection: RGB(0xB8, 0xD6, 0xFF),
        selectionForeground: RGB(0x00, 0x00, 0x00),
        ansi: [
            RGB(0x10, 0x14, 0x1A), RGB(0x9B, 0x00, 0x10), RGB(0x00, 0x5A, 0x1E), RGB(0x6E, 0x44, 0x00),
            RGB(0x00, 0x44, 0xA8), RGB(0x6B, 0x00, 0x84), RGB(0x00, 0x55, 0x60), RGB(0x3E, 0x45, 0x51),
            RGB(0x50, 0x57, 0x63), RGB(0xB0, 0x00, 0x18), RGB(0x00, 0x6A, 0x24), RGB(0x7E, 0x4E, 0x00),
            RGB(0x00, 0x4F, 0xC0), RGB(0x7A, 0x00, 0x94), RGB(0x00, 0x60, 0x6C), RGB(0x1E, 0x24, 0x2E),
        ]
    )

    // MARK: - TermFlow Paper（自研暖白浅色）

    static let termFlowPaper = TerminalTheme(
        id: "tf-paper",
        name: "TermFlow Paper",
        appearance: .light,
        themeDescription: "暖白纸感背景，长时间阅读更柔和",
        background: RGB(0xF7, 0xF3, 0xEA),
        foreground: RGB(0x33, 0x30, 0x2A),
        cursor: RGB(0x8A, 0x5A, 0x00),
        selection: RGB(0xE4, 0xDA, 0xC4),
        selectionForeground: RGB(0x1F, 0x1D, 0x18),
        ansi: [
            RGB(0x2C, 0x2A, 0x26), RGB(0xA3, 0x27, 0x22), RGB(0x2F, 0x6B, 0x2C), RGB(0x84, 0x5A, 0x00),
            RGB(0x25, 0x58, 0x9A), RGB(0x7C, 0x35, 0x82), RGB(0x0F, 0x63, 0x6A), RGB(0x5A, 0x56, 0x4E),
            RGB(0x6B, 0x67, 0x5E), RGB(0xB8, 0x36, 0x2F), RGB(0x36, 0x78, 0x33), RGB(0x94, 0x66, 0x00),
            RGB(0x2A, 0x62, 0xA8), RGB(0x8A, 0x40, 0x90), RGB(0x14, 0x6E, 0x76), RGB(0x3A, 0x37, 0x31),
        ]
    )

    // MARK: - Solarized Light

    static let solarizedLight = TerminalTheme(
        id: "solarized-light",
        name: "Solarized Light",
        appearance: .light,
        themeDescription: "Solarized 浅色配色",
        author: "Ethan Schoonover",
        license: "MIT",
        background: RGB(0xFD, 0xF6, 0xE3),
        foreground: RGB(0x65, 0x7B, 0x83),
        cursor: RGB(0x85, 0x99, 0x00),
        selection: RGB(0xEE, 0xE8, 0xD5),
        ansi: [
            RGB(0x07, 0x36, 0x42), RGB(0xDC, 0x32, 0x2F), RGB(0x85, 0x99, 0x00), RGB(0xB5, 0x89, 0x00),
            RGB(0x26, 0x8B, 0xD2), RGB(0xD3, 0x36, 0x82), RGB(0x2A, 0xA1, 0x98), RGB(0xEE, 0xE8, 0xD5),
            RGB(0x00, 0x2B, 0x36), RGB(0xCB, 0x4B, 0x16), RGB(0x58, 0x6E, 0x75), RGB(0x65, 0x7B, 0x83),
            RGB(0x83, 0x94, 0x96), RGB(0x6C, 0x71, 0xC4), RGB(0x93, 0xA1, 0xA1), RGB(0xFD, 0xF6, 0xE3),
        ]
    )

    // MARK: - Catppuccin Mocha

    static let catppuccinMocha = TerminalTheme(
        id: "catppuccin-mocha",
        name: "Catppuccin Mocha",
        appearance: .dark,
        themeDescription: "Catppuccin 深色，柔和紫灰底",
        author: "Catppuccin",
        license: "MIT",
        background: RGB(0x1E, 0x1E, 0x2E),
        foreground: RGB(0xCD, 0xD6, 0xF4),
        cursor: RGB(0xF5, 0xE0, 0xDC),
        selection: RGB(0x58, 0x5B, 0x70),
        ansi: [
            RGB(0x45, 0x47, 0x5A), RGB(0xF3, 0x8B, 0xA8), RGB(0xA6, 0xE3, 0xA1), RGB(0xF9, 0xE2, 0xAF),
            RGB(0x89, 0xB4, 0xFA), RGB(0xCB, 0xA6, 0xF7), RGB(0x89, 0xDC, 0xEB), RGB(0xBA, 0xC2, 0xDE),
            RGB(0x58, 0x5B, 0x70), RGB(0xF3, 0x8B, 0xA8), RGB(0xA6, 0xE3, 0xA1), RGB(0xF9, 0xE2, 0xAF),
            RGB(0x89, 0xB4, 0xFA), RGB(0xCB, 0xA6, 0xF7), RGB(0x89, 0xDC, 0xEB), RGB(0xA6, 0xAD, 0xC8),
        ]
    )

    // MARK: - Gruvbox Dark

    static let gruvboxDark = TerminalTheme(
        id: "gruvbox-dark",
        name: "Gruvbox Dark",
        appearance: .dark,
        themeDescription: "暖色复古、低饱和的经典深色",
        author: "Pavel Pertsev",
        license: "MIT",
        background: RGB(0x28, 0x28, 0x28),
        foreground: RGB(0xEB, 0xDB, 0xB2),
        cursor: RGB(0xEB, 0xDB, 0xB2),
        selection: RGB(0x50, 0x49, 0x45),
        ansi: [
            RGB(0x28, 0x28, 0x28), RGB(0xCC, 0x24, 0x1D), RGB(0x98, 0x97, 0x1A), RGB(0xD7, 0x99, 0x21),
            RGB(0x45, 0x85, 0x88), RGB(0xB1, 0x62, 0x86), RGB(0x68, 0x9D, 0x6A), RGB(0xA8, 0x99, 0x84),
            RGB(0x92, 0x83, 0x74), RGB(0xFB, 0x49, 0x34), RGB(0xB8, 0xBB, 0x26), RGB(0xFA, 0xBD, 0x2F),
            RGB(0x83, 0xA5, 0x98), RGB(0xD3, 0x86, 0x9B), RGB(0x8E, 0xC0, 0x7C), RGB(0xEB, 0xDB, 0xB2),
        ]
    )

    // MARK: - Tokyo Night

    static let tokyoNight = TerminalTheme(
        id: "tokyo-night",
        name: "Tokyo Night",
        appearance: .dark,
        themeDescription: "深蓝夜色 + 霓虹高亮",
        author: "Enkia",
        license: "MIT",
        background: RGB(0x1A, 0x1B, 0x26),
        foreground: RGB(0xC0, 0xCA, 0xF5),
        cursor: RGB(0xC0, 0xCA, 0xF5),
        selection: RGB(0x33, 0x46, 0x7C),
        ansi: [
            RGB(0x15, 0x16, 0x1E), RGB(0xF7, 0x76, 0x8E), RGB(0x9E, 0xCE, 0x6A), RGB(0xE0, 0xAF, 0x68),
            RGB(0x7A, 0xA2, 0xF7), RGB(0xBB, 0x9A, 0xF7), RGB(0x7D, 0xCF, 0xFF), RGB(0xA9, 0xB1, 0xD6),
            RGB(0x41, 0x48, 0x68), RGB(0xF7, 0x76, 0x8E), RGB(0x9E, 0xCE, 0x6A), RGB(0xE0, 0xAF, 0x68),
            RGB(0x7A, 0xA2, 0xF7), RGB(0xBB, 0x9A, 0xF7), RGB(0x7D, 0xCF, 0xFF), RGB(0xC0, 0xCA, 0xF5),
        ]
    )

    // MARK: - Tokyo Night Storm（Tokyo Night 的 Storm 变体，底色更亮）

    static let tokyoNightStorm = TerminalTheme(
        id: "tokyo-night-storm",
        name: "Tokyo Night Storm",
        appearance: .dark,
        themeDescription: "Tokyo Night Storm 变体，蓝灰底更柔和",
        author: "Enkia",
        license: "MIT",
        background: RGB(0x24, 0x28, 0x3B),
        foreground: RGB(0xC0, 0xCA, 0xF5),
        cursor: RGB(0xC0, 0xCA, 0xF5),
        selection: RGB(0x36, 0x4A, 0x82),
        ansi: [
            RGB(0x1D, 0x20, 0x2F), RGB(0xF7, 0x76, 0x8E), RGB(0x9E, 0xCE, 0x6A), RGB(0xE0, 0xAF, 0x68),
            RGB(0x7A, 0xA2, 0xF7), RGB(0xBB, 0x9A, 0xF7), RGB(0x7D, 0xCF, 0xFF), RGB(0xA9, 0xB1, 0xD6),
            RGB(0x41, 0x48, 0x68), RGB(0xF7, 0x76, 0x8E), RGB(0x9E, 0xCE, 0x6A), RGB(0xE0, 0xAF, 0x68),
            RGB(0x7A, 0xA2, 0xF7), RGB(0xBB, 0x9A, 0xF7), RGB(0x7D, 0xCF, 0xFF), RGB(0xC0, 0xCA, 0xF5),
        ]
    )

    // MARK: - Rosé Pine（官方主色板，MIT）

    static let rosePine = TerminalTheme(
        id: "rose-pine",
        name: "Rosé Pine",
        appearance: .dark,
        themeDescription: "松木与玫瑰的低饱和深色配色",
        author: "Rosé Pine",
        license: "MIT",
        background: RGB(0x19, 0x17, 0x24),
        foreground: RGB(0xE0, 0xDE, 0xF4),
        cursor: RGB(0xE0, 0xDE, 0xF4),
        selection: RGB(0x40, 0x3D, 0x52),
        ansi: [
            RGB(0x26, 0x23, 0x3A), RGB(0xEB, 0x6F, 0x92), RGB(0x31, 0x74, 0x8F), RGB(0xF6, 0xC1, 0x77),
            RGB(0x9C, 0xCF, 0xD8), RGB(0xC4, 0xA7, 0xE7), RGB(0xEB, 0xBC, 0xBA), RGB(0xE0, 0xDE, 0xF4),
            RGB(0x6E, 0x6A, 0x86), RGB(0xEB, 0x6F, 0x92), RGB(0x31, 0x74, 0x8F), RGB(0xF6, 0xC1, 0x77),
            RGB(0x9C, 0xCF, 0xD8), RGB(0xC4, 0xA7, 0xE7), RGB(0xEB, 0xBC, 0xBA), RGB(0xE0, 0xDE, 0xF4),
        ]
    )

    // MARK: - Kanagawa（wave 主题，MIT）

    static let kanagawa = TerminalTheme(
        id: "kanagawa",
        name: "Kanagawa",
        appearance: .dark,
        themeDescription: "浮世绘墨色，低对比护眼",
        author: "rebelot",
        license: "MIT",
        background: RGB(0x1F, 0x1F, 0x28),
        foreground: RGB(0xDC, 0xD7, 0xBA),
        cursor: RGB(0xC8, 0xC0, 0x93),
        selection: RGB(0x2D, 0x4F, 0x67),
        ansi: [
            RGB(0x16, 0x16, 0x1D), RGB(0xC3, 0x40, 0x43), RGB(0x76, 0x94, 0x6A), RGB(0xC0, 0xA3, 0x6E),
            RGB(0x7E, 0x9C, 0xD8), RGB(0x95, 0x7F, 0xB8), RGB(0x6A, 0x95, 0x89), RGB(0xC8, 0xC0, 0x93),
            RGB(0x72, 0x71, 0x69), RGB(0xE8, 0x24, 0x24), RGB(0x98, 0xBB, 0x6C), RGB(0xE6, 0xC3, 0x84),
            RGB(0x7F, 0xB4, 0xCA), RGB(0x93, 0x8A, 0xA9), RGB(0x7A, 0xA8, 0x9F), RGB(0xDC, 0xD7, 0xBA),
        ]
    )

    // MARK: - Everforest Dark
    static let everforestDark = TerminalTheme(
        id: "everforest-dark",
        name: "Everforest Dark",
        appearance: .dark,
        themeDescription: "森林绿灰底，护眼低对比",
        author: "sainnhe",
        license: "MIT",
        background: RGB(0x2D, 0x35, 0x3B),
        foreground: RGB(0xD3, 0xC6, 0xAA),
        cursor: RGB(0xD3, 0xC6, 0xAA),
        selection: RGB(0x47, 0x52, 0x58),
        ansi: [
            RGB(0x47, 0x52, 0x58), RGB(0xE6, 0x7E, 0x80), RGB(0xA7, 0xC0, 0x80), RGB(0xDB, 0xBC, 0x7F),
            RGB(0x7F, 0xBB, 0xB3), RGB(0xD6, 0x99, 0xB6), RGB(0x83, 0xC0, 0x92), RGB(0xD3, 0xC6, 0xAA),
            RGB(0x4F, 0x58, 0x5E), RGB(0xE6, 0x7E, 0x80), RGB(0xA7, 0xC0, 0x80), RGB(0xDB, 0xBC, 0x7F),
            RGB(0x7F, 0xBB, 0xB3), RGB(0xD6, 0x99, 0xB6), RGB(0x83, 0xC0, 0x92), RGB(0xD3, 0xC6, 0xAA),
        ]
    )

    // MARK: - Catppuccin Latte

    static let catppuccinLatte = TerminalTheme(
        id: "catppuccin-latte",
        name: "Catppuccin Latte",
        appearance: .light,
        themeDescription: "Catppuccin 浅色，柔和不刺眼",
        author: "Catppuccin",
        license: "MIT",
        background: RGB(0xEF, 0xF1, 0xF5),
        foreground: RGB(0x4C, 0x4F, 0x69),
        cursor: RGB(0xDC, 0x8A, 0x78),
        selection: RGB(0xCC, 0xD0, 0xDA),
        selectionForeground: RGB(0x4C, 0x4F, 0x69),
        ansi: [
            RGB(0x5C, 0x5F, 0x77), RGB(0xD2, 0x0F, 0x39), RGB(0x40, 0xA0, 0x2B), RGB(0xDF, 0x8E, 0x1D),
            RGB(0x1E, 0x66, 0xF5), RGB(0x88, 0x39, 0xEF), RGB(0x17, 0x92, 0x99), RGB(0xAC, 0xB0, 0xBE),
            RGB(0x6C, 0x6F, 0x85), RGB(0xD2, 0x0F, 0x39), RGB(0x40, 0xA0, 0x2B), RGB(0xDF, 0x8E, 0x1D),
            RGB(0x1E, 0x66, 0xF5), RGB(0x88, 0x39, 0xEF), RGB(0x17, 0x92, 0x99), RGB(0xBC, 0xC0, 0xCC),
        ]
    )

    // MARK: - Gruvbox Light

    static let gruvboxLight = TerminalTheme(
        id: "gruvbox-light",
        name: "Gruvbox Light",
        appearance: .light,
        themeDescription: "暖纸色底的 Gruvbox 浅色版",
        author: "Pavel Pertsev",
        license: "MIT",
        background: RGB(0xFB, 0xF1, 0xC7),
        foreground: RGB(0x3C, 0x38, 0x36),
        cursor: RGB(0x3C, 0x38, 0x36),
        selection: RGB(0xD5, 0xC4, 0xA1),
        selectionForeground: RGB(0x3C, 0x38, 0x36),
        ansi: [
            RGB(0x3C, 0x38, 0x36), RGB(0xCC, 0x24, 0x1D), RGB(0x98, 0x97, 0x1A), RGB(0xD7, 0x99, 0x21),
            RGB(0x45, 0x85, 0x88), RGB(0xB1, 0x62, 0x86), RGB(0x68, 0x9D, 0x6A), RGB(0x7C, 0x6F, 0x64),
            RGB(0x92, 0x83, 0x74), RGB(0x9D, 0x00, 0x06), RGB(0x79, 0x74, 0x0E), RGB(0xB5, 0x76, 0x14),
            RGB(0x07, 0x66, 0x78), RGB(0x8F, 0x3F, 0x71), RGB(0x42, 0x7B, 0x58), RGB(0x3C, 0x38, 0x36),
        ]
    )
}

// MARK: - 自定义色板覆盖（旧设置页兼容；仅作用于全局主题）

struct TerminalPaletteOverride: Codable, Equatable {
    var background: TerminalTheme.RGB
    var foreground: TerminalTheme.RGB
    var cursor: TerminalTheme.RGB
    var selection: TerminalTheme.RGB
    var ansi: [TerminalTheme.RGB]

    init(theme: TerminalTheme) {
        background = theme.background
        foreground = theme.foreground
        cursor = theme.cursor
        selection = theme.selection
        ansi = theme.ansi
    }
}

extension TerminalTheme {
    /// 合并旧版自定义色板（ANSI 必须是完整 16 色，否则忽略覆盖）
    func applying(_ override: TerminalPaletteOverride?) -> TerminalTheme {
        guard let override, override.ansi.count == 16 else { return self }
        var merged = self
        merged.background = override.background
        merged.foreground = override.foreground
        merged.cursor = override.cursor
        merged.selection = override.selection
        merged.ansi = override.ansi
        return merged
    }
}
