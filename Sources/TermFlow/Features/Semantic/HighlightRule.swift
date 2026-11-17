import Foundation

// MARK: - 高亮规则（v0.28.66 / Phase 13 重构）
//
// 与内置语义类别（HighlightCategory）并行的一套「用户可编辑规则」：
// - 每条规则支持普通文本 / 正则表达式两种匹配方式；
// - 深色与浅色终端各自保存独立样式（前景、背景、粗体、斜体、下划线）；
// - 匹配范围按优先级占位，后匹配到的规则不会覆盖已占用的文字；
// - 颜色支持预设 ANSI 槽位（"ansi:6"）与自定义十六进制（"#3AA3FF"），
//   前者随主题变化，后者固定。
//
// 设计边界：规则只作用于「终端渲染层」的普通文本，不修改 SSH 字节流，
// 不写入终端缓冲区，与内置语义高亮共用同一渲染通道（TerminalSemanticSpan）。

// MARK: 分类

enum HighlightRuleCategory: String, Codable, CaseIterable, Sendable, Identifiable {
    case basic
    case operations
    case diagnostics
    case minimal
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .basic: return "基础识别"
        case .operations: return "运维增强"
        case .diagnostics: return "日志诊断"
        case .minimal: return "极简"
        case .custom: return "自定义"
        }
    }

    var subtitle: String {
        switch self {
        case .basic: return "日志级别、IP、URL、时间戳、路径"
        case .operations: return "SSH 失败、权限、磁盘、OOM、服务"
        case .diagnostics: return "异常、堆栈、SQL、HTTP、Nginx"
        case .minimal: return "只突出 FATAL / CRITICAL / ERROR"
        case .custom: return "用户创建的规则"
        }
    }

    var isBuiltInCategory: Bool { self != .custom }
}

enum HighlightMatchType: String, Codable, CaseIterable, Sendable {
    case text
    case regex

    var title: String {
        switch self {
        case .text: return "普通文本"
        case .regex: return "正则表达式"
        }
    }
}

enum HighlightTargetScope: String, Codable, CaseIterable, Sendable {
    case text
    case line

    var title: String {
        switch self {
        case .text: return "仅匹配文字"
        case .line: return "匹配整行"
        }
    }
}

// MARK: 样式

struct HighlightStyle: Codable, Hashable, Sendable {
    /// "ansi:0"..."ansi:15" 或 "#RRGGBB"；nil = 保留终端原有颜色
    var foreground: String?
    var background: String?
    var bold: Bool = false
    var italic: Bool = false
    var underline: Bool = false

    static let empty = HighlightStyle()

    /// 样式指纹：导入去重使用
    var signature: String {
        [foreground ?? "-", background ?? "-",
         "\(bold)", "\(italic)", "\(underline)"].joined(separator: ",")
    }

    init(foreground: String? = nil, background: String? = nil,
         bold: Bool = false, italic: Bool = false, underline: Bool = false) {
        self.foreground = foreground
        self.background = background
        self.bold = bold
        self.italic = italic
        self.underline = underline
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        foreground = try c.decodeIfPresent(String.self, forKey: .foreground)
        background = try c.decodeIfPresent(String.self, forKey: .background)
        bold = try c.decodeIfPresent(Bool.self, forKey: .bold) ?? false
        italic = try c.decodeIfPresent(Bool.self, forKey: .italic) ?? false
        underline = try c.decodeIfPresent(Bool.self, forKey: .underline) ?? false
    }

    func resolvedForeground(in theme: TerminalTheme) -> TerminalTheme.RGB? {
        Self.resolve(foreground, in: theme)
    }

    func resolvedBackground(in theme: TerminalTheme) -> TerminalTheme.RGB? {
        Self.resolve(background, in: theme)
    }

    static func resolve(_ token: String?, in theme: TerminalTheme) -> TerminalTheme.RGB? {
        guard let token, !token.isEmpty else { return nil }
        if token.hasPrefix("ansi:"), let index = Int(token.dropFirst(5)), (0..<16).contains(index) {
            return theme.ansi[index]
        }
        return TerminalTheme.RGB(hex: token)
    }
}

// MARK: 规则

