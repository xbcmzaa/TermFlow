import Foundation

// MARK: - 命令行上下文解析（P1 最小实现）
//
// 输入来源（Phase 0 审计结论）：
//   - shell integration 模式：OSC 133 input 标记重建的命令行 + terminal buffer 光标列
//   - 降级模式：光标行启发式切分 + buffer 光标列
// 解析器本身只面对「纯文本 + UTF-16 光标偏移」，与来源解耦，可单测。
//
// 语义：
//   - leadingToken：光标前正在输入的那个 token（取光标前缀；光标在 token 中间时
//     只取光标之前的部分——补全引擎需要的正是"待补全前缀"）
//   - completedTokens：光标之前已经完整结束的 token（含首命令）
//   - 光标落在空白上 → leadingToken == ""（P1 引擎对空 token 不出候选；
//     "输入至少 1 个有效字符后显示"的策略在 Phase 2 控制器层）
//
// P1 范围：空白（空格/Tab）分割。引号/转义的 token 边界增强留给 P2
// （远程路径补全需要引号感知，届时在同一结构上扩展 tokenRanges 输出）。

/// 一次输入上下文的解析结果
struct CommandContext: Hashable, Sendable {
    /// 完整命令行
    let fullLine: String
    /// 光标 UTF-16 偏移（已钳制到 [0, length]）
    let cursorOffset: Int
    /// 光标前正在输入的 token 前缀
    let leadingToken: String
    /// 光标前已完成的 token（含首命令，按顺序）
    let completedTokens: [String]

    /// 光标是否处于命令名位置（P1 仅此位置给命令候选）
    var isAtCommandPosition: Bool { completedTokens.isEmpty }
}

enum CommandContextParser {

    static func parse(line: String, cursorOffset: Int) -> CommandContext {
        let units = Array(line.utf16)
        let clamped = min(max(cursorOffset, 0), units.count)

        var completed: [String] = []
        var leading = ""
        var index = 0

        while index < clamped {
            // 跳过空白
            guard !isWhitespace(units[index]) else {
                index += 1
                continue
            }
            // token 起点：收集到光标为止
            var end = index
            while end < clamped, !isWhitespace(units[end]) { end += 1 }
            let text = String(decoding: units[index..<end], as: UTF16.self)
            if end < clamped {
                completed.append(text)          // token 在光标前完整结束
            } else {
                leading = text                  // token 一直延伸到光标 → 正在输入
            }
            index = end
        }

        return CommandContext(fullLine: line,
                              cursorOffset: clamped,
                              leadingToken: leading,
                              completedTokens: completed)
    }

    private static func isWhitespace(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x09
    }
}
