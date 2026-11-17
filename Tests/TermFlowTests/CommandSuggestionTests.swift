import Testing
import Foundation
@testable import TermFlow

// MARK: - 命令补全 P1：知识库 / 上下文解析 / 匹配与排序
// 任务书 Phase 1 验收：输入 ls 正确显示 ls、lsof、lsblk、lscpu 等候选。

@Suite("命令补全·知识库")
struct CommandSpecRepositoryTests {

    @Test("内置知识库加载完整（任务书 3.1 清单 + security 扩充，字段健全无重复）")
    func builtinCatalogIntegrity() {
        let specs = CommandSpecRepository.loadBuiltins()
        // 任务书 3.1 清单 72 条 + v0.27.3 security 扩充 34 条（安全运营/整改/运维刚需）
        #expect(specs.count == 106, "知识库应为 106 条，当前 \(specs.count)")
        let problems = CommandSpecRepository.invalidEntries(in: specs)
        #expect(problems.isEmpty, "数据问题：\(problems)")

        // 五个分类全覆盖
        let categories = Set(specs.map(\.category))
        #expect(categories == Set(CommandCategory.allCases))

        // 任务书 3.1 明确点名的抽样核对 + v0.27.3 security 新增抽样
        for name in ["ls", "lsof", "lsblk", "lscpu", "lsmod", "lspci", "lsusb",
                     "systemctl", "journalctl", "docker-compose", "traceroute", "xargs",
                     "kill", "tmux", "chmod", "openssl", "nmap", "tcpdump", "sha256sum"] {
            #expect(specs.contains { $0.name == name }, "知识库缺命令：\(name)")
        }
        // 需要远程验证的命令已正确标注（v0.27.3 新增：服务器常缺失的安全排查工具）
        let remoteRequired = Set(specs.filter(\.requiresRemoteValidation).map(\.name))
        #expect(remoteRequired.isSuperset(of: ["systemctl", "service", "journalctl", "docker", "podman",
                                                "nmap", "tcpdump", "mtr", "tmux"]))
        #expect(!remoteRequired.contains("ls"), "基础命令不应要求远程验证")
    }

    @Test("JSON 解析缺省字段兼容（aliases/keywords 省略不崩）")
    func decodeTolerant() throws {
        let json = """
        {"commands":[{"name":"demo","summary":"演示","category":"basic"}]}
        """
        let data = try #require(json.data(using: .utf8))
        struct File: Codable { let commands: [CommandSpec] }
        let specs = try JSONDecoder().decode(File.self, from: data).commands
        #expect(specs.count == 1)
        #expect(specs[0].aliases.isEmpty)
        #expect(specs[0].keywords.isEmpty)
        #expect(!specs[0].requiresRemoteValidation)
        #expect(specs[0].effectiveInsertText == "demo")
    }
}

@Suite("命令补全·上下文解析")
struct CommandContextParserTests {

    @Test("光标在行尾：正在输入的 token 为前缀")
    func trailingInput() {
        let ctx = CommandContextParser.parse(line: "ls", cursorOffset: 2)
        #expect(ctx.leadingToken == "ls")
        #expect(ctx.completedTokens.isEmpty)
        #expect(ctx.isAtCommandPosition)
    }

    @Test("光标在 token 中间：只取光标前缀")
    func midTokenCursor() {
        let ctx = CommandContextParser.parse(line: "docker ps -n", cursorOffset: 3)
        #expect(ctx.leadingToken == "doc", "光标在 doc|ker 中间，前缀应只到光标")
        #expect(ctx.completedTokens.isEmpty)
    }

    @Test("多空格与已完成 token 切分")
    func completedTokens() {
        // "docker   ps  --tail"：0..5 docker / 6..8 三空格 / 9..10 ps / 11..12 两空格 / 13..18 --tail
        let ctx = CommandContextParser.parse(line: "docker   ps  --tail", cursorOffset: 19)
        #expect(ctx.completedTokens == ["docker", "ps"])
        #expect(ctx.leadingToken == "--tail")
        #expect(!ctx.isAtCommandPosition)
    }

    @Test("光标落在空白：无正在输入的 token")
    func cursorOnWhitespace() {
        let ctx = CommandContextParser.parse(line: "docker ps ", cursorOffset: 10)
        #expect(ctx.leadingToken.isEmpty)
        #expect(ctx.completedTokens == ["docker", "ps"])
    }

