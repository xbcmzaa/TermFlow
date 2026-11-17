import Foundation

// MARK: - AI 消息展示模型（Phase 12-A）
//
// 只负责「怎么展示」，不改变消息原文：解析只识别常见 Markdown 结构，
// 无法识别的行按原文保留为段落，绝不截断内容。
// 折叠只影响视图层，原始文本、代码块与工具输出始终完整保留。

/// 单条消息中的一个展示块
enum AIMessageBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case bulletList([String])
    case orderedList([String])
    case code(language: String, code: String)
    case quote(String)
    case table(headers: [String], rows: [[String]])
    case divider
}

/// 代码块（含语言标记与原文；复制时只复制 code，不带 ``` 装饰）
struct AIMessageCodeBlock: Equatable, Sendable, Identifiable {
    let id: Int
    let language: String
    let code: String

    /// 是否为可直接执行的命令块（用于「复制命令」入口）
    var isCommand: Bool {
        Self.commandLanguages.contains(language.lowercased())
    }

    private static let commandLanguages: Set<String> = [
        "sh", "bash", "zsh", "shell", "console", "shell-session", "terminal", "cmd", "powershell"
    ]
}

/// 以标题切分的章节；`heading` 为 nil 表示首个标题之前的内容
struct AIMessageSection: Equatable, Sendable, Identifiable {
    let id: Int
    let heading: String?
    let blocks: [AIMessageBlock]
    /// 核心章节（结论 / 异常 / 风险 / 验证）默认展开，次要章节默认折叠
    let isCore: Bool

    var plainText: String {
        blocks.map(\.plainText).joined(separator: "\n")
    }
}

/// 解析结果：章节 + 代码块索引
struct AIMessageDocument: Equatable, Sendable {
    let sections: [AIMessageSection]
    let codeBlocks: [AIMessageCodeBlock]

    var isEmpty: Bool { sections.isEmpty }
    var headings: [String] { sections.compactMap(\.heading) }
    var isStructured: Bool { sections.contains { $0.heading != nil } }
    var commandBlocks: [AIMessageCodeBlock] { codeBlocks.filter(\.isCommand) }
}

extension AIMessageBlock {
    /// 纯文本形态（用于「复制诊断数据」等，保留原始换行）
    var plainText: String {
        switch self {
        case .heading(_, let text):
            return text
        case .paragraph(let text), .quote(let text):
            return text
        case .bulletList(let items):
            return items.map { "• \($0)" }.joined(separator: "\n")
        case .orderedList(let items):
            return items.enumerated()
                .map { "\($0.offset + 1). \($0.element)" }
                .joined(separator: "\n")
        case .code(_, let code):
            return code
        case .table(let headers, let rows):
            return ([headers] + rows).map { $0.joined(separator: " | ") }.joined(separator: "\n")
        case .divider:
            return ""
        }
    }
}

enum AIMessageMarkup {

    /// 默认展开的核心章节关键词：结论与异常优先展示，分析过程可折叠
    private static let coreKeywords = [
        "结论", "摘要", "总览", "总体状态", "概况", "关键指标", "异常",
        "风险", "建议", "验证结果", "执行结果", "执行总结", "结果"
    ]

    static func parse(_ content: String) -> AIMessageDocument {
        var sections: [AIMessageSection] = []
        var currentHeading: String?
        var currentBlocks: [AIMessageBlock] = []
        var codeBlocks: [AIMessageCodeBlock] = []

        func flush() {
            guard currentHeading != nil || !currentBlocks.isEmpty else { return }
            let heading = currentHeading
            sections.append(AIMessageSection(id: sections.count,
                                             heading: heading,
                                             blocks: currentBlocks,
                                             isCore: isCore(heading: heading, blocks: currentBlocks)))
            currentBlocks = []
        }

        let lines = content.components(separatedBy: "\n")
        var index = 0

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // 代码块（未闭合时按已有内容展示，不改写原文）
            if trimmed.hasPrefix("```") {
                let language = String(trimmed.dropFirst(3))
                    .trimmingCharacters(in: .whitespaces)
                    .lowercased()
                var body: [String] = []
                index += 1
                while index < lines.count {
                    let candidate = lines[index]
                    if candidate.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                        index += 1
                        break
                    }
                    body.append(candidate)
                    index += 1
                }
                let code = body.joined(separator: "\n")
                codeBlocks.append(AIMessageCodeBlock(id: codeBlocks.count,
                                                     language: language,
                                                     code: code))
                currentBlocks.append(.code(language: language, code: code))
                continue
            }

            // 标题
            if let heading = headingText(from: trimmed) {
                flush()
                currentHeading = heading.text
                currentBlocks.append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }

            // 分隔线
            if isDivider(trimmed) {
                currentBlocks.append(.divider)
                index += 1
                continue
            }

            // 表格：当前行含分隔符且下一行是 |---| 形态
            if trimmed.contains("|"), index + 1 < lines.count,
               isTableSeparator(lines[index + 1]) {
                let headers = splitRow(trimmed)
                var rows: [[String]] = []
                index += 2
                while index < lines.count {
                    let rowLine = lines[index].trimmingCharacters(in: .whitespaces)
                    guard rowLine.contains("|"), !rowLine.isEmpty else { break }
                    rows.append(splitRow(rowLine))
                    index += 1
                }
                currentBlocks.append(.table(headers: headers, rows: rows))
                continue
            }

