import Foundation

// MARK: - 命令行语义分析（TF-COMPLETION-02）
//
// 单一职责：把 `CommandContext`（纯 token）解释成补全所需的语义位置：
//   - 目标命令与活跃子命令
//   - 已使用选项（短选项组合逐字符展开）
//   - 当前 token 角色（子命令 / 短选项组合 / 长选项 / 选项值 / 位置参数）
//   - 选项/位置参数的值类型
//
// 本地引擎与远程动态候选共用本分析器，避免两套解析产生分歧。
// 纯函数、零 IO，可在主线程逐键调用。

/// 短选项组合解析结果
struct ShortOptionCluster: Hashable, Sendable {
    /// 当前完整 token（如 "-ntlp"）
    let token: String
    /// 组合中的字符（按输入顺序）
    let flags: [Character]
    /// 已使用（含本 token 前缀）的短选项字符
    let usedFlags: Set<Character>
    /// 位于组合末尾、需要参数值但尚未给出值的选项
    let pendingValueOption: OptionSpec?
    /// 紧贴选项后的值（-ovalue / -o=value 中的 value）
    let attachedValue: String?
    /// 组合中是否存在未知字符
    let hasUnknownFlag: Bool
    /// 本组合命中的选项名（按字符顺序）
    let matchedOptions: [String]
    /// token 本身就是一个多字符选项（如 kill -HUP / -15）
    let exactOption: OptionSpec?
}

/// 长选项解析结果
struct LongOptionToken: Hashable, Sendable {
    /// 当前完整 token
    let token: String
    /// "=" 前的名称（如 "--output"）
    let name: String
    /// "=" 后的值（含空串；无 "=" 时为 nil）
    let attachedValue: String?
    /// 是否使用 `--name=value` 形式
    let hasEquals: Bool
}

/// 选项值位置
struct OptionValueContext: Hashable, Sendable {
    let option: OptionSpec
    /// 需要与值一起重建的前缀（"-o" / "--output="）；nil = 值单独一个 token
    let attachedPrefix: String?
    /// 当前已输入的值前缀
    let valuePrefix: String
    /// 值是否与选项分开（`--output value`）
    let separate: Bool
}

/// 当前 token 的语义角色
enum CommandTokenRole: Hashable, Sendable {
    case subcommand
    case shortCluster(ShortOptionCluster)
    case longOption(LongOptionToken)
    case optionValue(OptionValueContext)
    case positional(index: Int, argument: PositionalArgumentSpec?)
    case none
}

/// 一次命令行的语义分析结果
struct CommandLineAnalysis: Hashable, Sendable {
    let signature: CommandSignature
    /// 活跃子命令（已完成的 token）
    let subcommand: String?
    /// 生效选项表（活跃子命令 + 父命令）
    let options: [OptionSpec]
    /// 已使用选项名
    let usedOptions: Set<String>
    /// 已完成的位置参数
    let positionalTokens: [String]
    /// 当前 token 角色
    let role: CommandTokenRole
    /// 当前生效的位置参数表
    let positionalArguments: [PositionalArgumentSpec]

    /// 当前位置希望得到的值类型（nil = 命令/子命令/选项名位置）
    var valueType: CompletionValueType? {
        switch role {
        case .optionValue(let context):
            return context.option.valueType ?? .custom
        case .positional(let index, let argument):
            return argument?.valueType ?? Self.argument(at: index, in: positionalArguments)?.valueType
        default:
            return nil
        }
    }

    /// 当前位置对应的选项（值位置时非 nil）
    var valueOption: OptionSpec? {
        if case .optionValue(let context) = role { return context.option }
        return nil
    }

    /// 当前位置对应的值枚举（选项 values / 位置参数 values）
    var valueChoices: [OptionValueSpec] {
        if case .optionValue(let context) = role { return context.option.values ?? [] }
        if case .positional(let index, let argument) = role {
            return argument?.values
                ?? Self.argument(at: index, in: positionalArguments)?.values ?? []
        }
        return []
    }

    static func argument(at index: Int, in arguments: [PositionalArgumentSpec]) -> PositionalArgumentSpec? {
        guard !arguments.isEmpty else { return nil }
        if index < arguments.count { return arguments[index] }
        if let last = arguments.last, last.isRepeatable { return last }
        return nil
    }
}

enum CommandLineAnalyzer {

