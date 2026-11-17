import Foundation

// MARK: - 命令行上下文解析（P1 建立；P5+ 补强引号感知）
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
//   - 光标落在空白上 → leadingToken == ""（引擎对空 token 不出候选；
//     "输入至少 1 个有效字符后显示"的策略在控制器层）
//
// 引号感知（任务书承诺：远程路径补全需要引号上下文）：
//   - 单/双引号内的空白不切分 token；completedTokens 与 leadingToken 均为剥除引号后的内容
//   - leadingQuoteForm：光标所在 token 的活跃引号形式（未闭合到光标 = 光标在引号内输入）
//   - 填入侧：引号上下文中候选按裸文本填入（用户的引号继续有效）；
//     无引号上下文中含空格候选由填入层按 POSIX 单引号包裹
//   - POSIX 语义近似：单引号内无转义（'it'\''s' 拼接）；双引号内 \x 转义对按字面 x 收集
//   - 交替屏（vim 等）场景由控制器守卫，不会走到这里

/// 光标所在 token 的引号形式
enum TokenQuoteForm: String, Hashable, Sendable {
    case none      // 无引号（普通 shell 词）
    case single    // 未闭合的单引号内
    case double    // 未闭合的双引号内
}

/// 一次输入上下文的解析结果
struct CommandContext: Hashable, Sendable {
    /// 完整命令行
    let fullLine: String
    /// 光标 UTF-16 偏移（已钳制到 [0, length]）
    let cursorOffset: Int
    /// 光标前正在输入的 token 前缀（剥除引号与转义后的内容）
    let leadingToken: String
    /// 光标前已完成 token（剥除引号；含首命令，按顺序）
    let completedTokens: [String]
    /// 光标所在 token 的引号形式
    let leadingQuoteForm: TokenQuoteForm

    /// 光标是否处于命令名位置
    var isAtCommandPosition: Bool { completedTokens.isEmpty }
}

enum CommandContextParser {

    static func parse(line: String, cursorOffset: Int) -> CommandContext {
        let units = Array(line.utf16)
        let clamped = min(max(cursorOffset, 0), units.count)

        var completed: [String] = []
        var leading = ""
        var leadingQuote: TokenQuoteForm = .none

        var index = 0
        while index < clamped {
            // 跳过引号外的空白
            guard !isWhitespace(units[index]) else {
                index += 1
                continue
            }

            // token 扫描：引号感知（引号内空白不切分）；内容以 UTF-16 收集，统一解码
            var content: [UInt16] = []
            var activeQuote: TokenQuoteForm? = nil

            while index < clamped {
                let unit = units[index]
                if let quote = activeQuote {
                    switch quote {
                    case .single:
                        if unit == 0x27 {                 // ' 闭合
                            activeQuote = nil
                        } else {
                            content.append(unit)          // 单引号内一切字面（含空白）
                        }
                    case .double:
                        if unit == 0x22 {                 // " 闭合
                            activeQuote = nil
                        } else if unit == 0x5C, index + 1 < clamped {
                            // POSIX 近似：双引号内 \x 按字面 x 收集
                            index += 1
                            content.append(units[index])
                        } else {
                            content.append(unit)
                        }
                    case .none:
                        break
                    }
                } else {
                    if isWhitespace(unit) {
                        break                              // token 边界（引号外空白）
                    }
                    switch unit {
                    case 0x27: activeQuote = .single       // ' 开始
                    case 0x22: activeQuote = .double       // " 开始
                    case 0x5C where index + 1 < clamped:
                        // POSIX 近似：引号外 \.x 按字面 x 收集（如 'it'\''s 的转义引号）
                        index += 1
                        content.append(units[index])
                    default: content.append(unit)
                    }
                }
                index += 1
            }

            let text = String(decoding: content, as: UTF16.self)
            // token 延伸至光标（含未闭合引号）→ 正在输入；否则已完成（index 停在空白上）
            if index < clamped {
                completed.append(text)
            } else {
                leading = text
                // 引号未闭合到光标 = 光标处于引号内输入
                if let quote = activeQuote {
                    leadingQuote = (quote == .single) ? .single : .double
                }
            }
        }

        return CommandContext(fullLine: line,
                              cursorOffset: clamped,
                              leadingToken: leading,
                              completedTokens: completed,
                              leadingQuoteForm: leadingQuote)
    }

    private static func isWhitespace(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x09
    }
}
