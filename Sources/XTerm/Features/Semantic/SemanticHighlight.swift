import Foundation

// MARK: - 语义高亮类别（v0.15.0 Phase 3）
// 识别只作用于「终端显示层」的普通文本；不修改 SSH 字节流、不修改终端缓冲区。
// 颜色映射到当前主题的 ANSI 色，保证与主题对比度一致。

enum HighlightCategory: String, CaseIterable, Identifiable, Codable {
    case ip
    case url
    case path
    case error
    case warning
    case success
    case timestamp
    case hash

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ip: return "IP 地址"
        case .url: return "URL"
        case .path: return "文件路径"
        case .error: return "错误信息"
        case .warning: return "警告信息"
        case .success: return "成功信息"
        case .timestamp: return "时间戳"
        case .hash: return "哈希 / 提交 ID"
        }
    }

    /// 主题内取色：ANSI 6=青、4=蓝、1=红、3=黄、2=绿、5=紫；时间戳用前景与背景的中间灰蓝
    func rgb(in theme: TerminalTheme) -> TerminalTheme.RGB {
        switch self {
        case .ip: return theme.ansi[6]
        case .url: return theme.ansi[4]
        case .path: return theme.ansi[6]
        case .error: return theme.ansi[1]
        case .warning: return theme.ansi[3]
        case .success: return theme.ansi[2]
        case .timestamp: return Self.blend(theme.foreground, theme.background, 0.55)
        case .hash: return theme.ansi[5]
        }
    }

    private static func blend(_ a: TerminalTheme.RGB, _ b: TerminalTheme.RGB, _ t: Double) -> TerminalTheme.RGB {
        func mix(_ x: UInt8, _ y: UInt8) -> UInt8 {
            UInt8(max(0, min(255, Int((Double(x) * (1 - t) + Double(y) * t).rounded()))))
        }
        return TerminalTheme.RGB(mix(a.r, b.r), mix(a.g, b.g), mix(a.b, b.b))
    }
}

// MARK: - 识别结果

struct SemanticSpan: Equatable {
    let range: NSRange
    let category: HighlightCategory
}

// MARK: - 识别引擎
//
// 设计要点：
// - 纯文本、按行处理；调用方负责把行文本传入（不接触原始 SSH 字节）。
// - 按优先级占位：URL → 时间戳 → IPv4 → IPv6 → 路径 → 关键词 → 哈希，
//   后识别项不与已占用范围重叠，避免同一段文字被重复着色。
// - 所有规则都有边界约束，避免版本号/普通数字/时间被误判为 IP。

enum SemanticHighlighter {

    static func spans(in text: String, enabled: Set<HighlightCategory>) -> [SemanticSpan] {
        guard !text.isEmpty, !enabled.isEmpty else { return [] }
        let ns = text as NSString
        let full = NSRange(location: 0, length: ns.length)
        var occupied: [NSRange] = []
        var result: [SemanticSpan] = []

        func add(_ regex: NSRegularExpression, _ category: HighlightCategory, adjust: ((NSRange, NSString) -> NSRange)? = nil) {
            guard enabled.contains(category) else { return }
            regex.enumerateMatches(in: text, range: full) { match, _, _ in
                guard let match else { return }
                var range = match.range
                if let adjust { range = adjust(range, ns) }
                guard range.length > 0 else { return }
                guard !occupied.contains(where: { NSIntersectionRange($0, range).length > 0 }) else { return }
                occupied.append(range)
                result.append(SemanticSpan(range: range, category: category))
            }
        }

        add(Regex.url, .url) { range, ns in
            // 去掉 URL 末尾常见的标点
            var r = range
            let trailing = CharacterSet(charactersIn: ".,;:!?)]}'\"")
            while r.length > 8 {
                let last = ns.substring(with: NSRange(location: NSMaxRange(r) - 1, length: 1))
                if let scalar = last.unicodeScalars.first, trailing.contains(scalar) {
                    r.length -= 1
                } else { break }
            }
            return r
        }
        add(Regex.timestamp, .timestamp)
        add(Regex.ipv4, .ip) { range, ns in
            // 排除 “version 1.2.3.4”“v1.2.3.4”“版本 1.2.3.4” 这类版本号
            let start = max(0, range.location - 12)
            let prefix = ns.substring(with: NSRange(location: start, length: range.location - start)).lowercased()
            if prefix.hasSuffix("version ") || prefix.hasSuffix("version")
                || prefix.hasSuffix("v") || prefix.hasSuffix("版本 ") || prefix.hasSuffix("版本") {
                return NSRange(location: range.location, length: 0)
            }
            return range
        }
        add(Regex.ipv6, .ip)
        add(Regex.path, .path)
        add(Regex.errorWord, .error)
        add(Regex.warningWord, .warning)
        add(Regex.successWord, .success)
        add(Regex.hash, .hash)

        return result.sorted { $0.range.location < $1.range.location }
    }

    // MARK: 正则（静态缓存）

    private enum Regex {
        static let url = try! NSRegularExpression(
            pattern: #"https?://[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+"#,
            options: [.caseInsensitive]
        )

        /// 完整日期时间，或独立的 HH:MM:SS（先占位，避免被 IPv6 规则误判）
        static let timestamp = try! NSRegularExpression(
            pattern: #"\b\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:[.,]\d+)?\b|\b\d{2}:\d{2}:\d{2}\b"#
        )

        static let ipv4 = try! NSRegularExpression(
            pattern: #"(?<![0-9.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![0-9.])"#
        )

        /// 至少 4 段的 IPv6（避免把 12:00:00 这类时间误判）
        static let ipv6 = try! NSRegularExpression(
            pattern: #"(?i)(?<![0-9a-f:])(?:[0-9a-f]{1,4}:){3,7}[0-9a-f]{1,4}(?![0-9a-f:])"#
        )

        /// Unix 绝对路径 / ~ 家目录；前后不能是标识符字符或另一个路径分隔符
        static let path = try! NSRegularExpression(
            pattern: #"(?<![\w.~-])(?:~|\.{1,2})?/(?:[A-Za-z0-9._@%+-]+/)*[A-Za-z0-9._@%+-]+"#
        )

        static let errorWord = try! NSRegularExpression(
            pattern: #"\b(?:ERROR|FATAL|CRITICAL|FAILED|FAILURE|PANIC)\b"#
        )

        static let warningWord = try! NSRegularExpression(
            pattern: #"\b(?:WARNING|WARN)\b"#
        )

        static let successWord = try! NSRegularExpression(
            pattern: #"\b(?:SUCCESS|SUCCEEDED|OK)\b"#
        )

        /// 7–40 位十六进制；必须含 a-f，避免纯数字版本号/端口
        static let hash = try! NSRegularExpression(
            pattern: #"\b(?=[0-9a-f]*[a-f])[0-9a-f]{7,40}\b"#,
            options: [.caseInsensitive]
        )
    }
}