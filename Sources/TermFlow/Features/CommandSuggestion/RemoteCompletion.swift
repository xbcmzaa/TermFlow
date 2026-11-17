import Foundation
import os

// MARK: - P5：远程路径/进程/主机补全
//
// 红线（任务书 §7/§9.3）：
//   - 远程侧只用「只读命令」（ls / ps / command -v），不执行任何修改类命令；
//   - 用户输入经严格安全检查（含 shell 元字符即拒绝出候选，不做花式转义）；
//   - 不每键一次 SSH 请求：控制器层 150ms 防抖 + 结果级 TTL 缓存；
//   - exec 走独立 channel，与 PTY 会话互不影响（Citadel exec request）。
//
// 数据流：
//   SuggestionController.refresh → 本地三级引擎无候选 → RemoteCompletionTrigger 判定 kind
//   → provider 查缓存 → miss 则经 TerminalSession.remoteExecProxy 发只读命令 → 解析 → 回填弹窗。
//
// 路径模板采用 `cd <dir> && ls -1dp -- <base>*`：
//   每次补全都是独立 exec 进程，cd 只改变该一次性进程的工作目录（不落盘、无远端副作用），
//   输出直接是 basename（相对显示），无需前缀剥离，~ 由 $HOME 显式展开（引号外）。

// MARK: 触发判定（纯函数）

/// 由命令上下文判定是否需要远程/本地扩展候选
enum RemoteCompletionTrigger {

    /// 参数值位置接受路径候选的命令白名单（任务书 §4.2 核心场景 cd/cat/ls 等）
    static let pathArgumentCommands: Set<String> = [
        "cd", "ls", "cat", "less", "more", "head", "tail", "vim", "vi", "nano",
        "rm", "cp", "mv", "touch", "mkdir", "find", "grep", "sed", "awk",
        "tar", "unzip", "gzip", "chmod", "chown", "du", "df", "stat", "file", "diff",
        "source", ".", "sh", "bash", "python", "python3", "java", "node",
    ]
    /// 进程候选（kill 系；第一参数位置）
    static let processCommands: Set<String> = ["kill", "pkill", "killall"]
    /// 主机候选（本地 ~/.ssh/config + known_hosts；第一参数位置）
    static let hostCommands: Set<String> = ["ssh", "scp", "rsync", "sftp"]

    /// 判定需要哪种远程/本地扩展候选；nil = 不需要
    /// - note: 本地引擎三级分派（命令/子命令/参数）先行，命中时不会走到这里；
    ///         参数值位置（非 "-" token）才属于远程候选的领地。
    /// - Parameter catalog: 命令知识库（深位置 valueType 驱动用；默认空 = 白名单判定降级）
    static func kind(for context: CommandContext, catalog: [CommandSpec] = []) -> RemoteCandidate.Kind? {
        guard !context.isAtCommandPosition,
              let command = context.completedTokens.first else { return nil }
        let token = context.leadingToken
        // 空白 token（cd 后空格停顿）不出候选——"至少 1 个有效字符后显示"（§8.3）
        guard !token.isEmpty, !token.hasPrefix("-") else { return nil }

        if context.completedTokens.count == 1 {
            if hostCommands.contains(command) { return .host }
            if processCommands.contains(command) { return .process }
            if pathArgumentCommands.contains(command) { return .path }
            return nil
        }
        // 深位置：路径类命令的后续参数位（tar -xzf <file> / grep -i pat <dir> / cp a <b>）
        if pathArgumentCommands.contains(command) {
            if command == "cd" || command == "." || command == "source" { return nil }
            return .path
        }
        // 深位置（白名单外）：前一个 token 是 requiresValue 参数且带 valueType → 按类型驱动
        // （git -C <dir> / docker run -v <path> / curl -o <file> / grep --include <file>…）
        return valueTypeKind(for: context, catalog: catalog)
    }