    @Test("光标越界钳制与中文输入")
    func clampingAndCJK() {
        // 中文命令行场景：UTF-16 偏移由调用方（buffer 重建）提供
        let line = "echo 你好"
        let ctx = CommandContextParser.parse(line: line, cursorOffset: 999)
        #expect(ctx.cursorOffset == line.utf16.count)
        #expect(ctx.completedTokens == ["echo"])
        #expect(ctx.leadingToken == "你好")
        // 光标停在中文中间（'你' 之后）：前缀只含 '你'
        let mid = CommandContextParser.parse(line: line, cursorOffset: 6)
        #expect(mid.leadingToken == "你")
        #expect(mid.completedTokens == ["echo"])
    }

    // MARK: - 引号感知（P5+ 补强：远程路径补全需要引号上下文）

    @Test("引号内空格不切分：leading 为引号内内容并记录引号形式")
    func quotedLeadingToken() {
        // cd "my dir ←光标在未闭合双引号内
        let unclosed = CommandContextParser.parse(line: "cd \"my dir", cursorOffset: 10)
        #expect(unclosed.completedTokens == ["cd"], "引号内空格不应切分出新 token")
        #expect(unclosed.leadingToken == "my dir")
        #expect(unclosed.leadingQuoteForm == .double)
        #expect(unclosed.isAtCommandPosition == false)

        // 单引号同理
        let single = CommandContextParser.parse(line: "cat '/var/lo", cursorOffset: 12)
        #expect(single.completedTokens == ["cat"])
        #expect(single.leadingToken == "/var/lo")
        #expect(single.leadingQuoteForm == .single)
    }

    @Test("已闭合引号：completed 剥引号；闭合后空白归零 leading")
    func quotedCompletedTokens() {
        // cat 'a b.txt' mo：第二 token 完整闭合（含空格），行尾光标在 mo 后
        let ctx = CommandContextParser.parse(line: "cat 'a b.txt' mo", cursorOffset: 16)
        #expect(ctx.completedTokens == ["cat", "a b.txt"])
        #expect(ctx.leadingToken == "mo")
        #expect(ctx.leadingQuoteForm == .none)

        // 光标紧跟闭合引号（未出空格）：仍是同一 token 的尾部（shell 拼接语义）
        let glued = CommandContextParser.parse(line: "cat 'a'", cursorOffset: 7)
        #expect(glued.completedTokens == ["cat"])
        #expect(glued.leadingToken == "a")

        // 引号闭合后光标在空白之后：无正在输入的 token
        let trailing = CommandContextParser.parse(line: "cat 'a' ", cursorOffset: 8)
        #expect(trailing.completedTokens == ["cat", "a"])
        #expect(trailing.leadingToken.isEmpty)
        #expect(trailing.leadingQuoteForm == .none)

        // POSIX 拼接："ab"c → 单 token "abc"；'it'\''s → "it's"
        let glued2 = CommandContextParser.parse(line: "echo \"ab\"c", cursorOffset: 10)
        #expect(glued2.completedTokens == ["echo"])
        #expect(glued2.leadingToken == "abc")
        let escaped = CommandContextParser.parse(line: "echo 'it'\\''s", cursorOffset: 13)
        #expect(escaped.leadingToken == "it's")
    }

    @Test("双引号内反斜杠转义对按字面收集；引号内中文不切分")
    func quotedEscapes() {
        let ctx = CommandContextParser.parse(line: "cat \"a\\\"b 文件", cursorOffset: 15)
        #expect(ctx.completedTokens == ["cat"])
        #expect(ctx.leadingToken == "a\"b 文件", "转义引号按字面进入 token（含引号字符将被安全层拒绝补全）")
        #expect(ctx.leadingQuoteForm == .double)
    }
}

@Suite("命令补全·匹配与排序")
struct CommandMatcherTests {

    private let engine = CommandSuggestionEngine.builtins()