    /// 分析命令行上下文。
    /// - Parameters:
    ///   - context: 已剥离包装命令的上下文
    ///   - baseSpec: 主知识库条目（可为 nil）
    ///   - knowledge: 参数知识库
    /// - Returns: nil = 目标命令无任何知识（无法补全参数）
    static func analyze(_ context: CommandContext,
                        baseSpec: CommandSpec?,
                        knowledge: CommandArgumentKnowledge = .shared) -> CommandLineAnalysis? {
        guard let command = context.completedTokens.first,
              let signature = knowledge.signature(command: command, base: baseSpec) else { return nil }

        var subcommand: String?
        var usedOptions = Set<String>()
        var usedShortFlags = Set<Character>()
        var positionalTokens: [String] = []
        var awaitingValueOption: OptionSpec?
        var endOfOptions = false

        func effectiveOptions() -> [OptionSpec] {
            signature.options(for: subcommand)
        }

        let tokens = Array(context.completedTokens.dropFirst())
        for token in tokens {
            // 上一个选项需要值：本 token 即其值
            if awaitingValueOption != nil {
                awaitingValueOption = nil
                continue
            }
            if endOfOptions {
                positionalTokens.append(token)
                continue
            }
            if token == "--" {
                endOfOptions = true
                continue
            }
            if token.hasPrefix("--") {
                let parsed = parseLongToken(token)
                let option = effectiveOptions().first { $0.name == parsed.name }
                if let option {
                    usedOptions.insert(option.name)
                    if option.requiresValue, !parsed.hasEquals {
                        awaitingValueOption = option
                    }
                }
                continue
            }
            if token.hasPrefix("-"), token != "-" {
                let currentOptions = effectiveOptions()
                // 多字符单横线选项（kill -HUP / -15）整体精确匹配
                if let exact = currentOptions.first(where: { $0.name == token }) {
                    usedOptions.insert(exact.name)
                    if let flag = exact.shortFlag { usedShortFlags.insert(flag) }
                    if exact.requiresValue { awaitingValueOption = exact }
                    continue
                }
                let parsed = parseShortCluster(token: token,
                                               options: currentOptions,
                                               alreadyUsed: usedShortFlags)
                for optionName in parsed.matchedOptions {
                    usedOptions.insert(optionName)
                }
                usedShortFlags.formUnion(parsed.flags.filter { flag in
                    currentOptions.contains { $0.shortFlag == flag }
                })
                if let pending = parsed.pendingValueOption, parsed.attachedValue == nil {
                    awaitingValueOption = pending
                }
                continue
            }
            // 普通 token：优先识别子命令（仅第一个位置参数位）
            if subcommand == nil, positionalTokens.isEmpty,
               signature.subcommands.contains(where: { $0.name == token }) {
                subcommand = token
                continue
            }
            positionalTokens.append(token)
        }

        let options = signature.options(for: subcommand)
        let positionalArguments = signature.positionalArguments(for: subcommand)
        let leading = context.leadingToken
        let role = resolveRole(leading: leading,
                               options: options,
                               subcommand: subcommand,
                               positionalTokens: positionalTokens,
                               positionalArguments: positionalArguments,
                               hasSubcommands: !signature.subcommands.isEmpty,
                               matchesSubcommandPrefix: signature.subcommands.contains {
                                   $0.name.hasPrefix(leading)
                               },
                               awaitingValueOption: awaitingValueOption,
                               usedShortFlags: usedShortFlags,
                               endOfOptions: endOfOptions)

        return CommandLineAnalysis(signature: signature,
                                   subcommand: subcommand,
                                   options: options,
                                   usedOptions: usedOptions,
                                   positionalTokens: positionalTokens,
                                   role: role,
                                   positionalArguments: positionalArguments)
    }

    // MARK: - 当前 token 角色

