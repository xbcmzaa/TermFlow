import Foundation
import Testing
@testable import TermFlow

// MARK: - TF-COMPLETION-02：Shell 上下文 / 参数与短选项组合 / 动态候选 / 原生桥

private enum Completion02Fixtures {
    /// 生产补全实例：命令知识库 + 参数知识库（arguments.json）
    static let engine = CommandSuggestionEngine(
        specs: ShellCandidateCatalog.shared.specs(),
        maxCandidates: 20,
        knowledge: .shared
    )

    static func parse(_ line: String, cursor: Int? = nil,
                      shell: ShellType = .bash) -> CommandContext {
        CommandContextParser.parse(line: line,
                                   cursorOffset: cursor ?? line.utf16.count,
                                   shellType: shell)
    }

    static func suggestions(_ line: String, cursor: Int? = nil) -> [SuggestionCandidate] {
        engine.suggestions(for: parse(line, cursor: cursor))
    }
}

// MARK: - Phase 1：Shell 语法上下文

@Suite("TF-COMPLETION-02 · Shell 语法上下文")
struct ShellSyntaxContextTests {

    @Test("包装命令：sudo / env 赋值 / command / nohup / timeout")
    func wrappers() {
        let sudo = Completion02Fixtures.parse("sudo netstat -ntlp")
        #expect(sudo.completedTokens == ["netstat"])
        #expect(sudo.leadingToken == "-ntlp")
        #expect(sudo.commandPrefixes == ["sudo"])
        #expect(sudo.commandName == "netstat")

        let env = Completion02Fixtures.parse("env FOO=bar docker ps")
        #expect(env.completedTokens == ["docker"])
        #expect(env.leadingToken == "ps")

        let command = Completion02Fixtures.parse("command ls")
        #expect(command.completedTokens == [])
        #expect(command.leadingToken == "ls")
        #expect(Completion02Fixtures.suggestions("command ls").contains { $0.displayName == "ls" })

        let nohup = Completion02Fixtures.parse("nohup python app.py")
        #expect(nohup.completedTokens == ["python"])
        #expect(nohup.leadingToken == "app.py")

        let timeout = Completion02Fixtures.parse("timeout 5 curl -I")
        #expect(timeout.completedTokens == ["curl"])
        #expect(timeout.leadingToken == "-I")
    }

    @Test("全局选项不吞掉子命令：git -C /tmp status")
    func gitGlobalOption() {
        let context = Completion02Fixtures.parse("git -C /tmp status")
        #expect(context.completedTokens == ["git", "-C", "/tmp"])
        #expect(context.leadingToken == "status")

        let names = Completion02Fixtures.suggestions("git -C /tmp stat").map(\.displayName)
        #expect(names.contains("status"), "git -C 后仍应识别子命令，实际 \(names)")
    }

    @Test("管道 / 列表 / 子 shell 切分：后一个命令不污染前一个命令")
    func operators() {
        let pipe = Completion02Fixtures.parse("ls -la | grep test")
        #expect(pipe.completedTokens == ["grep"])
        #expect(pipe.leadingToken == "test")
        #expect(pipe.syntaxKind == .pipeline)

        let andOr = Completion02Fixtures.parse("git status && git log")
        #expect(andOr.completedTokens == ["git"])
        #expect(andOr.leadingToken == "log")
        #expect(andOr.syntaxKind == .andOr)

        let list = Completion02Fixtures.parse("cd /tmp; ls")
        #expect(list.completedTokens == [])
        #expect(list.leadingToken == "ls")
        #expect(list.syntaxKind == .list)

        let line = "( cd /tmp && ls )"
        let cursor = line.range(of: ")")!.lowerBound.utf16Offset(in: line)
        let subshell = Completion02Fixtures.parse(line, cursor: cursor)
        #expect(subshell.completedTokens == ["ls"])
        #expect(subshell.syntaxKind == .subshell)

        // 重定向里的 & 不是后台分隔符
        let redirect = Completion02Fixtures.parse("ls 2>&1")
        #expect(redirect.completedTokens == ["ls"])
        #expect(redirect.leadingToken == "2>&1")
    }