    /// 知识库 valueType 驱动：前一个 completed token 匹配的参数若是 requiresValue
    /// 且声明了 valueType（file/directory/process/host），当前值位置给对应候选。
    /// 参数表合并父命令与活跃子命令（docker run -v）。
    private static func valueTypeKind(for context: CommandContext,
                                      catalog: [CommandSpec]) -> RemoteCandidate.Kind? {
        guard let command = context.completedTokens.first,
              let spec = catalog.first(where: { $0.name == command }) else { return nil }
        var options = spec.options ?? []
        if context.completedTokens.count >= 2, let subs = spec.subcommands,
           let active = subs.first(where: { $0.name == context.completedTokens[1] }),
           let subOptions = active.options {
            options += subOptions
        }
        guard let previous = context.completedTokens.last,
              previous.hasPrefix("-"),
              let param = options.first(where: { $0.name == previous && $0.requiresValue }),
              let valueType = param.valueType else { return nil }
        switch valueType {
        case .file, .directory: return .path
        case .process: return .process
        case .host: return .host
        case .service, .container, .custom: return nil
        }
    }
}

// MARK: Shell 安全（纯函数）

/// POSIX 单引号转义与补全前缀安全检查
enum ShellQuoting {

    /// 单引号包裹（' → '\''）；引号内无任何展开，绝对安全
    static func singleQuote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// 补全前缀中不允许出现的字符：通配/引号/控制流/展开元字符。
    /// 尾部要拼 `*` 让远端 shell 展开，任何用户输入的元字符都会让结果不可预测 → 直接拒绝出候选
    /// （用户敲通配符属于自行 glob 意图，Enter 后由 shell 自行处理，无需补全打扰）。
    static let metacharacters: Set<Character> = [
        "*", "?", "[", "]", "'", "\"", "\\", ";", "&", "|", "<", ">",
        "(", ")", "$", "`", "{", "}", "\n", "\t",
    ]

    /// 输入前缀是否安全（可进入模板拼接）
    static func isSafePrefix(_ s: String) -> Bool {
        s.allSatisfy { !metacharacters.contains($0) }
    }

    /// 填入文本是否需要引号包裹（含空白或元字符，斜杠除外——路径正常）
    static func needsQuoting(_ s: String) -> Bool {
        s.contains(where: { $0.isWhitespace || metacharacters.contains($0) })
    }
}

// MARK: 只读命令模板（纯函数）

enum RemoteCommandTemplate {

    /// 路径查询：dir 段用 cd 进入（一次性 exec 进程内，无远端副作用），base 段尾部 glob 由远端 shell 展开
    struct PathQuery: Hashable, Sendable {
        /// 只读命令（cd 失败即整体失败）
        let command: String
        /// 填入时保留的用户输入目录段（用户视角：~ 形式原样保留，相对路径为空）
        let insertPrefix: String
        /// 显示名直接取 ls 输出 basename，无需前缀剥离
    }

    /// 构造路径候选查询。nil = 输入为空 / 含不安全元字符 / 相对路径但无工作目录（OSC 7 未上报）
    ///
    /// 示例：
    ///   token="/va"      → cd '/' && ls -1dp -- 'va'* ；insertPrefix "/"
    ///   token="/va/"     → cd '/va/' && ls -1dp -- ''* ；insertPrefix "/va/"
    ///   token="~/proj"   → cd $HOME'/' && ls -1dp -- 'proj'*；insertPrefix "~/"
    ///   token="rel"      → cd '{cwd}/' && ls -1dp -- 'rel'*；insertPrefix ""
    static func pathQuery(token: String, workingDirectory: String?) -> PathQuery? {
        guard !token.isEmpty, ShellQuoting.isSafePrefix(token) else { return nil }

        // ~ 展开（引号外 $HOME；exec channel 由用户 shell 执行，$HOME 环境继承）
        let expanded: String
        if token == "~" {
            expanded = "$HOME"
        } else if token.hasPrefix("~/") {
            expanded = "$HOME" + token.dropFirst()
        } else {
            expanded = token
        }

        // dirname/basename 分割（保留尾部 /；含 $HOME 时引号外拼接）
        let dirSegment: String    // 模板用（$HOME 已展开形态）
        let baseSegment: String
        var userDirSegment = ""   // 填入保留的目录段（原始 token 视角：~ 形式原样保留）
        if let slash = expanded.lastIndex(of: "/") {
            dirSegment = String(expanded[...slash])
            baseSegment = String(expanded[expanded.index(after: slash)...])
            userDirSegment = token.lastIndex(of: "/").map { String(token[...$0]) }
                ?? (token == "~" ? "~" : "")
        } else if expanded == "$HOME" {
            // token == "~"：整个 home 作为目录段
            dirSegment = "$HOME/"
            baseSegment = ""
            userDirSegment = "~"
        } else {
            // 相对路径：无工作目录（无 OSC 7）则不猜——exec 每次新进程从远端 HOME 起步，猜必错
            guard let raw = workingDirectory,
                  let cwd = normalizedWorkingDirectory(raw) else { return nil }
            dirSegment = cwd + "/"
            baseSegment = expanded
        }

        // 引号外 $HOME / 引号内其余；cd 一次性进程内改变工作目录（不落盘）
        let cdTarget: String
        if dirSegment.hasPrefix("$HOME") {
            cdTarget = "$HOME" + ShellQuoting.singleQuote(String(dirSegment.dropFirst("$HOME".count)))
        } else {
            cdTarget = ShellQuoting.singleQuote(dirSegment)
        }
        let command = "cd \(cdTarget) 2>/dev/null && ls -1dp -- \(ShellQuoting.singleQuote(baseSegment))* 2>/dev/null"
        return PathQuery(command: command, insertPrefix: userDirSegment)
    }

