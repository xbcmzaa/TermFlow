import Foundation

// MARK: - 提示符被动检测器（v0.32.0 技术方案 §2.3.3）
//
// 纯被动输出流分析：零探测命令、零注入、零网络——只消费调用方在「输出空闲 +
// 光标行」时送来的行快照与输入重建结果。八项可靠性机制逐条落实：
//
//   1. ANSI 控制序列清理（cleanANSI）：分析前剥离 CSI/OSC 序列，只对可见字符判定；
//   2. 只分析当前行：接口仅接受光标行 lineText，架构上不可能扫描历史输出；
//   3. 输出结束状态：cursorAtLineEnd / outputIdle 任一不满足 → 本次不采样；
//   4. 连续稳定匹配才确认（v3 采样独立性）：维护输出流代次（output generation），
//      每个 PTY 输出包到达时代次递增；连续 2 次稳定匹配必须来自不同代次——
//      同一缓冲区被重复读取（无新输出帧的定时重查）不作为稳定证据，
//      不得用定时重复采样伪造稳定；四项条件（空闲/行尾/格式/输入上下文）共同参与；
//   5. 排除命令输出中的相似字符串：提示符锚点后的剩余文本必须与输入重建的
//      当前 token 一致（提示行 = 提示符 + 正在输入的内容），不一致即回显/输出行，排除；
//   6. 分页状态不触发模式变更：行尾 --More-- / ---- More ---- → 跳过本帧，
//      且保留当前模式状态不清除；
//   7. 自定义提示符或无法确认 → 保持 unknown：全部形态均不匹配时保持现状，
//      已确认的模式不因一次失配被清除（但连续稳定的新匹配会切换）；
//   8. 仅提供 CLI 模式证据：不判定厂商身份（厂商由探测链/手动指定），不发探测命令。
//
// 提示符形态 → CLIMode（跨厂商通用形态特征，检测器不感知厂商）：
//   <主机名>            → userView   （Huawei/H3C 用户视图）
//   [主机名]            → systemView （Huawei/H3C 系统视图；含 / 判接口视图）
//   [主机名-接口名]      → interfaceConfig（内容含 / 是接口视图的高置信特征）
//   主机名>             → userView   （Cisco/Ruijie 用户 EXEC）
//   主机名#             → privilegedView
//   主机名(config)#     → globalConfig
//   主机名(config-if)#  → interfaceConfig
//
// 线程与性能：无 IO、无锁；每会话一个实例，由控制器在主线程驱动。

/// 一次采样的结论
enum PromptSampleOutcome: Equatable, Sendable {
    /// 连续稳定（跨代次）确认出新模式——调用方应更新画像并失效候选重查
    case confirmed(CLIMode)
    /// 本次匹配与已确认模式一致（无变化）
    case stable
    /// 本次未形成有效采样（保持现状，见 NotSampledReason）
    case notSampled(Reason)

    enum Reason: Equatable, Sendable {
        /// 分页帧（--More--）：跳过本帧且保留当前模式状态（机制 6）
        case paging
        /// 光标不在行尾（机制 3：命令回显进行中/行中编辑不采样）
        case cursorNotAtLineEnd
        /// 输出不空闲（机制 3：150ms 守卫由调用方维持）
        case outputBusy
        /// 同一输出代次的重复采样：不作为稳定证据（机制 4，v3 采样独立性）
        case sameGeneration
        /// 已匹配到提示符但等待跨代次的第二次稳定确认（机制 4）
        case pendingSecondSample
        /// 提示符形态不匹配（机制 7：保持 unknown/现状，不猜测）
        case unrecognized
        /// 提示符锚点后内容与输入重建不符（机制 5：回显/输出行排除）
        case echoMismatch
    }
}

/// 提示符被动检测器（会话级；值类型，随控制器持有）
struct PromptModeDetector: Sendable {

    /// 输出流代次：每个 PTY 输出包到达时由调用方递增（noteOutputArrived）。
    /// 两次稳定确认必须跨代次——同代次的重复读取不算新证据。
    private(set) var outputGeneration: Int = 0
    /// 最近一次匹配的（模式, 代次）——连续稳定确认的计数基础
    private var lastMatch: (mode: CLIMode, generation: Int)?
    /// 已确认模式（nil = 从未确认；对外经 currentMode 读，恒有 unknown 兜底）
    private(set) var confirmedMode: CLIMode?

    /// 当前生效模式：未确认恒 unknown（如实：未识别）
    var currentMode: CLIMode { confirmedMode ?? .unknown }

    // MARK: - 输出流代次

    /// PTY 输出包到达打点（控制器在输出桥调用；与 noteOutput 判活同源）
    mutating func noteOutputArrived() {
        outputGeneration += 1
    }

    // MARK: - 采样（控制器在输出空闲 + 光标行就绪时调用）

