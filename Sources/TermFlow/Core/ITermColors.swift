import Foundation

// MARK: - iTerm2 `.itermcolors` 兼容（TF-TERMINAL-THEME-02）
//
// 文件是标准 XML Property List：顶层字典，键为颜色名，值为包含
// `Red Component` / `Green Component` / `Blue Component` 的字典（0–1 浮点）。
// 本解析器独立于 .termflowtheme，不执行任何脚本，也不修改现有主题数据。
//
// 安全/容错边界：
// - 缺少必需颜色（背景/前景/ANSI 0–15）→ 明确错误，不静默填黑；
// - 分量缺失、非数字、NaN/Inf、超出 0–1 → 明确错误（携带字段名与数值）；
// - 可选颜色（光标/选区/光标文字/选区文字）缺失时按 iTerm2 的常见默认推导，
//   具体默认值在导入预览里以“已补全字段”提示，不伪装成文件原值。
// - 导出时把 TermFlow 专有元数据写成 iTerm2 会忽略的附加键，
//   保证 `.itermcolors` 往返后名称/作者/许可/外观不丢失。

enum ITermColorsError: LocalizedError, Equatable {
    case invalidPlist(String)
    case notADictionary
    case missingColor(String)
    case invalidColor(field: String, reason: String)
    case missingANSI([Int])

    var errorDescription: String? {
        switch self {
        case .invalidPlist(let detail):
            return "无法解析 iTerm2 主题文件：\(detail)"
        case .notADictionary:
            return "iTerm2 主题文件的根节点必须是字典（Property List）"
        case .missingColor(let field):
            return "iTerm2 主题缺少颜色字段「\(field)」"
        case .invalidColor(let field, let reason):
            return "iTerm2 主题颜色「\(field)」无效：\(reason)"
        case .missingANSI(let indexes):
            let list = indexes.map(String.init).joined(separator: "、")
            return "iTerm2 主题缺少 ANSI 颜色：\(list)"
        }
    }
}

enum ITermColorsCodec {

    /// iTerm2 标准键名
    static let backgroundKey = "Background Color"
    static let foregroundKey = "Foreground Color"
    static let cursorKey = "Cursor Color"
    static let cursorTextKey = "Cursor Text Color"
    static let selectionKey = "Selection Color"
    static let selectionTextKey = "Selected Text Color"

    /// iTerm2 实际使用的键名是 `Ansi 0 Color`（非全大写 ANSI）；
    /// 为兼容第三方生成器同时接受两种拼写。
    static func ansiKey(_ index: Int) -> String { "Ansi \(index) Color" }

    private static func ansiColor(_ root: [String: Any], index: Int) throws -> TerminalTheme.RGB? {
        if let value = root[ansiKey(index)] {
            return try parseColor(value, field: ansiKey(index))
        }
        let uppercase = "ANSI \(index) Color"
        if let value = root[uppercase] {
            return try parseColor(value, field: uppercase)
        }
        return nil
    }

    // TermFlow 附加元数据键（iTerm2 会忽略未知键）
    private enum ExtraKey {
        static let name = "TermFlow Theme Name"
        static let author = "TermFlow Author"
        static let license = "TermFlow License"
        static let description = "TermFlow Description"
        static let appearance = "TermFlow Appearance"
        static let version = "TermFlow Version"
    }

    // MARK: - 导入

    /// 解析 `.itermcolors` 数据；`fallbackName` 通常是去掉扩展名的文件名。
    static func decode(data: Data, fallbackName: String) throws -> TerminalTheme {
        let plist: Any
        do {
            var format = PropertyListSerialization.PropertyListFormat.xml
            plist = try PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: &format
            )
        } catch {
            throw ITermColorsError.invalidPlist(error.localizedDescription)
        }
        guard let root = plist as? [String: Any] else {
            throw ITermColorsError.notADictionary
        }

        let background = try requiredColor(root, key: backgroundKey)
        let foreground = try requiredColor(root, key: foregroundKey)

        var ansi: [TerminalTheme.RGB] = []
        var missing: [Int] = []
        for index in 0..<16 {
            if let color = try ansiColor(root, index: index) {
                ansi.append(color)
            } else {
                missing.append(index)
            }
        }
        guard missing.isEmpty else {
            throw ITermColorsError.missingANSI(missing)
        }

        // 可选字段：缺失时按 iTerm2 常见行为推导，UI 会明确列出补全项
        let cursor = try optionalColor(root, key: cursorKey) ?? foreground
        let cursorText = try optionalColor(root, key: cursorTextKey) ?? background
        let selection = try optionalColor(root, key: selectionKey)
            ?? RGBBlend.mix(background, foreground, ratio: 0.22)
        let selectionText = try optionalColor(root, key: selectionTextKey) ?? foreground