    @Test("引号与转义：路径/空格不破坏上下文")
    func quotesAndEscapes() {
        let closed = Completion02Fixtures.parse("cat \"my file.txt\"")
        #expect(closed.completedTokens == ["cat"])
        #expect(closed.leadingToken == "my file.txt")
        #expect(closed.leadingQuoteForm == .none)

        let open = Completion02Fixtures.parse("cat \"my fi")
        #expect(open.leadingToken == "my fi")
        #expect(open.leadingQuoteForm == .double)

        let single = Completion02Fixtures.parse("cat 'my fi")
        #expect(single.leadingQuoteForm == .single)

        let escaped = Completion02Fixtures.parse("cat my\\ file.txt")
        #expect(escaped.completedTokens == ["cat"])
        #expect(escaped.leadingToken == "my file.txt")
    }

    @Test("光标位于 token 中间：只解析光标前缀，不依赖整行末尾")
    func cursorInMiddle() {
        let line = "git checkout feature"
        let cursor = line.range(of: "feature")!.lowerBound.utf16Offset(in: line) + 3
        let context = Completion02Fixtures.parse(line, cursor: cursor)
        #expect(context.completedTokens == ["git", "checkout"])
        #expect(context.leadingToken == "fea")
    }

    @Test("Shell 类型透传：bash / zsh / unknown")
    func shellType() {
        #expect(Completion02Fixtures.parse("ls -", shell: .bash).shellType == .bash)
        #expect(Completion02Fixtures.parse("ls -", shell: .zsh).shellType == .zsh)
        #expect(Completion02Fixtures.parse("ls -", shell: .unknown).shellType == .unknown)
    }
}

// MARK: - Phase 2/3：选项、短选项组合、长选项、选项值

@Suite("TF-COMPLETION-02 · 参数与短选项组合")
struct ArgumentAndShortOptionTests {

    private func candidates(_ line: String) -> [SuggestionCandidate] {
        Completion02Fixtures.suggestions(line)
    }

    @Test("netstat - → 展示可用短选项（含中文说明）")
    func netstatBareDash() {
        let list = candidates("netstat -")
        let names = list.map(\.displayName)
        for expected in ["-a", "-t", "-u", "-l", "-n", "-p"] {
            #expect(names.contains(expected), "netstat - 缺 \(expected)：\(names)")
        }
        #expect(list.contains { $0.displaySummary.contains("TCP") })
        #expect(list.allSatisfy { $0.displayCategoryLabel == "短选项" || $0.displayCategoryLabel == "长选项" })
    }

    @Test("netstat -n → 识别 -n，提示仍可追加（插入 -nt）")
    func netstatSingleFlag() {
        let list = candidates("netstat -n")
        #expect(list.first?.displayName == "-n")
        #expect(list.first?.matchKind == .exact)

        let t = list.first { $0.displayName == "-t" }
        #expect(t != nil, "-t 应作为可追加选项出现")
        #expect(t?.effectiveInsertText == "-nt", "插入文本应为完整组合 -nt")
        #expect(t?.displaySummary.contains("-nt") == true, "说明应带组合示例")
    }

    @Test("netstat -nt → 已用 n/t 被过滤，追加候选为 -nt<x>")
    func netstatTwoFlags() {
        let list = candidates("netstat -nt")
        let names = list.map(\.displayName)
        #expect(!names.contains("-n"), "不应重复推荐已使用的 -n：\(names)")
        #expect(!names.contains("-t"), "不应重复推荐已使用的 -t：\(names)")

        let l = list.first { $0.displayName == "-l" }
        #expect(l?.effectiveInsertText == "-ntl")
    }

    @Test("netstat -ntl → 识别三个已用选项")
    func netstatThreeFlags() {
        let list = candidates("netstat -ntl")
        let names = list.map(\.displayName)
        #expect(!names.contains("-n"))
        #expect(!names.contains("-t"))
        #expect(!names.contains("-l"))
        #expect(list.first { $0.displayName == "-p" }?.effectiveInsertText == "-ntlp")
    }

    @Test("netstat -ntlp → 完整组合识别，不重复推荐")
    func netstatFullCluster() {
        let list = candidates("netstat -ntlp")
        let names = list.map(\.displayName)
        for used in ["-n", "-t", "-l", "-p"] {
            #expect(!names.contains(used), "不应重复推荐 \(used)：\(names)")
        }
        #expect(!list.isEmpty, "仍应给出可追加选项")
        #expect(list.contains { $0.displaySummary.contains("组合 -ntlp") })
    }