    /// 任务书 Phase 1 验收标准
    @Test("输入 ls → ls/lsof/lsblk/lscpu/lsmod/lspci 依次命中，ls 居首")
    func acceptanceLS() {
        let candidates = engine.commandSuggestions(for: "ls")
        let names = candidates.map(\.spec.name)
        #expect(names.first == "ls", "完全匹配应排第一，实际 \(names)")
        #expect(Set(names.prefix(6)) == ["ls", "lsof", "lsblk", "lscpu", "lsmod", "lspci"],
               "前 6 应为任务书指定候选，实际 \(names)")
        // 匹配方式与高亮
        #expect(candidates.first?.matchKind == .exact)
        #expect(candidates[1].matchKind == .prefix)
        #expect(candidates[1].highlightRanges == [0..<2], "lsof 应高亮前缀 ls")
    }

    @Test("输入 lsof → 精确匹配排第一")
    func exactMatch() {
        let candidates = engine.commandSuggestions(for: "lsof")
        #expect(candidates.first?.spec.name == "lsof")
        #expect(candidates.first?.matchKind == .exact)
        #expect(candidates.first?.highlightRanges == [0..<4])
    }

    @Test("模糊匹配：dker → docker（子序列 + 高亮区间正确）")
    func fuzzyMatch() {
        let candidates = engine.commandSuggestions(for: "dker")
        #expect(candidates.contains { $0.spec.name == "docker" && $0.matchKind == .fuzzy })
        if let docker = candidates.first(where: { $0.spec.name == "docker" }) {
            // d(0) k(3) e(4) r(5) → 相邻 3,4,5 合并
            #expect(docker.highlightRanges == [0..<1, 3..<6])
        }
    }

    @Test("别名匹配：netcat → nc（alias 前缀）")
    func aliasMatch() {
        let candidates = engine.commandSuggestions(for: "netca")
        #expect(candidates.contains { $0.spec.name == "nc" && $0.matchKind == .aliasPrefix })
        // compose 别名命中 docker-compose
        let compose = engine.commandSuggestions(for: "compose")
        #expect(compose.contains { $0.spec.name == "docker-compose" && $0.matchKind == .aliasPrefix })
    }

    @Test("中文关键词搜索：内存 → free")
    func chineseKeyword() {
        let candidates = engine.commandSuggestions(for: "内存")
        #expect(candidates.contains { $0.spec.name == "free" && $0.matchKind == .keyword })
    }

    @Test("排序稳定：同输入两次结果一致；上限生效")
    func stabilityAndLimit() {
        let a = engine.commandSuggestions(for: "l")
        let b = engine.commandSuggestions(for: "l")
        #expect(a.map(\.spec.name) == b.map(\.spec.name))
        #expect(a.count <= engine.maxCandidates, "候选数不应超过上限")
        let limited = CommandSuggestionEngine(specs: CommandSpecRepository.loadBuiltins(),
                                              maxCandidates: 3)
        #expect(limited.commandSuggestions(for: "l").count == 3)
    }

    @Test("空白输入不出候选；候选上限最小为 1")
    func emptyQueryGuard() {
        #expect(engine.commandSuggestions(for: "").isEmpty)
        #expect(engine.commandSuggestions(for: "   ").isEmpty)
        let one = CommandSuggestionEngine(specs: [], maxCandidates: 0)
        #expect(one.maxCandidates >= 1)
    }

    @Test("引擎按上下文三级分派：命令/子命令位置出，普通参数值位置不出（P4 契约）")
    func contextDispatch() {
        // 光标在首命令位置 → 出候选
        let atCommand = CommandContextParser.parse(line: "ls", cursorOffset: 2)
        #expect(!engine.suggestions(for: atCommand).isEmpty)
        // 第二 token = 子命令位置（P4）→ 出子命令候选，不再是 P1 时代的空
        let atSubcommand = CommandContextParser.parse(line: "docker p", cursorOffset: 8)
        let subs = engine.suggestions(for: atSubcommand)
        #expect(!subs.isEmpty, "docker p 应出子命令候选")
        #expect(subs.allSatisfy { $0.subcommand != nil })
        // 普通参数值位置（无子命令知识、非 "-" token）→ 不出候选（P5 远程路径接手）
        let atValue = CommandContextParser.parse(line: "cd /va", cursorOffset: 6)
        #expect(engine.suggestions(for: atValue).isEmpty)
        // 空行不出（“至少 1 个有效字符后显示”）
        let blank = CommandContextParser.parse(line: "", cursorOffset: 0)
        #expect(engine.suggestions(for: blank).isEmpty)
    }

    @Test("性能预算：单次匹配远低于 20ms（任务书 9.1）")
    func performanceBudget() {
        let specs = CommandSpecRepository.loadBuiltins()
        let start = CFAbsoluteTimeGetCurrent()
        for _ in 0..<1000 {
            _ = CommandMatcher.candidates(for: "ls", in: specs)
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        #expect(elapsed < 1.0, "1000 次匹配应在 1s 内（单次 20ms 预算），实测 \(elapsed)s")
    }
}