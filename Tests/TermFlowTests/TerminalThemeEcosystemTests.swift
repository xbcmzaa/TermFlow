import Testing
import Foundation
import SwiftTerm
@testable import TermFlow

// MARK: - TF-TERMINAL-THEME-02：主题生态 / iTerm2 兼容 / 颜色渲染 / 持久化

@MainActor
struct TerminalThemeEcosystemTests {

    private func makeDefaults(_ label: String) -> (UserDefaults, String) {
        let suite = "\(label)-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    private final class NullDelegate: TerminalDelegate {
        func showCursor(source: Terminal) {}
        func hideCursor(source: Terminal) {}
        func send(source: Terminal, data: ArraySlice<UInt8>) {}
        func sizeChanged(source: Terminal) {}
    }

    private func makeTerminal(cols: Int = 80, rows: Int = 4) -> Terminal {
        Terminal(delegate: NullDelegate(), options: TerminalOptions(cols: cols, rows: rows))
    }

    // MARK: - 主题模型与质量

    @Test("内置主题：ID/名称唯一、16 色完整、元数据齐全")
    func builtinThemeQualityGate() {
        let builtins = TerminalTheme.builtins
        #expect(builtins.count >= 22)
        #expect(builtins.count <= 25)
        #expect(Set(builtins.map(\.id)).count == builtins.count, "主题 ID 必须唯一")
        #expect(Set(builtins.map(\.name)).count == builtins.count, "主题名称必须唯一")
        for theme in builtins {
            #expect(theme.ansi.count == 16, "\(theme.name) ANSI 必须 16 色")
            #expect(!theme.name.isEmpty)
            #expect(!theme.author.isEmpty, "\(theme.name) 缺少作者/来源署名")
            #expect(!theme.license.isEmpty, "\(theme.name) 缺少许可证信息")
            // 前景/背景可读性（Solarized Light 官方为 4.1:1，故阈值 4.0）
            #expect(theme.foregroundContrast >= 4.0, "\(theme.name) 前景/背景对比度过低")
            // 光标必须在背景上可见
            #expect(TerminalTheme.RGB.contrast(theme.cursor, theme.background) >= 2.0,
                    "\(theme.name) 光标与背景对比度过低")
        }
    }

    @Test("新增主题存在且不是已有主题的重复")
    func newBuiltinsPresent() {
        let ids = Set(TerminalTheme.builtins.map(\.id))
        #expect(ids.contains("tokyo-night-storm"))
        #expect(ids.contains("rose-pine"))
        #expect(ids.contains("kanagawa"))
        // 已有主题仍在，未被替换
        #expect(ids.contains("tokyo-night"))
        #expect(ids.contains("nord"))
        #expect(ids.contains("catppuccin-mocha"))
        #expect(ids.contains("everforest-dark"))
        // 新增主题的调色板指纹不得与任何已有主题重复
        let newIDs: Set<String> = ["tokyo-night-storm", "rose-pine", "kanagawa"]
        let existing = TerminalTheme.builtins.filter { !newIDs.contains($0.id) }
        for theme in TerminalTheme.builtins where newIDs.contains(theme.id) {
            #expect(!existing.contains { $0.paletteSignature == theme.paletteSignature },
                    "\(theme.name) 与已有主题颜色完全相同")
        }
    }

    @Test("深浅分类覆盖正确")
    func appearanceClassification() {
        let dark = TerminalTheme.builtinDarkThemes
        let light = TerminalTheme.builtinLightThemes
        #expect(dark.count + light.count == TerminalTheme.builtins.count)
        #expect(dark.allSatisfy { $0.appearance == .dark })
        #expect(light.allSatisfy { $0.appearance == .light })
        #expect(light.count >= 6)
        // 浅色背景亮度必须显著高于深色
        let maxDark = dark.map(\.background.relativeLuminance).max() ?? 0
        let minLight = light.map(\.background.relativeLuminance).min() ?? 1
        #expect(minLight > maxDark)
    }

    @Test("复制主题：新 ID、独立数据、内置主题不被修改")
    func duplicatedThemeIsIndependent() {
        let original = TerminalTheme.nord
        let copy = original.duplicated(id: "custom-copy")
        #expect(copy.id != original.id)
        #expect(!copy.isBuiltIn)
        #expect(copy.source == "custom")
        #expect(copy.paletteSignature == original.paletteSignature)

        var edited = copy
        edited.background = TerminalTheme.RGB(1, 2, 3)
        #expect(TerminalTheme.nord.background == original.background)
        #expect(edited.paletteSignature != original.paletteSignature)
    }

    @Test("主题解析回退：未知 ID 回退默认深色")
    func resolveFallsBack() {
        #expect(TerminalTheme.resolve(id: "missing", custom: []).id == TerminalTheme.termFlowDark.id)
        let custom = TerminalTheme.termFlowLight.duplicated(id: "custom-x")
        #expect(TerminalTheme.resolve(id: "custom-x", custom: [custom]).id == "custom-x")
    }

    // MARK: - 收藏

    @Test("收藏：内置/自定义均可、持久化、不改主题数据、删除时清理")
    func favoritesLifecycle() {
        let (defaults, suite) = makeDefaults("favorites")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        let before = TerminalTheme.dracula.paletteSignature

        #expect(store.toggleFavorite(id: "dracula"))
        #expect(store.isFavorite(id: "dracula"))
        #expect(TerminalTheme.dracula.paletteSignature == before, "收藏不得改变主题数据")

        let custom = store.duplicate(TerminalTheme.termFlowDark, name: "收藏测试")
        store.add(custom)
        #expect(store.toggleFavorite(id: custom.id))
        #expect(store.favoriteThemes.count == 2)

        // 重新加载后收藏仍在
        let reloaded = TerminalThemeStore(defaults: defaults)
        #expect(reloaded.isFavorite(id: "dracula"))
        #expect(reloaded.isFavorite(id: custom.id))

        // 删除自定义主题 → 收藏同步清理
        reloaded.remove(id: custom.id)
        #expect(!reloaded.isFavorite(id: custom.id))
        #expect(TerminalThemeStore(defaults: defaults).favoriteIDs == ["dracula"])
    }

    @Test("收藏未知主题被拒绝，不会写入脏数据")
    func favoriteUnknownRejected() {
        let (defaults, suite) = makeDefaults("favorites-unknown")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        #expect(!store.toggleFavorite(id: "does-not-exist"))
        #expect(store.favoriteIDs.isEmpty)
    }

    @Test("编辑自定义主题：只改自身，不影响内置与其他自定义主题")
    func editingCustomThemeIsIsolated() {
        let (defaults, suite) = makeDefaults("edit-custom")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)

        var first = store.duplicate(TerminalTheme.nord, name: "自定义 A")
        first.background = TerminalTheme.RGB(5, 6, 7)
        store.add(first)
        let second = store.add(store.duplicate(TerminalTheme.termFlowDark, name: "自定义 B"))

        var edited = first
        edited.foreground = TerminalTheme.RGB(200, 201, 202)
        let saved = store.update(edited)

        #expect(store.theme(id: saved.id).foreground == TerminalTheme.RGB(200, 201, 202))
        #expect(store.theme(id: second.id) == second)
        #expect(TerminalTheme.nord.foreground != TerminalTheme.RGB(200, 201, 202))
        // 重新加载后修改仍在
        #expect(TerminalThemeStore(defaults: defaults)
            .theme(id: saved.id).foreground == TerminalTheme.RGB(200, 201, 202))
    }

    // MARK: - 导入去重 / 重名 / 唯一 ID

    @Test("导入：同名同色不重复、重名自动序号、ID 自动唯一")
    func importRules() {
        let (defaults, suite) = makeDefaults("import-rules")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)

        // 重名（不同颜色）→ 自动生成新名称
        var theme = TerminalTheme.termFlowDark.duplicated(id: "custom-a", name: "Nord")
        theme.background = TerminalTheme.RGB(1, 1, 1)
        let first = store.importTheme(theme)
        #expect(!first.isDuplicate)
        #expect(first.renamed)
        #expect(first.theme.name == "Nord 2")
        #expect(first.theme.id != TerminalTheme.nord.id)

        // 同名同色 → 视为重复
        let second = store.importTheme(first.theme)
        #expect(second.isDuplicate)
        #expect(store.customThemes.count == 1)

        // ID 与内置冲突 → 重新生成，不覆盖内置
        var conflicting = TerminalTheme.termFlowLight
        conflicting.id = TerminalTheme.nord.id
        conflicting.name = "完全不同的主题"
        conflicting.background = TerminalTheme.RGB(9, 9, 9)
        let third = store.importTheme(conflicting)
        #expect(!third.isDuplicate)
        #expect(third.theme.id != TerminalTheme.nord.id)
        #expect(TerminalTheme.nord.background != TerminalTheme.RGB(9, 9, 9))
    }

    // MARK: - iTerm2 .itermcolors 测试样本

    private func colorEntry(_ key: String,
                            red: Double,
                            green: Double,
                            blue: Double) -> String {
        func fmt(_ value: Double) -> String {
            String(format: "%.6f", locale: Locale(identifier: "en_US_POSIX"), value)
        }
        return """
            <key>\(key)</key>
            <dict>
                <key>Alpha Component</key>
                <real>1</real>
                <key>Blue Component</key>
                <real>\(fmt(blue))</real>
                <key>Color Space</key>
                <string>sRGB</string>
                <key>Green Component</key>
                <real>\(fmt(green))</real>
                <key>Red Component</key>
                <real>\(fmt(red))</real>
            </dict>
        """
    }

    private func rgb(_ value: TerminalTheme.RGB) -> (Double, Double, Double) {
        (Double(value.r) / 255, Double(value.g) / 255, Double(value.b) / 255)
    }

    /// 生成与真实 iTerm2 导出结构一致的 XML Property List 测试样本
    private func makeITermSample(theme: TerminalTheme = .catppuccinMocha,
                                 includeCursor: Bool = true,
                                 includeSelection: Bool = true,
                                 embeddedName: String? = nil,
                                 overrideFirstANSI: TerminalTheme.RGB? = nil,
                                 invalidRed: Double? = nil) -> Data {
        var entries: [String] = []
        let bg = rgb(theme.background)
        let fg = rgb(theme.foreground)
        entries.append(colorEntry("Background Color", red: bg.0, green: bg.1, blue: bg.2))
        entries.append(colorEntry("Foreground Color", red: fg.0, green: fg.1, blue: fg.2))
        if includeCursor {
            let cursor = rgb(theme.cursor)
            entries.append(colorEntry("Cursor Color", red: cursor.0, green: cursor.1, blue: cursor.2))
            let cursorText = rgb(theme.resolvedCursorText)
            entries.append(colorEntry("Cursor Text Color",
                                      red: cursorText.0, green: cursorText.1, blue: cursorText.2))
        }
        if includeSelection {
            let selection = rgb(theme.selection)
            entries.append(colorEntry("Selection Color",
                                      red: selection.0, green: selection.1, blue: selection.2))
            let selectedText = rgb(theme.resolvedSelectionForeground)
            entries.append(colorEntry("Selected Text Color",
                                      red: selectedText.0, green: selectedText.1, blue: selectedText.2))
        }
        for (index, value) in theme.ansi.enumerated() {
            let color = index == 0 ? (overrideFirstANSI ?? value) : value
            let c = rgb(color)
            entries.append(colorEntry("Ansi \(index) Color",
                                      red: index == 0 && invalidRed != nil ? invalidRed! : c.0,
                                      green: c.1,
                                      blue: c.2))
        }
        if let embeddedName {
            entries.append("<key>TermFlow Theme Name</key><string>\(embeddedName)</string>")
        }
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
        \(entries.joined(separator: "\n"))
        </dict>
        </plist>
        """
        return Data(xml.utf8)
    }

    private func decodeError(_ data: Data) -> ITermColorsError? {
        do {
            _ = try ITermColorsCodec.decode(data: data, fallbackName: "sample")
            return nil
        } catch let error as ITermColorsError {
            return error
        } catch {
            return nil
        }
    }

    @Test("iTerm2 导入：完整文件映射全部颜色字段")
    func itermDecodesCompleteFile() throws {
        let source = TerminalTheme.rosePine
        let data = makeITermSample(theme: source)
        let theme = try ITermColorsCodec.decode(data: data, fallbackName: "Rosé Pine Sample")
        #expect(theme.name == "Rosé Pine Sample")
        #expect(theme.background == source.background)
        #expect(theme.foreground == source.foreground)
        #expect(theme.cursor == source.cursor)
        #expect(theme.resolvedCursorText == source.resolvedCursorText)
        #expect(theme.selection == source.selection)
        #expect(theme.resolvedSelectionForeground == source.resolvedSelectionForeground)
        #expect(theme.ansi == source.ansi)
        #expect(theme.appearance == .dark)
        #expect(!theme.isBuiltIn)
        #expect(theme.source == "itermcolors")
    }

    @Test("iTerm2 导入：缺少可选字段时使用明确默认值并提示")
    func itermFillsOptionalColors() throws {
        let data = makeITermSample(includeCursor: false, includeSelection: false)
        let (theme, notes) = try ITermColorsCodec.decodeWithNotes(data: data, fallbackName: "No Optional")
        #expect(theme.cursor == terminalForegroundFallback(theme))
        #expect(notes.count == 4)
        #expect(notes.contains { $0.contains("光标颜色") })
        #expect(notes.contains { $0.contains("选区颜色") })
    }

    private func terminalForegroundFallback(_ theme: TerminalTheme) -> TerminalTheme.RGB {
        theme.foreground
    }

    @Test("iTerm2 导入：缺少 ANSI 色时给出具体缺失索引")
    func itermRejectsMissingANSI() {
        // 删掉 Ansi 15 条目
        var xml = String(decoding: makeITermSample(), as: UTF8.self)
        if let range = xml.range(of: "<key>Ansi 15 Color</key>"),
           let end = xml.range(of: "</dict>", range: range.upperBound..<xml.endIndex) {
            xml.removeSubrange(range.lowerBound..<end.upperBound)
        }
        let error = decodeError(Data(xml.utf8))
        #expect(error == .missingANSI([15]))
    }

    @Test("iTerm2 导入：非法 XML / 非法 RGB / 缺失分量均给出明确错误")
    func itermRejectsInvalidInput() {
        // 非法 XML
        let malformed = decodeError(Data("<plist><dict><key>oops".utf8))
        #expect(malformed != nil)
        if case .invalidPlist = malformed {} else {
            Issue.record("非法 XML 应返回 invalidPlist，实际：\(String(describing: malformed))")
        }

        // 非法 RGB（> 1）
        let outOfRange = decodeError(makeITermSample(invalidRed: 1.5))
        if case .invalidColor(let field, let reason) = outOfRange {
            #expect(field == "Ansi 0 Color")
            #expect(reason.contains("0–1"))
        } else {
            Issue.record("超范围分量应返回 invalidColor，实际：\(String(describing: outOfRange))")
        }

        // 缺失 Red Component
        var missing = String(decoding: makeITermSample(), as: UTF8.self)
        missing = missing.replacingOccurrences(of: "<key>Red Component</key>", with: "<key>No Red</key>")
        let missingError = decodeError(Data(missing.utf8))
        if case .invalidColor(_, let reason) = missingError {
            #expect(reason.contains("Red Component"))
        } else {
            Issue.record("缺失分量应返回 invalidColor，实际：\(String(describing: missingError))")
        }

        // 根节点不是字典
        let arrayPlist = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><array><string>x</string></array></plist>
        """.utf8)
        #expect(decodeError(arrayPlist) == .notADictionary)
    }

    @Test("iTerm2 导出：标准 XML、元数据保留、往返颜色一致")
    func itermExportRoundTrip() throws {
        let source = TerminalTheme.tokyoNightStorm
        let data = try ITermColorsCodec.encode(source)
        let text = String(decoding: data, as: UTF8.self)
        #expect(text.hasPrefix("<?xml"))
        #expect(text.contains("<key>Ansi 15 Color</key>"))
        #expect(text.contains("<key>Cursor Text Color</key>"))
        #expect(text.contains("<key>TermFlow Theme Name</key>"))
        #expect(text.contains(source.name))

        let decoded = try ITermColorsCodec.decode(data: data, fallbackName: "ignored")
        #expect(decoded.name == source.name)
        #expect(decoded.author == source.author)
        #expect(decoded.license == source.license)
        #expect(decoded.appearance == source.appearance)
        #expect(decoded.background == source.background)
        #expect(decoded.foreground == source.foreground)
        #expect(decoded.cursor == source.cursor)
        #expect(decoded.selection == source.selection)
        #expect(decoded.ansi == source.ansi)
    }

    @Test("iTerm2 导入后保存、再次导入识别为重复、同名冲突自动改名")
    func itermImportIntoSore() throws {
        let (defaults, suite) = makeDefaults("iterm-import")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)

        // 嵌入名称与内置主题同名 → 自动改名
        let conflictData = makeITermSample(embeddedName: "Nord")
        let conflictTheme = try ITermColorsCodec.decode(data: conflictData, fallbackName: "x")
        let first = store.importTheme(conflictTheme)
        #expect(first.renamed)
        #expect(first.theme.name == "Nord 2")

        // 持久化后重新加载仍在
        let reloaded = TerminalThemeStore(defaults: defaults)
        #expect(reloaded.customThemes.count == 1)
        #expect(reloaded.customThemes.first?.name == "Nord 2")

        // 同一文件再次导入 → 颜色指纹相同，识别为重复（即使名称已被自动改写）
        let again = reloaded.importTheme(conflictTheme)
        #expect(again.isDuplicate)
        #expect(reloaded.customThemes.count == 1)

        // 导入后导出 → 再次导入仍识别为重复
        let exported = try ITermColorsCodec.encode(first.theme)
        let roundTripped = try ITermColorsCodec.decode(data: exported, fallbackName: "x")
        #expect(roundTripped.paletteSignature == first.theme.paletteSignature)
        #expect(reloaded.importTheme(roundTripped).isDuplicate)
    }

    // MARK: - ANSI 16 / 256 / True Color 渲染兼容

    @Test("ANSI 16 色安装到 SwiftTerm：索引与颜色一一对应")
    func installsAnsi16Palette() {
        let theme = TerminalTheme.kanagawa
        let terminal = makeTerminal()
        terminal.installPalette(colors: theme.ansi.map {
            Color(red8: UInt16($0.r), green8: UInt16($0.g), blue8: UInt16($0.b))
        })
        for index in 0..<16 {
            let expected = theme.ansi[index]
            let actual = terminal.paletteColor(index: index)
            #expect(actual?.red == UInt16(expected.r) * 257, "ANSI \(index) 红色分量不一致")
            #expect(actual?.green == UInt16(expected.g) * 257, "ANSI \(index) 绿色分量不一致")
            #expect(actual?.blue == UInt16(expected.b) * 257, "ANSI \(index) 蓝色分量不一致")
        }
    }

    @Test("ANSI 256 色：16 色主题切换后立方体与灰阶仍完整")
    func extendedPaletteAfterThemeSwitch() {
        let terminal = makeTerminal()
        func install(_ theme: TerminalTheme) {
            terminal.installPalette(colors: theme.ansi.map {
                Color(red8: UInt16($0.r), green8: UInt16($0.g), blue8: UInt16($0.b))
            })
        }
        install(.rosePine)
        let firstRed = terminal.paletteColor(index: 1)
        let cube = (16...231).compactMap { terminal.paletteColor(index: $0) }
        let grays = (232...255).compactMap { terminal.paletteColor(index: $0) }
        #expect(cube.count == 216)
        #expect(grays.count == 24)
        // 灰阶亮度单调递增
        #expect(zip(grays, grays.dropFirst()).allSatisfy { $0.red <= $1.red })

        install(.kanagawa)
        // 16 色随主题变化
        #expect(terminal.paletteColor(index: 1) != firstRed)
        // 扩展调色板仍完整
        #expect((16...255).allSatisfy { terminal.paletteColor(index: $0) != nil })
    }

    @Test("True Color：主题切换不污染程序指定的 24 位颜色")
    func trueColorSurvivesThemeSwitch() {
        let terminal = makeTerminal()
        terminal.feed(text: "\u{1B}[38;2;255;100;50mX\u{1B}[48;2;10;20;30mY")
        #expect(terminal.getCharData(col: 0, row: 0)?.attribute.fg
                == .trueColor(red: 255, green: 100, blue: 50))
        #expect(terminal.getCharData(col: 1, row: 0)?.attribute.bg
                == .trueColor(red: 10, green: 20, blue: 30))

        terminal.installPalette(colors: TerminalTheme.nord.ansi.map {
            Color(red8: UInt16($0.r), green8: UInt16($0.g), blue8: UInt16($0.b))
        })
        #expect(terminal.getCharData(col: 0, row: 0)?.attribute.fg
                == .trueColor(red: 255, green: 100, blue: 50))
        #expect(terminal.getCharData(col: 1, row: 0)?.attribute.bg
                == .trueColor(red: 10, green: 20, blue: 30))

        terminal.installPalette(colors: TerminalTheme.githubDark.ansi.map {
            Color(red8: UInt16($0.r), green8: UInt16($0.g), blue8: UInt16($0.b))
        })
        #expect(terminal.getCharData(col: 0, row: 0)?.attribute.fg
                == .trueColor(red: 255, green: 100, blue: 50))
    }

    @Test("ANSI 256 / True Color SGR 解析与重置")
    func ansiSGRCompatibility() {
        let terminal = makeTerminal()
        terminal.feed(text: "\u{1B}[38;5;196mA\u{1B}[48;5;21mB\u{1B}[0mC")
        #expect(terminal.getCharData(col: 0, row: 0)?.attribute.fg == .ansi256(code: 196))
        #expect(terminal.getCharData(col: 1, row: 0)?.attribute.bg == .ansi256(code: 21))
        #expect(terminal.getCharData(col: 2, row: 0)?.attribute.fg == .defaultColor)
        #expect(terminal.getCharData(col: 2, row: 0)?.attribute.bg == .defaultColor)

        let styleTerminal = makeTerminal(cols: 8, rows: 2)
        styleTerminal.feed(text: "\u{1B}[1;4;3mS\u{1B}[0mT")
        let style = styleTerminal.getCharData(col: 0, row: 0)?.attribute.style
        #expect(style?.contains(.bold) == true)
        #expect(style?.contains(.underline) == true)
        #expect(style?.contains(.italic) == true)
        #expect(styleTerminal.getCharData(col: 1, row: 0)?.attribute.style.contains(.bold) == false)
    }

    // MARK: - 真实预览内容

    @Test("SwiftTerm 预览内容覆盖要求的所有视觉元素")
    func previewContentCoverage() {
        let content = TerminalThemeLivePreview.Coordinator.previewContent(theme: .termFlowDark)
        #expect(content.contains("\u{1B}[1m"), "缺少粗体")
        #expect(content.contains("\u{1B}[3m"), "缺少斜体")
        #expect(content.contains("\u{1B}[4m"), "缺少下划线")
        #expect(content.contains("[38;5;"), "缺少 ANSI 256 前景色")
        #expect(content.contains("[48;5;"), "缺少 ANSI 256 背景色")
        #expect(content.contains("[38;2;"), "缺少 True Color 前景色")
        #expect(content.contains("[48;2;"), "缺少 True Color 背景色")
        #expect(content.contains("ERROR"))
        #expect(content.contains("WARN"))
        #expect(content.contains("OK"))
        #expect(content.contains("/var/lib/docker"))
        #expect(content.contains("search_target"))
        // 16 色块至少覆盖 0–15
        for index in 0..<16 {
            #expect(content.contains("[48;5;\(index)m"))
        }
        // 内容可被真实终端解析（不抛错、有输出）
        let terminal = makeTerminal(cols: 120, rows: 30)
        terminal.feed(text: content)
        #expect(terminal.getCharData(col: 0, row: 0) != nil)
    }

    // MARK: - 持久化与生命周期

    @Test("重启加载：全局槽位/收藏/自定义主题保持，删除后引用回退")
    func persistenceAcrossRestart() throws {
        let (defaults, suite) = makeDefaults("theme-persistence")
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = TerminalThemeStore(defaults: defaults)
        let custom = store.duplicate(TerminalTheme.tokyoNightStorm, name: "重启测试")
        store.add(custom)
        store.toggleFavorite(id: custom.id)

        let settings = TerminalSettings(defaults: defaults)
        settings.darkThemeID = custom.id
        settings.lightThemeID = TerminalTheme.termFlowLight.id
        settings.customThemeID = custom.id

        // 模拟重启
        let reloadedStore = TerminalThemeStore(defaults: defaults)
        let reloadedSettings = TerminalSettings(defaults: defaults)
        #expect(reloadedStore.customThemes.contains { $0.id == custom.id })
        #expect(reloadedStore.isFavorite(id: custom.id))
        #expect(reloadedSettings.darkThemeID == custom.id)
        #expect(reloadedSettings.customThemeID == custom.id)

        // 删除后引用回退到内置主题
        let replacement = TerminalTheme.termFlowDark
        ThemeReferenceRewriter.rewrite(themeID: custom.id,
                                       replacement: replacement,
                                       sessionStore: SessionStore(database: try makeDatabase()),
                                       liveSessions: [],
                                       settings: reloadedSettings)
        reloadedStore.remove(id: custom.id)
        let finalSettings = TerminalSettings(defaults: defaults)
        let finalStore = TerminalThemeStore(defaults: defaults)
        #expect(finalSettings.darkThemeID == replacement.id)
        #expect(finalSettings.customThemeID == replacement.id)
        #expect(!finalStore.contains(id: custom.id))
        #expect(!finalStore.isFavorite(id: custom.id))
        #expect(TerminalTheme.resolve(id: finalSettings.darkThemeID,
                                      custom: finalStore.customThemes).id == replacement.id)
    }

    private func makeDatabase() throws -> SQLiteDatabase {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-theme-eco-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
    }
}