    @Test("netstat 不套用 ss 规则：-4 仅 ss 有")
    func netstatDoesNotBorrowSS() {
        #expect(!candidates("netstat -4").contains { $0.displayName == "-4" })
        #expect(candidates("ss -4").contains { $0.displayName == "-4" })
    }

    @Test("短选项组合接受时只追加差异字节（-n + -t → -nt）")
    func clusterAcceptPayload() {
        let payload = SuggestionController.acceptPayload(leading: "-n", target: "-nt",
                                                         trailingSpace: false)
        #expect(payload == Array("t".utf8))
    }

    @Test("长选项：-- 前缀、--name=value、独立值")
    func longOptions() {
        let prefix = candidates("netstat --nu").map(\.displayName)
        #expect(prefix.contains("--numeric-hosts"))
        #expect(prefix.contains("--numeric-ports"))
        #expect(prefix.contains("--numeric-users"))

        let exact = candidates("netstat --numeric-hosts")
        #expect(exact.first?.displayName == "--numeric-hosts")
        #expect(exact.first?.matchKind == .exact)

        let eq = candidates("curl --request=PO")
        let post = eq.first { $0.displayName == "POST" }
        #expect(post != nil, "--name=value 应出枚举值候选")
        #expect(post?.effectiveInsertText == "--request=POST")

        let separate = candidates("curl -X P").map(\.displayName)
        #expect(separate.contains("POST"))
        #expect(separate.contains("PUT"))
        #expect(!separate.contains("GET"), "值前缀 P 应过滤 GET")
    }

    @Test("选项值类型：端口 / 布尔 / 数字不误当普通字符串")
    func valueTypes() {
        let ports = candidates("ssh -p 2")
        #expect(ports.first?.displayName == "22")
        #expect(ports.first?.argumentValue?.valueType == .port)

        let bool = candidates("git log --stat")
        #expect(bool.first?.displayName == "--stat")

        let number = candidates("ping -c 1")
        #expect(number.isEmpty, "数字值没有静态候选，应交给用户输入")

        // 空 token 的静态枚举值位置：应立即可见（控制器 hasStaticValueCandidates 放行）
        let methods = candidates("curl -X ").map(\.displayName)
        #expect(methods.contains("GET"))
        #expect(methods.contains("POST"))
        let families = candidates("netstat -A ").map(\.displayName)
        #expect(families.contains("inet"))
        #expect(families.contains("inet6"))
    }

    @Test("子命令候选：systemctl / docker / git")
    func subcommands() {
        #expect(candidates("systemctl rest").contains { $0.displayName == "restart" })
        #expect(candidates("docker st").map(\.displayName).contains("start"))
        #expect(candidates("docker st").map(\.displayName).contains("stop"))
        #expect(candidates("git sw").contains { $0.displayName == "switch" })
        #expect(candidates("docker p").map(\.displayName).contains("ps"))
        // 参数知识库补充命令（主知识库未收录）：kubectl
        #expect(candidates("kubectl g").contains { $0.displayName == "get" })
    }

    @Test("任务书验收命令：docker / git / ssh / curl / tar")
    func acceptanceCommands() {
        #expect(candidates("docker").contains { $0.displayName == "docker" })
        #expect(candidates("git").contains { $0.displayName == "git" })
        #expect(candidates("docker ps").contains { $0.displayName == "ps" })
        #expect(candidates("ssh -p").contains { $0.displayName == "-p" })
        #expect(candidates("curl -").map(\.displayName).contains("-X"))
        #expect(candidates("tar -").map(\.displayName).contains("-x"))
    }

    @Test("选项元数据：可重复 / 互斥 / 依赖 / 中文说明可表达")
    func optionMetadata() throws {
        let specURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/TermFlow/Resources/CommandSpecs/arguments.json")
        let data = try Data(contentsOf: specURL)
        struct File: Decodable { let commands: [ArgumentCommandSpec] }
        let commands = try JSONDecoder().decode(File.self, from: data).commands
        let netstat = try #require(commands.first { $0.name == "netstat" })
        let options = try #require(netstat.options)
        #expect(options.contains { $0.name == "-n" && $0.summary.contains("不解析") })
        #expect(options.contains { $0.name == "-A" && $0.requiresValue })
        let curl = try #require(commands.first { $0.name == "curl" })
        #expect(curl.options?.contains { $0.name == "-H" && $0.isRepeatable } == true)
        #expect(curl.options?.contains { $0.name == "--request" && $0.values?.isEmpty == false } == true)
    }
}