struct HighlightRule: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var descriptionText: String
    var category: HighlightRuleCategory
    var pattern: String
    var matchType: HighlightMatchType
    var caseSensitive: Bool
    var wholeWord: Bool
    var isEnabled: Bool
    /// 数值越小优先级越高
    var priority: Int
    var targetScope: HighlightTargetScope
    var darkStyle: HighlightStyle
    var lightStyle: HighlightStyle
    var isBuiltIn: Bool
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID = UUID(),
        name: String,
        descriptionText: String = "",
        category: HighlightRuleCategory = .custom,
        pattern: String,
        matchType: HighlightMatchType = .regex,
        caseSensitive: Bool = false,
        wholeWord: Bool = false,
        isEnabled: Bool = true,
        priority: Int,
        targetScope: HighlightTargetScope = .text,
        darkStyle: HighlightStyle,
        lightStyle: HighlightStyle,
        isBuiltIn: Bool = false,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.descriptionText = descriptionText
        self.category = category
        self.pattern = pattern
        self.matchType = matchType
        self.caseSensitive = caseSensitive
        self.wholeWord = wholeWord
        self.isEnabled = isEnabled
        self.priority = priority
        self.targetScope = targetScope
        self.darkStyle = darkStyle
        self.lightStyle = lightStyle
        self.isBuiltIn = isBuiltIn
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    /// 旧版规则初始化器（v0.28.66 存储格式 / 测试兼容）
    init(
        id: UUID = UUID(),
        name: String,
        pattern: String,
        isEnabled: Bool = true,
        priority: Int,
        color: String,
        underline: Bool = false
    ) {
        self.init(
            id: id,
            name: name,
            pattern: pattern,
            isEnabled: isEnabled,
            priority: priority,
            darkStyle: HighlightStyle(foreground: color, underline: underline),
            lightStyle: HighlightStyle(foreground: color, underline: underline)
        )
    }

    // MARK: Codable（兼容旧版 color / underline 字段）

    enum CodingKeys: String, CodingKey {
        case id, name, description, category, pattern, matchType, caseSensitive, wholeWord
        case isEnabled, priority, targetScope, darkStyle, lightStyle, isBuiltIn, createdAt, updatedAt
        // 旧版字段
        case color, underline
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        descriptionText = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        category = try c.decodeIfPresent(HighlightRuleCategory.self, forKey: .category) ?? .custom
        pattern = try c.decode(String.self, forKey: .pattern)
        matchType = try c.decodeIfPresent(HighlightMatchType.self, forKey: .matchType) ?? .regex
        caseSensitive = try c.decodeIfPresent(Bool.self, forKey: .caseSensitive) ?? false
        wholeWord = try c.decodeIfPresent(Bool.self, forKey: .wholeWord) ?? false
        isEnabled = try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        priority = try c.decodeIfPresent(Int.self, forKey: .priority) ?? 100
        targetScope = try c.decodeIfPresent(HighlightTargetScope.self, forKey: .targetScope) ?? .text
        isBuiltIn = try c.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date(timeIntervalSince1970: 0)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(timeIntervalSince1970: 0)

        if let decodedDark = try c.decodeIfPresent(HighlightStyle.self, forKey: .darkStyle) {
            darkStyle = decodedDark
        } else {
            let legacyColor = try c.decodeIfPresent(String.self, forKey: .color)
            let legacyUnderline = try c.decodeIfPresent(Bool.self, forKey: .underline) ?? false
            darkStyle = HighlightStyle(foreground: legacyColor, underline: legacyUnderline)
        }
        if let decodedLight = try c.decodeIfPresent(HighlightStyle.self, forKey: .lightStyle) {
            lightStyle = decodedLight
        } else {
            let legacyColor = try c.decodeIfPresent(String.self, forKey: .color)
            let legacyUnderline = try c.decodeIfPresent(Bool.self, forKey: .underline) ?? false
            let fallback = HighlightStyle(foreground: legacyColor, underline: legacyUnderline)
            lightStyle = fallback == darkStyle ? fallback : Self.lightVariant(of: darkStyle)
        }
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(descriptionText, forKey: .description)
        try c.encode(category, forKey: .category)
        try c.encode(pattern, forKey: .pattern)
        try c.encode(matchType, forKey: .matchType)
        try c.encode(caseSensitive, forKey: .caseSensitive)
        try c.encode(wholeWord, forKey: .wholeWord)
        try c.encode(isEnabled, forKey: .isEnabled)
        try c.encode(priority, forKey: .priority)
        try c.encode(targetScope, forKey: .targetScope)
        try c.encode(darkStyle, forKey: .darkStyle)
        try c.encode(lightStyle, forKey: .lightStyle)
        try c.encode(isBuiltIn, forKey: .isBuiltIn)
        try c.encode(createdAt, forKey: .createdAt)
        try c.encode(updatedAt, forKey: .updatedAt)
    }

    // MARK: 匹配

    /// 实际参与编译的表达式：普通文本模式先转义；全词匹配再包一层单词边界
    var effectivePattern: String {
        let base = matchType == .text
            ? NSRegularExpression.escapedPattern(for: pattern)
            : pattern
        guard wholeWord else { return base }
        return "(?<![\\w])(?:\(base))(?![\\w])"
    }

    var regexOptions: NSRegularExpression.Options {
        var options: NSRegularExpression.Options = [.useUnicodeWordBoundaries]
        if !caseSensitive { options.insert(.caseInsensitive) }
        return options
    }

    /// 编译后的正则；非法表达式返回 nil（设置页用同一函数做即时校验）
    var compiledRegex: NSRegularExpression? {
        guard !pattern.isEmpty,
              pattern.utf16.count <= RegexSafety.maxPatternLength,
              !RegexSafety.isPotentiallyCatastrophic(effectivePattern) else { return nil }
        return try? NSRegularExpression(pattern: effectivePattern, options: regexOptions)
    }

    var isValid: Bool { compiledRegex != nil }

    /// 校验说明（设置页实时提示）
    var validationMessage: String? {
        if pattern.isEmpty { return "匹配内容不能为空" }
        if pattern.utf16.count > RegexSafety.maxPatternLength {
            return "表达式过长（上限 \(RegexSafety.maxPatternLength) 字符）"
        }
        if RegexSafety.isPotentiallyCatastrophic(effectivePattern) {
            return "表达式存在灾难性回溯风险，请改写嵌套量词"
        }
        if let offset = RegexSafety.unbalancedParenthesisOffset(effectivePattern) {
            return "括号不匹配，位置约在第 \(offset + 1) 个字符"
        }
        do {
            _ = try NSRegularExpression(pattern: effectivePattern, options: regexOptions)
            return nil
        } catch {
            return "正则语法无效：\(error.localizedDescription)"
        }
    }

    /// 该规则在某套主题下应使用的样式
    func style(for appearance: TerminalTheme.Appearance) -> HighlightStyle {
        appearance == .light ? lightStyle : darkStyle
    }

    /// 复制为新规则（内置规则复制后成为自定义规则）
    func duplicated() -> HighlightRule {
        var copy = self
        copy.id = UUID()
        copy.name = "\(name) 副本"
        copy.category = .custom
        copy.isBuiltIn = false
        copy.createdAt = Date()
        copy.updatedAt = Date()
        return copy
    }

    /// 旧数据缺少浅色样式时的兜底：ANSI 槽位本身随主题解析，直接沿用
    static func lightVariant(of style: HighlightStyle) -> HighlightStyle { style }
}

