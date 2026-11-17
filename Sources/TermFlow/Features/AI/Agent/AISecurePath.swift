import Foundation

// MARK: - 远端路径安全规范化（Phase 9 补测）
//
// 本地只做词法规范化（重复分隔符、"."、".."）；符号链接无法在本地可靠解析，
// 由 AIExecutionGateway 在执行前通过同一目标连接执行只读的 readlink -f/realpath -m。
// 远端解析失败、输出异常或路径为相对/越界时标记为「不确定」：
// - 路径拒绝/审批规则保守命中；
// - 路径允许规则不命中。
// 已知限制：解析与实际写文件之间仍存在符号链接竞态，本模块不声称消除该竞态。

enum AISecurePath {

    struct Normalized: Equatable, Sendable {
        let raw: String
        /// 词法规范化后的路径（绝对路径带前导 "/"）
        let canonical: String
        let isAbsolute: Bool
        /// 仅表示词法可确定（不含 ".." 越界、非空、无控制字符），不代表符号链接安全
        let isLexicallyCertain: Bool
    }

    static func normalize(_ raw: String) -> Normalized {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("\n"),
              !trimmed.contains("\r"),
              !trimmed.contains("\u{0}") else {
            return Normalized(raw: raw, canonical: trimmed, isAbsolute: false, isLexicallyCertain: false)
        }
        let isAbsolute = trimmed.hasPrefix("/")
        var stack: [String] = []
        var escaped = false
        for component in trimmed.split(separator: "/", omittingEmptySubsequences: true) {
            switch component {
            case ".":
                continue
            case "..":
                if stack.isEmpty {
                    escaped = true
                } else {
                    stack.removeLast()
                }
            default:
                stack.append(String(component))
            }
        }
        let joined = stack.joined(separator: "/")
        let canonical: String
        if isAbsolute {
            canonical = "/" + joined
        } else {
            canonical = joined
        }
        return Normalized(raw: raw,
                          canonical: canonical,
                          isAbsolute: isAbsolute,
                          isLexicallyCertain: !escaped && !joined.isEmpty)
    }

    /// 远端只读解析命令：优先 readlink -f，退化到 realpath -m。
    static func resolutionCommand(for path: String) -> String {
        let quoted = shellQuote(path)
        return "readlink -f -- \(quoted) 2>/dev/null || realpath -m -- \(quoted) 2>/dev/null || true"
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 解析 readlink/realpath 输出：只接受单行绝对路径。
    static func parseResolvedOutput(_ output: String) -> String? {
        let lines = output
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count == 1, let line = lines.first, line.hasPrefix("/"),
              !line.contains("\u{0}") else { return nil }
        return line
    }
}