    /// OSC 7 上报的目录可能带 file://user@host/path 形态 → 归一为绝对路径；非绝对路径拒绝使用
    static func normalizedWorkingDirectory(_ raw: String) -> String? {
        var value = raw
        if value.hasPrefix("file://") {
            value.removeFirst("file://".count)
            guard let slash = value.firstIndex(of: "/") else { return nil }
            value = String(value[slash...])
        }
        guard value.hasPrefix("/") else { return nil }
        // 末尾斜杠去重（统一在拼接处补）
        while value.count > 1, value.hasSuffix("/") { value.removeLast() }
        return value
    }

    /// 进程候选：ps 只读列出（pid= 去表头）
    static let processListCommand = "ps -eo pid=,comm= 2>/dev/null"

    /// 命令存在性验证：command -v 只读探测（一次批量多个，避免逐条请求）。
    /// 退出码归零（|| true）：任一命令不存在时 command -v 退出非零会触发 Citadel CommandFailed，
    /// 而存在的命令输出仍留在 stdout——退出码不是本查询的有效信息。
    static func commandExistsCommand(names: [String]) -> String? {
        guard !names.isEmpty else { return nil }
        return "command -v " + names.map(ShellQuoting.singleQuote).joined(separator: " ")
            + " 2>/dev/null || true"
    }
}

// MARK: 输出解析（纯函数）

enum RemoteSuggestionParser {

    /// ls -1dp 输出 → 路径候选（每行一个 basename；目录带尾 /；最多 200 条防御）
    /// - note: insertText 为裸文本——引号包裹在填入层决策（感知用户的引号上下文）
    static func paths(from output: String, insertPrefix: String) -> [RemoteCandidate] {
        var result: [RemoteCandidate] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard result.count < 200 else { break }
            let name = String(line)
            // 行内出现引号/空白异常 → 远端 ls quoting 行为异常，丢弃该行（宁可少候选不出错）
            guard !name.contains("\"") && !name.contains("'") else { continue }
            let isDirectory = name.hasSuffix("/")
            let full = insertPrefix + name
            result.append(RemoteCandidate(kind: .path,
                                          displayName: name,
                                          insertText: full,
                                          summary: isDirectory ? "目录" : "文件"))
        }
        return result
    }

    /// ps 输出（"  123 /usr/sbin/sshd"）→ 进程候选
    /// - Parameter killStyle: true=kill（填 PID）；pkill/killall 填命令名
    static func processes(from output: String, fillPID: Bool) -> [RemoteCandidate] {
        var result: [RemoteCandidate] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard result.count < 200 else { break }
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            guard parts.count >= 2, let pid = parts.first else { continue }
            let comm = parts.dropFirst().joined(separator: " ")
            let commName = (comm as NSString).lastPathComponent
            let display = "\(pid) \(commName)"
            let insert = fillPID ? String(pid) : commName
            result.append(RemoteCandidate(kind: .process, displayName: display,
                                           insertText: insert, summary: "进程"))
        }
        return result
    }

    /// command -v 输出 → 存在的命令名集合
    /// - note: zsh/bash 的 `command -v` 输出的是完整路径（/bin/ls）或内建说明行——
    ///   统一取行首词的 basename，对齐知识库命令名做集合匹配
    static func existingCommandNames(from output: String) -> Set<String> {
        var names = Set<String>()
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let first = line.split(separator: " ").first.map(String.init) ?? String(line)
            guard !first.isEmpty else { continue }
            names.insert((first as NSString).lastPathComponent)
        }
        return names
    }
}

