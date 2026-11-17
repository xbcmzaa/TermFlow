import Testing
import Foundation
import SwiftTerm
@testable import TermFlow

/// 语义高亮桥（SemanticHighlightBridge）：识别结果映射、缓存失效、线程安全
@MainActor
struct SemanticHighlightBridgeTests {

    private let sampleLine = "2026-11-05 10:23:45 ERROR connect to https://example.com/api from 10.20.30.40 failed"

    private func makeSettings(allEnabled: Bool)
        -> (settings: TerminalSettings, ruleStore: HighlightRulesStore, suite: String) {
        let suite = "bridge-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let settings = TerminalSettings(defaults: defaults)
        // 独立规则存储并清空：本套用例只验证内置语义类别的映射与缓存
        let ruleStore = HighlightRulesStore(defaults: defaults)
        ruleStore.replaceAll(with: [])
        // 全部开关默认为 true；关闭总开关构造“未启用”场景
        if !allEnabled {
            settings.semanticHighlightEnabled = false
        }
        return (settings, ruleStore, suite)
    }

    private func cleanUp(_ suite: String) {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    // MARK: - 识别结果映射

    @Test func bridgeMapsEngineSpansToThemeColors() {
        let (settings, ruleStore, suite) = makeSettings(allEnabled: true)
        defer { cleanUp(suite) }
        let theme = TerminalTheme.builtin(id: TerminalTheme.termFlowDark.id)
        let bridge = SemanticHighlightBridge(settings: settings, theme: theme, rulesStore: ruleStore)

        let spans = bridge.semanticSpans(forLine: sampleLine, absoluteRow: 0)
        let engine = SemanticHighlighter.spans(in: sampleLine,
                                              enabled: settings.enabledHighlightCategories)

        // 引擎应至少识别出时间戳 / 错误关键词 / URL / IP 四类，桥结果与之一一对应
        #expect(engine.contains { $0.category == .timestamp })
        #expect(engine.contains { $0.category == .error })
        #expect(engine.contains { $0.category == .url })
        #expect(engine.contains { $0.category == .ip })
        #expect(spans.count == engine.count)
        for (span, identified) in zip(spans, engine) {
            #expect(span.range == identified.range)
            let rgb = identified.category.rgb(in: theme)
            #expect(span.red == rgb.r)
            #expect(span.green == rgb.g)
            #expect(span.blue == rgb.b)
            // 仅 URL 类别带下划线
            #expect(span.underline == (identified.category == .url))
        }
    }

    @Test func bridgeReturnsEmptyWhenDisabled() {
        let (settings, ruleStore, suite) = makeSettings(allEnabled: false)
        defer { cleanUp(suite) }
        let bridge = SemanticHighlightBridge(settings: settings,
                                             theme: TerminalTheme.builtin(id: TerminalTheme.termFlowDark.id),
                                             rulesStore: ruleStore)
        #expect(bridge.semanticSpans(forLine: sampleLine, absoluteRow: 0).isEmpty)
    }

    @Test func bridgeHandlesEmptyAndNoMatchLines() {
        let (settings, ruleStore, suite) = makeSettings(allEnabled: true)
        defer { cleanUp(suite) }
        let bridge = SemanticHighlightBridge(settings: settings,
                                             theme: TerminalTheme.builtin(id: TerminalTheme.termFlowDark.id),
                                             rulesStore: ruleStore)
        #expect(bridge.semanticSpans(forLine: "", absoluteRow: 0).isEmpty)
        #expect(bridge.semanticSpans(forLine: "plain text without matches", absoluteRow: 0).isEmpty)
    }

    // MARK: - 缓存

    @Test func bridgeCachesRepeatedLines() {
        let (settings, ruleStore, suite) = makeSettings(allEnabled: true)
        defer { cleanUp(suite) }
        let bridge = SemanticHighlightBridge(settings: settings,
                                             theme: TerminalTheme.builtin(id: TerminalTheme.termFlowDark.id),
                                             rulesStore: ruleStore)
        let first = bridge.semanticSpans(forLine: sampleLine, absoluteRow: 0)
        let second = bridge.semanticSpans(forLine: sampleLine, absoluteRow: 0)
        #expect(first == second)
        #expect(!first.isEmpty)
        #expect(bridge.cachedEntryCount == 1)
    }

    // MARK: - 配置刷新（开关 / 主题变化）

    @Test func updateBumpsVersionAndInvalidatesCacheOnThemeChange() {
        let (settings, ruleStore, suite) = makeSettings(allEnabled: true)
        defer { cleanUp(suite) }
        // 选两套 ANSI 青色不同的主题，保证颜色确实会变
        let themeA = TerminalTheme.builtin(id: TerminalTheme.termFlowDark.id)
        let candidates = TerminalTheme.builtins.filter { $0.ansi[6] != themeA.ansi[6] }
        let themeB = candidates.first ?? TerminalTheme.builtins[1]

        let bridge = SemanticHighlightBridge(settings: settings, theme: themeA, rulesStore: ruleStore)
        _ = bridge.semanticSpans(forLine: sampleLine, absoluteRow: 0)
        #expect(bridge.cachedEntryCount == 1)
        let versionBefore = bridge.currentVersion

        #expect(bridge.update(settings: settings, theme: themeB) == true)
        #expect(bridge.currentVersion > versionBefore)
        #expect(bridge.cachedEntryCount == 0)

        // 同一行重新识别后应使用新主题的 IP 颜色（ANSI 6）
        let spansB = bridge.semanticSpans(forLine: sampleLine, absoluteRow: 0)
        let engine = SemanticHighlighter.spans(in: sampleLine,
                                               enabled: settings.enabledHighlightCategories)
        guard let ipIdentified = engine.first(where: { $0.category == .ip }),
              let ipSpan = spansB.first(where: { $0.range == ipIdentified.range }) else {
            Issue.record("应能找到 IP span")
            return
        }
        let expected = ipIdentified.category.rgb(in: themeB)
        #expect(ipSpan.red == expected.r && ipSpan.green == expected.g && ipSpan.blue == expected.b)

        // 配置未变时 update 返回 false，不递增版本
        #expect(bridge.update(settings: settings, theme: themeB) == false)
        #expect(bridge.currentVersion > versionBefore)
    }

    @Test func updateInvalidatesCacheWhenCategoriesChange() {
        let (settings, ruleStore, suite) = makeSettings(allEnabled: true)
        defer { cleanUp(suite) }
        let theme = TerminalTheme.builtin(id: TerminalTheme.termFlowDark.id)
        let bridge = SemanticHighlightBridge(settings: settings, theme: theme, rulesStore: ruleStore)
        #expect(!bridge.semanticSpans(forLine: sampleLine, absoluteRow: 0).isEmpty)

        // 关掉 URL/IP 等全部细项 → 结果变空
        settings.highlightURL = false
        settings.highlightIP = false
        settings.highlightPath = false
        settings.highlightError = false
        settings.highlightWarning = false
        settings.highlightSuccess = false
        settings.highlightTimestamp = false
        settings.highlightHash = false
        #expect(bridge.update(settings: settings, theme: theme) == true)
        #expect(bridge.semanticSpans(forLine: sampleLine, absoluteRow: 0).isEmpty)
    }

    // MARK: - 线程安全（渲染线程并发回调冒烟）

    @Test func bridgeIsThreadSafeUnderConcurrentCalls() {
        let (settings, ruleStore, suite) = makeSettings(allEnabled: true)
        defer { cleanUp(suite) }
        let theme = TerminalTheme.builtin(id: TerminalTheme.termFlowDark.id)
        let bridge = SemanticHighlightBridge(settings: settings, theme: theme, rulesStore: ruleStore)

        let group = DispatchGroup()
        let queue = DispatchQueue(label: "bridge-tests", attributes: .concurrent)
        let lock = NSLock()
        var results: [[TerminalSemanticSpan]] = []
        let reference = bridge.semanticSpans(forLine: sampleLine, absoluteRow: 0)
        #expect(!reference.isEmpty)

        for i in 0..<200 {
            group.enter()
            queue.async {
                let row = i % 7
                let spans = bridge.semanticSpans(forLine: self.sampleLine, absoluteRow: row)
                lock.lock()
                results.append(spans)
                lock.unlock()
                group.leave()
            }
        }
        group.wait()
        #expect(results.count == 200)
        #expect(results.allSatisfy { $0 == reference })
    }
}
