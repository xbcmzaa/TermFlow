import Testing
import Foundation
@testable import TermFlow

// MARK: - P5：远程补全单元测试
//
// 任务书 §7 红线验证：
//   - 只读命令模板（ls/ps/command -v），用户输入安全检查（元字符拒绝）
//   - 缓存 TTL（目录 10s/进程 3s），不每键一次 SSH
//   - 相对路径仅在 OSC 7 工作目录已知时补全（不猜远端 HOME）

@Suite("命令补全·远程路径与扩展候选（P5）")
struct RemoteCompletionTests {

    // MARK: - Shell 转义与安全

    @Test("单引号转义：普通/含单引号/含空格")
    func shellQuoting() {
        #expect(ShellQuoting.singleQuote("abc") == "'abc'")
        #expect(ShellQuoting.singleQuote("it's") == "'it'\\''s'")
        #expect(ShellQuoting.singleQuote("my file") == "'my file'")
        #expect(ShellQuoting.isSafePrefix("my file/va") == true, "空格是安全前缀（引号内无展开）")
        #expect(ShellQuoting.isSafePrefix("a*b") == false, "通配符拒绝")
        #expect(ShellQuoting.isSafePrefix("a;b") == false, "分号拒绝")
        #expect(ShellQuoting.isSafePrefix("$(x)") == false, "命令替换拒绝")
        #expect(ShellQuoting.isSafePrefix("~") == true, "波浪线安全（模板层显式展开）")
        #expect(ShellQuoting.needsQuoting("my file") == true)
        #expect(ShellQuoting.needsQuoting("/var/log") == false)
    }

    // MARK: - 路径查询模板

    @Test("路径模板：绝对路径/尾斜杠/~/相对路径")
    func pathQueryTemplates() {
        // 绝对路径：cd '/' && ls 'va'*
        let abs = RemoteCommandTemplate.pathQuery(token: "/va", workingDirectory: nil)
        #expect(abs?.command == "cd '/' 2>/dev/null && ls -1dp -- 'va'* 2>/dev/null")
        #expect(abs?.insertPrefix == "/")

        // 尾斜杠（cd /va/ 场景）：列出目录全部内容
        let slash = RemoteCommandTemplate.pathQuery(token: "/va/", workingDirectory: nil)
        #expect(slash?.command == "cd '/va/' 2>/dev/null && ls -1dp -- ''* 2>/dev/null")
        #expect(slash?.insertPrefix == "/va/")

        // ~ 展开：$HOME 引号外（shell 展开），insertPrefix 保留用户输入视角的 ~
        let tilde = RemoteCommandTemplate.pathQuery(token: "~/proj", workingDirectory: nil)
        #expect(tilde?.command == "cd $HOME'/' 2>/dev/null && ls -1dp -- 'proj'* 2>/dev/null")
        #expect(tilde?.insertPrefix == "~/")

        // 相对路径 + 已知工作目录：cd 到 cwd 再列
        let rel = RemoteCommandTemplate.pathQuery(token: "re", workingDirectory: "/home/u")
        #expect(rel?.command == "cd '/home/u/' 2>/dev/null && ls -1dp -- 're'* 2>/dev/null")
        #expect(rel?.insertPrefix == "")

        // 相对路径但无工作目录（OSC 7 未上报）→ 不猜（exec 每次从远端 HOME 起步，猜必错）
        #expect(RemoteCommandTemplate.pathQuery(token: "re", workingDirectory: nil) == nil)

        // OSC 7 file:// 形态归一
        let osc7 = RemoteCommandTemplate.pathQuery(token: "re", workingDirectory: "file://u@h/home/u")
        #expect(osc7?.command == "cd '/home/u/' 2>/dev/null && ls -1dp -- 're'* 2>/dev/null")

        // 危险输入拒绝（红线：元字符不做花式转义，直接不出候选）
        #expect(RemoteCommandTemplate.pathQuery(token: "/va*", workingDirectory: nil) == nil)
        #expect(RemoteCommandTemplate.pathQuery(token: "a;rm", workingDirectory: "/tmp") == nil)
        #expect(RemoteCommandTemplate.pathQuery(token: "", workingDirectory: nil) == nil)
    }

