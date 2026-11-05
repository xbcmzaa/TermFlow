import Foundation
import SwiftTerm

// MARK: - 语义高亮桥（方案 A / v0.15.x 渲染层接线）
//
// 职责：把 App 侧识别引擎（SemanticHighlighter，纯文本正则）的输出
// 映射为 SwiftTerm 渲染层可用的纯值 span（NSRange + sRGB UInt8 + 下划线）。
//
// 线程模型：渲染准备可能在后台线程回调本类，所有可变状态由锁保护；
// 识别引擎本身是无状态纯函数（NSRegularExpression 不可变、线程安全）。
// 不接触终端缓冲区、不接触 SSH 字节流——只处理渲染层送来的行文本。
//
// 缓存：按 (配置版本, 行文本) 缓存识别结果。同一行在滚动/选中/重绘时会被
// 反复询问，命中缓存后识别成本为一次哈希查找；配置（开关/主题色）变化时
// 版本号自增并清空缓存。

final class SemanticHighlightBridge: TerminalSemanticHighlightProvider, @unchecked Sendable {

    private struct Config {
        let enabled: Set<HighlightCategory>
        let colors: [HighlightCategory: TerminalTheme.RGB]
        let version: Int
    }

    private struct CacheKey: Hashable {
        let version: Int
        let text: String
    }

    private let lock = NSLock()
    private var config: Config
    private var cache: [CacheKey: [TerminalSemanticSpan]] = [:]
    /// 缓存上限：超出整表清空（行文本以短行为主，4096 条足够一屏+滚动历史）
    private let cacheLimit: Int

    // MARK: 初始化 / 配置刷新（主线程）

    @MainActor
    init(settings: TerminalSettings, theme: TerminalTheme, cacheLimit: Int = 4096) {
        let enabled = settings.enabledHighlightCategories
        var colors: [HighlightCategory: TerminalTheme.RGB] = [:]
        for category in enabled {
            colors[category] = category.rgb(in: theme)
        }
        self.config = Config(enabled: enabled, colors: colors, version: 1)
        self.cacheLimit = cacheLimit
    }

    /// 设置/主题变化时刷新识别快照。
    /// - Returns: 配置是否实际发生变化（调用方可据此触发一次整屏重绘）。
    @discardableResult
    @MainActor
    func update(settings: TerminalSettings, theme: TerminalTheme) -> Bool {
        let enabled = settings.enabledHighlightCategories
        var colors: [HighlightCategory: TerminalTheme.RGB] = [:]
        for category in enabled {
            colors[category] = category.rgb(in: theme)
        }
        lock.lock()
        defer { lock.unlock() }
        guard config.enabled != enabled || config.colors != colors else { return false }
        config = Config(enabled: enabled, colors: colors, version: config.version + 1)
        cache.removeAll()
        return true
    }

    // MARK: TerminalSemanticHighlightProvider（渲染线程回调）

    func semanticSpans(forLine text: String, absoluteRow: Int) -> [TerminalSemanticSpan] {
        guard !text.isEmpty else { return [] }
        lock.lock()
        let version = config.version
        let enabled = config.enabled
        guard !enabled.isEmpty else {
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
        let identified = SemanticHighlighter.spans(in: text, enabled: enabled)
        let mapped = identified.map { span -> TerminalSemanticSpan in
            let rgb = colors[span.category] ?? TerminalTheme.RGB(0, 0, 0)
            return TerminalSemanticSpan(
                range: span.range,
                red: rgb.r, green: rgb.g, blue: rgb.b,
                underline: span.category == .url
            )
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
