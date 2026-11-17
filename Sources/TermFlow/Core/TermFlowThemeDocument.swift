import Foundation

// MARK: - .termflowtheme 分享文件（Phase 13）
//
// 纯数据 JSON，带版本号，只包含：
// - 颜色主题（TerminalTheme?）
// - 高亮规则（[HighlightRule]?）
// - 预览元数据（可选）
//
// 安全边界：文件不解码为可执行对象、不包含脚本/命令/插件；导入只写入
// 自定义主题与规则集合，不改变其他设置，也不触发任何网络或命令执行。

struct TermFlowThemeDocument: Codable, Identifiable {
    /// 当前实现的文件格式版本
    static let currentFormatVersion = 1

    var id: String { "\(name)#\(formatVersion)#\(appVersion)" }
    static let fileExtension = "termflowtheme"

    struct PreviewMetadata: Codable, Hashable {
        var backgroundHex: String?
        var foregroundHex: String?
        var ansiHexes: [String]
        var ruleCount: Int

        init(theme: TerminalTheme?, ruleCount: Int) {
            backgroundHex = theme?.background.hex
            foregroundHex = theme?.foreground.hex
            ansiHexes = theme?.ansi.map(\.hex) ?? []
            self.ruleCount = ruleCount
        }
    }

    var formatVersion: Int
    var appVersion: String
    var name: String
    var descriptionText: String
    var author: String
    var license: String
    var source: String
    var theme: TerminalTheme?
    var highlightRules: [HighlightRule]?
    var previewMetadata: PreviewMetadata?

    enum CodingKeys: String, CodingKey {
        case formatVersion, appVersion, name, description, author, license, source
        case theme, highlightRules, previewMetadata
    }

    init(formatVersion: Int = TermFlowThemeDocument.currentFormatVersion,
         appVersion: String = TermFlowThemeDocument.currentAppVersion,
         name: String,
         descriptionText: String,
         author: String,
         license: String,
         source: String,
         theme: TerminalTheme?,
         highlightRules: [HighlightRule]?,
         previewMetadata: PreviewMetadata? = nil) {
        self.formatVersion = formatVersion
        self.appVersion = appVersion
        self.name = name
        self.descriptionText = descriptionText
        self.author = author
        self.license = license
        self.source = source
        self.theme = theme
        self.highlightRules = highlightRules
        self.previewMetadata = previewMetadata
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.decodeIfPresent(Int.self, forKey: .formatVersion) ?? 0
        appVersion = try c.decodeIfPresent(String.self, forKey: .appVersion) ?? ""
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        descriptionText = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        author = try c.decodeIfPresent(String.self, forKey: .author) ?? ""
        license = try c.decodeIfPresent(String.self, forKey: .license) ?? ""
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? ""
        theme = try c.decodeIfPresent(TerminalTheme.self, forKey: .theme)
        highlightRules = try c.decodeIfPresent([HighlightRule].self, forKey: .highlightRules)
        previewMetadata = try c.decodeIfPresent(PreviewMetadata.self, forKey: .previewMetadata)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(formatVersion, forKey: .formatVersion)
        try c.encode(appVersion, forKey: .appVersion)
        try c.encode(name, forKey: .name)
        try c.encode(descriptionText, forKey: .description)
        try c.encode(author, forKey: .author)
        try c.encode(license, forKey: .license)
        try c.encode(source, forKey: .source)
        try c.encodeIfPresent(theme, forKey: .theme)
        try c.encodeIfPresent(highlightRules, forKey: .highlightRules)
        try c.encodeIfPresent(previewMetadata, forKey: .previewMetadata)
    }

    // MARK: 导出

    enum ExportKind: String, CaseIterable, Identifiable {
        case theme
        case rules
        case profile

        var id: String { rawValue }

        var title: String {
            switch self {
            case .theme: return "仅颜色主题"
            case .rules: return "仅高亮规则"
            case .profile: return "完整方案（主题 + 规则）"
            }
        }
    }