// MARK: - 正则安全校验（防灾难性回溯）

enum RegexSafety {
    /// 单个表达式的最大长度（超长表达式本身难以审查，直接拒绝）
    static let maxPatternLength = 512
    /// 有界重复超过该上限且组内已有量词/分支时，视为高风险
    private static let riskyRepetitionLimit = 8

    private struct GroupState {
        var hasAlternation = false
        var hasQuantifier = false
    }

    /// 结构化检测灾难性回溯风险：
    /// - 组内已有量词或分支（`(a+)+`、`(a|aa)+`、`(.*)*`），且该组被无界重复；
    /// - 组内已有量词或分支，且被较大上界的有界重复（如 `{20}`）；
    /// - 连续量词、超长表达式。
    ///
    /// 终端渲染在主线程上执行，宁可拒绝少数合法但结构复杂的表达式，
    /// 也不允许单个表达式把 UI 阻塞到无法操作。
    static func isPotentiallyCatastrophic(_ pattern: String) -> Bool {
        guard pattern.utf16.count <= maxPatternLength else { return true }
        // 先去掉字符类内容（支持 \] 转义），避免把 "[()*+;=%]" 里的字符误判为结构字符
        let stripped = strippingCharacterClasses(pattern)
        if stripped.range(of: #"[*+][*+]"#, options: .regularExpression) != nil { return true }
        return hasRiskyGroupRepetition(Array(stripped))
    }

    private static func hasRiskyGroupRepetition(_ chars: [Character]) -> Bool {
        var stack: [GroupState] = []
        var escaped = false
        var index = 0

        while index < chars.count {
            let character = chars[index]
            if escaped {
                escaped = false
                index += 1
                continue
            }
            if character == "\\" {
                escaped = true
                index += 1
                continue
            }

            switch character {
            case "(":
                stack.append(GroupState())
            case "|":
                if !stack.isEmpty { stack[stack.count - 1].hasAlternation = true }
            case "*", "+", "?":
                if !stack.isEmpty { stack[stack.count - 1].hasQuantifier = true }
            case "{":
                // 组内出现任何 {m,n} 都视为“已含量词”
                if let close = chars[index...].firstIndex(of: "}") {
                    if !stack.isEmpty { stack[stack.count - 1].hasQuantifier = true }
                    index = close
                }
            case ")":
                guard let group = stack.popLast() else {
                    index += 1
                    continue
                }
                var cursor = index + 1
                var unbounded = false
                var boundedLimit: Int?
                if cursor < chars.count {
                    let next = chars[cursor]
                    if next == "*" || next == "+" {
                        unbounded = true
                    } else if next == "{" , let close = chars[cursor...].firstIndex(of: "}") {
                        let body = String(chars[(cursor + 1)..<close])
                        if let upper = repetitionUpperBound(body) {
                            boundedLimit = upper
                        } else {
                            // {m,} 或非法写法：按无界处理
                            unbounded = true
                        }
                        cursor = close
                    }
                }
                let risky = (group.hasAlternation || group.hasQuantifier)
                if risky && (unbounded || (boundedLimit ?? 0) >= riskyRepetitionLimit) {
                    return true
                }
                if !stack.isEmpty { stack[stack.count - 1].hasQuantifier = true }
                index = cursor
            default:
                break
            }
            index += 1
        }
        return false
    }

    /// 解析 {m,n} 的上界；{m,} 或非法形式返回 nil
    private static func repetitionUpperBound(_ body: String) -> Int? {
        let parts = body.split(separator: ",", omittingEmptySubsequences: false)
        if parts.count == 1 {
            return Int(parts[0].trimmingCharacters(in: .whitespaces))
        }
        guard parts.count == 2 else { return nil }
        let upper = parts[1].trimmingCharacters(in: .whitespaces)
        return upper.isEmpty ? nil : Int(upper)
    }

    /// 返回未闭合/多余右括号的大致字符下标（从 0 开始）；括号匹配时返回 nil
    static func unbalancedParenthesisOffset(_ pattern: String) -> Int? {
        var stack: [Int] = []
        var inClass = false
        var escaped = false
        for (offset, character) in pattern.enumerated() {
            if escaped { escaped = false; continue }
            if character == "\\" { escaped = true; continue }
            if inClass {
                if character == "]" { inClass = false }
                continue
            }
            switch character {
            case "[": inClass = true
            case "(": stack.append(offset)
            case ")":
                if stack.popLast() == nil { return offset }
            default: break
            }
        }
        return stack.first
    }

    /// 去掉 [...] 的内容，保留转义字符与结构字符
    static func strippingCharacterClasses(_ pattern: String) -> String {
        var result = ""
        var inClass = false
        var escaped = false
        for character in pattern {
            if escaped {
                if !inClass { result.append("\\"); result.append(character) }
                escaped = false
                continue
            }
            if character == "\\" {
                escaped = true
                if !inClass { result.append(character) }
                continue
            }
            if inClass {
                if character == "]" { inClass = false }
                continue
            }
            if character == "[" {
                inClass = true
                result.append("[]")
                continue
            }
            result.append(character)
        }
        return result
    }
}

// MARK: - 默认规则库（基础 / 运维 / 日志 / 极简）

enum HighlightRuleDefaults {