            // 无序列表
            if let item = bulletItem(from: line) {
                var items = [item]
                index += 1
                while index < lines.count, let next = bulletItem(from: lines[index]) {
                    items.append(next)
                    index += 1
                }
                currentBlocks.append(.bulletList(items))
                continue
            }

            // 有序列表
            if let item = orderedItem(from: line) {
                var items = [item]
                index += 1
                while index < lines.count, let next = orderedItem(from: lines[index]) {
                    items.append(next)
                    index += 1
                }
                currentBlocks.append(.orderedList(items))
                continue
            }

            // 引用
            if trimmed.hasPrefix(">") {
                var quoted: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix(">") else { break }
                    quoted.append(String(candidate.dropFirst())
                        .trimmingCharacters(in: .whitespaces))
                    index += 1
                }
                currentBlocks.append(.quote(quoted.joined(separator: "\n")))
                continue
            }

            // 空行：不产生内容，但结束当前段落
            if trimmed.isEmpty {
                index += 1
                continue
            }

            // 普通段落：连续的普通行合并为一段，保留原始换行
            var paragraph: [String] = [line]
            index += 1
            while index < lines.count {
                let candidate = lines[index]
                let candidateTrimmed = candidate.trimmingCharacters(in: .whitespaces)
                if candidateTrimmed.isEmpty
                    || candidateTrimmed.hasPrefix("```")
                    || headingText(from: candidateTrimmed) != nil
                    || isDivider(candidateTrimmed)
                    || bulletItem(from: candidate) != nil
                    || orderedItem(from: candidate) != nil
                    || candidateTrimmed.hasPrefix(">")
                    || (candidateTrimmed.contains("|")
                        && index + 1 < lines.count
                        && isTableSeparator(lines[index + 1])) {
                    break
                }
                paragraph.append(candidate)
                index += 1
            }
            currentBlocks.append(.paragraph(paragraph.joined(separator: "\n")))
        }

        flush()
        return AIMessageDocument(sections: sections, codeBlocks: codeBlocks)
    }

    /// 次要章节关键词：这些章节属于分析过程 / 证据，内容较长时默认折叠
    private static let secondaryKeywords = [
        "原因分析", "详细", "证据", "日志", "原始", "附录", "排查过程", "后续检查", "补充"
    ]

    /// 章节是否默认展开：
    /// - 核心章节（结论 / 指标 / 异常 / 风险 / 建议 / 验证）始终展开；
    /// - 次要章节仅在内容较长时折叠；
    /// - 其余章节只有超长（> 900 字）才折叠，避免把主要分析藏起来。
    static func isCore(heading: String?, blocks: [AIMessageBlock]) -> Bool {
        guard let heading else { return true }
        let normalized = heading.replacingOccurrences(of: "#", with: "")
        if coreKeywords.contains(where: { normalized.contains($0) }) { return true }
        let length = blocks.map(\.plainText).joined().count
        if secondaryKeywords.contains(where: { normalized.contains($0) }) {
            return length <= 200
        }
        return length <= 900
    }

    // MARK: 内部

    private static func headingText(from trimmed: String) -> (level: Int, text: String)? {
        let hashes = trimmed.prefix { $0 == "#" }
        guard !hashes.isEmpty, hashes.count <= 6 else { return nil }
        let rest = trimmed.dropFirst(hashes.count)
        guard rest.hasPrefix(" ") else { return nil }
        let text = rest.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return nil }
        return (hashes.count, text)
    }

    private static func isDivider(_ trimmed: String) -> Bool {
        guard trimmed.count >= 3 else { return false }
        let allowed: Set<Character> = ["-", "*", "_"]
        return trimmed.allSatisfy { allowed.contains($0) }
    }

    private static func bulletItem(from line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        for marker in ["- ", "* ", "+ ", "• "] where trimmed.hasPrefix(marker) {
            let text = String(trimmed.dropFirst(marker.count))
                .trimmingCharacters(in: .whitespaces)
            return text.isEmpty ? nil : text
        }
        return nil
    }

    private static func orderedItem(from line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        var digits = ""
        var rest = Substring(trimmed)
        while let first = rest.first, first.isNumber {
            digits.append(first)
            rest = rest.dropFirst()
        }
        guard !digits.isEmpty,
              let marker = rest.first, marker == "." || marker == ")",
              rest.dropFirst().hasPrefix(" ") else { return nil }
        let text = String(rest.dropFirst()).trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    private static func isTableSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-"), trimmed.contains("|") else { return false }
        let allowed: Set<Character> = ["|", "-", ":", " "]
        return trimmed.allSatisfy { allowed.contains($0) }
    }

    private static func splitRow(_ line: String) -> [String] {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }
        if text.hasSuffix("|") { text.removeLast() }
        return text.components(separatedBy: "|")
            .map { $0.trimmingCharacters(in: .whitespaces) }
    }
}
