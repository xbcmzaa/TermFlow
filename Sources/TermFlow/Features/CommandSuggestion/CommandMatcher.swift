import Foundation

// MARK: - 匹配引擎（P1）：前缀 / 模糊 / 关键词 → 排序 + 高亮区间
//
// 匹配语义（对齐 Fig 的直觉）：
//   名称全等 > 名称前缀 > 别名前缀 > 名称子序列 > 别名子序列 > 关键词包含
// 同级排序：名称短的优先（输入 ls 时 ls 先于 lsblk），再按字典序稳定。
// 性能：73 条全量扫描 + 单遍打分，远低于 20ms 预算；知识库增长后可按首字符分组，
// 结构上保留（candidates(in:) 接口不变）。

enum CommandMatcher {

    // MARK: - 对外接口

    /// 在 specs 中查找 query 的候选命令。
    /// - Parameters:
    ///   - query: 正在输入的 token（命令名位置）
    ///   - maxCount: 上限（设置项 Maximum Suggestions；默认 10）
    ///   - ranking: 用户管理权重（置顶 / 使用频次 / 加成）；默认无偏好
    static func candidates(for query: String,
                           in specs: [CommandSpec],
                           maxCount: Int = 10,
                           ranking: CommandRanking = .none) -> [SuggestionCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return [] }

        var scored: [(candidate: SuggestionCandidate, kind: MatchKind, nameLength: Int)] = []

        for spec in specs {
            let name = spec.name
            // v0.32.0：来源映射（§2.5）——历史命令候选标 .history，
            // 其余（内置/自定义）标 .knowledge
            let source: SuggestionCandidateSource = spec.origin == .history ? .history : .knowledge
            // 1) 名称全等 / 前缀
            if name == trimmed {
                scored.append((SuggestionCandidate(spec: spec, matchKind: .exact,
                                                    highlightRanges: fullRanges(of: name),
                                                    matchedAlias: nil,
                                                    source: source), .exact, name.count))
                continue
            }
            if name.hasPrefix(trimmed) {
                scored.append((SuggestionCandidate(spec: spec, matchKind: .prefix,
                                                    highlightRanges: prefixRanges(trimmed),
                                                    matchedAlias: nil,
                                                    source: source), .prefix, name.count))
                continue
            }
            // 2) 别名前缀（命中别名时高亮命令名前 0 段即不高亮，UI 可显示别名徽标）
            var aliasHit: String?
            for alias in spec.aliases where alias.hasPrefix(trimmed) {
                aliasHit = alias
                break
            }
            if aliasHit == nil {
                for alias in spec.aliases where alias == trimmed { aliasHit = alias; break }
            }
            if let alias = aliasHit {
                scored.append((SuggestionCandidate(spec: spec, matchKind: .aliasPrefix,
                                                    highlightRanges: [],
                                                    matchedAlias: alias,
                                                    source: source), .aliasPrefix, name.count))
                continue
            }
            // 3) 名称子序列（模糊）
            if let ranges = fuzzyRanges(trimmed, in: name) {
                scored.append((SuggestionCandidate(spec: spec, matchKind: .fuzzy,
                                                    highlightRanges: ranges,
                                                    matchedAlias: nil,
                                                    source: source), .fuzzy, name.count))
                continue
            }
            // 4) 别名子序列
            for alias in spec.aliases where fuzzyRanges(trimmed, in: alias) != nil {
                scored.append((SuggestionCandidate(spec: spec, matchKind: .aliasFuzzy,
                                                    highlightRanges: [],
                                                    matchedAlias: alias,
                                                    source: source), .aliasFuzzy, name.count))
                break
            }
            // 5) 关键词包含（大小写不敏感；中文按原文）
            if let _ = firstKeywordHit(trimmed, spec: spec) {
                scored.append((SuggestionCandidate(spec: spec, matchKind: .keyword,
                                                    highlightRanges: [],
                                                    matchedAlias: nil,
                                                    source: source), .keyword, name.count))
            }
        }

