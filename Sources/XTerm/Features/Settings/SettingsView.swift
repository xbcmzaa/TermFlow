import SwiftUI
import AppKit

// MARK: - 设置页（v0.28.14 重构：macOS 27 原生形态）
// 设计依据（用户要求 + WWDC26 Session 289「Modernize your AppKit app」+ Adopting Liquid Glass）：
//  - 窗口：系统标准标题栏——原生红绿灯三键 + 标题「设置」（标题栏 free-floating text，
//    自动获得 hard-edge 滚动边缘效果）；不自绘、不隐藏任何窗口装饰（融合式 hack 已退役）；
//  - 侧栏：NavigationSplitView + List(.sidebar) 原生侧栏——延伸至窗口边缘、内容从其后
//    流过（系统滚动边缘效果）、选中态系统强调色 + 半粗体（macOS 27 系统自动）、
//    宽度 200–320 可拖动（ideal 230）；
//  - 内容：Form(.formStyle(.grouped)) 分组卡片，列宽上限 660 居中（系统设置形态），
//    超长页自然滚动，窗口缩放自适应；
//  - 七分类：通用 / 主题与外观 / 终端 / 终端增强 / 连接 / 快捷键 / 关于——
//    原有设置项全部保留（UserDefaults 键不变，旧数据零迁移直接读取）；
//  - 排版：系统语义字体（Form 默认正文 + caption 脚注），清除 v0.23 版 8–12pt 手写
//    小字号，控件高度/间距由系统统一定义；
//  - Liquid Glass：侧栏材质/标题栏/滚动边缘效果由系统组件自动获得，不过度自定义玻璃。

struct SettingsView: View {
    @ObservedObject private var settings = TerminalSettings.shared
    @State private var monoFamilies: [String] = []
    @State private var section: SettingsSection = .general

    /// App 菜单「关于 TermFlow」打开设置窗口时的目标分类（窗口尚未创建时先记录）
    static var pendingSection: SettingsSection?

    enum SettingsSection: String, CaseIterable, Identifiable {
        case general = "通用"
        case appearance = "主题与外观"
        case terminal = "终端"
        case enhancements = "终端增强"
        case connections = "连接"
        case shortcuts = "快捷键"
        case about = "关于"

        var id: String { rawValue }