    @Test("工作目录归一：file:// 剥离 / 相对拒绝 / 尾斜杠去重")
    func workingDirectoryNormalization() {
        #expect(RemoteCommandTemplate.normalizedWorkingDirectory("file://user@host/home/u") == "/home/u")
        #expect(RemoteCommandTemplate.normalizedWorkingDirectory("/home/u/") == "/home/u")
        #expect(RemoteCommandTemplate.normalizedWorkingDirectory("/home") == "/home")
        #expect(RemoteCommandTemplate.normalizedWorkingDirectory("relative") == nil, "相对路径不可用")
        #expect(RemoteCommandTemplate.normalizedWorkingDirectory("file://host") == nil)
    }

    // MARK: - 输出解析

    @Test("ls 输出解析：目录尾斜杠/文件/引号行过滤/填入前缀")
    func pathParsing() {
        let output = "hosts/\nresolv.conf\nreadme.md/\nwe\"ird\n"
        let candidates = RemoteSuggestionParser.paths(from: output, insertPrefix: "/etc/")
        let names = candidates.map(\.displayName)
        #expect(names == ["hosts/", "resolv.conf", "readme.md/"], "含引号的异常行应过滤")
        #expect(candidates[0].insertText == "/etc/hosts/")
        #expect(candidates[0].summary == "目录")
        #expect(candidates[1].insertText == "/etc/resolv.conf")
        #expect(candidates[1].summary == "文件")
        // 文件名含空格 → insertText 为裸文本（引号包裹由填入层按用户引号上下文决策）
        let spaced = RemoteSuggestionParser.paths(from: "my file.txt\n", insertPrefix: "/tmp/")
        #expect(spaced.first?.insertText == "/tmp/my file.txt")
    }

    @Test("ps 输出解析：PID+命令名；kill 填 PID / pkill 填命令名")
    func processParsing() {
        let output = "  123 /usr/sbin/sshd\n999 zsh\n"
        let kill = RemoteSuggestionParser.processes(from: output, fillPID: true)
        #expect(kill.map(\.displayName) == ["123 sshd", "999 zsh"])
        #expect(kill.map(\.insertText) == ["123", "999"])
        let pkill = RemoteSuggestionParser.processes(from: output, fillPID: false)
        #expect(pkill.map(\.insertText) == ["sshd", "zsh"])
    }

    @Test("command -v 输出解析：完整路径取 basename；只收命令名")
    func existenceParsing() {
        let output = "/bin/ls\nsh is a shell builtin\n/usr/bin/cat\n"
        let names = RemoteSuggestionParser.existingCommandNames(from: output)
        #expect(names.contains("ls"), "完整路径取 basename")
        #expect(names.contains("cat"), "完整路径取 basename")
        #expect(names.contains("sh"), "说明行首词也计入存在（保守不误杀）")
    }

    // MARK: - 触发判定

    @Test("触发判定：路径/进程/主机；参数与未知位置不触发")
    func triggerKinds() {
        func kind(_ line: String, cursor: Int) -> RemoteCandidate.Kind? {
            RemoteCompletionTrigger.kind(for: CommandContextParser.parse(line: line, cursorOffset: cursor))
        }
        // 路径（任务书 §4.2：cd <dir>/ 与 cat /etc/…）
        #expect(kind("cd /va", cursor: 6) == .path)
        #expect(kind("cat /etc/h", cursor: 10) == .path)
        #expect(kind("tar -xzf arch", cursor: 12) == .path, "深位置参数值仍是路径")
        #expect(kind("grep -i pat /var", cursor: 15) == .path)
        #expect(kind("cd /va sub", cursor: 11) == nil, "cd 只要一个参数（第二参数位不触发）")
        // 进程 / 主机
        #expect(kind("kill 12", cursor: 7) == .process)
        #expect(kind("pkill ssh", cursor: 9) == .process)
        #expect(kind("ssh prod", cursor: 8) == .host)
        #expect(kind("scp prod:", cursor: 9) == .host)
        // 不触发：参数名（- 开头）、未知命令、子命令位置由本地引擎负责
        #expect(kind("ls -l", cursor: 5) == nil, "参数名位置不出远程候选")
        #expect(kind("docker ps", cursor: 10) == nil, "docker 不在远程白名单（本地子命令负责）")
        #expect(kind("zzzz /va", cursor: 8) == nil, "未知命令不触发")
        #expect(kind("cd ", cursor: 3) == nil, "空 token 不触发（至少 1 个有效字符）")
        #expect(kind("ls", cursor: 2) == nil, "命令位置不触发远程（本地命令候选负责）")
    }