// MARK: - Phase 5/6：动态值判定与解析

@Suite("TF-COMPLETION-02 · 动态参数值")
struct DynamicArgumentCompletionTests {

    @Test("触发判定：service / container / image / branch / host")
    func dynamicKinds() {
        func kind(_ line: String) -> RemoteCandidate.Kind? {
            RemoteCompletionTrigger.kind(for: Completion02Fixtures.parse(line))
        }
        #expect(kind("systemctl restart nginx") == .service)
        #expect(kind("docker start web") == .container)
        #expect(kind("docker pull nginx") == .image)
        #expect(kind("git switch main") == .branch)
        #expect(kind("ssh prod") == .host)
        #expect(kind("git -C /tmp") == .path)
        // SysV 顺序：service <name>（有子命令但当前前缀不匹配 → 位置参数）
        #expect(kind("service ngin") == .service)
        // scp/rsync：本地路径与 user@host:path 区分
        #expect(kind("scp /tmp/fi") == .path)
        #expect(kind("scp prod:") == .host)
        // 引号内带空格路径
        #expect(kind("cat \"/etc/my fi") == .path)
    }

    @Test("不触发：选项位置 / 无值类型 / 越界位置 / 未知命令")
    func noFalseDynamic() {
        func kind(_ line: String) -> RemoteCandidate.Kind? {
            RemoteCompletionTrigger.kind(for: Completion02Fixtures.parse(line))
        }
        #expect(kind("ls -la") == nil)
        #expect(kind("docker ps -f /va") == nil)
        #expect(kind("cd /va second") == nil)
        #expect(kind("zzzz /va") == nil)
    }

    @Test("解析：systemctl / service / docker / kubectl / git / 用户")
    func parsers() {
        let services = RemoteSuggestionParser.services(
            from: "nginx.service enabled\nssh.service disabled\n")
        #expect(services.map(\.displayName) == ["nginx", "ssh"])

        let sysv = RemoteSuggestionParser.services(from: " [ + ]  cron\n [ - ]  rsync\n")
        #expect(sysv.map(\.displayName) == ["cron", "rsync"])

        let containers = RemoteSuggestionParser.containers(
            from: "web\tnginx:latest\tUp 2 hours\ndb\tpostgres:16\tExited\n")
        #expect(containers.map(\.displayName) == ["web", "db"])
        #expect(containers.first?.summary.contains("nginx:latest") == true)

        let pods = RemoteSuggestionParser.containers(from: "pod/api-7d9f\npod/web-1\n")
        #expect(pods.map(\.displayName) == ["api-7d9f", "web-1"])

        let images = RemoteSuggestionParser.images(from: "nginx:latest\nredis:7\n<none>:<none>\n")
        #expect(images.map(\.displayName) == ["nginx:latest", "redis:7"])

        let branches = RemoteSuggestionParser.branches(
            from: "main\nfeature/login\norigin/main\norigin/HEAD\n")
        #expect(branches.map(\.displayName) == ["main", "feature/login", "origin/main"])
        #expect(branches.last?.summary == "远程分支")

        let users = RemoteSuggestionParser.users(from: "root\nnginx\n")
        #expect(users.map(\.displayName) == ["root", "nginx"])
    }

    @Test("只读查询模板：不修改远端配置、无写操作")
    func readonlyTemplates() {
        let service = RemoteCommandTemplate.serviceListCommand(for: "systemctl")
        #expect(service.contains("list-unit-files"))
        #expect(!service.contains("systemctl start"))

        let container = RemoteCommandTemplate.containerListCommand(for: "docker")
        #expect(container.contains("docker ps -a"))
        #expect(!container.contains("docker rm"))

        let branch = RemoteCommandTemplate.branchListCommand(workingDirectory: "/srv/app")
        #expect(branch?.contains("git for-each-ref") == true)
        #expect(branch?.contains("cd '/srv/app'") == true)

        #expect(RemoteSuggestionParser.existingCommandNames(from: "/bin/ls\n/usr/bin/git\n")
                == Set(["ls", "git"]))
    }

    @Test("动态候选来源标注与图标")
    func candidatePresentation() {
        let candidate = SuggestionCandidate.makeRemote(
            RemoteCandidate(kind: .service, displayName: "nginx", insertText: "nginx", summary: "服务"),
            token: "ng", parentCommand: "systemctl")
        #expect(candidate.displayCategoryLabel == "服务")
        #expect(candidate.displayIcon == "gearshape.2")
        #expect(candidate.displayName == "nginx")
    }
}

