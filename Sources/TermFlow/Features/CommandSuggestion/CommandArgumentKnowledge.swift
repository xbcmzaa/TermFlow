import Foundation
import os

// MARK: - 参数知识库（TF-COMPLETION-02）
//
// 现有 5 份命令 JSON（106 条）保留不动；参数/选项/位置参数补充在
// `Resources/CommandSpecs/arguments.json`，由本类型单独加载。
//
// 为什么独立文件：
//   1. 不改变 `CommandSpecRepository.loadBuiltins()` 的 106 条计数与既有回归断言；
//   2. 参数知识可以覆盖尚未进入主知识库的命令（kubectl / pnpm / yarn / mount …）；
//   3. 主知识库条目缺少参数时，本库按名称合并/覆盖，不重写 `CommandSpec`。
//
// 数据流：
//   CommandSuggestionEngine / CommandLineAnalyzer
//     → CommandArgumentKnowledge.signature(command:base:)
//     → 合并后的 CommandSignature（options/subcommands/positional arguments）
//
// 加载失败不致命：空库 + 日志，补全回退现有行为。

/// 参数知识库中的一条命令（字段全部可选，JSON 可增量维护）
struct ArgumentCommandSpec: Codable, Hashable, Sendable {
    let name: String
    let summary: String?
    let summaryEN: String?
    let category: CommandCategory?
    let keywords: [String]?
    let options: [OptionSpec]?
    let subcommands: [SubcommandSpec]?
    let arguments: [PositionalArgumentSpec]?
    let requiresRemoteValidation: Bool?

    enum CodingKeys: String, CodingKey {
        case name, summary, summaryEN = "summary_en", category, keywords
        case options, subcommands, arguments
        case requiresRemoteValidation = "requires_remote_validation"
    }

    init(name: String, summary: String? = nil, summaryEN: String? = nil,
         category: CommandCategory? = nil, keywords: [String]? = nil,
         options: [OptionSpec]? = nil, subcommands: [SubcommandSpec]? = nil,
         arguments: [PositionalArgumentSpec]? = nil,
         requiresRemoteValidation: Bool? = nil) {
        self.name = name
        self.summary = summary
        self.summaryEN = summaryEN
        self.category = category
        self.keywords = keywords
        self.options = options
        self.subcommands = subcommands
        self.arguments = arguments
        self.requiresRemoteValidation = requiresRemoteValidation
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        summaryEN = try c.decodeIfPresent(String.self, forKey: .summaryEN)
        category = try c.decodeIfPresent(CommandCategory.self, forKey: .category)
        keywords = try c.decodeIfPresent([String].self, forKey: .keywords)
        options = try c.decodeIfPresent([OptionSpec].self, forKey: .options)
        subcommands = try c.decodeIfPresent([SubcommandSpec].self, forKey: .subcommands)
        arguments = try c.decodeIfPresent([PositionalArgumentSpec].self, forKey: .arguments)
        requiresRemoteValidation = try c.decodeIfPresent(Bool.self, forKey: .requiresRemoteValidation)
    }
}

/// 归一化后的命令签名：命令主知识库 + 参数知识库合并结果
struct CommandSignature: Hashable, Sendable {
    let name: String
    let summary: String
    let category: CommandCategory
    let options: [OptionSpec]
    let subcommands: [SubcommandSpec]
    let arguments: [PositionalArgumentSpec]
    let requiresRemoteValidation: Bool

    /// 生成候选时使用的父命令条目（主知识库缺失时合成）
    let spec: CommandSpec

    /// 长选项
    var longOptions: [OptionSpec] { options.filter(\.isLongOption) }
    /// 可组合短选项
    var shortOptions: [OptionSpec] { options.filter { $0.shortFlag != nil } }

    /// 合并父命令与活跃子命令的选项（子命令优先）
    func options(for subcommand: String?) -> [OptionSpec] {
        guard let subcommand,
              let active = subcommands.first(where: { $0.name == subcommand }),
              let subOptions = active.options, !subOptions.isEmpty else { return options }
        var merged = subOptions
        let names = Set(subOptions.map(\.name))
        merged.append(contentsOf: options.filter { !names.contains($0.name) })
        return merged
    }

    /// 活跃子命令的位置参数；未命中子命令时为命令级位置参数
    func positionalArguments(for subcommand: String?) -> [PositionalArgumentSpec] {
        if let subcommand,
           let active = subcommands.first(where: { $0.name == subcommand }),
           let arguments = active.arguments, !arguments.isEmpty {
            return arguments
        }
        return arguments
    }

    /// 产出一份 `CommandSpec`（保留原有 options/subcommands 以复用匹配器）
    static func spec(name: String, summary: String, summaryEN: String,
                     category: CommandCategory, keywords: [String],
                     options: [OptionSpec], subcommands: [SubcommandSpec],
                     requiresRemoteValidation: Bool) -> CommandSpec {
        CommandSpec(name: name, summary: summary, summaryEN: summaryEN,
                    category: category, keywords: keywords,
                    requiresRemoteValidation: requiresRemoteValidation,
                    subcommands: subcommands.isEmpty ? nil : subcommands,
                    options: options.isEmpty ? nil : options)
    }
}

/// 参数知识库（进程内只加载一次；运行期不可变）
final class CommandArgumentKnowledge: @unchecked Sendable {

    static let shared = CommandArgumentKnowledge()
    /// 空库（测试隔离用）
    static let empty = CommandArgumentKnowledge(entries: [])

    private static let log = Logger(subsystem: "com.termflow.mac", category: "suggestion")

    private let entries: [String: ArgumentCommandSpec]