    /// 默认规则集：基础识别启用，运维与日志诊断启用，
    /// 极简方案默认关闭（避免与基础规则重复占位）。
    static func terminalRules() -> [HighlightRule] {
        basicRules() + operationsRules() + diagnosticsRules() + minimalRules()
    }

    // MARK: A. 基础识别

    static func basicRules() -> [HighlightRule] {
        [
            rule("URL 链接", "http/https 链接", .basic, 1,
                 #"https?://[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+"#,
                 dark: "#82B4F0", light: "#1D5DB8", underline: true),
            rule("IP 地址", "IPv4 / IPv6 地址", .basic, 2,
                 #"(?<![0-9.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![0-9.])|(?i)(?<![0-9a-f:])(?:[0-9a-f]{1,4}:){3,7}[0-9a-f]{1,4}(?![0-9a-f:])"#,
                 dark: "#82DCE6", light: "#0B6974"),
            rule("时间戳", "日志日期与时间", .basic, 3,
                 #"\b\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:[.,]\d+)?\b|\b\d{2}:\d{2}:\d{2}\b"#,
                 dark: "#6E7484", light: "#5C6573"),
            rule("文件路径", "Unix 绝对/相对路径", .basic, 4,
                 // 单字符类覆盖路径分隔符，避免嵌套量词带来的回溯风险
                 #"(?<![\w.~-])(?:~|\.{1,2})?/[A-Za-z0-9._@%+/-]+"#,
                 dark: "#82DCE6", light: "#0B6974"),
            rule("ERROR", "错误级别关键字", .basic, 10,
                 #"\bERROR\b"#, dark: "#F07878", light: "#B4252B", bold: true),
            rule("FATAL", "致命错误关键字", .basic, 11,
                 #"\bFATAL\b"#, dark: "#F07878", light: "#9B0010", bold: true),
            rule("CRITICAL", "严重错误关键字", .basic, 12,
                 #"\bCRITICAL\b"#, dark: "#F07878", light: "#9B0010", bold: true),
            rule("WARN", "警告级别关键字", .basic, 13,
                 #"\bWARNING\b|\bWARN\b"#, dark: "#F0CE82", light: "#8A5A00"),
            rule("SUCCESS", "成功状态关键字", .basic, 14,
                 #"\bSUCCESS(?:FUL)?\b|\bSUCCEEDED\b"#, dark: "#96E296", light: "#1B6E38"),
            rule("INFO", "信息级别关键字", .basic, 15,
                 #"\bINFO\b"#, dark: "#82B4F0", light: "#1D5DB8"),
            rule("DEBUG", "调试级别关键字", .basic, 16,
                 #"\bDEBUG\b"#, dark: "#6E7484", light: "#6B7482"),
            rule("Failed", "失败状态", .basic, 17,
                 #"\bFailed\b"#, dark: "#F07878", light: "#B4252B"),
            rule("Denied", "拒绝访问", .basic, 18,
                 #"\bDenied\b|\bdenied\b"#, dark: "#F07878", light: "#B4252B"),
            rule("Timeout", "超时", .basic, 19,
                 #"\b[Tt]imed?\s?out\b|\bTimeout\b"#, dark: "#F0CE82", light: "#8A5A00"),
        ]
    }

    // MARK: B. 运维增强

    static func operationsRules() -> [HighlightRule] {
        [
            rule("SSH 登录失败", "认证失败 / 登录被拒", .operations, 30,
                 #"Failed password for|Invalid user|authentication failure|Permission denied \(publickey\)"#,
                 dark: "#F07878", light: "#B4252B"),
            rule("Permission denied", "权限不足", .operations, 31,
                 #"Permission denied"#, dark: "#F07878", light: "#B4252B", bold: true),
            rule("Connection refused", "端口拒绝连接", .operations, 32,
                 #"Connection refused"#, dark: "#F07878", light: "#B4252B"),
            rule("Connection timed out", "连接超时", .operations, 33,
                 #"Connection timed out|Operation timed out"#, dark: "#F0CE82", light: "#8A5A00"),
            rule("Host key verification failed", "主机密钥校验失败", .operations, 34,
                 #"Host key verification failed"#, dark: "#F07878", light: "#9B0010", bold: true),
            rule("Authentication failure", "认证失败", .operations, 35,
                 #"Authentication failure|authentication failed"#, dark: "#F07878", light: "#B4252B"),
            rule("systemd 启动失败", "服务启动失败", .operations, 36,
                 #"(?:Failed to start|Job for .* failed|Unit .* entered failed state)"#,
                 dark: "#F07878", light: "#B4252B"),
            rule("sudo 权限问题", "sudo 拒绝 / 不在 sudoers", .operations, 37,
                 #"sudo: .*(?:not in the sudoers|a password is required|command not allowed)"#,
                 dark: "#F0CE82", light: "#8A5A00"),
            rule("磁盘空间不足", "No space left on device", .operations, 38,
                 #"No space left on device|Disk quota exceeded|disk is full"#,
                 dark: "#F07878", light: "#9B0010", bold: true),
            rule("OOM", "内存不足 / OOM killer", .operations, 39,
                 #"Out of memory|oom-kill|Killed process \d+|Out of Memory"#,
                 dark: "#F07878", light: "#9B0010", bold: true),
            rule("Kernel panic", "内核崩溃", .operations, 40,
                 #"Kernel panic"#, dark: "#FFFFFF", light: "#FFFFFF",
                 darkBg: "#B4252B", lightBg: "#9B0010", bold: true),
            rule("Segmentation fault", "段错误", .operations, 41,
                 #"Segmentation fault|SIGSEGV"#, dark: "#F07878", light: "#B4252B"),
            rule("端口占用", "Address already in use", .operations, 42,
                 #"Address already in use|bind: .*in use"#, dark: "#F0CE82", light: "#8A5A00"),
            rule("服务启动失败", "服务未能启动", .operations, 43,
                 #"(?:Failed to start|failed to start|Start request repeated too quickly)"#,
                 dark: "#F07878", light: "#B4252B"),
            rule("服务停止失败", "服务停止异常", .operations, 44,
                 #"(?:Failed to stop|stop operation timed out|Job for .* stop failed)"#,
                 dark: "#F0CE82", light: "#8A5A00"),
        ]
    }

    // MARK: C. 日志诊断

    static func diagnosticsRules() -> [HighlightRule] {
        [
            rule("日志级别", "常见日志级别前缀", .diagnostics, 50,
                 #"(?m)^\s*(?:TRACE|DEBUG|INFO|NOTICE|WARNING|WARN|ERROR|CRITICAL|FATAL|ALERT|EMERG)\b"#,
                 dark: "#B482DC", light: "#832A92"),
            rule("Exception", "异常类型", .diagnostics, 51,
                 #"\b[A-Z]\w*(?:Exception|Error)\b"#, dark: "#F07878", light: "#B4252B"),
            rule("Stack trace", "堆栈帧", .diagnostics, 52,
                 #"(?m)^\s*at\s+[\w.$/]+\(.*\)|^\s+File \"[^\"]+\", line \d+"#,
                 dark: "#6E7484", light: "#5C6573"),
            rule("Caused by", "异常原因链", .diagnostics, 53,
                 #"Caused by:"#, dark: "#F0CE82", light: "#8A5A00"),
            rule("数据库连接失败", "数据库连接错误", .diagnostics, 54,
                 #"(?:could not connect to server|Can't connect to (?:local )?MySQL|connection to server .* failed)"#,
                 dark: "#F07878", light: "#9B0010"),
            rule("SQL 错误", "SQL 语法/执行错误", .diagnostics, 55,
                 #"(?i)\b(?:SQLSTATE\[|syntax error at or near|You have an error in your SQL syntax)"#,
                 dark: "#F07878", light: "#B4252B"),
            rule("HTTP 4xx", "HTTP 客户端错误", .diagnostics, 56,
                 #"(?:\s4\d{2}\s|\bHTTP/1\.[01]"\s4\d{2}\b)"#, dark: "#F0CE82", light: "#8A5A00"),
            rule("HTTP 5xx", "HTTP 服务端错误", .diagnostics, 57,
                 #"(?:\s5\d{2}\s|\bHTTP/1\.[01]"\s5\d{2}\b)"#, dark: "#F07878", light: "#B4252B"),
            rule("Nginx 错误", "Nginx 错误日志", .diagnostics, 58,
                 #"(?i)\[error\] \d+#\d+.*(?:nginx|upstream)"#, dark: "#F07878", light: "#B4252B"),
            rule("Apache 错误", "Apache 错误日志", .diagnostics, 59,
                 #"(?i)\[core:error\].*|AH\d{5}:"#, dark: "#F07878", light: "#B4252B"),
            rule("Kernel 日志", "内核日志前缀", .diagnostics, 60,
                 #"(?i)\bkernel:\s|\bdmesg\b"#, dark: "#B482DC", light: "#832A92"),
            rule("systemd 日志", "systemd 单元日志前缀", .diagnostics, 61,
                 #"(?i)\bsystemd\[\d+\]:"#, dark: "#B482DC", light: "#832A92"),
            rule("PID", "进程号", .diagnostics, 62,
                 #"\b(?:pid|PID)[:=\s]+\d+\b"#, dark: "#6E7484", light: "#5C6573"),
            rule("文件路径与行号", "path:line", .diagnostics, 63,
                 #"[\w./-]+\.\w+:\d+"#, dark: "#82DCE6", light: "#0B6974"),
        ]
    }

    // MARK: D. 极简（默认关闭）

    static func minimalRules() -> [HighlightRule] {
        [
            rule("FATAL", "极简方案：致命错误", .minimal, 200,
                 #"\bFATAL\b"#, dark: "#FFFFFF", light: "#FFFFFF",
                 darkBg: "#B4252B", lightBg: "#9B0010", bold: true, enabled: false),
            rule("CRITICAL", "极简方案：严重错误", .minimal, 201,
                 #"\bCRITICAL\b"#, dark: "#FFFFFF", light: "#FFFFFF",
                 darkBg: "#B4252B", lightBg: "#9B0010", bold: true, enabled: false),
            rule("ERROR", "极简方案：错误", .minimal, 202,
                 #"\bERROR\b"#, dark: "#F07878", light: "#B4252B", bold: true, enabled: false),
        ]
    }

    // MARK: 构造辅助

    private static func rule(
        _ name: String,
        _ description: String,
        _ category: HighlightRuleCategory,
        _ priority: Int,
        _ pattern: String,
        dark: String?,
        light: String?,
        darkBg: String? = nil,
        lightBg: String? = nil,
        bold: Bool = false,
        italic: Bool = false,
        underline: Bool = false,
        enabled: Bool = true
    ) -> HighlightRule {
        HighlightRule(
            name: name,
            descriptionText: description,
            category: category,
            pattern: pattern,
            matchType: .regex,
            caseSensitive: false,
            wholeWord: false,
            isEnabled: enabled,
            priority: priority,
            darkStyle: HighlightStyle(foreground: dark, background: darkBg,
                                      bold: bold, italic: italic, underline: underline),
            lightStyle: HighlightStyle(foreground: light, background: lightBg,
                                       bold: bold, italic: italic, underline: underline),
            isBuiltIn: true
        )
    }
}

// MARK: - 规则方案（预设组合，保留旧版数据结构）

struct HighlightPreset: Identifiable, Codable, Hashable, Sendable {
    var id: UUID
    var name: String
    var rules: [HighlightRule]

    init(id: UUID = UUID(), name: String, rules: [HighlightRule]) {
        self.id = id
        self.name = name
        self.rules = rules
    }
}

// MARK: - 颜色辅助

extension TerminalTheme.RGB {
    /// 解析 "#RRGGBB" / "RRGGBB"（非法返回 nil）
    init?(hex: String) {
        var text = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        self.init(UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF))
    }
}