    static var currentAppVersion: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "0"
        return "\(version) (\(build))"
    }

    /// 生成导出文档；规则导出时只包含启用规则（停用规则不进入分享文件）
    static func make(kind: ExportKind,
                     name: String,
                     theme: TerminalTheme,
                     rules: [HighlightRule]) -> TermFlowThemeDocument {
        let exportedTheme: TerminalTheme? = kind == .rules ? nil : {
            var value = theme
            value.isBuiltIn = false
            value.source = "export"
            value.updatedAt = Date()
            return value
        }()
        let exportedRules: [HighlightRule]? = kind == .theme
            ? nil
            : rules.map { rule in
                var copy = rule
                copy.isBuiltIn = false
                return copy
            }
        let docName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return TermFlowThemeDocument(
            name: docName.isEmpty ? theme.name : docName,
            descriptionText: theme.themeDescription,
            author: theme.author,
            license: theme.license,
            source: theme.source,
            theme: exportedTheme,
            highlightRules: exportedRules,
            previewMetadata: PreviewMetadata(theme: theme, ruleCount: exportedRules?.count ?? 0)
        )
    }

    func encodedData() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    static func decode(from data: Data) throws -> TermFlowThemeDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(TermFlowThemeDocument.self, from: data)
        } catch {
            throw ThemeDocumentError.invalidJSON(error.localizedDescription)
        }
    }

    // MARK: 导入校验

    /// 校验格式版本与内容合法性；失败时抛出可直接展示给用户的错误。
    func validate() throws {
        guard formatVersion > 0 else {
            throw ThemeDocumentError.invalidFormatVersion(0)
        }
        guard formatVersion <= Self.currentFormatVersion else {
            throw ThemeDocumentError.unsupportedFormatVersion(formatVersion)
        }
        guard theme != nil || highlightRules != nil else {
            throw ThemeDocumentError.emptyPayload
        }
        if let theme {
            guard theme.ansi.count == 16 else {
                throw ThemeDocumentError.invalidTheme("ANSI 调色板必须包含 16 色")
            }
            guard !theme.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw ThemeDocumentError.invalidTheme("主题名称不能为空")
            }
        }
        if let rules = highlightRules {
            guard rules.count <= 500 else {
                throw ThemeDocumentError.invalidRules("规则数量超过 500 条上限")
            }
            for rule in rules {
                if rule.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw ThemeDocumentError.invalidRules("规则名称不能为空")
                }
                if let message = rule.validationMessage {
                    throw ThemeDocumentError.invalidRules("「\(rule.name)」\(message)")
                }
            }
        }
    }
}

// MARK: - 错误

enum ThemeDocumentError: LocalizedError {
    case invalidFormatVersion(Int)
    case unsupportedFormatVersion(Int)
    case emptyPayload
    case invalidTheme(String)
    case invalidRules(String)
    case invalidJSON(String)

    var errorDescription: String? {
        switch self {
        case .invalidFormatVersion:
            return "文件缺少有效的格式版本，可能不是 TermFlow 主题文件"
        case .unsupportedFormatVersion(let version):
            return "此文件使用格式版本 \(version)，当前 TermFlow 仅支持版本 \(TermFlowThemeDocument.currentFormatVersion)"
        case .emptyPayload:
            return "文件既不包含颜色主题，也不包含高亮规则"
        case .invalidTheme(let message):
            return "主题内容无效：\(message)"
        case .invalidRules(let message):
            return "高亮规则无效：\(message)"
        case .invalidJSON(let detail):
            return "无法解析主题文件：\(detail)"
        }
    }
}

// MARK: - 文件读写

enum ThemeDocumentFile {
    /// 建议文件名（去重后附加 .termflowtheme）
    static func suggestedFileName(for document: TermFlowThemeDocument) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|")
        let clean = document.name.components(separatedBy: bad).joined()
        let base = clean.trimmingCharacters(in: .whitespacesAndNewlines)
        return (base.isEmpty ? "TermFlow Theme" : base) + "." + TermFlowThemeDocument.fileExtension
    }

    static func write(_ document: TermFlowThemeDocument, to url: URL) throws {
        let data = try document.encodedData()
        try data.write(to: url, options: .atomic)
    }

    static func load(from url: URL) throws -> TermFlowThemeDocument {
        let data = try Data(contentsOf: url)
        let document = try TermFlowThemeDocument.decode(from: data)
        try document.validate()
        return document
    }
}
