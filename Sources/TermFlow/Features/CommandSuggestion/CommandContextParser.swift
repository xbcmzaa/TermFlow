import Foundation

// MARK: - 命令行上下文解析（P1 建立；P5+ 引号感知；TF-COMPLETION-02 Shell 语法上下文）
//
// 输入来源：光标行启发式切分 + terminal buffer 光标列（不依赖远端 Shell Integration）。
// 解析器本身只面对「纯文本 + UTF-16 光标偏移」，与来源解耦，可单测。
//
// 语义：
//   - leadingToken：光标前正在输入的那个 token（取光标前缀；光标在 token 中间时
//     只取光标之前的部分——补全引擎需要的正是"待补全前缀"）
//   - completedTokens：**当前简单命令**内、光标之前已经完整结束的 token（含首命令）
//   - 光标落在空白上 → leadingToken == ""（引擎对空 token 不出候选；
//     "输入至少 1 个有效字符后显示"的策略在控制器层）
//
// TF-COMPLETION-02 增强：
//   - Shell 运算符切分：`|`、`||`、`&&`、`;`、`&`、`(`、`)`、换行。
//     管道/列表后面的命令不会污染前一个命令的 token 列表。
//   - 包装命令剥离：`sudo`、`env FOO=bar`、`command`、`nohup`、`timeout`、
//     `nice`、`ionice`、`stdbuf`、`exec`、`xargs`、`watch`、`time`。
//     剥离后首 token 即用户真正要补全的目标命令。
//   - shellType / syntaxKind：供原生补全与显示层判断。
//
// 引号感知（任务书承诺：远程路径补全需要引号上下文）：
//   - 单/双引号内的空白与运算符不切分 token；content 为剥除引号后的内容
//   - leadingQuoteForm：光标所在 token 的活跃引号形式（未闭合到光标 = 光标在引号内输入）
//   - 填入侧：引号上下文中候选按裸文本填入（用户的引号继续有效）；
//     无引号上下文中含空格候选由填入层按 POSIX 单引号包裹

/// 光标所在 token 的引号形式
enum TokenQuoteForm: String, Hashable, Sendable {
    case none      // 无引号（普通 shell 词）
    case single    // 未闭合的单引号内
    case double    // 未闭合的双引号内
}

/// Shell 语法场景（当前简单命令所在的上下文）
enum ShellSyntaxKind: String, Hashable, Sendable {
    case simple     // 单条命令
    case pipeline   // 含 | 或 ||
    case andOr      // 含 && 或 ||
    case list       // 含 ; 或后台 &
    case subshell   // 含 ( )
    case unknown
}

/// 一次输入上下文的解析结果
struct CommandContext: Hashable, Sendable {
    /// 完整命令行
    let fullLine: String
    /// 光标 UTF-16 偏移（已钳制到 [0, length]）
    let cursorOffset: Int
    /// 光标前正在输入的 token 前缀（剥除引号与转义后的内容）
    let leadingToken: String
    /// 光标前已完成 token（剥除包装命令/环境变量赋值；首个为真正目标命令）
    let completedTokens: [String]
    /// 光标所在 token 的引号形式
    let leadingQuoteForm: TokenQuoteForm
    /// TF-COMPLETION-02：远端 Shell 类型（unknown = 未识别）
    let shellType: ShellType
    /// TF-COMPLETION-02：当前简单命令的语法上下文
    let syntaxKind: ShellSyntaxKind
    /// TF-COMPLETION-02：被剥离的包装命令/环境变量赋值（诊断用，不参与匹配）
    let commandPrefixes: [String]

    init(fullLine: String, cursorOffset: Int, leadingToken: String,
         completedTokens: [String], leadingQuoteForm: TokenQuoteForm,
         shellType: ShellType = .unknown, syntaxKind: ShellSyntaxKind = .simple,
         commandPrefixes: [String] = []) {
        self.fullLine = fullLine
        self.cursorOffset = cursorOffset
        self.leadingToken = leadingToken
        self.completedTokens = completedTokens
        self.leadingQuoteForm = leadingQuoteForm
        self.shellType = shellType
        self.syntaxKind = syntaxKind
        self.commandPrefixes = commandPrefixes
    }

    /// 光标是否处于命令名位置
    var isAtCommandPosition: Bool { completedTokens.isEmpty }

    /// 当前目标命令（nil = 用户正在输入命令名）
    var commandName: String? { completedTokens.first }
}

enum CommandContextParser {

    /// 兼容旧签名（Shell 类型 / 语法上下文使用缺省值）
    static func parse(line: String, cursorOffset: Int) -> CommandContext {
        parse(line: line, cursorOffset: cursorOffset, shellType: .unknown)
    }

