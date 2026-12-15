import Foundation

// MARK: - 轻量语法高亮（TF-SFTP-REDESIGN-01 Phase 4）
//
// 只做「关键字 / 字符串 / 注释 / 数字」四类着色，单次线性扫描，
// 不引入任何第三方解析器，也不尝试做 AST 级高亮：
//  - 目标是把远程预览从「一坨纯文本」变成可读的代码；
//  - 扫描过程中一旦进入注释/字符串就整段吞掉，不会把里面的关键字误着色；
//  - 未闭合的字符串在行尾结束，未闭合的块注释在文件末尾结束（不抛错、不吞掉后续内容）。
//
// 纯函数、无 UI 依赖，可被测试直接覆盖。

/// 高亮类别（渲染层按类别取色，不在这里绑定颜色）
enum CodeHighlightKind: String, Equatable, Sendable {
    case keyword
    case string
    case comment
    case number
}

/// 一段高亮区间（相对于输入文本）
struct CodeHighlightToken: Equatable, Sendable {
    let range: Range<String.Index>
    let kind: CodeHighlightKind
}

/// 语言特化：注释标记、字符串边界、关键字集合
struct CodeHighlightProfile: Equatable, Sendable {
    var lineCommentPrefixes: [String]
    var blockComment: (start: String, end: String)?
    var stringDelimiters: [Character]
    /// 支持反引号跨行的语言（模板字符串）
    var allowsMultilineStrings: Bool
    var keywords: Set<String>

    static func == (lhs: CodeHighlightProfile, rhs: CodeHighlightProfile) -> Bool {
        lhs.lineCommentPrefixes == rhs.lineCommentPrefixes
            && lhs.blockComment?.start == rhs.blockComment?.start
            && lhs.blockComment?.end == rhs.blockComment?.end
            && lhs.stringDelimiters == rhs.stringDelimiters
            && lhs.allowsMultilineStrings == rhs.allowsMultilineStrings
            && lhs.keywords == rhs.keywords
    }
}

enum CodeHighlighter {

    /// 超过这个长度的文本不做高亮（10 万字符以上的预览仍按纯文本渲染，避免主线程卡顿）
    static let maxHighlightLength = 120_000

    /// 入口：按语言取配置，返回需要着色的区间（按起点升序、互不重叠）。
    /// 识别不出语言（纯文本 / 无扩展名）时不做任何高亮。
    static func tokens(in text: String, language: FileLanguage?) -> [CodeHighlightToken] {
        guard let language else { return [] }
        guard !text.isEmpty, text.count <= maxHighlightLength else { return [] }
        let profile = profile(for: language)
        return scan(text: text, profile: profile)
    }

    // MARK: 扫描

    private static func scan(text: String, profile: CodeHighlightProfile) -> [CodeHighlightToken] {
        var tokens: [CodeHighlightToken] = []
        var index = text.startIndex

        while index < text.endIndex {
            let character = text[index]

            // 1) 行注释：从标记到行尾
            if let prefix = profile.lineCommentPrefixes.first(where: { text[index...].hasPrefix($0) }) {
                let start = index
                var end = index
                while end < text.endIndex, text[end] != "\n" { end = text.index(after: end) }
                appendToken(&tokens, start..<end, .comment)
                _ = prefix
                index = end
                continue
            }

            // 2) 块注释：可能跨行
            if let block = profile.blockComment, text[index...].hasPrefix(block.start) {
                let start = index
                var cursor = text.index(index, offsetBy: block.start.count)
                var end = text.endIndex
                while cursor < text.endIndex {
                    if text[cursor...].hasPrefix(block.end) {
                        end = text.index(cursor, offsetBy: block.end.count)
                        break
                    }
                    cursor = text.index(after: cursor)
                }
                appendToken(&tokens, start..<end, .comment)
                index = end
                continue
            }

            // 3) 字符串：同种引号成对；未闭合到行尾（允许跨行的语言到文件尾）
            if profile.stringDelimiters.contains(character) {
                let start = index
                let quote = character
                var cursor = text.index(after: index)
                var end = text.endIndex
                var closed = false
                while cursor < text.endIndex {
                    let current = text[cursor]
                    if current == "\\" {
                        cursor = text.index(after: cursor)
                        if cursor < text.endIndex { cursor = text.index(after: cursor) }
                        continue
                    }
                    if current == quote {
                        end = text.index(after: cursor)
                        closed = true
                        break
                    }
                    if current == "\n", !profile.allowsMultilineStrings {
                        end = cursor
                        break
                    }
                    cursor = text.index(after: cursor)
                }
                if !closed {
                    // 未闭合字符串：只着色到行尾，绝不吞掉后续内容
                    end = minIndex(end, lineEnd(in: text, from: start))
                }
                appendToken(&tokens, start..<end, .string)
                index = end
                continue
            }

            // 4) 数字字面量（含小数与下划线分隔）
            if character.isNumber {
                let start = index
                var cursor = text.index(after: index)
                while cursor < text.endIndex, isNumberBody(text[cursor]) {
                    cursor = text.index(after: cursor)
                }
                appendToken(&tokens, start..<cursor, .number)
                index = cursor
                continue
            }

            // 5) 标识符 → 关键字
            if isIdentifierStart(character) {
                let start = index
                var cursor = text.index(after: index)
                while cursor < text.endIndex, isIdentifierBody(text[cursor]) {
                    cursor = text.index(after: cursor)
                }
                if profile.keywords.contains(String(text[start..<cursor])) {
                    appendToken(&tokens, start..<cursor, .keyword)
                }
                index = cursor
                continue
            }

            index = text.index(after: index)
        }
        return tokens
    }