    private static func resolveRole(leading: String,
                                    options: [OptionSpec],
                                    subcommand: String?,
                                    positionalTokens: [String],
                                    positionalArguments: [PositionalArgumentSpec],
                                    hasSubcommands: Bool,
                                    matchesSubcommandPrefix: Bool,
                                    awaitingValueOption: OptionSpec?,
                                    usedShortFlags: Set<Character>,
                                    endOfOptions: Bool) -> CommandTokenRole {
        // 1) 上一个选项等待值
        if let awaiting = awaitingValueOption {
            return .optionValue(OptionValueContext(option: awaiting,
                                                   attachedPrefix: nil,
                                                   valuePrefix: leading,
                                                   separate: true))
        }
        guard !leading.isEmpty else { return .none }

        // 2) 长选项
        if leading.hasPrefix("--") {
            let parsed = parseLongToken(leading)
            if let option = options.first(where: { $0.name == parsed.name }),
               option.requiresValue, parsed.hasEquals {
                return .optionValue(OptionValueContext(option: option,
                                                       attachedPrefix: parsed.name + "=",
                                                       valuePrefix: parsed.attachedValue ?? "",
                                                       separate: false))
            }
            return .longOption(parsed)
        }

        // 3) 短选项组合（含单独的 "-"：展示全部可用短选项）
        if leading.hasPrefix("-") {
            // 需要值的选项 / 多字符单横线选项：整体精确匹配，不再追加字符
            if let exact = options.first(where: { $0.name == leading }),
               exact.requiresValue || exact.shortFlag == nil {
                return .shortCluster(ShortOptionCluster(token: leading,
                                                        flags: [],
                                                        usedFlags: usedShortFlags,
                                                        pendingValueOption: nil,
                                                        attachedValue: nil,
                                                        hasUnknownFlag: false,
                                                        matchedOptions: [exact.name],
                                                        exactOption: exact))
            }
            let cluster = parseShortCluster(token: leading, options: options,
                                            alreadyUsed: usedShortFlags)
            // 组合末尾是需要值的选项且没有贴值 → 值补全优先于继续列选项
            if let pending = cluster.pendingValueOption, cluster.attachedValue == nil {
                return .optionValue(OptionValueContext(option: pending,
                                                       attachedPrefix: pending.name,
                                                       valuePrefix: "",
                                                       separate: false))
            }
            if let pending = cluster.pendingValueOption, let attached = cluster.attachedValue {
                return .optionValue(OptionValueContext(option: pending,
                                                       attachedPrefix: pending.name,
                                                       valuePrefix: attached,
                                                       separate: false))
            }
            return .shortCluster(cluster)
        }

        // 4) 子命令位置（第一参数位、未识别子命令、非 -- 之后；仅当命令有子命令知识）
        //    若命令同时声明了位置参数（service <name>），且当前前缀不匹配任何子命令，
        //    则按位置参数处理，避免 `service nginx` 无法出服务名候选。
        if !endOfOptions, hasSubcommands, subcommand == nil, positionalTokens.isEmpty {
            if matchesSubcommandPrefix || positionalArguments.isEmpty {
                return .subcommand
            }
        }

        // 5) 位置参数
        let index = positionalTokens.count
        let argument = CommandLineAnalysis.argument(at: index, in: positionalArguments)
        return .positional(index: index, argument: argument)
    }

    // MARK: - Token 解析

    /// 解析短选项组合。未知字符不视为错误（仍展示可添加的已知选项）。
    static func parseShortCluster(token: String, options: [OptionSpec],
                                  alreadyUsed: Set<Character>) -> ShortOptionCluster {
        let chars = Array(token.dropFirst())
        var used = alreadyUsed
        var pending: OptionSpec?
        var attached: String?
        var matchedOptions: [String] = []
        var hasUnknown = false

        var index = 0
        while index < chars.count {
            let flag = chars[index]
            let option = options.first { $0.shortFlag == flag }
            guard let option else {
                hasUnknown = true
                index += 1
                continue
            }
            used.insert(flag)
            matchedOptions.append(option.name)
            if option.requiresValue {
                let rest = String(chars[(index + 1)...])
                if !rest.isEmpty {
                    attached = rest
                    index = chars.count
                } else {
                    pending = option
                    index += 1
                }
            } else {
                index += 1
            }
        }
        // 兼容已有调用：ShortOptionCluster 需要 matchedOptions，但对外模型只暴露展示字段
        return ShortOptionCluster(token: token,
                                  flags: chars,
                                  usedFlags: used,
                                  pendingValueOption: pending,
                                  attachedValue: attached,
                                  hasUnknownFlag: hasUnknown,
                                  matchedOptions: matchedOptions,
                                  exactOption: nil)
    }

    /// 解析长选项 `--name` / `--name=value`
    static func parseLongToken(_ token: String) -> LongOptionToken {
        guard let equals = token.firstIndex(of: "=") else {
            return LongOptionToken(token: token, name: token, attachedValue: nil, hasEquals: false)
        }
        return LongOptionToken(token: token,
                               name: String(token[token.startIndex..<equals]),
                               attachedValue: String(token[token.index(after: equals)...]),
                               hasEquals: true)
    }
}