    @Test("深位置 valueType 驱动：requiresValue 参数的值按声明类型出候选（P5+）")
    func valueTypeDrivenKinds() {
        let catalog = CommandSpecRepository.loadBuiltins()
        func kind(_ line: String, cursor: Int) -> RemoteCandidate.Kind? {
            RemoteCompletionTrigger.kind(for: CommandContextParser.parse(line: line, cursorOffset: cursor),
                                         catalog: catalog)
        }
        // 知识库声明 valueType 的带值参数（白名单外命令）：
        #expect(kind("git -C /va", cursor: 10) == .path, "git -C 的值是目录")
        #expect(kind("docker run -v /va", cursor: 16) == .path, "docker run -v 的值是路径（子命令参数表合并）")
        #expect(kind("curl -o /va", cursor: 11) == .path, "curl -o 的值是远端文件")
        #expect(kind("grep --include re", cursor: 17) == .path, "grep --include 的值是文件（file）")
        #expect(kind("tar -C /va", cursor: 10) == .path, "tar 白名单优先（深位置直接路径）")
        // 不触发：无 valueType 声明的参数 / 值位未开始输入 / 参数名本身
        #expect(kind("docker ps -f /va", cursor: 15) == nil, "未声明 valueType 的参数值不触发")
        #expect(kind("git -C ", cursor: 7) == nil, "值位空 token 不触发")
        #expect(kind("git -C", cursor: 6) == nil, "光标在参数名上不触发（本地参数候选负责）")
        #expect(kind("docker run -v", cursor: 12) == nil, "参数名位置不触发")
    }

    // MARK: - SSH 主机（本地文件，零网络）

    @Test("SSH 主机候选：config Host 行 + known_hosts 非哈希条目")
    func sshHosts() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-hosts-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let config = dir.appendingPathComponent("config")
        try """
        Host prod-web
            HostName 1.2.3.4
        Host *.wild jump-01 !excluded
            User root
        """.write(to: config, atomically: true, encoding: .utf8)
        let knownHosts = dir.appendingPathComponent("known_hosts")
        try """
        |1|hashkey|hashdata ssh-ed25519 AAAA
        10.0.0.8,10.0.0.9 ssh-ed25519 AAAA
        bastion.example.com:2200 ssh-ed25519 AAAA
        """.write(to: knownHosts, atomically: true, encoding: .utf8)

