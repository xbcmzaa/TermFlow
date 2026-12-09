import Testing
import Foundation
import SwiftTerm
@testable import TermFlow

// MARK: - Phase 13：终端主题系统 / 高亮规则 / 分享文件

@MainActor
struct TerminalThemeSystemTests {

    private func makeDefaults(_ label: String) -> (UserDefaults, String) {
        let suite = "\(label)-\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    // MARK: 迁移与模式

    @Test("旧用户迁移：保持原暗色主题，不因升级变浅色")
    func migratesLegacyThemeToAlwaysDark() throws {
        let (defaults, suite) = makeDefaults("theme-migration")
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("dracula", forKey: "terminal.themeID")

        let settings = TerminalSettings(defaults: defaults)
        #expect(settings.themeMode == .alwaysDark)
        #expect(settings.activeThemeID == "dracula")
        #expect(settings.theme.id == "dracula")
        #expect(settings.lightThemeID == TerminalTheme.termFlowLight.id)
        // 新键已写回，旧键保留
        #expect(defaults.string(forKey: "terminal.themeID") == "dracula")
        #expect(defaults.string(forKey: "terminal.theme.mode.v1") == "alwaysDark")
    }

    @Test("跟随系统解析为显式深浅：不返回 nil，避免切换延迟")
    func followSystemResolvesExplicitScheme() {
        #expect(TerminalSettings.resolvedColorScheme(appearance: "dark", system: .light) == .dark)
        #expect(TerminalSettings.resolvedColorScheme(appearance: "light", system: .dark) == .light)
        #expect(TerminalSettings.resolvedColorScheme(appearance: "system", system: .light) == .light)
        #expect(TerminalSettings.resolvedColorScheme(appearance: "system", system: .dark) == .dark)
        // 旧值/未知值按跟随系统处理，同样给出具体值
        #expect(TerminalSettings.resolvedColorScheme(appearance: "legacy", system: .dark) == .dark)

        let (defaults, suite) = makeDefaults("theme-follow-system")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TerminalSettings(defaults: defaults)
        settings.appearance = "system"
        #expect(settings.colorScheme != nil)
    }

    @Test("应用外观与终端外观解耦：切换应用深浅色不覆盖终端主题")
    func appAppearanceDoesNotOverrideTerminalTheme() {
        let (defaults, suite) = makeDefaults("theme-decouple")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TerminalSettings(defaults: defaults)
        settings.themeMode = .alwaysDark
        settings.darkThemeID = "monokai"

        settings.appearance = "light"
        #expect(settings.theme.id == "monokai")

        settings.themeMode = .followApp
        #expect(settings.resolvedTerminalAppearance == .light)
        #expect(settings.theme.id == settings.lightThemeID)

        settings.appearance = "dark"
        #expect(settings.theme.id == "monokai")
    }

    @Test("全新安装：终端默认跟随应用外观")
    func freshInstallDefaultsToFollowApp() {
        let (defaults, suite) = makeDefaults("theme-fresh-follow")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TerminalSettings(defaults: defaults)
        #expect(settings.themeMode == .followApp)
        #expect(defaults.string(forKey: "terminal.theme.mode.v1") == "followApp")

        settings.appearance = "light"
        #expect(settings.theme.id == settings.lightThemeID)
        #expect(settings.theme.appearance == .light)

        settings.appearance = "dark"
        #expect(settings.theme.id == settings.darkThemeID)
        #expect(settings.theme.appearance == .dark)
    }

    @Test("旧版默认暗色迁移：未显式选主题时改为跟随外观")
    func legacyDefaultThemeMigratesToFollowApp() {
        let (defaults, suite) = makeDefaults("theme-legacy-default-follow")
        defer { defaults.removePersistentDomain(forName: suite) }
        // 复刻旧版迁移写入的完整状态（用户从未改过主题）。
        defaults.set(TerminalTheme.termFlowDark.id, forKey: "terminal.themeID")
        defaults.set("alwaysDark", forKey: "terminal.theme.mode.v1")
        defaults.set(TerminalTheme.termFlowDark.id, forKey: "terminal.theme.darkID")
        defaults.set(TerminalTheme.termFlowLight.id, forKey: "terminal.theme.lightID")
        defaults.set(TerminalTheme.termFlowDark.id, forKey: "terminal.theme.customID")

        let settings = TerminalSettings(defaults: defaults)
        #expect(settings.themeMode == .followApp)
        #expect(defaults.string(forKey: "terminal.theme.mode.v1") == "followApp")

        settings.appearance = "light"
        #expect(settings.theme.id == TerminalTheme.termFlowLight.id)
        settings.appearance = "dark"
        #expect(settings.theme.id == TerminalTheme.termFlowDark.id)
    }

    @Test("用户显式选择「始终深色」后不被默认迁移改写")
    func explicitAlwaysDarkIsPreserved() {
        let (defaults, suite) = makeDefaults("theme-explicit-dark")
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(TerminalTheme.termFlowDark.id, forKey: "terminal.themeID")
        defaults.set("alwaysDark", forKey: "terminal.theme.mode.v1")
        defaults.set(TerminalTheme.termFlowDark.id, forKey: "terminal.theme.darkID")
        defaults.set(true, forKey: "terminal.theme.mode.explicit.v1")

        let settings = TerminalSettings(defaults: defaults)
        #expect(settings.themeMode == .alwaysDark)
        settings.appearance = "light"
        #expect(settings.theme.id == TerminalTheme.termFlowDark.id)
    }

    @Test("自定义主题不受应用外观切换影响")
    func customThemeUnaffectedByAppearance() {
        let (defaults, suite) = makeDefaults("theme-custom-appearance")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TerminalSettings(defaults: defaults)
        settings.themeMode = .custom
        settings.customThemeID = "dracula"

        settings.appearance = "light"
        #expect(settings.theme.id == "dracula")
        settings.appearance = "dark"
        #expect(settings.theme.id == "dracula")
        #expect(settings.themeMode == .custom)
    }

    @Test("followApp 解析：应用显式深浅优先，系统模式回落系统值")
    func followAppResolutionMapping() {
        #expect(TerminalSettings.themeAppearance(appAppearance: "light", system: .dark) == .light)
        #expect(TerminalSettings.themeAppearance(appAppearance: "dark", system: .light) == .dark)
        #expect(TerminalSettings.themeAppearance(appAppearance: "system", system: .light) == .light)
        #expect(TerminalSettings.themeAppearance(appAppearance: "legacy", system: .dark) == .dark)
    }

    @Test("内置主题覆盖深浅两种外观，且每套 16 色")
    func builtinsCoverBothAppearances() {
        #expect(TerminalTheme.builtinDarkThemes.count >= 4)
        #expect(TerminalTheme.builtinLightThemes.count >= 3)
        for theme in TerminalTheme.builtins {
            #expect(theme.ansi.count == 16)
        }
        // 浅色主题背景亮度必须高于深色主题（不是反色生成的占位数据）
        let light = TerminalTheme.termFlowLight
        let dark = TerminalTheme.termFlowDark
        #expect(light.background.relativeLuminance > dark.background.relativeLuminance)
        #expect(light.foreground.relativeLuminance < light.background.relativeLuminance)
        #expect(TerminalTheme.RGB.contrast(light.foreground, light.background) >= 4.5)
    }

    // MARK: 自定义主题

    @Test("自定义主题：复制 / 编辑 / 删除 / 持久化")
    func customThemeLifecycle() throws {
        let (defaults, suite) = makeDefaults("theme-store")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        #expect(store.customThemes.isEmpty)

        let copy = store.duplicate(TerminalTheme.termFlowDark, name: "我的深色")
        store.add(copy)
        #expect(store.customThemes.count == 1)
        #expect(store.theme(id: copy.id).name == "我的深色")

        var edited = copy
        edited.name = "改名"
        store.update(edited)
        #expect(store.theme(id: copy.id).name == "改名")

        let reloaded = TerminalThemeStore(defaults: defaults)
        #expect(reloaded.customThemes.first?.name == "改名")

        store.remove(id: copy.id)
        #expect(store.customThemes.isEmpty)
        // 内置主题不受影响
        #expect(TerminalTheme.builtins.contains { $0.id == "xt-dark" })
    }

    // MARK: 规则模型

    @Test("旧规则 JSON 可解码为深浅双样式")
    func decodesLegacyRuleJSON() throws {
        let json = """
        [{"id":"6D6D6D6D-1111-2222-3333-444444444444","name":"旧规则","pattern":"\\\\bTODO\\\\b","isEnabled":true,"priority":7,"color":"#FF0000","underline":true}]
        """
        let rules = try JSONDecoder().decode([HighlightRule].self, from: Data(json.utf8))
        let rule = try #require(rules.first)
        #expect(rule.name == "旧规则")
        #expect(rule.darkStyle.foreground == "#FF0000")
        #expect(rule.darkStyle.underline)
        #expect(rule.lightStyle.foreground == "#FF0000")
        #expect(rule.category == .custom)
    }

    @Test("危险正则被拒绝，普通规则保持可用")
    func rejectsCatastrophicRegex() {
        // 嵌套量词 / 分支重复 / 大上界重复
        #expect(RegexSafety.isPotentiallyCatastrophic("(a+)+"))
        #expect(RegexSafety.isPotentiallyCatastrophic("(.*)*"))
        #expect(RegexSafety.isPotentiallyCatastrophic("(a|aa)+"))
        #expect(RegexSafety.isPotentiallyCatastrophic("(a?){20}"))
        #expect(RegexSafety.isPotentiallyCatastrophic("(a+){2,}"))
        // 合法且被内置库使用
        #expect(!RegexSafety.isPotentiallyCatastrophic(#"https?://[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+"#))
        #expect(!RegexSafety.isPotentiallyCatastrophic(#"(?<![\w.~-])(?:~|\.{1,2})?/[A-Za-z0-9._@%+/-]+"#))
        #expect(!RegexSafety.isPotentiallyCatastrophic(
            #"(?<![0-9.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![0-9.])"#))
        #expect(!RegexSafety.isPotentiallyCatastrophic(
            #"(?m)^\s*at\s+[\w.$/]+\(.*\)|^\s+File \"[^\"]+\", line \d+"#))

        let dangerous = HighlightRule(name: "危险", pattern: "(a+)+", priority: 1,
                                      darkStyle: .empty, lightStyle: .empty)
        #expect(!dangerous.isValid)
        #expect(dangerous.validationMessage != nil)

        // 超长表达式直接拒绝
        let long = HighlightRule(name: "超长", pattern: String(repeating: "a", count: 600),
                                 priority: 1, darkStyle: .empty, lightStyle: .empty)
        #expect(!long.isValid)
        #expect(long.validationMessage?.contains("过长") == true)
    }

    @Test("默认规则库全部通过安全校验")
    func defaultRulesPassSafetyCheck() {
        for rule in HighlightRuleDefaults.terminalRules() {
            #expect(rule.isValid, "规则 \(rule.name) 未通过：\(rule.validationMessage ?? "")")
            #expect(!RegexSafety.isPotentiallyCatastrophic(rule.effectivePattern), "规则 \(rule.name) 被判定有风险")
        }
    }

    @Test("导入规则重新分配 ID 且重复导入被跳过")
    func importRulesDeduplicates() throws {
        let (defaults, suite) = makeDefaults("import-rules")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HighlightRulesStore(defaults: defaults)
        store.replaceAll(with: [])

        let rule = HighlightRule(name: "ERROR", pattern: "ERROR", matchType: .text,
                                 priority: 1,
                                 darkStyle: HighlightStyle(foreground: "#F07878"),
                                 lightStyle: HighlightStyle(foreground: "#B4252B"))
        let first = store.appendImported([rule])
        #expect(first.added == 1)
        #expect(first.skipped == 0)
        // 导入对象使用新的本地 id
        #expect(store.rules.first?.id != rule.id)

        let second = store.appendImported([rule])
        #expect(second.added == 0)
        #expect(second.skipped == 1)
        #expect(store.rules.count == 1)
    }

    @Test("同名同色主题被识别为重复导入")
    func importThemeDeduplicates() {
        let (defaults, suite) = makeDefaults("import-theme")
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = TerminalThemeStore(defaults: defaults)
        let copy = store.duplicate(TerminalTheme.termFlowLight, name: "导入主题")
        store.add(copy)
        #expect(store.equivalentTheme(to: copy)?.id == copy.id)
        var sameColors = copy
        sameColors.id = "custom-other"
        #expect(store.equivalentTheme(to: sameColors) != nil)
        var different = copy
        different.background = TerminalTheme.RGB(1, 2, 3)
        #expect(store.equivalentTheme(to: different) == nil)
    }

    @Test("一条规则分别在深色与浅色终端解析样式")
    func resolvesDualStyles() {
        let rule = HighlightRule(name: "ERROR", pattern: "ERROR", priority: 1,
                                 darkStyle: HighlightStyle(foreground: "#F07878", bold: true),
                                 lightStyle: HighlightStyle(foreground: "#B4252B", bold: true))
        #expect(rule.style(for: .dark).resolvedForeground(in: .termFlowDark)?.hex == "#F07878")
        #expect(rule.style(for: .light).resolvedForeground(in: .termFlowLight)?.hex == "#B4252B")
    }

    // MARK: 分享文件

    @Test("三种导出类型可往返解码")
    func documentRoundTrip() throws {
        let rules = HighlightRuleDefaults.basicRules()
        for kind in TermFlowThemeDocument.ExportKind.allCases {
            let document = TermFlowThemeDocument.make(kind: kind, name: "测试主题",
                                                      theme: .termFlowLight, rules: rules)
            try document.validate()
            let data = try document.encodedData()
            let decoded = try TermFlowThemeDocument.decode(from: data)
            #expect(decoded.formatVersion == TermFlowThemeDocument.currentFormatVersion)
            #expect(decoded.name == "测试主题")
            switch kind {
            case .theme:
                #expect(decoded.theme != nil)
                #expect(decoded.highlightRules == nil)
            case .rules:
                #expect(decoded.theme == nil)
                #expect(decoded.highlightRules?.count == rules.count)
            case .profile:
                #expect(decoded.theme != nil)
                #expect(decoded.highlightRules?.count == rules.count)
            }
        }
    }

    @Test("不支持的版本与非法规则被拒绝")
    func documentValidationRejectsBadInput() {
        let future = TermFlowThemeDocument(formatVersion: 99, name: "未来",
                                           descriptionText: "", author: "", license: "",
                                           source: "", theme: .termFlowDark, highlightRules: nil)
        #expect(throws: ThemeDocumentError.self) { try future.validate() }

        let empty = TermFlowThemeDocument(name: "空", descriptionText: "", author: "",
                                          license: "", source: "", theme: nil, highlightRules: nil)
        #expect(throws: ThemeDocumentError.self) { try empty.validate() }

        let badRule = HighlightRule(name: "坏正则", pattern: "(", priority: 1,
                                    darkStyle: .empty, lightStyle: .empty)
        let invalid = TermFlowThemeDocument(name: "坏", descriptionText: "", author: "",
                                            license: "", source: "", theme: nil,
                                            highlightRules: [badRule])
        #expect(throws: ThemeDocumentError.self) { try invalid.validate() }
    }

    // MARK: 渲染桥的深浅样式

    @Test("渲染桥按主题外观应用不同规则样式（含背景色/粗体）")
    func bridgeAppliesAppearanceSpecificStyle() throws {
        let (defaults, suite) = makeDefaults("bridge-styles")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TerminalSettings(defaults: defaults)
        settings.semanticHighlightEnabled = false
        let rules = HighlightRulesStore(defaults: defaults)
        rules.replaceAll(with: [
            HighlightRule(name: "ERROR", pattern: "ERROR", matchType: .text, priority: 1,
                          darkStyle: HighlightStyle(foreground: "#FF5555", background: "#220000", bold: true),
                          lightStyle: HighlightStyle(foreground: "#AA0000", background: "#FFEEEE"))
        ])

        let darkBridge = SemanticHighlightBridge(settings: settings,
                                                 theme: .termFlowDark,
                                                 rulesStore: rules)
        let darkSpans = darkBridge.semanticSpans(forLine: "an ERROR occurred", absoluteRow: 0)
        let darkSpan = try #require(darkSpans.first)
        #expect(darkSpan.backgroundRed == 0x22)
        #expect(darkSpan.bold)
        #expect(darkSpan.red == 0xFF)

        let lightBridge = SemanticHighlightBridge(settings: settings,
                                                  theme: .termFlowLight,
                                                  rulesStore: rules)
        let lightSpans = lightBridge.semanticSpans(forLine: "an ERROR occurred", absoluteRow: 0)
        let lightSpan = try #require(lightSpans.first)
        #expect(lightSpan.backgroundRed == 0xFF)
        #expect(lightSpan.backgroundGreen == 0xEE)
        #expect(!lightSpan.bold)
        #expect(lightSpan.red == 0xAA)
    }

    @Test("200 条规则下 1000 行匹配保持在可接受范围")
    func performanceWith200Rules() {
        let (defaults, suite) = makeDefaults("bridge-perf")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TerminalSettings(defaults: defaults)
        settings.semanticHighlightEnabled = false
        let rules = HighlightRulesStore(defaults: defaults)

        var library: [HighlightRule] = []
        for index in 0..<200 {
            library.append(HighlightRule(name: "R\(index)",
                                         pattern: "token\(index)",
                                         matchType: .text,
                                         priority: 100 + index,
                                         darkStyle: HighlightStyle(foreground: "#82B4F0"),
                                         lightStyle: HighlightStyle(foreground: "#1D5DB8")))
        }
        library.append(HighlightRule(name: "ERROR", pattern: "ERROR", matchType: .text, priority: 1,
                                     darkStyle: HighlightStyle(foreground: "#F07878", bold: true),
                                     lightStyle: HighlightStyle(foreground: "#B4252B", bold: true)))
        rules.replaceAll(with: library)

        let bridge = SemanticHighlightBridge(settings: settings,
                                             theme: .termFlowDark,
                                             rulesStore: rules)
        // 预热（编译/首行）
        _ = bridge.semanticSpans(forLine: "warm ERROR token1", absoluteRow: 0)

        let clock = ContinuousClock()
        var total = Duration.zero
        for index in 0..<1000 {
            let line = "2026-11-15 12:00:01 ERROR token\(index % 200) id=\(index)"
            total += clock.measure {
                _ = bridge.semanticSpans(forLine: line, absoluteRow: index)
            }
        }
        print("[perf] 200 rules / 1000 lines: \(total) (avg \(total / 1000))")
        #expect(total < .seconds(5))
    }

    @Test("默认规则面对超长对抗输入仍保持有界")
    func adversarialInputStaysBounded() {
        let (defaults, suite) = makeDefaults("bridge-adversarial")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TerminalSettings(defaults: defaults)
        settings.semanticHighlightEnabled = false
        let store = HighlightRulesStore(defaults: defaults)
        let bridge = SemanticHighlightBridge(settings: settings,
                                             theme: .termFlowDark,
                                             rulesStore: store)

        let inputs = [
            String(repeating: "a", count: 2000),
            String(repeating: "a/", count: 1000),
            String(repeating: "1.", count: 1000),
            String(repeating: "ERROR ", count: 300),
            String(repeating: "-", count: 2000),
        ]
        let clock = ContinuousClock()
        let total = clock.measure {
            for (index, line) in inputs.enumerated() {
                _ = bridge.semanticSpans(forLine: line, absoluteRow: index)
            }
        }
        print("[perf] adversarial lines: \(total)")
        #expect(total < .seconds(2))
    }

    @Test("整行规则覆盖整行文字")
    func lineScopeCoversWholeLine() throws {
        let (defaults, suite) = makeDefaults("bridge-line")
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = TerminalSettings(defaults: defaults)
        settings.semanticHighlightEnabled = false
        let rules = HighlightRulesStore(defaults: defaults)
        rules.replaceAll(with: [
            HighlightRule(name: "整行", pattern: "FATAL", matchType: .text,
                          priority: 1, targetScope: .line,
                          darkStyle: HighlightStyle(foreground: "#FFFFFF", background: "#B4252B"),
                          lightStyle: HighlightStyle(foreground: "#FFFFFF", background: "#9B0010"))
        ])
        let bridge = SemanticHighlightBridge(settings: settings,
                                             theme: .termFlowDark,
                                             rulesStore: rules)
        let line = "2026-11-15 FATAL kernel panic"
        let spans = bridge.semanticSpans(forLine: line, absoluteRow: 0)
        let span = try #require(spans.first)
        #expect(span.range.location == 0)
        #expect(span.range.length == (line as NSString).length)
    }

    // MARK: 删除主题的引用改写（Phase 13 收尾）

    private func makeDatabase() throws -> SQLiteDatabase {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-theme-delete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
    }

    private func makeReferencedTheme() -> TerminalTheme {
        var theme = TerminalTheme.termFlowDark
        theme.id = "custom-ref-\(UUID().uuidString)"
        theme.name = "引用测试主题"
        theme.isBuiltIn = false
        return theme
    }

    private func makeLiveSession() -> TerminalSession {
        var config = SessionConfig()
        config.name = "ref-host"
        config.host = "192.0.2.10"
        config.port = 22
        return TerminalSession(config: config, credentials: .password("p"),
                               hostKeyDecider: { _ in true })
    }

    @Test("删除主题：服务器配置引用被改写并持久化")
    func deletionRewritesServerReference() throws {
        let (defaults, suite) = makeDefaults("theme-del-server")
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try makeDatabase()
        let store = SessionStore(database: db)
        let theme = makeReferencedTheme()
        var config = SessionConfig()
        config.id = UUID()
        config.name = "srv-ref"
        config.host = "192.0.2.10"
        config.themeID = theme.id
        store.upsert(config)

        let settings = TerminalSettings(defaults: defaults)
        let refs = ThemeReferenceRewriter.rewrite(themeID: theme.id,
                                                  replacement: .termFlowDark,
                                                  sessionStore: store,
                                                  liveSessions: [],
                                                  settings: settings)
        #expect(refs.servers == 1)
        // 重新从 SQLite 加载，确认不是内存中的临时状态
        let reloaded = SessionStore(database: db)
        #expect(reloaded.sessions.first(where: { $0.id == config.id })?.themeID
                == TerminalTheme.termFlowDark.id)
    }