        let embeddedName = (root[ExtraKey.name] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (embeddedName?.isEmpty == false ? embeddedName! : fallbackName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let appearance: TerminalTheme.Appearance = {
            if let raw = root[ExtraKey.appearance] as? String,
               let value = TerminalTheme.Appearance(rawValue: raw) {
                return value
            }
            return background.relativeLuminance < 0.35 ? .dark : .light
        }()

        return TerminalTheme(
            id: "custom-" + UUID().uuidString,
            name: name.isEmpty ? "iTerm2 主题" : name,
            appearance: appearance,
            themeDescription: (root[ExtraKey.description] as? String) ?? "从 iTerm2 .itermcolors 导入",
            author: (root[ExtraKey.author] as? String) ?? "",
            version: (root[ExtraKey.version] as? String) ?? "1.0",
            license: (root[ExtraKey.license] as? String) ?? "",
            source: "itermcolors",
            isBuiltIn: false,
            background: background,
            foreground: foreground,
            cursor: cursor,
            selection: selection,
            cursorText: cursorText,
            selectionForeground: selectionText,
            ansi: ansi,
            createdAt: Date(),
            updatedAt: Date()
        )
    }

    /// 解析并返回“补全了哪些可选字段”，供导入预览如实展示。
    static func decodeWithNotes(data: Data, fallbackName: String) throws -> (theme: TerminalTheme, notes: [String]) {
        let plist: Any
        do {
            var format = PropertyListSerialization.PropertyListFormat.xml
            plist = try PropertyListSerialization.propertyList(from: data, options: [], format: &format)
        } catch {
            throw ITermColorsError.invalidPlist(error.localizedDescription)
        }
        guard let root = plist as? [String: Any] else {
            throw ITermColorsError.notADictionary
        }
        let theme = try decode(data: data, fallbackName: fallbackName)
        var notes: [String] = []
        if root[cursorKey] == nil { notes.append("缺少「光标颜色」，已使用前景色") }
        if root[cursorTextKey] == nil { notes.append("缺少「光标文字颜色」，已使用背景色") }
        if root[selectionKey] == nil { notes.append("缺少「选区颜色」，已按前景/背景混合推导") }
        if root[selectionTextKey] == nil { notes.append("缺少「选区文字颜色」，已使用前景色") }
        return (theme, notes)
    }

    // MARK: - 导出

    /// 生成标准 XML Property List；所有可表达颜色字段全部映射。
    static func encode(_ theme: TerminalTheme) throws -> Data {
        var root: [String: Any] = [:]
        root[backgroundKey] = colorDictionary(theme.background)
        root[foregroundKey] = colorDictionary(theme.foreground)
        root[cursorKey] = colorDictionary(theme.cursor)
        root[cursorTextKey] = colorDictionary(theme.resolvedCursorText)
        root[selectionKey] = colorDictionary(theme.selection)
        root[selectionTextKey] = colorDictionary(theme.resolvedSelectionForeground)
        for (index, color) in theme.ansi.enumerated() where index < 16 {
            root[ansiKey(index)] = colorDictionary(color)
        }
        // iTerm2 无法表达的元数据：写入附加键，重新导入时可恢复
        root[ExtraKey.name] = theme.name
        root[ExtraKey.author] = theme.author
        root[ExtraKey.license] = theme.license
        root[ExtraKey.description] = theme.themeDescription
        root[ExtraKey.appearance] = theme.appearance.rawValue
        root[ExtraKey.version] = theme.version

        return try PropertyListSerialization.data(fromPropertyList: root, format: .xml, options: 0)
    }

    static func suggestedFileName(for theme: TerminalTheme) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let clean = theme.name.components(separatedBy: bad).joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (clean.isEmpty ? "TermFlow Theme" : clean) + ".itermcolors"
    }

    // MARK: - 颜色读取

    private static func colorDictionary(_ rgb: TerminalTheme.RGB) -> [String: Any] {
        [
            "Red Component": Double(rgb.r) / 255,
            "Green Component": Double(rgb.g) / 255,
            "Blue Component": Double(rgb.b) / 255,
            "Color Space": "sRGB",
        ]
    }

    private static func requiredColor(_ root: [String: Any], key: String) throws -> TerminalTheme.RGB {
        guard let value = root[key] else { throw ITermColorsError.missingColor(key) }
        return try parseColor(value, field: key)
    }

    private static func optionalColor(_ root: [String: Any], key: String) throws -> TerminalTheme.RGB? {
        guard let value = root[key] else { return nil }
        return try parseColor(value, field: key)
    }

    private static func parseColor(_ value: Any, field: String) throws -> TerminalTheme.RGB {
        guard let dictionary = value as? [String: Any] else {
            throw ITermColorsError.invalidColor(field: field, reason: "值不是颜色字典")
        }
        let red = try component(dictionary, name: "Red Component", field: field)
        let green = try component(dictionary, name: "Green Component", field: field)
        let blue = try component(dictionary, name: "Blue Component", field: field)
        return TerminalTheme.RGB(byte(red), byte(green), byte(blue))
    }

    private static func component(_ dictionary: [String: Any],
                                  name: String,
                                  field: String) throws -> Double {
        guard let raw = dictionary[name] else {
            throw ITermColorsError.invalidColor(field: field, reason: "缺少 \(name)")
        }
        var value: Double
        if let number = raw as? NSNumber {
            value = number.doubleValue
        } else if let string = raw as? String, let parsed = Double(string) {
            value = parsed
        } else {
            throw ITermColorsError.invalidColor(
                field: field,
                reason: "\(name) 不是数字（\(raw)）"
            )
        }
        guard value.isFinite else {
            throw ITermColorsError.invalidColor(field: field, reason: "\(name) 不是有限数值")
        }
        // iTerm2 规范为 0–1 浮点；超出范围视为损坏数据，绝不静默裁剪成黑色
        guard value >= 0, value <= 1 else {
            throw ITermColorsError.invalidColor(
                field: field,
                reason: "\(name) 应在 0–1 之间，实际为 \(value)"
            )
        }
        return value
    }

    private static func byte(_ value: Double) -> UInt8 {
        UInt8(max(0, min(255, Int((value * 255).rounded()))))
    }
}

private enum RGBBlend {
    static func mix(_ a: TerminalTheme.RGB,
                    _ b: TerminalTheme.RGB,
                    ratio: Double) -> TerminalTheme.RGB {
        let t = max(0, min(1, ratio))
        func channel(_ x: UInt8, _ y: UInt8) -> UInt8 {
            UInt8(max(0, min(255, Int((Double(x) * (1 - t) + Double(y) * t).rounded()))))
        }
        return TerminalTheme.RGB(channel(a.r, b.r), channel(a.g, b.g), channel(a.b, b.b))
    }
}