// MARK: SSH 主机候选（纯本地，零网络）

enum SSHHostCompletion {

    /// 从 ~/.ssh/config（Host 行）与 known_hosts（非哈希行）收集主机名
    /// - Parameters: paths 可注入（默认 ~/.ssh/…；测试传临时文件）
    static func hosts(configPath: String? = nil, knownHostsPath: String? = nil) -> [RemoteCandidate] {
        var names = Set<String>()

        let config = URL(fileURLWithPath: configPath ?? NSHomeDirectory() + "/.ssh/config")
        if let text = try? String(contentsOf: config, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces).lowercased()
                guard trimmed.hasPrefix("host ") else { continue }
                for token in trimmed.dropFirst(5).split(separator: " ") {
                    let name = String(token)
                    // 通配/排除模式不是真实主机名，跳过（Host *.example.com / !跳板）
                    guard !name.contains("*") && !name.contains("?") && !name.hasPrefix("!") else { continue }
                    names.insert(name)
                }
            }
        }

        let knownHosts = URL(fileURLWithPath: knownHostsPath ?? NSHomeDirectory() + "/.ssh/known_hosts")
        if let text = try? String(contentsOf: knownHosts, encoding: .utf8) {
            for line in text.split(separator: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                // 哈希主机名（|1|…）无法还原，跳过
                guard !trimmed.hasPrefix("|") else { continue }
                guard let first = trimmed.split(separator: " ").first else { continue }
                for host in first.split(separator: ",") {
                    var name = String(host)
                    // 端口剥离：[host]:port 取括号内；host:port 在尾段纯数字且非 IPv6（无 ::）时去端口
                    if name.hasPrefix("["), let close = name.firstIndex(of: "]") {
                        let inner = name.index(after: name.startIndex)
                        guard inner < close else { continue }
                        name = String(name[inner..<close])
                    } else if let colon = name.lastIndex(of: ":"), !name.contains("::") {
                        let after = name[name.index(after: colon)...]
                        if !after.isEmpty, after.allSatisfy(\.isNumber) {
                            name = String(name[..<colon])
                        }
                    }
                    guard !name.isEmpty else { continue }
                    names.insert(name)
                }
            }
        }

        return names.sorted().map {
            RemoteCandidate(kind: .host, displayName: $0, insertText: $0, summary: "SSH 主机")
        }
    }
}

// MARK: 缓存（actor，TTL 过期）

/// 会话级补全缓存：TTL 内同查询直接回缓存，不重复发 exec（红线：不每键一次 SSH）
actor CompletionCache<Value: Sendable> {
    private struct Entry { let value: Value; let expiresAt: Date }
    private var storage: [String: Entry] = [:]

    private var maxEntries: Int { 256 }

    func value(forKey key: String) -> Value? {
        guard let entry = storage[key] else { return nil }
        guard Date() < entry.expiresAt else {
            storage.removeValue(forKey: key)
            return nil
        }
        return entry.value
    }

    func store(_ value: Value, forKey key: String, ttl: TimeInterval) {
        storage[key] = Entry(value: value, expiresAt: Date().addingTimeInterval(ttl))
        if storage.count > maxEntries {
            let now = Date()
            storage = storage.filter { $0.value.expiresAt > now }
            if storage.count > maxEntries { storage.removeAll() }
        }
    }

    func removeAll() { storage.removeAll() }
}

// MARK: 远程补全 Provider（查询 + 缓存 + 超时）