    private static func appendToken(_ tokens: inout [CodeHighlightToken],
                                    _ range: Range<String.Index>,
                                    _ kind: CodeHighlightKind) {
        guard range.lowerBound < range.upperBound else { return }
        tokens.append(CodeHighlightToken(range: range, kind: kind))
    }

    private static func lineEnd(in text: String, from start: String.Index) -> String.Index {
        var cursor = start
        while cursor < text.endIndex, text[cursor] != "\n" {
            cursor = text.index(after: cursor)
        }
        return cursor
    }

    private static func minIndex(_ a: String.Index, _ b: String.Index) -> String.Index {
        a < b ? a : b
    }

    private static func isIdentifierStart(_ character: Character) -> Bool {
        character == "_" || character.isLetter
    }

    private static func isIdentifierBody(_ character: Character) -> Bool {
        character == "_" || character.isLetter || character.isNumber
    }

    private static func isNumberBody(_ character: Character) -> Bool {
        // 只收数字与进制/小数/指数标记；不能把 a-f 当数字（否则 `0x1f` 之外的标识符会被吞）
        character.isNumber || character == "." || character == "_"
            || character == "x" || character == "X"
            || character == "e" || character == "E"
    }

    // MARK: 语言配置

    static func profile(for language: FileLanguage?) -> CodeHighlightProfile {
        guard let language else {
            return CodeHighlightProfile(lineCommentPrefixes: [],
                                        blockComment: nil,
                                        stringDelimiters: [],
                                        allowsMultilineStrings: false,
                                        keywords: [])
        }
        switch language {
        case .python, .shell, .ruby, .perl, .yaml, .toml, .dockerfile, .makefile:
            return CodeHighlightProfile(
                lineCommentPrefixes: ["#"],
                blockComment: nil,
                stringDelimiters: ["\"", "'"],
                allowsMultilineStrings: language == .python,
                keywords: keywords(for: language)
            )
        case .sql:
            return CodeHighlightProfile(
                lineCommentPrefixes: ["--"],
                blockComment: ("/*", "*/"),
                stringDelimiters: ["'", "\""],
                allowsMultilineStrings: false,
                keywords: keywords(for: language)
            )
        case .lua:
            return CodeHighlightProfile(
                lineCommentPrefixes: ["--"],
                blockComment: nil,
                stringDelimiters: ["\"", "'"],
                allowsMultilineStrings: false,
                keywords: keywords(for: language)
            )
        case .css:
            return CodeHighlightProfile(
                lineCommentPrefixes: [],
                blockComment: ("/*", "*/"),
                stringDelimiters: ["\"", "'"],
                allowsMultilineStrings: false,
                keywords: keywords(for: language)
            )
        case .html, .vue, .svelte:
            return CodeHighlightProfile(
                lineCommentPrefixes: [],
                blockComment: ("<!--", "-->"),
                stringDelimiters: ["\"", "'"],
                allowsMultilineStrings: false,
                keywords: keywords(for: language)
            )
        case .json:
            return CodeHighlightProfile(
                lineCommentPrefixes: [],
                blockComment: nil,
                stringDelimiters: ["\""],
                allowsMultilineStrings: false,
                keywords: ["true", "false", "null"]
            )
        case .javascript, .typescript, .c, .cpp, .csharp, .java, .kotlin, .swift,
             .go, .rust, .php, .dart, .scala:
            return CodeHighlightProfile(
                lineCommentPrefixes: ["//"],
                blockComment: ("/*", "*/"),
                stringDelimiters: ["\"", "'", "`"],
                allowsMultilineStrings: true,
                keywords: keywords(for: language)
            )
        case .elixir:
            return CodeHighlightProfile(
                lineCommentPrefixes: ["#"],
                blockComment: nil,
                stringDelimiters: ["\"", "'"],
                allowsMultilineStrings: true,
                keywords: keywords(for: language)
            )
        }
    }

