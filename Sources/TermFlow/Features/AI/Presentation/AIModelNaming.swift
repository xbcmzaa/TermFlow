import Foundation

// MARK: - 模型 / Provider 展示命名（AI 面板模型切换按钮）
//
// 按钮内只展示「模型简称」：模型名常带日期快照或版本尾巴
// （deepseek-chat-20251115、kimi-k2-0905-preview、glm-4.6v2 …），
// 简称剥离这些后缀，让按钮稳定、可扫读；完整名称仍用于菜单与详情。
enum AIModelNaming {

    /// 视为「版本尾巴」的小写 token（剥离候选）
    private static let versionSuffixes: Set<String> = [
        "preview", "latest", "stable", "exp", "experimental",
        "snapshot", "chat-latest", "hf", "gguf", "awq", "gptq",
    ]

    /// 模型简称：去掉日期（4 位 / 8 位纯数字段）与常见版本后缀。
    /// 保留至少一个 token；无法剥离时原样返回。
    /// - 例：deepseek-chat-20251115 → deepseek-chat
    /// - 例：kimi-k2-0905-preview → kimi-k2
    /// - 例：glm-5.3-flash → glm-5.3-flash（无后缀，不动）
    static func shortModelName(displayName: String, modelID: String) -> String {
        let source = displayName.isEmpty ? modelID : displayName
        let tokens = source
            .split(omittingEmptySubsequences: true,
                   whereSeparator: { $0 == "-" || $0 == "_" || $0 == " " })
            .map(String.init)
        guard tokens.count > 1 else {
            return stripGluedVersionSuffix(source) ?? source
        }
        var kept = tokens
        while kept.count > 1, isStrippableSuffix(kept.last!) {
            kept.removeLast()
        }
        let joined = kept.joined(separator: "-")
        return stripGluedVersionSuffix(joined) ?? joined
    }

    /// 粘连版本段剥离：模型名末尾的「数字/点 + v数字」形态（glm-4.6v2 → glm-4.6）。
    /// 要求 v 前是数字或点（非字母），避免误伤 llama3.1 这类纯版本号主体。
    private static let gluedVersionRegex = try? NSRegularExpression(
        pattern: "(?<=[0-9.])v\\d+(?:\\.\\d+)?$")

    private static func stripGluedVersionSuffix(_ value: String) -> String? {
        guard let regex = gluedVersionRegex else { return nil }
        let range = NSRange(value.startIndex..., in: value)
        guard let match = regex.firstMatch(in: value, range: range),
              match.range.length < value.count,
              let swiftRange = Range(match.range, in: value) else { return nil }
        let stripped = String(value[..<swiftRange.lowerBound])
        return stripped.isEmpty ? nil : stripped
    }

    private static func isStrippableSuffix(_ token: String) -> Bool {
        let lower = token.lowercased()
        // 日期快照：20251115（8 位）或 0905（4 位，月份段 01-12 优先但不强校验）
        if lower.count == 8, lower.allSatisfy(\.isNumber) { return true }
        if lower.count == 4, lower.allSatisfy(\.isNumber) { return true }
        // 版本尾巴：v2 / v3.1 / preview / latest …
        if lower.hasPrefix("v"), lower.dropFirst().contains(where: \.isNumber),
           lower.dropFirst().allSatisfy({ $0.isNumber || $0 == "." }) { return true }
        return versionSuffixes.contains(lower)
    }

    /// Provider 徽标字母（按钮内的小徽标，对齐「黑色方块 + 白色字母」风格）。
    /// 已知厂商按名称/模型 ID 关键词识别；未知时取名称首字母。
    static func providerBadgeLetter(provider: AIProviderConfig?,
                                    modelID: String) -> String {
        guard let provider else { return "" }
        switch provider.kind {
        case .openAI: return "O"
        case .anthropic: return "A"
        case .gemini: return "G"
        case .ollama: return "L"
        case .openAICompatible: break // 由名称/模型 ID 关键词推断
        }
        let haystack = (provider.name + " " + modelID).lowercased()
        let keywords: [(match: String, letter: String)] = [
            ("zhipu", "Z"), ("glm", "Z"), ("bigmodel", "Z"),
            ("deepseek", "D"),
            ("qwen", "Q"), ("dashscope", "Q"), ("aliyun", "Q"),
            ("kimi", "K"), ("moonshot", "K"),
            ("minimax", "M"),
            ("doubao", "B"), ("volc", "B"),
            ("ernie", "E"), ("baidu", "E"),
            ("hunyuan", "H"),
            ("grok", "X"),
            ("mistral", "M"),
            ("llama", "L"),
        ]
        for (match, letter) in keywords where haystack.contains(match) {
            return letter
        }
        // 兜底：Provider 名称首个 ASCII 字母；中文等无 ASCII 时取模型简称首字符
        if let first = provider.name.first(where: { $0.isLetter && $0.isASCII }) {
            return String(first).uppercased()
        }
        if let first = modelID.first(where: \.isLetter) {
            return String(first).uppercased()
        }
        return "?"
    }

    /// Token 数紧凑格式：8000 → "8.0K"，139500 → "139.5K"，3_400_000 → "3.4M"
    static func formatTokenCount(_ count: Int) -> String {
        let value = Double(max(0, count))
        if value >= 1_000_000 {
            return String(format: "%.1fM", value / 1_000_000)
        }
        if value >= 1_000 {
            return String(format: "%.1fK", value / 1_000)
        }
        return String(Int(value))
    }

    /// 上下文大小档位：按所选模型的输入上限动态给出（不写死通用阶梯）。
    /// - 已知上限：三档 = 上限的 1/4、1/2、满额（1M → 250K/500K/1M；
    ///   128K → 32K/64K/128K），保证任何模型都不会选到超出上限的值；
    /// - 上限很小（< 8K）：收敛为两档（上限/2 与满额）；
    /// - 未配置上限：退回通用三档（小/中/大）。
    static func contextBudgetTiers(modelInputLimit: Int?) -> [Int] {
        guard let limit = modelInputLimit, limit > 0 else {
            return [8_000, 32_000, 128_000]
        }
        if limit < 8_000 {
            let half = max(1_000, limit / 2)
            return half < limit ? [half, limit] : [limit]
        }
        let tiers = [limit / 4, limit / 2, limit].filter { $0 > 0 }
        var deduped: [Int] = []
        for tier in tiers where deduped.last != tier {
            deduped.append(tier)
        }
        return deduped
    }

    /// 当前设置值落到档位下标（超出最高档时落在最高档，保证滑杆总可表达）
    static func contextBudgetIndex(for tokens: Int, in tiers: [Int]) -> Int {
        guard !tiers.isEmpty else { return 0 }
        var index = 0
        for (candidate, tier) in tiers.enumerated() where tokens >= tier {
            index = candidate
        }
        return index
    }
}
