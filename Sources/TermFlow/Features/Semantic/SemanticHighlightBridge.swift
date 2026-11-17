import Foundation
import SwiftTerm

// MARK: - 语义高亮桥（方案 A / v0.15.x 渲染层接线 / Phase 13 扩展）
//
// 职责：把 App 侧识别引擎（SemanticHighlighter，纯文本正则）与用户高亮规则
// 映射为 SwiftTerm 渲染层可用的纯值 span（NSRange + sRGB UInt8 + 下划线 +
// 可选背景色 / 粗体 / 斜体）。
//
// 线程模型：渲染准备可能在后台线程回调本类，所有可变状态由锁保护；
// 识别引擎本身是无状态纯函数（NSRegularExpression 不可变、线程安全）。
// 不接触终端缓冲区、不接触 SSH 字节流——只处理渲染层送来的行文本。
//
// 性能：
// - 规则在配置刷新时预编译一次（不在每行文本上重新编译）；
// - 按 (配置版本, 行文本) 缓存识别结果；
// - 单行匹配长度与匹配数量都有上限，避免超长输出或无界匹配阻塞渲染；
// - 危险正则（嵌套量词）在规则层已被拒绝，不会进入编译快照。

final class SemanticHighlightBridge: TerminalSemanticHighlightProvider, @unchecked Sendable {

    private struct Config {
        let enabled: Set<HighlightCategory>
        let colors: [HighlightCategory: TerminalTheme.RGB]
        /// 用户规则快照（按优先级排序，正则已编译，深浅样式已按当前主题解析）
        let rules: [CompiledRule]
        let ruleRevision: Int
        let ruleSignature: [String]
        let themeFingerprint: Int
        let version: Int
    }

    private struct CompiledRule {
        let regex: NSRegularExpression
        let foreground: TerminalTheme.RGB
        let background: TerminalTheme.RGB?
        let bold: Bool
        let italic: Bool
        let underline: Bool
        let targetScope: HighlightTargetScope
    }

    private struct CacheKey: Hashable {
        let version: Int
        let text: String
    }

    /// 单行参与正则匹配的最大 UTF-16 长度（终端行通常远小于此值）
    private let maxMatchLength = 2000
    /// 单条规则单行最大匹配数（防止病态正则产生海量结果）
    private let maxMatchesPerRule = 200

    private let lock = NSLock()
    private var config: Config
    private var cache: [CacheKey: [TerminalSemanticSpan]] = [:]
    /// 缓存上限：超出整表清空（行文本以短行为主，4096 条足够一屏+滚动历史）
    private let cacheLimit: Int
    /// 规则来源（生产为共享实例；测试可注入独立存储避免相互污染）
    private let rulesStore: HighlightRulesStore

    // MARK: 初始化 / 配置刷新（主线程）

    @MainActor
    init(settings: TerminalSettings, theme: TerminalTheme,
         rulesStore: HighlightRulesStore = .shared,
         cacheLimit: Int = 4096) {
        self.rulesStore = rulesStore
        let snapshot = Self.makeSnapshot(settings: settings, theme: theme, store: rulesStore)
        self.config = Config(enabled: snapshot.enabled,
                             colors: snapshot.colors,
                             rules: snapshot.rules,
                             ruleRevision: snapshot.revision,
                             ruleSignature: snapshot.signature,
                             themeFingerprint: theme.hashValue,
                             version: 1)
        self.cacheLimit = cacheLimit
    }

    /// 设置/主题变化时刷新识别快照。
    /// - Returns: 配置是否实际发生变化（调用方可据此触发一次整屏重绘）。
    @discardableResult
    @MainActor
    func update(settings: TerminalSettings, theme: TerminalTheme) -> Bool {
        let enabled = settings.enabledHighlightCategories
        let fingerprint = theme.hashValue
        // 快路径：规则版本与主题未变化时不做任何正则编译
        lock.lock()
        let unchanged = config.enabled == enabled
            && config.themeFingerprint == fingerprint
            && config.ruleRevision == rulesStore.revision
        lock.unlock()
        if unchanged { return false }

        let snapshot = Self.makeSnapshot(settings: settings, theme: theme, store: rulesStore)
        lock.lock()
        defer { lock.unlock() }
        guard config.enabled != snapshot.enabled
            || config.colors != snapshot.colors
            || config.ruleRevision != snapshot.revision
            || config.ruleSignature != snapshot.signature
            || config.themeFingerprint != fingerprint else { return false }
        config = Config(enabled: snapshot.enabled,
                        colors: snapshot.colors,
                        rules: snapshot.rules,
                        ruleRevision: snapshot.revision,
                        ruleSignature: snapshot.signature,
                        themeFingerprint: fingerprint,
                        version: config.version + 1)
        cache.removeAll()
        return true
    }