    /// 关键字表：只收录各语言最常用的一批，不追求完整语法
    static func keywords(for language: FileLanguage) -> Set<String> {
        sharedKeywords.union(specificKeywords[language] ?? [])
    }

    private static let sharedKeywords: Set<String> = [
        "if", "else", "for", "while", "return", "true", "false", "null", "nil",
        "break", "continue", "import", "from", "in", "is", "not", "and", "or",
        "class", "struct", "enum", "func", "function", "var", "let", "const",
    ]

    private static let specificKeywords: [FileLanguage: Set<String>] = [
        .swift: ["guard", "defer", "protocol", "extension", "mutating", "async", "await",
                 "throws", "throw", "try", "switch", "case", "default", "where", "some",
                 "any", "private", "public", "internal", "fileprivate", "open", "static",
                 "final", "lazy", "weak", "unowned", "self", "Self", "init", "deinit",
                 "subscript", "typealias", "associatedtype", "inout", "rethrows"],
        .python: ["def", "elif", "lambda", "pass", "raise", "with", "as", "yield",
                  "global", "nonlocal", "assert", "del", "except", "finally", "None",
                  "True", "False", "self", "async", "await", "match"],
        .javascript: ["const", "let", "var", "async", "await", "export", "default",
                      "new", "this", "typeof", "instanceof", "delete", "void", "yield",
                      "static", "get", "set", "extends", "super", "undefined"],
        .typescript: ["interface", "type", "namespace", "declare", "readonly", "enum",
                      "implements", "as", "never", "unknown", "keyof", "infer",
                      "public", "private", "protected", "abstract", "satisfies"],
        .shell: ["then", "fi", "do", "done", "esac", "case", "function", "local",
                 "export", "source", "echo", "cd", "eval", "exit"],
        .go: ["package", "defer", "go", "chan", "select", "interface", "map", "range",
              "type", "make", "new", "len", "cap", "append", "nil"],
        .rust: ["fn", "impl", "trait", "mod", "pub", "use", "match", "Some", "None",
                "Ok", "Err", "mut", "ref", "move", "where", "unsafe", "dyn", "crate"],
        .sql: ["select", "from", "where", "insert", "into", "values", "update", "set",
               "delete", "create", "table", "index", "join", "left", "right", "inner",
               "outer", "group", "by", "order", "having", "limit", "offset", "as",
               "and", "or", "not", "null", "primary", "key", "foreign", "references"],
        .java: ["public", "private", "protected", "static", "final", "void", "new",
                "extends", "implements", "interface", "package", "throws", "try",
                "catch", "finally", "synchronized", "abstract"],
        .kotlin: ["fun", "val", "when", "object", "companion", "data", "sealed",
                  "override", "suspend", "lateinit", "by", "init"],
        .c: ["include", "define", "ifdef", "ifndef", "endif", "sizeof", "typedef",
             "static", "extern", "unsigned", "signed", "goto"],
        .cpp: ["namespace", "template", "typename", "using", "public", "private",
               "protected", "virtual", "override", "nullptr", "constexpr", "auto"],
        .csharp: ["using", "namespace", "public", "private", "protected", "internal",
                  "sealed", "override", "virtual", "async", "await", "readonly"],
        .ruby: ["def", "end", "module", "require", "attr_accessor", "do", "unless",
                "elsif", "unless", "yield", "self", "nil"],
        .php: ["function", "echo", "namespace", "use", "public", "private", "protected",
               "static", "require", "include", "foreach", "as"],
        .lua: ["local", "function", "end", "then", "elseif", "repeat", "until", "nil"],
        .perl: ["my", "sub", "use", "package", "foreach", "unless", "elsif", "die"],
        .dart: ["final", "const", "async", "await", "mixin", "late", "required"],
        .scala: ["def", "val", "object", "trait", "case", "match", "implicit", "sealed"],
        .elixir: ["defmodule", "defp", "def", "case", "cond", "pipe", "fn", "do", "end"],
        .html: ["html", "head", "body", "div", "span", "script", "style", "meta", "link"],
        .vue: ["template", "script", "style", "setup"],
        .svelte: ["script", "style", "slot"],
        .css: ["important", "media", "import", "keyframes", "url"],
        .yaml: ["true", "false", "null"],
        .toml: ["true", "false"],
        .dockerfile: ["FROM", "RUN", "COPY", "ADD", "ENV", "CMD", "ENTRYPOINT",
                      "WORKDIR", "EXPOSE", "ARG", "VOLUME", "USER"],
        .makefile: ["include", "ifeq", "ifneq", "endif", "define", "endef"],
        .json: [],
    ]
}