        /// 侧栏图标（SF Symbols；尺寸/颜色随系统选中态自动变化）
        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .appearance: return "paintpalette"
            case .terminal: return "terminal"
            case .enhancements: return "wand.and.stars"
            case .connections: return "server.rack"
            case .shortcuts: return "command"
            case .about: return "info.circle"
            }
        }

        /// ASCII 标识（调试环境变量通道与测试存档命名；rawValue 为中文展示名）
        var key: String {
            switch self {
            case .general: return "general"
            case .appearance: return "appearance"
            case .terminal: return "terminal"
            case .enhancements: return "enhancements"
            case .connections: return "connections"
            case .shortcuts: return "shortcuts"
            case .about: return "about"
            }
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .navigationTitle("设置")
        .frame(minWidth: 700, minHeight: 520)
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
        // 视图挂窗即应用 macOS 27 设置窗口形态（不依赖 didBecomeKey/标题赋值时序）
        .background(SettingsWindowTreatment())
    }

    /// 设置窗口形态挂接：视图挂到宿主窗口时直接回调应用（侧栏通顶 + 标题悬浮 +
    /// 补齐被 SwiftUI Settings 场景默认禁用的最小化/缩放），见
    /// XTermAppDelegate.applySettingsWindowForm。
    /// SwiftUI 场景首开时标题晚于 becomeKey 赋值，仅靠 AppDelegate 标题识别存在
    /// 首开不生效的窗口期——本挂接确定生效，两条路径幂等互备。
    private struct SettingsWindowTreatment: NSViewRepresentable {
        func makeNSView(context: Context) -> NSView { TreatmentView() }
        func updateNSView(_ view: NSView, context: Context) {}

        final class TreatmentView: NSView {
            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                guard let window else { return }
                XTermAppDelegate.applySettingsWindowForm(window)
            }
        }
    }

    // MARK: 左：原生侧栏（系统选中态：强调色 + 半粗体由 macOS 27 自动；不自绘样式）

    private var sidebar: some View {
        List(selection: $section) {
            ForEach(SettingsSection.allCases) { item in
                Label(item.rawValue, systemImage: item.icon)
                    .tag(item)
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
    }

    // MARK: 右：分组表单（列宽上限 660 居中，长页自然滚动）

    private var detail: some View {
        Group {
            switch section {
            case .general: generalPane
            case .appearance: appearancePane
            case .terminal: terminalPane
            case .enhancements: enhancementsPane
            case .connections: connectionsPane
            case .shortcuts: shortcutsPane
            case .about: aboutPane
            }
        }
        .frame(maxWidth: 660)
        .frame(maxWidth: .infinity)
    }

    // MARK: 通用

    private var generalPane: some View {
        Form {
            Section {
                Picker("外观模式", selection: $settings.appearance) {
                    Text("跟随系统").tag("system")
                    Text("深色").tag("dark")
                    Text("浅色").tag("light")
                }
                Picker("强调色", selection: $settings.accent) {
                    Text("跟随系统").tag("system")
                    Text("蓝").tag("blue")
                    Text("紫").tag("purple")
                    Text("粉").tag("pink")
                    Text("橙").tag("orange")
                    Text("绿").tag("green")
                    Text("石墨").tag("graphite")
                }
                Picker("语言", selection: $settings.language) {
                    Text("跟随系统").tag("system")
                    Text("简体中文").tag("zh-Hans")
                }
            } header: {
                Text("外观")
            } footer: {
                Text("外观模式作用于主窗口、SFTP 浏览器与设置页；终端配色由「主题与外观」独立控制。强调色同时作用于原生控件与 TermFlow 自绘元素。")
            }
            Section {
                Toggle("关闭最后一个窗口时退出", isOn: $settings.quitOnLastWindowClosed)
            } header: {
                Text("窗口")
            } footer: {
                Text("默认关闭后应用驻留 Dock，可随时重新打开；勾选后关闭全部窗口即退出应用。")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: 主题与外观（配色方案 + 自定义色板 + 实时预览）

    private var appearancePane: some View {
        Form {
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
                if let contrast = Optional(settings.theme.foregroundContrast), contrast < 4.5 {
                    Label(String(format: "前景/背景对比度 %.1f:1，低于 4.5:1", contrast),
                          systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            } header: {
                Text("主题")
            } footer: {
                Text("256 色由 16 色按 xterm 规则推导；TrueColor 由 SGR 38;2/48;2 直接渲染；切换主题会清除自定义色板。")
            }

            Section {
                colorRow("背景", binding: paletteBinding(\.background))
                colorRow("前景", binding: paletteBinding(\.foreground))
                colorRow("光标", binding: paletteBinding(\.cursor))
                colorRow("选区", binding: paletteBinding(\.selection))
                VStack(alignment: .leading, spacing: 6) {
                    Text("ANSI 16 色")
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
                Button("恢复当前主题默认颜色") {
                    settings.customPalette = nil
                }
                .disabled(settings.customPalette == nil)
            } header: {
                Text("自定义色板")
            } footer: {
                Text("自定义仅作用于全局主题；服务器或会话指定主题时使用该主题的官方色板。")
            }

            Section {
                TerminalAppearancePreview(settings: settings)
            } header: {
                Text("实时预览")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: 终端（排版 + 光标 + 滚动）

    private var terminalPane: some View {
        Form {
            Section {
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
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 48, alignment: .leading)
                    }
                }
            } header: {
                Text("排版")
            }

            Section {
                Picker("形状", selection: $settings.cursorStyle) {
                    Text("块状").tag("block")
                    Text("竖线").tag("bar")
                    Text("下划线").tag("underline")
                }
                Toggle("闪烁", isOn: $settings.cursorBlink)
            } header: {
                Text("光标")
            } footer: {
                Text("光标形状对新打开的终端生效；颜色与闪烁即时生效。")
            }

            Section {
                Stepper(value: $settings.scrollbackLines, in: 100...10000, step: 100) {
                    LabeledContent("回滚行数", value: "\(settings.scrollbackLines) 行")
                }
            } header: {
                Text("滚动")
            } footer: {
                Text("可向上翻阅的历史输出行数（100–10000）；对新打开的终端生效，已打开的终端保持原值。")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: 终端增强（语义高亮 + 命令补全 + Shell 集成）

    /// Shell 集成安装片段的目标 shell（bash / zsh）
    @State private var integrationShell: String = "bash"

    private var enhancementsPane: some View {
        Form {
            Section {
                Toggle("启用智能语义高亮", isOn: $settings.semanticHighlightEnabled)
                ForEach(HighlightCategory.allCases) { category in
                    Toggle(category.label, isOn: binding(for: category))
                        .disabled(!settings.semanticHighlightEnabled)
                }
            } header: {
                Text("语义高亮")
            } footer: {
                Text("只对未被 ANSI 明确着色的普通文本做识别；不修改终端缓冲区与 SSH 数据。")
            }

            Section {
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
            } header: {
                Text("命令补全")
            } footer: {
                Text("命令与子命令/参数来自本地知识库（71 条，零网络）；远程路径与命令存在性验证只用只读命令（ls / ps / command -v），按会话缓存，不会逐键发起请求。Enter 只填入不执行。")
            }

            Section {
                Picker("目标 Shell", selection: $integrationShell) {
                    Text("Bash（~/.bashrc）").tag("bash")
                    Text("Zsh（~/.zshrc）").tag("zsh")
                }
                .pickerStyle(.segmented)
                .frame(width: 300)
                Text(ShellIntegrationScript.installHint(forShell: integrationShell))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("复制集成片段") {
                    let script = ShellIntegrationScript.script(forShell: integrationShell)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(script, forType: .string)
                }
            } header: {
                Text("Shell 集成（OSC 133）")
            } footer: {
                Text("不安装片段也可用（光标行启发式降级）；安装后获得精确模式：命令行重建不再依赖启发式，多行编辑/续行场景更准。片段仅在 TermFlow 会话内生效（TERM_PROGRAM 守卫），不影响其他终端；卸载时删除 rc 文件中「TermFlow shell integration」标记区段即可。")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: 连接（新建会话默认值；会话编辑器内仍可单独调整）

    private var connectionsPane: some View {
        Form {
            Section {
                Stepper(value: $settings.sshConnectTimeoutSeconds, in: 3...300, step: 1) {
                    LabeledContent("建连超时", value: "\(settings.sshConnectTimeoutSeconds) 秒")
                }
            } header: {
                Text("SSH 与 SFTP")
            } footer: {
                Text("新建 SSH / SFTP 会话的初始建连超时（两者共用同一值）；已有会话保持各自设置不变。")
            }

            Section {
                Picker("默认分辨率", selection: $settings.rdpDefaultResolution) {
                    Text("自动").tag("auto")
                    Text("1280 × 720").tag("1280x720")
                    Text("1920 × 1080").tag("1920x1080")
                    Text("2560 × 1440").tag("2560x1440")
                    Text("3840 × 2160").tag("3840x2160")
                }
                Toggle("文件剪贴板", isOn: $settings.rdpFileClipboardEnabled)
            } header: {
                Text("RDP")
            } footer: {
                Text("新建 RDP 会话的初始分辨率，可在会话编辑器中单独调整。\n"
                     + "文件剪贴板：支持 Mac 与 Windows 之间复制文件/文件夹；"
                     + "文件内容在粘贴时才传输（远程复制的大文件在粘贴时会等待下载）。"
                     + "关闭后仅同步文本。")
            }

            Section {
                Picker("默认画质", selection: $settings.vncDefaultQuality) {
                    Text("高").tag("high")
                    Text("均衡").tag("balanced")
                    Text("低").tag("low")
                }
            } header: {
                Text("VNC")
            } footer: {
                Text("新建 VNC 会话的初始画质，可在会话编辑器中单独调整。")
            }
        }
        .formStyle(.grouped)
    }

    // MARK: 快捷键（内置固定映射，只读对照表）

    private var shortcutsPane: some View {
        Form {
            Section {
                shortcutRow("命令面板", "⌘K")
                shortcutRow("打开设置", "⌘,")
                shortcutRow("关闭窗口", "⌘W")
                shortcutRow("最小化", "⌘M")
                shortcutRow("隐藏 TermFlow", "⌘H")
                shortcutRow("隐藏其他应用", "⌥⌘H")
                shortcutRow("退出 TermFlow", "⌘Q")
            } header: {
                Text("全局")
            }
            Section {
                shortcutRow("复制 / 粘贴 / 全选", "⌘C / ⌘V / ⌘A")
                shortcutRow("切换补全候选", "↑ ↓")
                shortcutRow("填入候选（不执行）", "Return")
                shortcutRow("关闭候选弹窗", "Esc")
            } header: {
                Text("终端与补全")
            } footer: {
                Text("当前为内置固定映射，暂不支持自定义。")
            }
        }
        .formStyle(.grouped)
    }

    private func shortcutRow(_ label: String, _ keys: String) -> some View {
        LabeledContent(label) {
            Text(keys)
                .font(.system(.body, design: .monospaced))
                .foregroundStyle(.secondary)
        }
    }

    // MARK: 关于（版本 + 更新 + 开源致谢）

    private var aboutPane: some View {
        Form {
            Section {
                HStack(alignment: .center, spacing: 12) {
                    appBadge
                    VStack(alignment: .leading, spacing: 3) {
                        Text("TermFlow")
                            .font(.title3.weight(.semibold))
                        Text("版本 \(appVersion)（build \(appBuild)）")
                            .font(.system(.callout, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        Text("原生 macOS SSH 工作台：多标签终端 / SFTP 浏览器 / 服务器监控 / 端口转发 / 跳板链")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                }
                LabeledContent("版权") {
                    Text("© 2026 TermFlow")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("关于")
            }

            Section {
                LabeledContent("检查更新") {
                    Text("手动更新")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("更新")
            } footer: {
                Text("TermFlow 通过替换安装包更新：新版 .app 直接覆盖「应用程序」中的 TermFlow 即可；设置与连接数据保存在用户目录，不受影响。")
            }

            Section {
                ForEach(Self.acknowledgements) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(item.name)
                            Text(item.license)
                                .font(.caption.weight(.semibold))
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
                            }
                            .help(item.url.absoluteString)
                        }
                        Text(item.role)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Spacer()
                    noticesButton
                }
                .padding(.top, 2)
            } header: {
                Text("开源软件与致谢")
            } footer: {
                Text("以上项目版权归各自作者所有，按原许可证条款使用（MIT / Apache License 2.0 / ISC / BSD / LGPL-2.1 / GPL-2.0 / Zlib）。许可证全文见 THIRD_PARTY_NOTICES.md（随应用分发）。")
            }
        }
        .formStyle(.grouped)
    }

    /// 应用徽章：v0.28.11 起使用真实应用图标（与 Dock/安装包同源，即 v0.28.6 品牌图标
    /// 「深炭底 >_ 提示符」）——此前用 SF Symbol terminal 通用图标，用户反馈关于页 logo 未换。
    /// NSApp.applicationIconImage 始终返回当前构建实际使用的图标（开发运行/打包安装两态一致）
    private var appBadge: some View {
        Image(nsImage: NSApp.applicationIconImage)
            .resizable()
            .scaledToFit()
            .frame(width: 56, height: 56)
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

    private func colorRow(_ label: String, binding: Binding<Color>) -> some View {
        LabeledContent(label) {
            HStack {
                ColorPicker("", selection: binding, supportsOpacity: false)
                    .labelsHidden()
                Text(hexString(binding.wrappedValue))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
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
                .font(.caption)
                .foregroundStyle(.secondary)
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