    /// 采样一次光标行。
    /// - Parameters:
    ///   - lineText: 光标行可见文本（可能含 ANSI 残留——检测器自行清理，机制 1）
    ///   - cursorAtLineEnd: 光标是否位于行文本末尾（无进行中的行中编辑/回显）
    ///   - outputIdle: 输出是否空闲（调用方维持 150ms 守卫的结果）
    ///   - inputToken: 输入重建给出的当前正在输入 token（机制 5 回显排除依据）
    mutating func sample(lineText: String,
                         cursorAtLineEnd: Bool,
                         outputIdle: Bool,
                         inputToken: String) -> PromptSampleOutcome {
        // 机制 6：分页帧跳过且保留当前模式状态不清除
        if Self.isPaginationPrompt(lineText) {
            return .notSampled(.paging)
        }
        // 机制 3：输出结束状态（行尾 + 空闲）共同参与
        guard cursorAtLineEnd else { return .notSampled(.cursorNotAtLineEnd) }
        guard outputIdle else { return .notSampled(.outputBusy) }

        // 机制 1：ANSI 控制序列清理后判定
        let cleaned = Self.cleanANSI(lineText)
        // 机制 2：仅分析本行（接口保证），锚点从行首解析
        guard let parsed = Self.parsePromptMode(cleaned) else {
            // 机制 7：形态不匹配 → 保持现状（不猜测，不清除已确认模式）
            return .notSampled(.unrecognized)
        }
        // 机制 5：提示符后的剩余文本必须与输入重建的 token 一致
        //（提示行 = 提示符 + 正在输入内容；readline 尾随空格残影按无输入处理）
        let rest = cleaned.dropFirst(parsed.promptLength)
            .drop(while: { $0 == " " })
        let restText = String(rest).trimmingCharacters(in: .whitespaces)
        guard restText == inputToken else {
            return .notSampled(.echoMismatch)
        }

        // 机制 4（v3）：连续稳定匹配必须跨代次——同代次重复采样不作为稳定证据
        if let last = lastMatch, last.mode == parsed.mode {
            guard last.generation != outputGeneration else {
                return .notSampled(.sameGeneration)
            }
            lastMatch = (parsed.mode, outputGeneration)
            if confirmedMode == parsed.mode { return .stable }
            confirmedMode = parsed.mode
            return .confirmed(parsed.mode)
        }
        // 新匹配或模式变化：记录并等待跨代次的第二次稳定确认
        lastMatch = (parsed.mode, outputGeneration)
        return .notSampled(.pendingSecondSample)
    }

    // MARK: - 机制 1：ANSI 清理（纯函数，可测）

    /// 剥离 CSI（ESC[…m 等字母/波浪号终结）与 OSC（ESC]…BEL / ST）序列。
    static func cleanANSI(_ text: String) -> String {
        var scalars = Array(text.unicodeScalars)
        var result = String.UnicodeScalarView()
        var index = 0
        while index < scalars.count {
            let scalar = scalars[index]
            guard scalar == "\u{1b}" else {
                result.append(scalar)
                index += 1
                continue
            }
            // ESC 后无内容 → 丢弃
            guard index + 1 < scalars.count else { break }
            let next = scalars[index + 1]
            switch next {
            case "[":   // CSI：终结于 0x40–0x7E 区间字符
                index += 2
                while index < scalars.count {
                    let c = scalars[index]
                    index += 1
                    if c.value >= 0x40 && c.value <= 0x7E { break }
                }
            case "]":   // OSC：终结于 BEL 或 ST（ESC\）
                index += 2
                while index < scalars.count {
                    let c = scalars[index]
                    index += 1
                    if c == "\u{07}" { break }
                    if c == "\u{1b}", index < scalars.count, scalars[index] == "\\" {
                        index += 1
                        break
                    }
                    if c == "\\" && scalars[index - 1] == "\u{1b}" { break }
                }
            default:    // 其他两字符 ESC 序列（ESC c 等）整对丢弃
                index += 2
            }
        }
        return String(result)
    }

    // MARK: - 机制 6：分页提示识别（纯函数，可测）

    /// 行尾分页提示（Cisco `--More--` / Huawei VRP `---- More ----` / `-- More --`）。
    /// 命中即跳过本帧，且调用方不得清除已确认模式。
    static func isPaginationPrompt(_ lineText: String) -> Bool {
        let trimmed = cleanANSI(lineText)
            .trimmingCharacters(in: .whitespaces)
        let forms = ["--More--", "---- More ----", "-- More --"]
        return forms.contains { trimmed.hasSuffix($0) }
    }

    // MARK: - 提示符解析（机制 7 形态匹配；纯函数，可测）

