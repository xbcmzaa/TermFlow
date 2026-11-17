import Testing
import Foundation
@testable import TermFlow

// MARK: - P4：子命令与参数补全
//
// 任务书 Phase 4 验收：docker → 子命令；docker ps → 参数；
// ls - → 参数；systemctl → start/stop/status…；上下文切换不出现无关候选。

@Suite("命令补全·子命令与参数（P4）")
struct SubcommandOptionTests {

    private let engine = CommandSuggestionEngine.builtins(maxCandidates: 12)

    private func suggestions(line: String, cursor: Int) -> [SuggestionCandidate] {
        engine.suggestions(for: CommandContextParser.parse(line: line, cursorOffset: cursor))
    }

    // MARK: - 子命令位置（第二 token）

    @Test("docker → 子命令候选（ps/images/logs/exec…）")
    func dockerSubcommands() {
        // 空白 token 不触发（任务书 §8.3：至少 1 个有效字符后显示）
        #expect(suggestions(line: "docker ", cursor: 7).isEmpty,
                "空 token 不应自动弹候选")
        let list = suggestions(line: "docker p", cursor: 8)
        let names = list.map(\.displayName)
        #expect(names.contains("ps") && names.contains("pull") && names.contains("push"),
                "docker p 应出 ps/pull/push，实际 \(names)")
        #expect(list.allSatisfy { $0.subcommand != nil }, "第二 token 应全部是子命令候选")

        // 前缀过滤：docker st → start/stop/stats
        let st = suggestions(line: "docker st", cursor: 9).map(\.displayName)
        #expect(st.prefix(3).sorted() == ["start", "stats", "stop"].sorted(),
                "docker st 应命中 start/stats/stop，实际 \(st)")

        // 精确命中排第一
        let exact = suggestions(line: "docker ps", cursor: 9)
        #expect(exact.first?.matchKind == .exact)
        #expect(exact.first?.displayName == "ps")
    }

    @Test("git → 子命令（status/log/branch/checkout…）")
    func gitSubcommands() {
        // git 子命令 18 条 > maxCount(12)：分前缀验证核心命令
        for (prefix, expected) in [("s", "status"), ("lo", "log"), ("b", "branch"),
                                   ("ch", "checkout"), ("pu", "pull"), ("pus", "push"),
                                   ("co", "commit")] {
            let line = "git \(prefix)"
            let names = suggestions(line: line, cursor: line.count).map(\.displayName)
            #expect(names.contains(expected), "git \(prefix) 缺 \(expected)：\(names)")
        }
    }

    @Test("systemd 服务控制 → start/stop/status/enable/disable（任务书 §四 示例）")
    func systemdSubcommands() {
        // 13 个子命令 > maxCount(12)：分前缀验证（覆盖任务书全部示例）
        for (prefix, expected) in [("s", "status"), ("st", "start"), ("sto", "stop"),
                                   ("r", "restart"), ("e", "enable"), ("d", "disable")] {
            let line = "systemctl \(prefix)"
            let names = suggestions(line: line, cursor: line.count).map(\.displayName)
            #expect(names.contains(expected), "\(line) 缺 \(expected)：\(names)")
        }
        // 说明可用（中文）
        let status = suggestions(line: "systemctl status", cursor: 16).first
        #expect(status?.displaySummary.isEmpty == false)
    }

    // MARK: - 参数位置（"-" 开头 token）

    @Test("ls - → 参数候选（任务书 §4.1 示例：-l/-a/-h/-R/-t/-S）")
    func lsOptions() {
        let names = suggestions(line: "ls -", cursor: 4).map(\.displayName)
        for expected in ["-l", "-a", "-h", "-R", "-t", "-S"] {
            #expect(names.contains(expected), "ls 参数缺 \(expected)")
        }
        #expect(names.allSatisfy { $0.hasPrefix("-") }, "参数候选必须以 - 开头")

        // 前缀收敛：ls -h → -h 精确第一
        let h = suggestions(line: "ls -h", cursor: 5)
        #expect(h.first?.displayName == "-h")
        #expect(h.first?.matchKind == .exact)
    }

    @Test("docker ps → 合并子命令参数与父命令参数")
    func dockerSubcommandOptions() {
        // docker ps - → ps 的参数（-a/-q/--format）+ 父命令参数（-H）
        let names = suggestions(line: "docker ps -", cursor: 11).map(\.displayName)
        #expect(names.contains("-a"), "docker ps 的 -a 缺失")
        #expect(names.contains("--format"), "docker ps 的 --format 缺失")
        #expect(names.contains("-H"), "应合并父命令参数 -H")
    }

    @Test("grep - → 参数（-r/-i/-n/-v/-E/-A…）")
    func grepOptions() {
        let names = suggestions(line: "grep -", cursor: 6).map(\.displayName)
        for expected in ["-r", "-i", "-n", "-v", "-E", "-A"] {
            #expect(names.contains(expected), "grep 参数缺 \(expected)")
        }
    }

    @Test("journalctl -u 等长参数与 curl/ssh 参数")
    func longOptions() {
        // "journalctl -" 长 12（journalctl 为 10 个字母），光标须在行尾才处于参数位置
        let journal = suggestions(line: "journalctl -", cursor: 12).map(\.displayName)
        #expect(journal.contains("-u") && journal.contains("-f") && journal.contains("--since"),
                "journalctl 参数缺项，实际 \(journal)")
        let curl = suggestions(line: "curl -X", cursor: 7)
        #expect(curl.first?.displayName == "-X", "curl -X 应精确命中")
        let ssh = suggestions(line: "ssh -", cursor: 5).map(\.displayName)
        #expect(ssh.contains("-p") && ssh.contains("-i") && ssh.contains("-L"))
    }

    // MARK: - 上下文正确性（不出现无关候选）

    @Test("无知识库的命令/未知位置 → 空候选（不硬凑）")
    func noFalseCandidates() {
        // cd 不在子命令位置出东西（无 subcommands 数据）
        #expect(suggestions(line: "cd ", cursor: 3).isEmpty)
        // 未知命令
        #expect(suggestions(line: "zzzz ", cursor: 5).isEmpty)
        // 参数位置的非参数 token（普通路径位置）→ P4 阶段为空（P5 远程路径接手）
        #expect(suggestions(line: "ls /va", cursor: 7).isEmpty)
        // 命令位置（P1 行为回归）：docker 仍出命令候选
        let cmd = suggestions(line: "docker", cursor: 6)
        #expect(cmd.first?.displayName == "docker" && cmd.first?.subcommand == nil)
    }

    @Test("填入目标：子命令填子命令名，参数填参数名")
    func insertTargets() {
        let sub = suggestions(line: "docker st", cursor: 9).first
        #expect(sub?.effectiveInsertText == "start" || sub?.effectiveInsertText == "stats"
                || sub?.effectiveInsertText == "stop")
        let opt = suggestions(line: "ls -h", cursor: 5).first
        #expect(opt?.effectiveInsertText == "-h")
        // 完整命令候选仍填 insertText
        let plain = engine.suggestions(
            for: CommandContextParser.parse(line: "ls", cursorOffset: 2)).first
        #expect(plain?.effectiveInsertText == "ls")
    }

    @Test("高亮基准切换：子命令命中高亮子命令名而非父命令名")
    func highlightBasis() {
        // git che → checkout 前缀命中：高亮区间应作用于 "checkout"
        let checkout = suggestions(line: "git che", cursor: 7).first { $0.displayName == "checkout" }
        #expect(checkout?.highlightRanges == [0..<3], "che 应高亮在 checkout 前 3 字符")
    }

    @Test("知识库完整性回归：P4 数据加载不破坏 P1 断言")
    func catalogRegression() {
        let specs = CommandSpecRepository.loadBuiltins()
        // 72（任务书 3.1）+ 34（v0.27.3 security 扩充）
        #expect(specs.count == 106)
        let problems = CommandSpecRepository.invalidEntries(in: specs)
        #expect(problems.isEmpty, "数据问题：\(problems)")
        // 子命令/参数数据抽查
        let git = specs.first { $0.name == "git" }
        #expect((git?.subcommands?.count ?? 0) >= 15)
        let docker = specs.first { $0.name == "docker" }
        #expect((docker?.subcommands?.count ?? 0) >= 15)
        let ls = specs.first { $0.name == "ls" }
        #expect((ls?.options?.count ?? 0) >= 8)
    }
}