    static func parse(line: String, cursorOffset: Int,
                      shellType: ShellType) -> CommandContext {
        let units = Array(line.utf16)
        let clamped = min(max(cursorOffset, 0), units.count)

        let syntax = syntaxKind(in: units)
        let segment = activeSegment(in: units, cursor: clamped)
        let tokenized = tokenize(units: units, start: segment, end: clamped)
        let stripped = ShellCommandPrefixes.strip(tokenized.completed)

        return CommandContext(fullLine: line,
                              cursorOffset: clamped,
                              leadingToken: tokenized.leading,
                              completedTokens: stripped.tokens,
                              leadingQuoteForm: tokenized.quote,
                              shellType: shellType,
                              syntaxKind: syntax,
                              commandPrefixes: stripped.prefixes)
    }

    // MARK: - 语法切分

    /// 当前简单命令的起点（最后一个运算符之后的 UTF-16 偏移）
    static func activeSegment(in units: [UInt16], cursor: Int) -> Int {
        var start = 0
        var index = 0
        var quote: UInt16?
        while index < cursor {
            let unit = units[index]
            if let active = quote {
                if unit == active { quote = nil }
                else if active == 0x22, unit == 0x5C, index + 1 < cursor {
                    index += 1
                }
                index += 1
                continue
            }
            switch unit {
            case 0x27, 0x22:
                quote = unit
                index += 1
            case 0x5C where index + 1 < cursor:
                index += 2
            case 0x7C: // |
                if index + 1 < cursor, units[index + 1] == 0x7C { index += 1 }
                index += 1
                start = index
            case 0x26: // && / & / &> / >&
                if index + 1 < cursor, units[index + 1] == 0x26 { index += 1 }
                if isBackgroundAmpersand(units, at: index) {
                    index += 1
                    start = index
                } else {
                    index += 1
                }
            case 0x3B, 0x0A: // ; newline
                index += 1
                start = index
            case 0x28, 0x29: // ( )
                index += 1
                start = index
            default:
                index += 1
            }
        }
        return start
    }

    /// 整行语法类型（只看引号外的运算符）
    static func syntaxKind(in units: [UInt16]) -> ShellSyntaxKind {
        var hasPipe = false
        var hasAndOr = false
        var hasList = false
        var hasSubshell = false
        var index = 0
        var quote: UInt16?
        while index < units.count {
            let unit = units[index]
            if let active = quote {
                if unit == active { quote = nil }
                else if active == 0x22, unit == 0x5C, index + 1 < units.count { index += 1 }
                index += 1
                continue
            }
            switch unit {
            case 0x27, 0x22:
                quote = unit
            case 0x5C where index + 1 < units.count:
                index += 1
            case 0x7C:
                if index + 1 < units.count, units[index + 1] == 0x7C {
                    hasAndOr = true
                    index += 1
                } else {
                    hasPipe = true
                }
            case 0x26:
                if index + 1 < units.count, units[index + 1] == 0x26 {
                    hasAndOr = true
                    index += 1
                } else if isBackgroundAmpersand(units, at: index) {
                    hasList = true
                }
            case 0x3B, 0x0A:
                hasList = true
            case 0x28, 0x29:
                hasSubshell = true
            default:
                break
            }
            index += 1
        }
        if hasSubshell { return .subshell }
        if hasPipe { return .pipeline }
        if hasAndOr { return .andOr }
        if hasList { return .list }
        return .simple
    }

    // MARK: - Token 扫描（引号感知）

    private struct Tokenized {
        let completed: [String]
        let leading: String
        let quote: TokenQuoteForm
    }

    private static func tokenize(units: [UInt16], start: Int, end: Int) -> Tokenized {
        var completed: [String] = []
        var leading = ""
        var leadingQuote: TokenQuoteForm = .none

        var index = start
        while index < end {
            // 跳过引号外的空白
            guard !isWhitespace(units[index]) else {
                index += 1
                continue
            }

            var content: [UInt16] = []
            var activeQuote: TokenQuoteForm? = nil

            while index < end {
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
                        } else if unit == 0x5C, index + 1 < end {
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
                    case 0x5C where index + 1 < end:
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
            if index < end {
                completed.append(text)
            } else {
                leading = text
                // 引号未闭合到光标 = 光标处于引号内输入
                if let quote = activeQuote {
                    leadingQuote = (quote == .single) ? .single : .double
                }
            }
        }

        return Tokenized(completed: completed, leading: leading, quote: leadingQuote)
    }

    private static func isWhitespace(_ unit: UInt16) -> Bool {
        unit == 0x20 || unit == 0x09
    }

    /// `&` 是否为后台分隔符（`&>` / `>&` 属于重定向，不切分命令）
    private static func isBackgroundAmpersand(_ units: [UInt16], at index: Int) -> Bool {
        if index + 1 < units.count, units[index + 1] == 0x3E { return false } // &>
        if index > 0, units[index - 1] == 0x3E { return false }               // >&2
        return true
    }
}

// MARK: - 包装命令剥离（TF-COMPLETION-02）

/// 包装命令描述：`sudo -u root netstat -nt` 中 `sudo -u root` 不是补全目标。
struct ShellWrapperSpec: Sendable {
    let name: String
    /// 需要参数值的选项（如 sudo -u root）
    let valueOptions: Set<String>
    /// 需要跳过的位置参数数量（timeout 的第一个参数是时长）
    let positionalPrefix: Int