    /// 从行首解析提示符形态 → CLI 模式与提示符长度。
    /// 匹配失败返回 nil（调用方保持现状——机制 7）。
    /// - Note: 机制 2——只接受当前行文本，历史输出在架构上不可达。
    static func parsePromptMode(_ line: String) -> (mode: CLIMode, promptLength: Int)? {
        let units = Array(line.unicodeScalars)
        guard let first = units.first else { return nil }

        // 形态一：<主机名>（Huawei/H3C 用户视图）
        if first == "<" {
            guard let close = units.firstIndex(of: ">"), close > 1 else { return nil }
            // 尖括号内不得有空白（主机名简单字符集），不得跨到行尾之外
            let inner = units[1..<close]
            guard inner.allSatisfy({ $0 != " " && $0 != "\t" }) else { return nil }
            return (.userView, close + 1)
        }

        // 形态二：[主机名] / [主机名-接口名]（Huawei/H3C 系统视图 / 接口视图）
        if first == "[" {
            guard let close = units.firstIndex(of: "]"), close > 1 else { return nil }
            let inner = units[1..<close]
            guard inner.allSatisfy({ $0 != " " && $0 != "\t" }) else { return nil }
            // 接口名几乎总含 /（GigabitEthernet0/0/1）；主机名一般不含 →
            // 含 / 是接口视图的高置信特征，否则按系统视图（保守向浅层）
            let mode: CLIMode = inner.contains("/") ? .interfaceConfig : .systemView
            return (mode, close + 1)
        }

        // 形态三：主机名(…)# / 主机名# / 主机名>（Cisco/Ruijie）
        var cursor = 0
        guard isHostnameStart(units[cursor]) else { return nil }
        cursor += 1
        while cursor < units.count, isHostnameBody(units[cursor]) { cursor += 1 }
        let hostnameEnd = cursor
        guard hostnameEnd >= 1, cursor < units.count else { return nil }

        switch units[cursor] {
        case ">":                                    // 用户 EXEC
            return (.userView, cursor + 1)
        case "#":                                    // 特权 EXEC
            return (.privilegedView, cursor + 1)
        case "(":                                    // 配置模式：主机名(config…)#
            cursor += 1
            guard let close = units[cursor...].firstIndex(of: ")") else { return nil }
            let inner = String(String.UnicodeScalarView(units[cursor..<close]))
            cursor = close + 1
            guard cursor < units.count, units[cursor] == "#" else { return nil }
            // config-if 族 → 接口配置；其余 config 族（config/config-line/config-vlan…）
            // 保守向 globalConfig
            if inner.hasPrefix("config-if") { return (.interfaceConfig, cursor + 1) }
            if inner.hasPrefix("config") { return (.globalConfig, cursor + 1) }
            return nil
        default:
            return nil
        }
    }

    /// 光标行快照 → 网络设备输入上下文（提示符形态切分）。
    /// 生产（SuggestionController 网络分支）与 Phase A 验证工具共用同一路径——
    /// 验证结论直接代表生产行为。
    /// 失败返回 nil（形态不匹配/光标在提示符之前 → 控制器不出候选，宁缺毋错）。
    ///
    /// 行文本处理：快照的行尾含 buffer padding 空格（SwiftTerm 按整行宽度填充）
    /// 与 readline 退格残影——输入命令行一律剥除尾随空白；光标落在提示符后
    /// 空白区（含空提示行「提示符 + 全 padding」与 token 之间）时偏移钳制到
    /// 有效命令行长度（行尾编辑语义）。
    static func networkInputContext(lineText: String, cursorColumn: Int) -> CommandContext? {
        let cleaned = cleanANSI(lineText)
        guard let prompt = parsePromptMode(cleaned) else { return nil }
        let rest = cleaned.dropFirst(prompt.promptLength)
        let leadingSpaces = rest.prefix { $0 == " " }.count
        let meaningful = String(rest.dropFirst(leadingSpaces))
            .trimmingCharacters(in: .whitespaces)
        // 光标必须落在提示符之后（光标在提示符上/前 = 非输入态，不重建）
        guard cursorColumn >= prompt.promptLength else { return nil }
        let promptEndColumn = prompt.promptLength + leadingSpaces
        // 空提示行时 leadingSpaces 会吃掉全部 padding（promptEndColumn 远超光标列）——
        // 光标列相对命令行起点取 max(0) 后再钳制到有效长度
        let offset = min(max(cursorColumn - promptEndColumn, 0), meaningful.utf16.count)
        return CommandContextParser.parse(line: meaningful, cursorOffset: offset)
    }

    private static func isHostnameStart(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x41 && scalar.value <= 0x5A)   // A-Z
            || (scalar.value >= 0x61 && scalar.value <= 0x7A)   // a-z
            || (scalar.value >= 0x30 && scalar.value <= 0x39)   // 0-9
    }

    private static func isHostnameBody(_ scalar: Unicode.Scalar) -> Bool {
        isHostnameStart(scalar) || scalar == "." || scalar == "_" || scalar == "-"
    }
}