/// 每个终端会话一个实例（缓存与会话亲和）；exec 闭包由 TerminalSession.remoteExecProxy 提供
final class RemoteCompletionProvider: Sendable {

    /// TTL（任务书 §6.3：目录 3–10s / 进程 1–3s / 主机与命令存在性长 TTL）
    static let pathTTL: TimeInterval = 10
    static let processTTL: TimeInterval = 3
    static let hostTTL: TimeInterval = 300
    static let validatedCommandTTL: TimeInterval = 300
    /// exec 整体超时（Citadel 只对开通道有 15s 超时，收集输出须自兜底）
    static let requestTimeout: TimeInterval = 2

    private static let log = Logger(subsystem: "com.termflow.mac", category: "suggestion-remote")

    private let exec: @Sendable (_ command: String) async -> String?
    private let pathCache = CompletionCache<[RemoteCandidate]>()
    private let processCache = CompletionCache<[RemoteCandidate]>()
    private let hostCache = CompletionCache<[RemoteCandidate]>()
    private let validatedCache = CompletionCache<Set<String>>()

    init(exec: @escaping @Sendable (_ command: String) async -> String?) {
        self.exec = exec
    }

    // MARK: 路径

    /// 路径候选（nil = 输入不安全/无工作目录/远端无输出）
    func paths(token: String, workingDirectory: String?) async -> [RemoteCandidate]? {
        guard let query = RemoteCommandTemplate.pathQuery(token: token,
                                                          workingDirectory: workingDirectory) else { return nil }
        let key = "\(workingDirectory ?? "-")|\(token)"
        if let cached = await pathCache.value(forKey: key) { return cached }
        guard let output = await run(query.command) else { return nil }
        let candidates = RemoteSuggestionParser.paths(from: output, insertPrefix: query.insertPrefix)
        guard !candidates.isEmpty else { return nil }
        await pathCache.store(candidates, forKey: key, ttl: Self.pathTTL)
        return candidates
    }

    // MARK: 进程

    /// 进程候选（kill 填 PID；pkill/killall 填命令名）
    func processes(fillPID: Bool) async -> [RemoteCandidate]? {
        if let cached = await processCache.value(forKey: "all") { return cached }
        guard let output = await run(RemoteCommandTemplate.processListCommand) else { return nil }
        let candidates = RemoteSuggestionParser.processes(from: output, fillPID: fillPID)
        guard !candidates.isEmpty else { return nil }
        await processCache.store(candidates, forKey: "all", ttl: Self.processTTL)
        return candidates
    }

    // MARK: SSH 主机（本地文件，不经 exec）

    func sshHosts() async -> [RemoteCandidate]? {
        if let cached = await hostCache.value(forKey: "all") { return cached }
        let candidates = SSHHostCompletion.hosts()
        guard !candidates.isEmpty else { return nil }
        await hostCache.store(candidates, forKey: "all", ttl: Self.hostTTL)
        return candidates
    }

    // MARK: 命令存在性（requires_remote_validation 批量验证）

    /// 验证知识库中标记 requiresRemoteValidation 的命令在远端是否存在；失败返回 nil（降级不阻断展示）
    func validateCommands(_ names: [String]) async -> Set<String>? {
        guard !names.isEmpty,
              let command = RemoteCommandTemplate.commandExistsCommand(names: names) else { return nil }
        if let cached = await validatedCache.value(forKey: "all") { return cached }
        guard let output = await run(command) else { return nil }
        let found = RemoteSuggestionParser.existingCommandNames(from: output)
        await validatedCache.store(found, forKey: "all", ttl: Self.validatedCommandTTL)
        return found
    }

    // MARK: 执行（超时竞速）

    private func run(_ command: String) async -> String? {
        Self.log.debug("远程补全查询：\(command, privacy: .public)")
        return await withTimeout(seconds: Self.requestTimeout) { await self.exec(command) }
    }

    /// 竞速超时：op 挂死时由计时分支返回 nil，不依赖对挂死任务的等待
    private func withTimeout<T: Sendable>(seconds: TimeInterval,
                                           _ op: @escaping @Sendable () async -> T?) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await op() }
            group.addTask {
                try? await Task.sleep(for: .seconds(seconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}
