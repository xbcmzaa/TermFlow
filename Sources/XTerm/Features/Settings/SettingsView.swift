import SwiftUI
import AppKit

/// 设置页（v0.15.0）：左侧分组表单 + 右侧终端实时预览
/// 分组：通用 / 主题 / 颜色 / 排版 / 光标 / 语义高亮 / 安全
struct SettingsView: View {
    @ObservedObject private var settings = TerminalSettings.shared
    @State private var monoFamilies: [String] = []

    var body: some View {
        HStack(spacing: 0) {
            Form {
                generalSection
                themeSection
                colorSection
                typographySection
                cursorSection
                highlightingSection
                securitySection
            }
            .formStyle(.grouped)
            .frame(width: 460)

            Divider()

            TerminalAppearancePreview(settings: settings)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(TermFlowPalette.windowBackground)
        }
        .frame(minWidth: 820, minHeight: 680)
        .onAppear(perform: loadFonts)
    }

    // MARK: 通用

    private var generalSection: some View {
        Section("通用") {
            Picker("外观模式", selection: $settings.appearance) {
                Text("跟随系统").tag("system")
                Text("深色").tag("dark")
                Text("浅色").tag("light")
            }
        }
    }

    // MARK: 主题

    private var themeSection: some View {
        Section {
            Picker("配色方案", selection: $settings.themeID) {
                ForEach(TerminalTheme.builtins) { theme in
                    Text(theme.name).tag(theme.id)
                }
            }
            .onChange(of: settings.themeID) { _, _ in
                // 切换官方主题时清除自定义色板，避免旧覆盖遮住新主题
                settings.customPalette = nil
            }

            HStack(spacing: 4) {
                ForEach(Array(settings.theme.ansi.enumerated()), id: \.offset) { _, rgb in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(rgb.color)
                        .frame(height: 14)
                }
            }
            .padding(.vertical, 2)

            if let contrast = Optional(settings.theme.foregroundContrast), contrast < 4.5 {
                Label(String(format: "前景/背景对比度 %.1f:1，低于 4.5:1", contrast),
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("主题")
        } footer: {
            Text("256 色由 16 色按 xterm 规则推导；TrueColor 由 SGR 38;2/48;2 直接渲染。")
                .font(.caption)
        }
    }

    // MARK: 颜色（自定义色板）

    private var colorSection: some View {
        Section {
            colorRow("背景", binding: paletteBinding(\.background))
            colorRow("前景", binding: paletteBinding(\.foreground))
            colorRow("光标", binding: paletteBinding(\.cursor))
            colorRow("选区", binding: paletteBinding(\.selection))

            VStack(alignment: .leading, spacing: 6) {
                Text("ANSI 16 色")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(24), spacing: 8), count: 8), spacing: 8) {
                    ForEach(0..<16, id: \.self) { index in
                        ColorPicker("", selection: ansiBinding(index), supportsOpacity: false)
                            .labelsHidden()
                            .frame(width: 24, height: 24)
                            .help("ANSI \(index)")
                    }
                }
            }
            .padding(.vertical, 2)

            Button("恢复当前主题默认颜色") {
                settings.customPalette = nil
            }
            .disabled(settings.customPalette == nil)
        } header: {
            Text("颜色")
        } footer: {
            Text("自定义仅作用于全局主题；服务器或会话指定主题时使用该主题的官方色板。")
                .font(.caption)
        }
    }

    private func colorRow(_ label: String, binding: Binding<Color>) -> some View {
        LabeledContent(label) {
            HStack {
                ColorPicker("", selection: binding, supportsOpacity: false)
                    .labelsHidden()
                Text(hexString(binding.wrappedValue))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    // MARK: 排版

    private var typographySection: some View {
        Section("排版") {
            Picker("字体", selection: $settings.fontName) {
                ForEach(fontOptions, id: \.self) { family in
                    Text(family).tag(family)
                }
            }
            Picker("字号", selection: $settings.fontSize) {
                ForEach([10.0, 11, 12, 13, 14, 15, 16, 18, 20, 24], id: \.self) { size in
                    Text("\(Int(size)) pt").tag(size)
                }
            }
            LabeledContent("行距") {
                HStack(spacing: 8) {
                    Slider(value: $settings.lineHeight, in: 0.9...1.8, step: 0.05)
                        .frame(width: 160)
                    Text(String(format: "%.2f×", settings.lineHeight))
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 48, alignment: .trailing)
                }
            }
        }
    }

    // MARK: 光标

    private var cursorSection: some View {
        Section("光标") {
            Picker("形状", selection: $settings.cursorStyle) {
                Text("块状").tag("block")
                Text("竖线").tag("bar")
                Text("下划线").tag("underline")
            }
            Toggle("闪烁", isOn: $settings.cursorBlink)
            Text("光标形状对新打开的终端生效；颜色与闪烁即时生效。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 语义高亮（Phase 3 实现前先占位分组，避免设置页结构后续大改）

    private var highlightingSection: some View {
        Section("语义高亮") {
            Toggle("启用智能语义高亮", isOn: $settings.semanticHighlightEnabled)
            Text("只对未被 ANSI 明确着色的普通文本做识别；不修改终端缓冲区与 SSH 数据。")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(HighlightCategory.allCases) { category in
                Toggle(category.label, isOn: binding(for: category))
                    .disabled(!settings.semanticHighlightEnabled)
            }
        }
    }

    // MARK: 安全

    private var securitySection: some View {
        Section("安全") {
            Toggle("Touch ID 保护已保存密码", isOn: $settings.useTouchID)
            Text("密码经 AES-GCM 本地加密存储；开启后读取时需 Touch ID 或开机密码验证（验证通过后 5 分钟内免重复），不依赖系统钥匙串弹窗。")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 绑定与辅助

    private var palette: TerminalPaletteOverride {
        settings.customPalette ?? TerminalPaletteOverride(theme: TerminalTheme.builtin(id: settings.themeID))
    }

    private func paletteBinding(_ keyPath: WritableKeyPath<TerminalPaletteOverride, TerminalTheme.RGB>) -> Binding<Color> {
        Binding(
            get: { palette[keyPath: keyPath].color },
            set: { newValue in
                var updated = palette
                updated[keyPath: keyPath] = TerminalTheme.RGB(nsColor: NSColor(newValue))
                settings.customPalette = updated
            }
        )
    }

    private func ansiBinding(_ index: Int) -> Binding<Color> {
        Binding(
            get: { palette.ansi[index].color },
            set: { newValue in
                var updated = palette
                updated.ansi[index] = TerminalTheme.RGB(nsColor: NSColor(newValue))
                settings.customPalette = updated
            }
        )
    }

    private func binding(for category: HighlightCategory) -> Binding<Bool> {
        switch category {
        case .ip: return $settings.highlightIP
        case .url: return $settings.highlightURL
        case .path: return $settings.highlightPath
        case .error: return $settings.highlightError
        case .warning: return $settings.highlightWarning
        case .success: return $settings.highlightSuccess
        case .timestamp: return $settings.highlightTimestamp
        case .hash: return $settings.highlightHash
        }
    }

    private func hexString(_ color: Color) -> String {
        TerminalTheme.RGB(nsColor: NSColor(color)).hex
    }

    private func loadFonts() {
        guard monoFamilies.isEmpty else { return }
        monoFamilies = TerminalSettings.monospacedFontFamilies()
        if !monoFamilies.contains(settings.fontName) {
            monoFamilies.insert(settings.fontName, at: 0)
        }
    }

    private var fontOptions: [String] {
        monoFamilies.isEmpty ? [settings.fontName] : monoFamilies
    }
}

// MARK: - 终端外观实时预览

private struct TerminalAppearancePreview: View {
    @ObservedObject var settings: TerminalSettings

    private var theme: TerminalTheme { settings.theme }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("实时预览")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            terminalCard

            Text("256 色 / TrueColor 由终端渲染器直接处理；自定义色板只覆盖 16 色基础色。")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)

            Spacer()
        }
        .padding(18)
    }

    private var terminalCard: some View {
        VStack(alignment: .leading, spacing: max(2, settings.fontSize * 0.28 * settings.lineHeight)) {
            line("user@termflow:~$ ls -la", color: theme.foreground)
            line("drwxr-xr-x  deploy  staff   /var/log", color: theme.ansi[4])
            line("-rw-r--r--  deploy  staff   README.md", color: theme.foreground)
            line("ERROR  connect timeout", color: theme.ansi[1])
            line("WARN   retrying in 2s", color: theme.ansi[3])
            line("SUCCESS  deployed 2026-11-05 12:00", color: theme.ansi[2])
            HStack(spacing: 0) {
                Text("user@termflow:~$ ")
                    .foregroundStyle(theme.ansi[2].color)
                cursor
            }
            .padding(.top, 2)
        }
        .font(previewFont)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.background.color)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.white.opacity(0.08)))
    }

    private func line(_ text: String, color: TerminalTheme.RGB) -> some View {
        Text(text)
            .foregroundStyle(color.color)
            .lineLimit(1)
    }

    private var cursor: some View {
        Group {
            switch settings.cursorStyle {
            case "bar":
                Rectangle().fill(theme.cursor.color).frame(width: 2, height: settings.fontSize * 1.15)
            case "underline":
                Rectangle().fill(theme.cursor.color).frame(width: settings.fontSize * 0.6, height: 2)
            default:
                Rectangle().fill(theme.cursor.color)
                    .frame(width: settings.fontSize * 0.6, height: settings.fontSize * 1.1)
                    .opacity(settings.cursorBlink ? 0.75 : 1)
            }
        }
    }

    private var previewFont: Font {
        if NSFont(name: settings.fontName, size: settings.fontSize) != nil {
            return .custom(settings.fontName, size: settings.fontSize)
        }
        return .system(size: settings.fontSize, design: .monospaced)
    }
}

// MARK: - 颜色转换

extension TerminalTheme.RGB {
    var color: Color {
        Color(red: Double(r) / 255, green: Double(g) / 255, blue: Double(b) / 255)
    }

    init(nsColor: NSColor) {
        let c = nsColor.usingColorSpace(.sRGB) ?? nsColor
        self.init(
            UInt8(max(0, min(255, Int((c.redComponent * 255).rounded())))),
            UInt8(max(0, min(255, Int((c.greenComponent * 255).rounded())))),
            UInt8(max(0, min(255, Int((c.blueComponent * 255).rounded()))))
        )
    }
}