    /// 生产加载：Bundle 内 `arguments.json`（与 5 份命令 JSON 同目录、同 SPM 资源处理）
    init(bundle: Bundle = .module) {
        guard let url = bundle.url(forResource: "arguments", withExtension: "json"),
              let data = try? Data(contentsOf: url) else {
            Self.log.error("参数知识库文件缺失：arguments.json")
            entries = [:]
            return
        }
        do {
            struct File: Codable { let commands: [ArgumentCommandSpec] }
            let decoded = try JSONDecoder().decode(File.self, from: data).commands
            entries = Dictionary(decoded.map { ($0.name, $0) },
                                 uniquingKeysWith: { first, _ in first })
            Self.log.notice("参数知识库加载：\(decoded.count, privacy: .public) 条")
        } catch {
            Self.log.error("参数知识库解析失败：\(String(describing: error), privacy: .public)")
            entries = [:]
        }
    }

    /// 测试注入
    init(entries: [ArgumentCommandSpec]) {
        self.entries = Dictionary(entries.map { ($0.name, $0) },
                                  uniquingKeysWith: { first, _ in first })
    }

    var count: Int { entries.count }

    /// 合并主知识库条目与参数知识库，得到补全分析签名。
    /// - Parameters:
    ///   - command: 目标命令名
    ///   - base: 主知识库条目（nil = 仅参数知识库）
    func signature(command: String, base: CommandSpec?) -> CommandSignature? {
        let extra = entries[command]
        guard base != nil || extra != nil else { return nil }

        let mergedOptions = Self.mergeOptions(base: base?.options ?? [], extra: extra?.options ?? [])
        let mergedSubcommands = Self.mergeSubcommands(base: base?.subcommands ?? [],
                                                      extra: extra?.subcommands ?? [])
        let summary = extra?.summary ?? base?.summary ?? ""
        let summaryEN = extra?.summaryEN ?? base?.summaryEN ?? ""
        let category = extra?.category ?? base?.category ?? .basic
        let keywords = extra?.keywords ?? base?.keywords ?? []
        let requiresRemote = extra?.requiresRemoteValidation ?? base?.requiresRemoteValidation ?? false
        let positional = extra?.arguments ?? []

        let spec = base.map { baseSpec in
            CommandSpec(name: baseSpec.name,
                        summary: summary,
                        summaryEN: summaryEN,
                        category: category,
                        aliases: baseSpec.aliases,
                        keywords: keywords,
                        insertText: baseSpec.insertText,
                        requiresRemoteValidation: requiresRemote,
                        subcommands: mergedSubcommands.isEmpty ? nil : mergedSubcommands,
                        options: mergedOptions.isEmpty ? nil : mergedOptions)
        } ?? CommandSignature.spec(name: command, summary: summary, summaryEN: summaryEN,
                                   category: category, keywords: keywords,
                                   options: mergedOptions, subcommands: mergedSubcommands,
                                   requiresRemoteValidation: requiresRemote)

        return CommandSignature(name: command,
                                summary: summary,
                                category: category,
                                options: mergedOptions,
                                subcommands: mergedSubcommands,
                                arguments: positional,
                                requiresRemoteValidation: requiresRemote,
                                spec: spec)
    }

    /// 参数知识库中、主知识库尚未覆盖的命令（用于命令位置候选）。
    /// 结果按名称排除已存在条目，避免重复候选。
    func supplementalSpecs(excluding existingNames: Set<String>) -> [CommandSpec] {
        entries.values
            .filter { !existingNames.contains($0.name) }
            .sorted { $0.name < $1.name }
            .map { entry in
                CommandSignature.spec(
                    name: entry.name,
                    summary: entry.summary ?? "",
                    summaryEN: entry.summaryEN ?? "",
                    category: entry.category ?? .basic,
                    keywords: entry.keywords ?? [],
                    options: entry.options ?? [],
                    subcommands: entry.subcommands ?? [],
                    requiresRemoteValidation: entry.requiresRemoteValidation ?? false)
            }
    }

    // MARK: - 合并

    /// 选项按名称合并：参数知识库条目覆盖主库同名字段（保留主库顺序在前）。
    static func mergeOptions(base: [OptionSpec], extra: [OptionSpec]) -> [OptionSpec] {
        guard !extra.isEmpty else { return base }
        let extras = Dictionary(extra.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var merged: [OptionSpec] = []
        var used = Set<String>()
        for option in base {
            if let override = extras[option.name] {
                merged.append(override)
                used.insert(option.name)
            } else {
                merged.append(option)
            }
        }
        for option in extra where !used.contains(option.name) {
            merged.append(option)
        }
        return merged
    }

    /// 子命令按名称合并：参数知识库提供更完整的 options/arguments。
    static func mergeSubcommands(base: [SubcommandSpec], extra: [SubcommandSpec]) -> [SubcommandSpec] {
        guard !extra.isEmpty else { return base }
        let extras = Dictionary(extra.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        var merged: [SubcommandSpec] = []
        var used = Set<String>()
        for sub in base {
            if let override = extras[sub.name] {
                let options = mergeOptions(base: sub.options ?? [], extra: override.options ?? [])
                merged.append(SubcommandSpec(name: sub.name,
                                             summary: override.summary.isEmpty ? sub.summary : override.summary,
                                             options: options.isEmpty ? nil : options,
                                             arguments: override.arguments ?? sub.arguments))
                used.insert(sub.name)
            } else {
                merged.append(sub)
            }
        }
        for sub in extra where !used.contains(sub.name) {
            merged.append(sub)
        }
        return merged
    }
}