    @MainActor
    private static func makeSnapshot(settings: TerminalSettings, theme: TerminalTheme,
                                     store: HighlightRulesStore)
        -> (enabled: Set<HighlightCategory>,
            colors: [HighlightCategory: TerminalTheme.RGB],
            rules: [CompiledRule],
            revision: Int,
            signature: [String]) {
        let enabled = settings.enabledHighlightCategories
        var colors: [HighlightCategory: TerminalTheme.RGB] = [:]
        for category in enabled {
            colors[category] = category.rgb(in: theme)
        }
        var compiled: [CompiledRule] = []
        var signature: [String] = []
        for rule in store.enabledRules {
            guard let regex = rule.compiledRegex else { continue }
            let style = rule.style(for: theme.appearance)
            let foreground = style.resolvedForeground(in: theme) ?? theme.foreground
            let background = style.resolvedBackground(in: theme)
            guard style.foreground != nil || background != nil
                    || style.bold || style.italic || style.underline else { continue }
            compiled.append(CompiledRule(regex: regex,
                                         foreground: foreground,
                                         background: background,
                                         bold: style.bold,
                                         italic: style.italic,
                                         underline: style.underline,
                                         targetScope: rule.targetScope))
            signature.append("\(rule.id)|\(rule.priority)|\(rule.effectivePattern)|"
                             + "\(foreground.hex)|\(background?.hex ?? "-")|"
                             + "\(style.bold)\(style.italic)\(style.underline)|\(rule.targetScope.rawValue)")
        }
        return (enabled, colors, compiled, store.revision, signature)
    }

    // MARK: TerminalSemanticHighlightProvider（渲染线程回调）

    func semanticSpans(forLine text: String, absoluteRow: Int) -> [TerminalSemanticSpan] {
        guard !text.isEmpty else { return [] }
        lock.lock()
        let version = config.version
        let enabled = config.enabled
        let rules = config.rules
        guard !enabled.isEmpty || !rules.isEmpty else {
            lock.unlock()
            return []
        }
        let colors = config.colors
        let key = CacheKey(version: version, text: text)
        if let cached = cache[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        // 识别在锁外进行：纯函数，避免长文本时长时间持锁
        let source = text as NSString
        let matchLength = min(source.length, maxMatchLength)
        let matchText = matchLength == source.length
            ? text
            : source.substring(to: matchLength)
        let full = NSRange(location: 0, length: matchLength)

        let identified = SemanticHighlighter.spans(in: matchText, enabled: enabled)
        var occupied = identified.map(\.range)
        var mapped = identified.map { span -> TerminalSemanticSpan in
            let rgb = colors[span.category] ?? TerminalTheme.RGB(0, 0, 0)
            return TerminalSemanticSpan(
                range: span.range,
                red: rgb.r, green: rgb.g, blue: rgb.b,
                underline: span.category == .url
            )
        }

        // 用户规则：按优先级依次占位，内置类别已占用的范围跳过。
        // 每行最多分配 8ms 给用户规则，超出后本行剩余规则不再执行，
        // 防止规则数量过多或个别表达式偏慢拖慢主线程渲染。
        if !rules.isEmpty {
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .milliseconds(8))
            for rule in rules {
                if clock.now >= deadline { break }
                if rule.targetScope == .line {
                    // 整行匹配：只要命中一次就把整行纳入高亮
                    guard rule.regex.firstMatch(in: matchText, range: full) != nil else { continue }
                    let lineRange = NSRange(location: 0, length: matchLength)
                    guard !occupied.contains(where: { NSIntersectionRange($0, lineRange).length > 0 })
                    else { continue }
                    occupied.append(lineRange)
                    mapped.append(span(for: lineRange, rule: rule))
                    continue
                }
                var count = 0
                rule.regex.enumerateMatches(in: matchText, range: full) { match, _, stop in
                    guard let range = match?.range, range.length > 0 else { return }
                    count += 1
                    if count > maxMatchesPerRule { stop.pointee = true; return }
                    guard !occupied.contains(where: { NSIntersectionRange($0, range).length > 0 })
                    else { return }
                    occupied.append(range)
                    mapped.append(span(for: range, rule: rule))
                }
            }
            mapped.sort { $0.range.location < $1.range.location }
        }

        lock.lock()
        defer { lock.unlock() }
        // 期间配置若已变化则丢弃，避免旧结果污染新版本缓存
        guard config.version == version else { return mapped }
        if cache.count >= cacheLimit {
            cache.removeAll()
        }
        cache[key] = mapped
        return mapped
    }

    private func span(for range: NSRange, rule: CompiledRule) -> TerminalSemanticSpan {
        TerminalSemanticSpan(
            range: range,
            red: rule.foreground.r, green: rule.foreground.g, blue: rule.foreground.b,
            underline: rule.underline,
            backgroundRed: rule.background?.r,
            backgroundGreen: rule.background?.g,
            backgroundBlue: rule.background?.b,
            bold: rule.bold,
            italic: rule.italic
        )
    }

    // MARK: 测试支持

    var cachedEntryCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cache.count
    }

    var currentVersion: Int {
        lock.lock()
        defer { lock.unlock() }
        return config.version
    }
}