        let hosts = SSHHostCompletion.hosts(configPath: config.path, knownHostsPath: knownHosts.path)
        let names = Set(hosts.map(\.displayName))
        #expect(names.contains("prod-web"), "config Host 条目")
        #expect(names.contains("jump-01"), "同一行的具体主机名（通配模式跳过）")
        #expect(!names.contains("*.wild"), "通配模式不是主机名")
        #expect(!names.contains("!excluded"), "排除项跳过")
        #expect(names.contains("10.0.0.8") && names.contains("10.0.0.9"), "known_hosts 逗号分隔多主机")
        #expect(names.contains("bastion.example.com"), "known_hosts 带 :port 的主机")
        #expect(!names.contains { $0.hasPrefix("|") }, "哈希条目无法还原，跳过")
        #expect(hosts.allSatisfy { $0.insertText == $0.displayName && $0.summary == "SSH 主机" })
    }

    // MARK: - 缓存 TTL

    @Test("缓存：TTL 内命中（不重复 exec）、过期后重新查询")
    func cacheTTL() async {
        let cache = CompletionCache<String>()
        await cache.store("v", forKey: "k", ttl: 0.15)
        #expect(await cache.value(forKey: "k") == "v", "TTL 内命中")
        try? await Task.sleep(for: .milliseconds(250))
        #expect(await cache.value(forKey: "k") == nil, "过期后失效")
        #expect(await cache.value(forKey: "missing") == nil)
    }

    // MARK: - Provider（缓存命中/超时兜底）

    /// 线程安全调用计数（exec 注入验证「不每键一次 SSH」）
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() { lock.lock(); value += 1; lock.unlock() }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    @Test("Provider：同查询缓存命中，不重复执行 exec；新查询才发新请求")
    func providerCacheHit() async {
        let counter = Counter()
        let provider = RemoteCompletionProvider(exec: { _ in
            counter.increment()
            return "hosts/\nresolv.conf\n"
        })
        let first = await provider.paths(token: "/etc/", workingDirectory: nil)
        #expect(first?.map(\.displayName) == ["hosts/", "resolv.conf"])
        let second = await provider.paths(token: "/etc/", workingDirectory: nil)
        #expect(second?.map(\.displayName) == ["hosts/", "resolv.conf"])
        #expect(counter.count == 1, "同查询两次调用只应 exec 一次（红线：不每键一次 SSH）")
        _ = await provider.paths(token: "/etc/ho", workingDirectory: nil)
        #expect(counter.count == 2, "不同查询发新请求")
    }

    @Test("Provider：危险输入直接拒绝（不发请求）；挂死 exec 2s 竞速超时返回 nil")
    func providerSafetyAndTimeout() async {
        let counter = Counter()
        let provider = RemoteCompletionProvider(exec: { _ in
            counter.increment()
            return ""
        })
        // 元字符：模板层拒绝 → 不触达 exec
        _ = await provider.paths(token: "/va*;rm", workingDirectory: nil)
        #expect(counter.count == 0, "危险输入不得发出任何远程命令")

        // 挂死 exec：竞速超时兜底（Citadel 只对开通道有超时，收集输出须自兜底）
        let slow = RemoteCompletionProvider(exec: { _ in
            try? await Task.sleep(for: .seconds(8))
            return "never"
        })
        let start = Date()
        let result = await slow.paths(token: "/etc/", workingDirectory: nil)
        let elapsed = Date().timeIntervalSince(start)
        #expect(result == nil, "挂死 exec 应超时返回 nil")
        #expect(elapsed < 4, "应在超时上限附近返回，实测 \(elapsed)s")
    }

    // MARK: - 远程候选装载

    @Test("远程候选进 SuggestionCandidate：展示/填入/高亮与 Enter 放行判定")
    func remoteCandidatePayload() {
        let dir = RemoteCandidate(kind: .path, displayName: "hosts/",
                                  insertText: "/etc/hosts/", summary: "目录")
        let candidate = SuggestionCandidate.makeRemote(dir, token: "/etc/ho", parentCommand: "cd")
        #expect(candidate.displayName == "hosts/")
        #expect(candidate.effectiveInsertText == "/etc/hosts/")
        #expect(candidate.displaySummary == "目录")
        #expect(candidate.remote?.kind == .path)
        // 高亮区间：token 尾段 "ho" 与 displayName "hosts/" 公共前缀 2
        #expect(candidate.highlightRanges == [0..<2])
        // 完全一致的填入文本（Enter 不接管——用户意图执行）
        let same = RemoteCandidate(kind: .path, displayName: "hosts", insertText: "hosts", summary: "文件")
        let sameCandidate = SuggestionCandidate.makeRemote(same, token: "hosts", parentCommand: "cat")
        #expect(sameCandidate.effectiveInsertText == "hosts")
    }
}