    init(_ name: String, valueOptions: Set<String> = [], positionalPrefix: Int = 0) {
        self.name = name
        self.valueOptions = valueOptions
        self.positionalPrefix = positionalPrefix
    }

    /// 跳过包装命令自身选项/参数，返回目标命令的起始下标。
    /// - Returns: `ok == false` 表示选项值尚未输入完（当前输入应视为该选项值）。
    func advance(tokens: [String], from index: Int) -> (ok: Bool, next: Int) {
        var cursor = index
        var remainingPositionals = positionalPrefix
        while cursor < tokens.count {
            let token = tokens[cursor]
            if token == "--" { cursor += 1; break }
            if token.hasPrefix("-"), token != "-" {
                let optionName = token.split(separator: "=", maxSplits: 1,
                                             omittingEmptySubsequences: false).first.map(String.init) ?? token
                if valueOptions.contains(optionName) || valueOptions.contains(token) {
                    if token.contains("=") { cursor += 1; continue }
                    if cursor + 1 < tokens.count { cursor += 2; continue }
                    return (false, cursor)     // 值还没输入，停止剥离
                }
                cursor += 1                    // 布尔/未知开关：跳过
                continue
            }
            if remainingPositionals > 0 {
                remainingPositionals -= 1
                cursor += 1
                continue
            }
            break
        }
        return (true, cursor)
    }

    /// 已知包装命令（保守：只剥离确定语义的）
    static let known: [String: ShellWrapperSpec] = {
        var map: [String: ShellWrapperSpec] = [:]
        func add(_ spec: ShellWrapperSpec) { map[spec.name] = spec }

        add(ShellWrapperSpec("sudo", valueOptions: [
            "-u", "--user", "-g", "--group", "-p", "--prompt", "-C", "--close-from",
            "-U", "--other-user", "-r", "--role", "-t", "--type",
            "-T", "--command-timeout", "-D", "--chdir", "-R", "--chroot",
        ]))
        add(ShellWrapperSpec("doas", valueOptions: ["-u", "-C"]))
        add(ShellWrapperSpec("env", valueOptions: [
            "-u", "--unset", "-C", "--chdir", "-S", "--split-string",
        ]))
        add(ShellWrapperSpec("command"))
        add(ShellWrapperSpec("builtin"))
        add(ShellWrapperSpec("exec", valueOptions: ["-a"]))
        add(ShellWrapperSpec("nohup"))
        add(ShellWrapperSpec("time", valueOptions: ["-f", "--format", "-o", "--output"]))
        add(ShellWrapperSpec("timeout", valueOptions: ["-s", "--signal", "-k", "--kill-after"],
                             positionalPrefix: 1))
        add(ShellWrapperSpec("nice", valueOptions: ["-n", "--adjustment"]))
        add(ShellWrapperSpec("ionice", valueOptions: [
            "-c", "--class", "-n", "--classdata", "-p", "--pid", "-P", "--pgid", "-u", "--uid",
        ]))
        add(ShellWrapperSpec("stdbuf", valueOptions: [
            "-i", "--input", "-o", "--output", "-e", "--error",
        ]))
        add(ShellWrapperSpec("xargs", valueOptions: [
            "-a", "--arg-file", "-d", "--delimiter", "-E", "--eof", "-I", "--replace",
            "-L", "--max-lines", "-n", "--max-args", "-P", "--max-procs",
            "-s", "--max-chars",
        ]))
        add(ShellWrapperSpec("watch", valueOptions: ["-n", "--interval"]))
        return map
    }()
}

/// 包装命令/环境变量赋值剥离结果
enum ShellCommandPrefixes {

    struct Result: Sendable {
        let tokens: [String]
        let prefixes: [String]
    }

    /// 剥离命令前的环境变量赋值与包装命令。
    /// - 只剥离已完成的 token（光标前有空白）；正在输入的 token 不会被剥离，
    ///   因此 "sudo" 仍会作为命令名候选参与匹配。
    static func strip(_ tokens: [String]) -> Result {
        var index = 0
        var prefixes: [String] = []

        while index < tokens.count {
            let token = tokens[index]
            if isAssignment(token) {
                prefixes.append(token)
                index += 1
                continue
            }
            guard let wrapper = ShellWrapperSpec.known[token] else { break }
            prefixes.append(token)
            index += 1
            let outcome = wrapper.advance(tokens: tokens, from: index)
            if !outcome.ok {
                // 选项值尚未输入：把包装命令本身作为当前命令，交给选项值分析
                return Result(tokens: Array(tokens[(index - 1)...]), prefixes: prefixes)
            }
            index = outcome.next
        }

        return Result(tokens: Array(tokens[index...]), prefixes: prefixes)
    }

    /// 环境变量赋值形态：`FOO=bar` / `FOO=`（不把 `=` 出现在命令名中当赋值）
    static func isAssignment(_ token: String) -> Bool {
        guard let equals = token.firstIndex(of: "="), equals != token.startIndex else { return false }
        let name = token[token.startIndex..<equals]
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }
}