        return scored
            .sorted {
                // 置顶永远排第一；同级匹配再按使用频次/加成降序（真实管理结果影响候选顺序）
                let lp = ranking.isPinned($0.candidate.spec.name)
                let rp = ranking.isPinned($1.candidate.spec.name)
                if lp != rp { return lp }
                if $0.kind != $1.kind { return $0.kind < $1.kind }
                let lw = ranking.weight(for: $0.candidate.spec.name)
                let rw = ranking.weight(for: $1.candidate.spec.name)
                if lw != rw { return lw > rw }
                if $0.nameLength != $1.nameLength { return $0.nameLength < $1.nameLength }
                return $0.candidate.spec.name < $1.candidate.spec.name
            }
            .prefix(maxCount)
            .map(\.candidate)
    }

    // MARK: - 高亮区间（UTF-16 偏移；合并相邻命中，展示为连续块）

    /// 前缀匹配 → [0, query 长度)
    private static func prefixRanges(_ query: String) -> [Range<Int>] {
        [0..<query.utf16.count]
    }

    /// 全等 → 整名
    private static func fullRanges(of name: String) -> [Range<Int>] {
        [0..<name.utf16.count]
    }

    /// 子序列模糊匹配：query 的字符按序出现在 name 中即命中（贪心左对齐），
    /// 返回 name 中命中字符的 UTF-16 偏移区间（相邻合并）。
    static func fuzzyRanges(_ query: String, in name: String) -> [Range<Int>]? {
        guard !query.isEmpty, !name.isEmpty else { return nil }
        let nameUnits = Array(name.unicodeScalars)
        let queryUnits = Array(query.unicodeScalars)
        guard queryUnits.count <= nameUnits.count else { return nil }

        var hits: [Int] = []   // name 的 scalar 下标
        var cursor = 0
        for q in queryUnits {
            var found: Int?
            var i = cursor
            while i < nameUnits.count {
                if nameUnits[i] == q { found = i; break }
                i += 1
            }
            guard let hit = found else { return nil } // 子序列断裂
            hits.append(hit)
            cursor = hit + 1
        }
        return mergedRanges(scalarHits: hits, in: name)
    }

    /// scalar 下标 → UTF-16 区间（相邻 scalar 合并为一个区间；CJK 代理对处理正确）
    private static func mergedRanges(scalarHits hits: [Int], in name: String) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var iter = name.unicodeScalars.makeIterator()
        var utf16Offset = 0
        var scalarIndex = 0
        var pending: (start: Int, end: Int)?

        while let scalar = iter.next() {
            defer {
                utf16Offset += UTF16.width(scalar)
                scalarIndex += 1
            }
            guard hits.contains(scalarIndex) else {
                if let open = pending { ranges.append(open.start..<open.end); pending = nil }
                continue
            }
            let start = utf16Offset
            let end = start + UTF16.width(scalar)
            if var open = pending, open.end == start {
                open.end = end
                pending = open
            } else {
                if let open = pending { ranges.append(open.start..<open.end) }
                pending = (start, end)
            }
        }
        if let open = pending { ranges.append(open.start..<open.end) }
        return ranges
    }

    /// 关键词命中（大小写不敏感）
    private static func firstKeywordHit(_ query: String, spec: CommandSpec) -> String? {
        let lowered = query.lowercased()
        return spec.keywords.first {
            $0.lowercased().contains(lowered) || lowered.contains($0.lowercased())
        }
    }
}

// MARK: - P4：子命令 / 参数候选（与命令候选同一套匹配语义）

extension CommandMatcher {

    /// 父命令的子命令候选（第二 token 位置）
    static func subcommandCandidates(for token: String,
                                      in subs: [SubcommandSpec],
                                      parent: CommandSpec,
                                      maxCount: Int = 10) -> [SuggestionCandidate] {
        let trimmed = token.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !subs.isEmpty else { return [] }

        var scored: [(candidate: SuggestionCandidate, kind: MatchKind, nameLength: Int)] = []
        for sub in subs {
            if sub.name == trimmed {
                scored.append((SuggestionCandidate(spec: parent, matchKind: .exact,
                                                    highlightRanges: fullRanges(of: sub.name),
                                                    subcommand: sub), .exact, sub.name.count))
            } else if sub.name.hasPrefix(trimmed) {
                scored.append((SuggestionCandidate(spec: parent, matchKind: .prefix,
                                                    highlightRanges: prefixRanges(trimmed),
                                                    subcommand: sub), .prefix, sub.name.count))
            } else if let ranges = fuzzyRanges(trimmed, in: sub.name) {
                scored.append((SuggestionCandidate(spec: parent, matchKind: .fuzzy,
                                                    highlightRanges: ranges,
                                                    subcommand: sub), .fuzzy, sub.name.count))
            }
        }
        return scored
            .sorted {
                if $0.kind != $1.kind { return $0.kind < $1.kind }
                if $0.nameLength != $1.nameLength { return $0.nameLength < $1.nameLength }
                return $0.candidate.displayName < $1.candidate.displayName
            }
            .prefix(maxCount)
            .map(\.candidate)
    }

    /// 父命令（或其子命令）的参数候选（token 以 "-" 开头的位置）
    static func optionCandidates(for token: String,
                                  in options: [OptionSpec],
                                  parent: CommandSpec,
                                  maxCount: Int = 10) -> [SuggestionCandidate] {
        let trimmed = token.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("-"), !options.isEmpty else { return [] }

        var scored: [(candidate: SuggestionCandidate, kind: MatchKind, nameLength: Int)] = []
        for option in options {
            if option.name == trimmed {
                scored.append((SuggestionCandidate(spec: parent, matchKind: .exact,
                                                    highlightRanges: fullRanges(of: option.name),
                                                    option: option), .exact, option.name.count))
            } else if option.name.hasPrefix(trimmed) {
                scored.append((SuggestionCandidate(spec: parent, matchKind: .prefix,
                                                    highlightRanges: prefixRanges(trimmed),
                                                    option: option), .prefix, option.name.count))
            } else if trimmed != "-" {
                // 单独一个 "-" 是“给我看全部参数”的触发符，不做模糊（避免噪声）
                if let ranges = fuzzyRanges(trimmed, in: option.name) {
                    scored.append((SuggestionCandidate(spec: parent, matchKind: .fuzzy,
                                                        highlightRanges: ranges,
                                                        option: option), .fuzzy, option.name.count))
                }
            }
        }
        return scored
            .sorted {
                if $0.kind != $1.kind { return $0.kind < $1.kind }
                if $0.nameLength != $1.nameLength { return $0.nameLength < $1.nameLength }
                return $0.candidate.displayName < $1.candidate.displayName
            }
            .prefix(maxCount)
            .map(\.candidate)
    }
}