// MARK: - Phase 4：Bash / Zsh 原生补全受控桥

@Suite("TF-COMPLETION-02 · Bash/Zsh 原生桥")
struct NativeCompletionBridgeTests {

    @Test("Bash：compgen 非交互、无 rc/profile")
    func bashTemplate() throws {
        let command = try #require(
            RemoteCommandTemplate.nativeCommandListCommand(shell: .bash, prefix: "git"))
        #expect(command.contains("compgen -c"))
        #expect(command.contains("--noprofile"))
        #expect(command.contains("--norc"))
        #expect(!command.contains(".bashrc"))
        #expect(command.contains("sort -u"))
    }

    @Test("Zsh：zsh -f 跳过启动文件")
    func zshTemplate() throws {
        let command = try #require(
            RemoteCommandTemplate.nativeCommandListCommand(shell: .zsh, prefix: "git"))
        #expect(command.contains("zsh -f -c"))
        #expect(!command.contains(".zshrc"))
        #expect(command.contains("commands"))
    }

    @Test("不支持 / 不安全：unknown shell 与 shell 元字符")
    func safety() {
        #expect(RemoteCommandTemplate.nativeCommandListCommand(shell: .unknown, prefix: "ls") == nil)
        #expect(RemoteCommandTemplate.nativeCommandListCommand(shell: .bash, prefix: "a;rm") == nil)
        #expect(RemoteCommandTemplate.nativeCommandListCommand(shell: .zsh, prefix: "a$(rm)") == nil)
    }

    @Test("原生结果解析：去路径、去重、限制数量")
    func parseNative() {
        let candidates = RemoteSuggestionParser.nativeCommands(
            from: "/usr/bin/git\n/usr/local/bin/git\ngit-lfs\n.\n")
        #expect(candidates.map(\.displayName) == ["git", "git-lfs"])
        #expect(candidates.allSatisfy { $0.kind == .command })
    }

    @Test("原生候选展示：Shell 原生标签")
    func nativePresentation() {
        let candidate = SuggestionCandidate.makeRemote(
            RemoteCandidate(kind: .command, displayName: "rg", insertText: "rg",
                            summary: "Shell 原生命令"),
            token: "r", parentCommand: nil, source: .native)
        #expect(candidate.displayCategoryLabel == "Shell 原生")
        #expect(candidate.displayIcon == "terminal")
        #expect(candidate.source == .native)
    }
}

// MARK: - Phase 7/8：交互安全、性能与回退

@Suite("TF-COMPLETION-02 · 交互与性能")
struct CompletionInteractionSafetyTests {

    @Test("接受候选只追加文本，绝不执行命令（无换行）")
    func acceptNeverExecutes() {
        let payload = SuggestionController.acceptPayload(leading: "-ntl",
                                                         target: "-ntlp",
                                                         trailingSpace: true)
        #expect(payload == Array("p ".utf8))
        #expect(!payload.contains(0x0A))
        #expect(!payload.contains(0x0D))
    }

    @Test("未知命令 / 无知识库回退为空候选，不阻塞")
    func fallback() {
        let legacy = CommandSuggestionEngine(specs: ShellCandidateCatalog.shared.specs(),
                                             maxCandidates: 10, knowledge: .empty)
        let context = Completion02Fixtures.parse("netstat -ntlp")
        #expect(legacy.suggestions(for: context).isEmpty,
                "参数知识库未加载时应回退，而不是崩溃或硬凑")
        #expect(Completion02Fixtures.suggestions("zzzz -x").isEmpty)
    }

    @Test("性能：短选项组合解析逐键亚毫秒级（500 次）")
    func performance() {
        let context = Completion02Fixtures.parse("netstat -ntlp")
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for _ in 0..<500 {
                _ = Completion02Fixtures.engine.suggestions(for: context)
            }
        }
        #expect(elapsed < .seconds(1), "500 次查询应远低于 1s，实际 \(elapsed)")
    }
}
