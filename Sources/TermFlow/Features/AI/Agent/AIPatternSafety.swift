import Foundation

// MARK: - 用户自定义正则的安全约束（Phase 9 最终补测）
//
// 用户可以在「命令规则」和「安全策略」里写正则。正则本身在 NSRegularExpression 下
// 没有超时机制，灾难性回溯（例如 (a+)+$ 匹配一长串 a）会让执行链在主线程上长时间卡住。
// 这里做两层约束：
// 1. 保存时拒绝明显的嵌套量词模式与超长模式；
// 2. 匹配时截断输入长度，限制回溯可消耗的字符规模。
//
// 局限（如实）：这是启发式防护，不等于正则引擎级超时；无法识别所有构造，
// 仍是「降低风险」而非「彻底消除」。执行链的最终安全边界仍是用户拒绝规则与权限模式。

enum AIPatternSafety {

    /// 单个正则模式的最大长度
    static let maxPatternLength = 256
    /// 参与正则匹配的文本最大长度（超出部分不参与匹配）
    static let maxMatchInputLength = 8_192

    /// 明显危险：括号分组内部已有量词，分组外再叠加量词（(a+)+ / (.*)* / (a{1,})*）。
    private static let nestedQuantifier = try? NSRegularExpression(
        pattern: #"\([^()]*(?:[+*]|\{\d+,\})[^()]*\)\s*(?:[+*]|\{\d+,\})"#
    )

    /// 模式是否可安全使用（可编译 + 长度受限 + 无嵌套量词）。
    static func isSafe(_ pattern: String) -> Bool {
        guard !pattern.isEmpty, pattern.count <= maxPatternLength else { return false }
        guard (try? NSRegularExpression(pattern: pattern)) != nil else { return false }
        let range = NSRange(pattern.startIndex..<pattern.endIndex, in: pattern)
        if nestedQuantifier?.firstMatch(in: pattern, options: [], range: range) != nil {
            return false
        }
        return true
    }

    /// 截断到匹配上限；返回文本可能与原文不同，仅用于匹配，不用于执行。
    static func truncatedForMatching(_ text: String) -> String {
        guard text.utf8.count > maxMatchInputLength else { return text }
        let end = text.index(text.startIndex,
                             offsetBy: maxMatchInputLength,
                             limitedBy: text.endIndex) ?? text.endIndex
        return String(text[text.startIndex..<end])
    }
}