    @Test("删除主题：活跃会话 override 被改写")
    func deletionRewritesLiveSessionOverride() {
        let (defaults, suite) = makeDefaults("theme-del-live")
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = makeReferencedTheme()
        let session = makeLiveSession()
        session.themeOverrideID = theme.id

        let settings = TerminalSettings(defaults: defaults)
        let refs = ThemeReferenceRewriter.rewrite(themeID: theme.id,
                                                  replacement: .termFlowLight,
                                                  sessionStore: SessionStore(database: try! makeDatabase()),
                                                  liveSessions: [session],
                                                  settings: settings)
        #expect(refs.liveSessions == 1)
        #expect(session.themeOverrideID == TerminalTheme.termFlowLight.id)
    }

    @Test("删除主题：全局深色槽位被改写并持久化")
    func deletionRewritesDarkSlot() {
        let (defaults, suite) = makeDefaults("theme-del-dark-slot")
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = makeReferencedTheme()
        let settings = TerminalSettings(defaults: defaults)
        settings.darkThemeID = theme.id

        let refs = ThemeReferenceRewriter.rewrite(themeID: theme.id,
                                                  replacement: .termFlowDark,
                                                  sessionStore: SessionStore(database: try! makeDatabase()),
                                                  liveSessions: [],
                                                  settings: settings)
        #expect(refs.settingsSlots == 1)
        #expect(TerminalSettings(defaults: defaults).darkThemeID == TerminalTheme.termFlowDark.id)
    }

