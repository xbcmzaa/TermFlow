import SwiftUI
import AppKit

// MARK: - 设置页（v0.23.0 重构：左路径导航 + 右具体内容）
// 设计依据（用户要求）：
//  - "左边是路径、右侧放具体的内容"——左侧分类导航（路径）+ 右侧按分类展示内容，
//    内容区顶部带"设置 › 分类"面包屑；
//  - 新增「关于」：版本/构建信息 + 开源软件致谢——引用开源逐项列出名称、许可证与主页
//    （MIT / Apache-2.0 / ISC），完整许可证文本见仓库 THIRD_PARTY_NOTICES.md，避免侵权；
//  - 外观跟随设置的"外观模式"（与主窗口 / SFTP 浏览器同源）；
//  - Liquid Glass：侧栏用系统 .sidebar（macOS 26 原生玻璃材质），
//    关于页应用徽章用 .glassEffect（26+；15/25 回退实色圆角块）。

struct SettingsView: View {
    @ObservedObject private var settings = TerminalSettings.shared
    @State private var monoFamilies: [String] = []
    @State private var section: SettingsSection = .general

    /// App 菜单「关于 TermFlow」打开设置窗口时的目标分类（窗口尚未创建时先记录）
    static var pendingSection: SettingsSection?

    enum SettingsSection: String, CaseIterable, Identifiable {
        case general = "通用"
        case theme = "主题"
        case color = "颜色"
        case typography = "排版"
        case cursor = "光标"
        case highlighting = "语义高亮"
        case completion = "智能补全"
        case about = "关于"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .theme: return "paintpalette"
            case .color: return "eyedropper"
            case .typography: return "text.alignleft"
            case .cursor: return "cursorarrow"
            case .highlighting: return "highlighter"
            case .completion: return "sparkles"
            case .about: return "info.circle"
            }
        }

        /// 左导航副标题（路径说明）
        var subtitle: String {
            switch self {
            case .general: return "外观模式"
            case .theme: return "配色方案"
            case .color: return "自定义色板"
            case .typography: return "字体与行距"
            case .cursor: return "形状与闪烁"
            case .highlighting: return "文本识别"
            case .completion: return "命令补全与 Shell 集成"
            case .about: return "版本与开源致谢"
            }
        }

        /// 内容区面包屑（路径式标题）
        var detailTitle: String { "设置 › \(rawValue)" }
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            content
        }
        .frame(minWidth: 880, minHeight: 720)
        .preferredColorScheme(settings.colorScheme)
        .onAppear {
            loadFonts()
            if let pending = Self.pendingSection {
                section = pending
                Self.pendingSection = nil
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .termFlowShowAbout)) { _ in
            section = .about
        }
    }

    // MARK: 左：路径导航

    private var sidebar: some View {
        List(SettingsSection.allCases, selection: $section) { item in
            HStack(spacing: 8) {
                Image(systemName: item.icon)
                    .font(.system(size: 12))
                    .foregroundStyle(section == item ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                    .frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.rawValue)
                        .font(.system(size: 12, weight: section == item ? .semibold : .regular))
                    Text(item.subtitle)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .tag(item)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .listStyle(.sidebar)
        .frame(width: 216)
    }

    // MARK: 右：具体内容（面包屑 + 表单）

    private var content: some View {
        VStack(spacing: 0) {
            HStack {
                Text(section.detailTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 14)
            .padding(.bottom, 4)

            Form {
                switch section {
                case .general:
                    generalSection
                case .theme:
                    themeSection
                    previewSection
                case .color:
                    colorSection
                    previewSection
                case .typography:
                    typographySection
                    previewSection
                case .cursor:
                    cursorSection
                case .highlighting:
                    highlightingSection
                case .completion:
                    completionSection
                case .about:
                    aboutSection
                    openSourceSection
                }
            }
            .formStyle(.grouped)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: 通用

    private var generalSection: some View {
        Section {
            Picker("外观模式", selection: $settings.appearance) {
                Text("跟随系统").tag("system")
                Text("深色").tag("dark")
                Text("浅色").tag("light")
            }
        } header: {
            Text("通用")
        } footer: {
            Text("作用于主窗口、SFTP 浏览器与设置页；终端配色由「主题」独立控制。")
                .font(.caption)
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

    // MARK: 语义高亮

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

    // MARK: 智能补全（P6：设置页智能补全节 + Shell 集成指引）

    /// Shell 集成安装片段的目标 shell（bash / zsh）
    @State private var integrationShell: String = "bash"

    private var completionSection: some View {
        Group {
            Section("命令补全") {
                Toggle("启用智能命令补全", isOn: $settings.suggestionEnabled)
                if settings.suggestionEnabled {
                    Stepper(value: $settings.maxSuggestions, in: 3...15) {
                        LabeledContent("候选数量上限", value: "\(settings.maxSuggestions) 条")
                    }
                    Stepper(value: $settings.suggestionMinChars, in: 1...3) {
                        LabeledContent("最少触发字符", value: "\(settings.suggestionMinChars) 字符")
                    }
                    Toggle("↑↓ 键优先切换历史命令", isOn: $settings.arrowKeysNavigateHistory)
                    Toggle("远程路径补全", isOn: $settings.remotePathCompletionEnabled)
                    Toggle("候选显示中文说明", isOn: $settings.suggestionChineseDescriptions)
                    Toggle("候选显示分类图标", isOn: $settings.suggestionShowIcons)
                }
                Text("命令与子命令/参数来自本地知识库（71 条，零网络）；远程路径与命令存在性验证只用只读命令（ls / ps / command -v），按会话缓存，不会逐键发起请求。Enter 只填入不执行。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Shell 集成（OSC 133）") {
                Text("不安装片段也可用（光标行启发式降级）；安装后获得精确模式：命令行重建不再依赖启发式，多行编辑/续行场景更准。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Picker("目标 Shell", selection: $integrationShell) {
                    Text("Bash（~/.bashrc）").tag("bash")
                    Text("Zsh（~/.zshrc）").tag("zsh")
                }
                .pickerStyle(.segmented)
                .frame(width: 300)

                VStack(alignment: .leading, spacing: 6) {
                    Text("安装步骤")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(ShellIntegrationScript.installHint(forShell: integrationShell))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack {
                    Button("复制集成片段") {
                        let script = ShellIntegrationScript.script(forShell: integrationShell)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(script, forType: .string)
                    }
                    Spacer()
                }
                Text("片段仅在 TermFlow 会话内生效（TERM_PROGRAM 守卫），不影响其他终端；卸载时删除 rc 文件中「TermFlow shell integration」标记区段即可。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: 实时预览

    private var previewSection: some View {
        Section("实时预览") {
            TerminalAppearancePreview(settings: settings)
        }
    }

    // MARK: 关于（版本 + 开源致谢）

    private var aboutSection: some View {
        Section("关于") {
            HStack(alignment: .center, spacing: 12) {
                appBadge
                VStack(alignment: .leading, spacing: 3) {
                    Text("TermFlow")
                        .font(.system(size: 15, weight: .semibold))
                    Text("版本 \(appVersion)（build \(appBuild)）")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Text("原生 macOS SSH 工作台：多标签终端 / SFTP 浏览器 / 服务器监控 / 端口转发 / 跳板链")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .padding(.vertical, 2)

            LabeledContent("版权") {
                Text("© 2026 TermFlow")
                    .foregroundStyle(.secondary)
            }
            LabeledContent("致谢说明") {
                Text("感谢所有开源作者，详见下方列表")
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// 应用徽章：macOS 26+ 液态玻璃，15/25 回退实色
    @ViewBuilder
    private var appBadge: some View {
        if #available(macOS 26.0, *) {
            Image(systemName: "terminal")
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(TermFlowPalette.accent)
                .frame(width: 56, height: 56)
                .glassEffect(.regular.tint(TermFlowPalette.accent.opacity(0.22)), in: RoundedRectangle(cornerRadius: 14))
        } else {
            RoundedRectangle(cornerRadius: 14)
                .fill(TermFlowPalette.accent)
                .frame(width: 56, height: 56)
                .overlay(
                    Image(systemName: "terminal")
                        .font(.system(size: 24, weight: .semibold))
                        .foregroundStyle(.white)
                )
        }
    }

    private var openSourceSection: some View {
        Section {
            ForEach(Self.acknowledgements) { item in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(item.name)
                            .font(.system(size: 11, weight: .semibold))
                        Text(item.license)
                            .font(.system(size: 8, weight: .semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(
                                RoundedRectangle(cornerRadius: 3)
                                    .fill(TermFlowPalette.panelSubBackground)
                            )
                            .foregroundStyle(TermFlowPalette.textSecondary)
                        Spacer()
                        Link(destination: item.url) {
                            Image(systemName: "arrow.up.right.square")
                                .font(.system(size: 10))
                        }
                        .help(item.url.absoluteString)
                    }
                    Text(item.role)
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }

            HStack {
                Spacer()
                noticesButton
            }
            .padding(.top, 2)
        } header: {
            Text("开源软件与致谢")
        } footer: {
            Text("以上项目版权归各自作者所有，按原许可证条款使用（MIT / Apache License 2.0 / ISC / BSD）。许可证全文见 THIRD_PARTY_NOTICES.md（随应用分发）。")
                .font(.caption)
        }
    }

    /// 打开随应用分发的第三方许可证全文（26+ 液态玻璃，15/25 回退系统样式）
    @ViewBuilder
    private var noticesButton: some View {
        if #available(macOS 26.0, *) {
            Button("查看完整许可证文本") { openNotices() }
                .buttonStyle(.glass)
        } else {
            Button("查看完整许可证文本") { openNotices() }
                .buttonStyle(.bordered)
        }
    }

    private func openNotices() {
        if let bundled = Bundle.main.url(forResource: "THIRD_PARTY_NOTICES", withExtension: "md") {
            NSWorkspace.shared.open(bundled)
            return
        }
        // 开发环境（未打包）：尝试当前工作目录下的仓库根目录
        let devPath = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("THIRD_PARTY_NOTICES.md")
        if FileManager.default.fileExists(atPath: devPath.path) {
            NSWorkspace.shared.open(devPath)
        } else {
            NSSound.beep()
        }
    }

    struct Acknowledgement: Identifiable {
        let name: String
        let role: String
        let license: String
        let url: URL
        var id: String { name }
    }

    /// 开源依赖清单（与 Package.swift / Vendor 目录一致；增删依赖时须同步维护）
    static let acknowledgements: [Acknowledgement] = [
        .init(name: "SwiftTerm",
              role: "终端模拟器（本项目使用含语义高亮渲染扩展的定制 fork；作者 Miguel de Icaza 与 xterm.js 贡献者）",
              license: "MIT",
              url: URL(string: "https://github.com/migueldeicaza/SwiftTerm")!),
        .init(name: "Citadel",
              role: "Swift SSH 客户端协议栈",
              license: "MIT",
              url: URL(string: "https://github.com/orlandos-nl/Citadel")!),
        .init(name: "SwiftNIO",
              role: "异步网络框架（Apple）",
              license: "Apache-2.0",
              url: URL(string: "https://github.com/apple/swift-nio")!),
        .init(name: "swift-nio-ssh",
              role: "SSH 协议实现（Apple / Wellz26 fork）",
              license: "Apache-2.0",
              url: URL(string: "https://github.com/apple/swift-nio-ssh")!),
        .init(name: "Swift Crypto",
              role: "加密算法实现（Apple）",
              license: "Apache-2.0",
              url: URL(string: "https://github.com/apple/swift-crypto")!),
        .init(name: "bcrypt_pbkdf",
              role: "OpenBSD 口令派生算法（加密私钥解密，vendored）",
              license: "ISC",
              url: URL(string: "https://github.com/openbsd/src")!),
        .init(name: "RoyalVNCKit",
              role: "VNC/RFB 协议与帧缓冲渲染（VNC 会话）",
              license: "MIT",
              url: URL(string: "https://github.com/royalapplications/royalvnc")!),
        .init(name: "FreeRDP",
              role: "RDP 协议客户端（内置 sdl-freerdp 运行时）",
              license: "Apache-2.0",
              url: URL(string: "https://github.com/FreeRDP/FreeRDP")!),
        .init(name: "FFmpeg",
              role: "H.264 解码（FreeRDP 内置运行时依赖）",
              license: "LGPL-2.1",
              url: URL(string: "https://ffmpeg.org")!),
        .init(name: "x264 / x265",
              role: "视频编解码（FFmpeg 链接组件）",
              license: "GPL-2.0",
              url: URL(string: "https://www.videolan.org/developers/x264.html")!),
        .init(name: "SDL3",
              role: "FreeRDP SDL 客户端窗口与输入",
              license: "Zlib",
              url: URL(string: "https://github.com/libsdl-org/SDL")!),
    ]

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
    }

    private var appBuild: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "dev"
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

// MARK: - 终端外观实时预览（设置页内嵌于 Section）

private struct TerminalAppearancePreview: View {
    @ObservedObject var settings: TerminalSettings

    private var theme: TerminalTheme { settings.theme }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            terminalCard
            Text("256 色 / TrueColor 由终端渲染器直接处理；自定义色板只覆盖 16 色基础色。")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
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

// MARK: - 关于菜单通知（App 菜单"关于 TermFlow" → 设置页切到关于分类）

extension Notification.Name {
    static let termFlowShowAbout = Notification.Name("termflow.showAbout")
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