    @Test("删除主题：全局浅色槽位被改写并持久化")
    func deletionRewritesLightSlot() {
        let (defaults, suite) = makeDefaults("theme-del-light-slot")
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = makeReferencedTheme()
        let settings = TerminalSettings(defaults: defaults)
        settings.lightThemeID = theme.id

        let refs = ThemeReferenceRewriter.rewrite(themeID: theme.id,
                                                  replacement: .termFlowLight,
                                                  sessionStore: SessionStore(database: try! makeDatabase()),
                                                  liveSessions: [],
                                                  settings: settings)
        #expect(refs.settingsSlots == 1)
        #expect(TerminalSettings(defaults: defaults).lightThemeID == TerminalTheme.termFlowLight.id)
    }

    @Test("删除主题：自定义主题槽位被改写并持久化")
    func deletionRewritesCustomSlot() {
        let (defaults, suite) = makeDefaults("theme-del-custom-slot")
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = makeReferencedTheme()
        let settings = TerminalSettings(defaults: defaults)
        settings.customThemeID = theme.id

        let refs = ThemeReferenceRewriter.rewrite(themeID: theme.id,
                                                  replacement: .termFlowDark,
                                                  sessionStore: SessionStore(database: try! makeDatabase()),
                                                  liveSessions: [],
                                                  settings: settings)
        #expect(refs.settingsSlots == 1)
        #expect(TerminalSettings(defaults: defaults).customThemeID == TerminalTheme.termFlowDark.id)
    }

    @Test("删除主题：多种引用同时存在时全部改写")
    func deletionRewritesAllReferenceKinds() throws {
        let (defaults, suite) = makeDefaults("theme-del-all")
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try makeDatabase()
        let store = SessionStore(database: db)
        let theme = makeReferencedTheme()

        var config = SessionConfig()
        config.id = UUID()
        config.name = "srv-all"
        config.host = "192.0.2.11"
        config.themeID = theme.id
        store.upsert(config)

        let session = makeLiveSession()
        session.themeOverrideID = theme.id

        let settings = TerminalSettings(defaults: defaults)
        settings.darkThemeID = theme.id
        settings.lightThemeID = theme.id
        settings.customThemeID = theme.id
        settings.themeID = theme.id

        let refs = ThemeReferenceRewriter.count(themeID: theme.id,
                                                sessionStore: store,
                                                liveSessions: [session],
                                                settings: settings)
        #expect(refs == ThemeReferenceRewriter.References(servers: 1, liveSessions: 1, settingsSlots: 4))
        #expect(refs.hasAny)

        ThemeReferenceRewriter.rewrite(themeID: theme.id,
                                       replacement: .termFlowLight,
                                       sessionStore: store,
                                       liveSessions: [session],
                                       settings: settings)

        let reloadedSettings = TerminalSettings(defaults: defaults)
        #expect(SessionStore(database: db).sessions.first(where: { $0.id == config.id })?.themeID
                == TerminalTheme.termFlowLight.id)
        #expect(session.themeOverrideID == TerminalTheme.termFlowLight.id)
        #expect(reloadedSettings.darkThemeID == TerminalTheme.termFlowLight.id)
        #expect(reloadedSettings.lightThemeID == TerminalTheme.termFlowLight.id)
        #expect(reloadedSettings.customThemeID == TerminalTheme.termFlowLight.id)
        #expect(reloadedSettings.themeID == TerminalTheme.termFlowLight.id)
    }

    @Test("删除主题后重新加载：主题已移除且所有引用仍指向有效主题")
    func deletionLeavesValidReferencesAfterReload() throws {
        let (defaults, suite) = makeDefaults("theme-del-reload")
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = try makeDatabase()
        let theme = makeReferencedTheme()

        let themeStore = TerminalThemeStore(defaults: defaults)
        _ = themeStore.add(theme)
        #expect(themeStore.contains(id: theme.id))

        let sessionStore = SessionStore(database: db)
        var config = SessionConfig()
        config.id = UUID()
        config.name = "srv-reload"
        config.host = "192.0.2.12"
        config.themeID = theme.id
        sessionStore.upsert(config)

        let settings = TerminalSettings(defaults: defaults)
        settings.darkThemeID = theme.id

        // 与设置页相同的顺序：先改写引用，再从主题库移除
        ThemeReferenceRewriter.rewrite(themeID: theme.id,
                                       replacement: .termFlowDark,
                                       sessionStore: sessionStore,
                                       liveSessions: [],
                                       settings: settings)
        themeStore.remove(id: theme.id)

        // 全部重新加载
        let reloadedThemeStore = TerminalThemeStore(defaults: defaults)
        let reloadedSessions = SessionStore(database: db)
        let reloadedSettings = TerminalSettings(defaults: defaults)

        #expect(!reloadedThemeStore.contains(id: theme.id))
        let sessionThemeID = try #require(reloadedSessions.sessions.first(where: { $0.id == config.id })?.themeID)
        #expect(sessionThemeID == TerminalTheme.termFlowDark.id)
        #expect(reloadedSettings.darkThemeID == TerminalTheme.termFlowDark.id)
        #expect(TerminalTheme.resolve(id: sessionThemeID,
                                      custom: reloadedThemeStore.customThemes).id
                == TerminalTheme.termFlowDark.id)
        #expect(TerminalTheme.resolve(id: reloadedSettings.darkThemeID,
                                      custom: reloadedThemeStore.customThemes).id
                == TerminalTheme.termFlowDark.id)
    }

    @Test("删除主题：替代主题不可用时引用仍可安全解析")
    func deletionWithUnavailableReplacementFallsBackSafely() {
        let (defaults, suite) = makeDefaults("theme-del-missing-replacement")
        defer { defaults.removePersistentDomain(forName: suite) }
        let theme = makeReferencedTheme()

        // 自定义库为空：被删主题已不存在
        let emptyCustom: [TerminalTheme] = []
        // 替代主题是内置主题，不依赖自定义库
        #expect(TerminalTheme.resolve(id: TerminalTheme.termFlowLight.id, custom: emptyCustom).id
                == TerminalTheme.termFlowLight.id)
        // 万一仍有悬空引用，解析回退到内置暗色而不是崩溃/空主题
        #expect(TerminalTheme.resolve(id: theme.id, custom: emptyCustom).id
                == TerminalTheme.termFlowDark.id)

        // 改写后所有引用都指向可解析的内置替代主题
        let settings = TerminalSettings(defaults: defaults)
        settings.customThemeID = theme.id
        ThemeReferenceRewriter.rewrite(themeID: theme.id,
                                       replacement: .termFlowLight,
                                       sessionStore: SessionStore(database: try! makeDatabase()),
                                       liveSessions: [],
                                       settings: settings)
        #expect(TerminalTheme.resolve(id: settings.customThemeID, custom: emptyCustom).id
                == TerminalTheme.termFlowLight.id)
    }

    @Test("命令补全两个开关沿用旧持久化键，迁移后原值不变")
    func suggestionTogglesKeepLegacyKeys() {
        let (defaults, suite) = makeDefaults("suggest-keys")
        defer { defaults.removePersistentDomain(forName: suite) }
        // 旧版本写入的键值
        defaults.set(true, forKey: "terminal.suggest.arrowHistory")
        defaults.set(false, forKey: "terminal.suggest.remotePath")

        let settings = TerminalSettings(defaults: defaults)
        #expect(settings.arrowKeysNavigateHistory)
        #expect(!settings.remotePathCompletionEnabled)

        // 设置页迁移入口后仍写回原键
        settings.remotePathCompletionEnabled = true
        #expect(defaults.bool(forKey: "terminal.suggest.remotePath"))
        #expect(TerminalSettings(defaults: defaults).remotePathCompletionEnabled)
    }
}
