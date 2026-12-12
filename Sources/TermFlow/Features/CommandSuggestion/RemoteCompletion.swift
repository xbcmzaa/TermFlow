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

/// 一次动态补全请求（TF-COMPLETION-02：携带父命令/子命令，供 provider 选择只读查询）
struct RemoteCompletionRequest: Hashable, Sendable {
    let kind: RemoteCandidate.Kind
    /// 目标命令（docker / systemctl / git …）
    let command: String
    /// 活跃子命令（docker start 的 start）
    let subcommand: String?
    /// 触发本次请求的选项名（选项值位置；nil = 位置参数）
    let optionName: String?
    /// 当前值前缀（用于 provider 侧过滤/缓存键）
    let valuePrefix: String
}

/// 由命令上下文判定是否需要远程/本地扩展候选
enum RemoteCompletionTrigger {

    /// 参数值位置接受路径候选的命令白名单（任务书 §4.2 核心场景 cd/cat/ls 等）
    /// - note: 参数知识库覆盖的命令优先走语义分析；白名单是未知命令的降级路径。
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
    static func kind(for context: CommandContext, catalog: [CommandSpec] = [],
                     knowledge: CommandArgumentKnowledge = .shared) -> RemoteCandidate.Kind? {
        request(for: context, catalog: catalog, knowledge: knowledge)?.kind
    }

    /// 判定一次动态补全请求（控制器消费；包含父命令/子命令用于只读查询）
    static func request(for context: CommandContext, catalog: [CommandSpec] = [],
                        knowledge: CommandArgumentKnowledge = .shared) -> RemoteCompletionRequest? {
        guard !context.isAtCommandPosition,
              let command = context.completedTokens.first else { return nil }
        let token = context.leadingToken
        // 空白 token（cd 后空格停顿）不出候选——"至少 1 个有效字符后显示"（§8.3）
        guard !token.isEmpty, !token.hasPrefix("-") else { return nil }

        let base = catalog.first(where: { $0.name == command })
        if let analysis = CommandLineAnalyzer.analyze(context, baseSpec: base,
                                                     knowledge: knowledge) {
            if let request = requestFromAnalysis(analysis, context: context, command: command) {
                return request
            }
            // 路径类命令的未声明类型选项值：保持既有深位置路径补全（tar -C <dir>）
            if case .optionValue = analysis.role, pathArgumentCommands.contains(command) {
                return RemoteCompletionRequest(kind: .path, command: command,
                                               subcommand: analysis.subcommand,
                                               optionName: analysis.valueOption?.name,
                                               valuePrefix: token)
            }
            // 分析器明确判定“该位置不是动态值”（如 cd 的第二参数位）→ 不降级
            if analysis.signature.arguments.count > 0 || !analysis.options.isEmpty
                || !analysis.signature.subcommands.isEmpty {
                return nil
            }
        }
        return legacyRequest(command: command, context: context, catalog: catalog)
    }

    /// 语义分析结果 → 动态请求
    private static func requestFromAnalysis(_ analysis: CommandLineAnalysis,
                                            context: CommandContext,
                                            command: String) -> RemoteCompletionRequest? {
        switch analysis.role {
        case .optionValue(let value):
            guard let type = value.option.valueType,
                  let kind = dynamicKind(for: type) else { return nil }
            return RemoteCompletionRequest(kind: kind, command: command,
                                           subcommand: analysis.subcommand,
                                           optionName: value.option.name,
                                           valuePrefix: value.valuePrefix)
        case .positional(let index, let argument):
            guard let argument else { return nil }
            var kind = dynamicKind(for: argument.valueType)
            // scp/rsync 首参数既可能是 user@host:path，也可能是本地路径：
            // 不含 ":" 且像路径时优先路径候选，否则保留主机候选（既有行为）
            if kind == .host {
                let token = context.leadingToken
                if !token.contains(":"),
                   token.contains("/") || token.hasPrefix(".") || token.hasPrefix("~") {
                    kind = .path
                }
            }
            guard let kind else { return nil }
            _ = index
            return RemoteCompletionRequest(kind: kind, command: command,
                                           subcommand: analysis.subcommand,
                                           optionName: nil,
                                           valuePrefix: context.leadingToken)
        default:
            return nil
        }
    }

    /// 值类型 → 远程候选 kind；nil = 由本地引擎处理（枚举/数字/布尔/端口）
    static func dynamicKind(for type: CompletionValueType) -> RemoteCandidate.Kind? {
        switch type {
        case .file, .directory: return .path
        case .process: return .process
        case .host, .remote: return .host
        case .service: return .service
        case .container: return .container
        case .image: return .image
        case .branch: return .branch
        case .username: return .user
        case .port, .number, .boolean, .enumeration, .custom: return nil
        }
    }

    /// 旧白名单降级（命令不在参数知识库时保持既有行为）
    private static func legacyRequest(command: String, context: CommandContext,
                                      catalog: [CommandSpec]) -> RemoteCompletionRequest? {
        let token = context.leadingToken
        if context.completedTokens.count == 1 {
            if hostCommands.contains(command) {
                return RemoteCompletionRequest(kind: .host, command: command,
                                               subcommand: nil, optionName: nil,
                                               valuePrefix: token)
            }
            if processCommands.contains(command) {
                return RemoteCompletionRequest(kind: .process, command: command,
                                               subcommand: nil, optionName: nil,
                                               valuePrefix: token)
            }
            if pathArgumentCommands.contains(command) {
                return RemoteCompletionRequest(kind: .path, command: command,
                                               subcommand: nil, optionName: nil,
                                               valuePrefix: token)
            }
            return nil
        }
        // 深位置：路径类命令的后续参数位（tar -xzf <file> / grep -i pat <dir> / cp a <b>）
        if pathArgumentCommands.contains(command) {
            if command == "cd" || command == "." || command == "source" { return nil }
            return RemoteCompletionRequest(kind: .path, command: command,
                                           subcommand: nil, optionName: nil,
                                           valuePrefix: token)
        }
        return valueTypeKind(for: context, catalog: catalog)
    }

    /// 知识库 valueType 驱动：前一个 completed token 匹配的参数若是 requiresValue
    /// 且声明了 valueType（file/directory/process/host），当前值位置给对应候选。
    /// 参数表合并父命令与活跃子命令（docker run -v）。
    private static func valueTypeKind(for context: CommandContext,
                                      catalog: [CommandSpec]) -> RemoteCompletionRequest? {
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
              let valueType = param.valueType,
              let kind = dynamicKind(for: valueType) else { return nil }
        return RemoteCompletionRequest(kind: kind, command: command,
                                       subcommand: context.completedTokens.count >= 2
                                        ? context.completedTokens[1] : nil,
                                       optionName: param.name,
                                       valuePrefix: context.leadingToken)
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

    // MARK: TF-COMPLETION-02：动态值只读查询模板

    /// 服务名（systemd / SysV）
    static func serviceListCommand(for command: String) -> String {
        if command == "service" {
            return "service --status-all 2>/dev/null"
        }
        return "systemctl list-unit-files --type=service --no-pager --no-legend 2>/dev/null"
    }

    /// 容器名/ID（docker / podman / kubectl）
    static func containerListCommand(for command: String) -> String {
        switch command {
        case "kubectl":
            return "kubectl get pods -o name 2>/dev/null"
        case "podman":
            return "podman ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' 2>/dev/null"
        default:
            return "docker ps -a --format '{{.Names}}\t{{.Image}}\t{{.Status}}' 2>/dev/null"
        }
    }

    /// 镜像（docker / podman）
    static func imageListCommand(for command: String) -> String {
        switch command {
        case "podman":
            return "podman images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null"
        case "kubectl":
            return "kubectl get deploy,statefulset,daemonset -o name 2>/dev/null"
        default:
            return "docker images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null"
        }
    }

    /// Git 分支（本地 + 远程）。需要 OSC 7 工作目录；否则返回 nil（不猜 HOME）
    static func branchListCommand(workingDirectory: String?) -> String? {
        guard let raw = workingDirectory,
              let cwd = normalizedWorkingDirectory(raw) else { return nil }
        return "cd \(ShellQuoting.singleQuote(cwd)) 2>/dev/null"
            + " && git for-each-ref --format='%(refname:short)' refs/heads refs/remotes 2>/dev/null"
    }

    /// 用户名（/etc/passwd 只读）
    static let userListCommand = "awk -F: '{print $1}' /etc/passwd 2>/dev/null"

    /// Shell 原生命令名（受控：非交互、无 rc/profile）
    /// - Bash：`compgen -c` 是内建，不加载用户配置、不执行用户命令。
    /// - Zsh：`zsh -f` 跳过全部启动文件，用内建 commands 关联数组按前缀过滤。
    static func nativeCommandListCommand(shell: ShellType, prefix: String) -> String? {
        guard ShellQuoting.isSafePrefix(prefix) else { return nil }
        let quoted = ShellQuoting.singleQuote(prefix)
        switch shell {
        case .bash:
            // 外层双引号防止远端 shell 提前展开；内层单引号是传给 bash 的字面前缀
            return "bash --noprofile --norc -c \"compgen -c -- \(quoted) 2>/dev/null | sort -u | head -200\" 2>/dev/null || true"
        case .zsh:
            // \$ 由外层 shell 保留给 zsh；zsh -f 跳过所有启动文件
            return "zsh -f -c \"print -rl -- \\${(M)\\${(k)commands}:#\(quoted)*\" 2>/dev/null || true"
        default:
            return nil
        }
    }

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

    // MARK: TF-COMPLETION-02：动态值解析

    /// systemctl / service 输出 → 服务候选
    static func services(from output: String) -> [RemoteCandidate] {
        var result: [RemoteCandidate] = []
        var seen = Set<String>()
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard result.count < 200 else { break }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let name: String
            if line.contains("[") {
                // SysV：`[ + ]  nginx`
                guard let last = line.split(separator: " ").last else { continue }
                name = String(last)
            } else {
                // systemd：`nginx.service enabled`
                guard let first = line.split(separator: " ").first else { continue }
                name = String(first)
            }
            var service = name
            if service.hasSuffix(".service") {
                service.removeLast(".service".count)
            }
            guard !service.isEmpty, seen.insert(service).inserted else { continue }
            result.append(RemoteCandidate(kind: .service, displayName: service,
                                          insertText: service, summary: "服务"))
        }
        return result
    }

    /// docker/podman/kubectl 输出 → 容器候选
    static func containers(from output: String) -> [RemoteCandidate] {
        var result: [RemoteCandidate] = []
        var seen = Set<String>()
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard result.count < 200 else { break }
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            let rawName = String(parts.first ?? "")
            let name: String
            if rawName.contains("/") {
                name = (rawName as NSString).lastPathComponent
            } else {
                name = rawName
            }
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            let detail = parts.dropFirst().map(String.init)
                .filter { !$0.isEmpty }.joined(separator: " · ")
            result.append(RemoteCandidate(kind: .container, displayName: name,
                                          insertText: name,
                                          summary: detail.isEmpty ? "容器" : detail))
        }
        return result
    }

    /// docker/podman/kubectl 输出 → 镜像候选
    static func images(from output: String) -> [RemoteCandidate] {
        var result: [RemoteCandidate] = []
        var seen = Set<String>()
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard result.count < 200 else { break }
            var name = rawLine.trimmingCharacters(in: .whitespaces)
            if name.contains("/") {
                name = (name as NSString).lastPathComponent
            }
            guard !name.isEmpty, name != "<none>:<none>",
                  seen.insert(name).inserted else { continue }
            result.append(RemoteCandidate(kind: .image, displayName: name,
                                          insertText: name, summary: "镜像"))
        }
        return result
    }

    /// git for-each-ref 输出 → 分支候选
    static func branches(from output: String) -> [RemoteCandidate] {
        var result: [RemoteCandidate] = []
        var seen = Set<String>()
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard result.count < 200 else { break }
            let name = rawLine.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name != "HEAD", !name.hasSuffix("/HEAD"),
                  seen.insert(name).inserted else { continue }
            let isRemote = name.contains("/")
            result.append(RemoteCandidate(kind: .branch, displayName: name,
                                          insertText: name,
                                          summary: isRemote ? "远程分支" : "本地分支"))
        }
        return result
    }

    /// /etc/passwd 用户名输出 → 用户候选
    static func users(from output: String) -> [RemoteCandidate] {
        var result: [RemoteCandidate] = []
        var seen = Set<String>()
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard result.count < 200 else { break }
            let name = rawLine.trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(":"), seen.insert(name).inserted else { continue }
            result.append(RemoteCandidate(kind: .user, displayName: name,
                                          insertText: name, summary: "用户"))
        }
        return result
    }

    /// 原生命令名输出 → 命令候选（去重、去路径、限 200）
    static func nativeCommands(from output: String) -> [RemoteCandidate] {
        var result: [RemoteCandidate] = []
        var seen = Set<String>()
        for rawLine in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard result.count < 200 else { break }
            let first = rawLine.split(separator: " ").first.map(String.init) ?? String(rawLine)
            let name = (first as NSString).lastPathComponent
            guard !name.isEmpty, !name.hasPrefix("."), seen.insert(name).inserted else { continue }
            result.append(RemoteCandidate(kind: .command, displayName: name,
                                          insertText: name, summary: "Shell 原生命令"))
        }
        return result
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
    // TF-COMPLETION-02：动态值缓存
    static let serviceTTL: TimeInterval = 60
    static let containerTTL: TimeInterval = 15
    static let imageTTL: TimeInterval = 60
    static let branchTTL: TimeInterval = 10
    static let userTTL: TimeInterval = 300
    static let nativeCommandTTL: TimeInterval = 120
    /// exec 整体超时（Citadel 只对开通道有 15s 超时，收集输出须自兜底）
    static let requestTimeout: TimeInterval = 2

    private static let log = Logger(subsystem: "com.termflow.mac", category: "suggestion-remote")

    private let exec: @Sendable (_ command: String) async -> String?
    private let pathCache = CompletionCache<[RemoteCandidate]>()
    private let processCache = CompletionCache<[RemoteCandidate]>()
    private let hostCache = CompletionCache<[RemoteCandidate]>()
    private let validatedCache = CompletionCache<Set<String>>()
    private let serviceCache = CompletionCache<[RemoteCandidate]>()
    private let containerCache = CompletionCache<[RemoteCandidate]>()
    private let imageCache = CompletionCache<[RemoteCandidate]>()
    private let branchCache = CompletionCache<[RemoteCandidate]>()
    private let userCache = CompletionCache<[RemoteCandidate]>()
    private let nativeCommandCache = CompletionCache<[RemoteCandidate]>()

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

    // MARK: - 动态值（TF-COMPLETION-02）

    /// 连接切换 / 断开时清空全部缓存（不同 SSH 会话不得共享候选）
    func invalidateAll() async {
        await pathCache.removeAll()
        await processCache.removeAll()
        await hostCache.removeAll()
        await validatedCache.removeAll()
        await serviceCache.removeAll()
        await containerCache.removeAll()
        await imageCache.removeAll()
        await branchCache.removeAll()
        await userCache.removeAll()
        await nativeCommandCache.removeAll()
    }

    /// 服务名
    func services(command: String, prefix: String) async -> [RemoteCandidate]? {
        let key = command
        let all = await load(serviceCache, key: key,
                             command: RemoteCommandTemplate.serviceListCommand(for: command),
                             ttl: Self.serviceTTL,
                             parse: RemoteSuggestionParser.services(from:))
        return filter(all, prefix: prefix)
    }

    /// 容器名/ID
    func containers(command: String, prefix: String) async -> [RemoteCandidate]? {
        let all = await load(containerCache, key: command,
                             command: RemoteCommandTemplate.containerListCommand(for: command),
                             ttl: Self.containerTTL,
                             parse: RemoteSuggestionParser.containers(from:))
        return filter(all, prefix: prefix)
    }

    /// 镜像名
    func images(command: String, prefix: String) async -> [RemoteCandidate]? {
        let all = await load(imageCache, key: command,
                             command: RemoteCommandTemplate.imageListCommand(for: command),
                             ttl: Self.imageTTL,
                             parse: RemoteSuggestionParser.images(from:))
        return filter(all, prefix: prefix)
    }

    /// Git 分支（无工作目录 → nil，不猜远端 HOME）
    func branches(workingDirectory: String?, prefix: String) async -> [RemoteCandidate]? {
        guard let command = RemoteCommandTemplate.branchListCommand(workingDirectory: workingDirectory) else {
            return nil
        }
        let key = workingDirectory ?? "-"
        let all = await load(branchCache, key: key, command: command,
                             ttl: Self.branchTTL,
                             parse: RemoteSuggestionParser.branches(from:))
        return filter(all, prefix: prefix)
    }

    /// 用户名
    func users(prefix: String) async -> [RemoteCandidate]? {
        let all = await load(userCache, key: "all",
                             command: RemoteCommandTemplate.userListCommand,
                             ttl: Self.userTTL,
                             parse: RemoteSuggestionParser.users(from:))
        return filter(all, prefix: prefix)
    }

    /// 常见端口（本地静态，不发远程请求）
    func ports(prefix: String) -> [RemoteCandidate]? {
        let choices = CommandMatcher.defaultValueChoices(for: .port)
        let matched = choices.filter {
            prefix.isEmpty || $0.value.hasPrefix(prefix)
        }
        guard !matched.isEmpty else { return nil }
        return matched.map {
            RemoteCandidate(kind: .port, displayName: $0.value,
                            insertText: $0.value, summary: $0.summary)
        }
    }

    /// Shell 原生命令名（受控、非交互、无 rc/profile；失败回退 nil）
    func nativeCommands(shell: ShellType, prefix: String) async -> [RemoteCandidate]? {
        guard shell == .bash || shell == .zsh,
              let command = RemoteCommandTemplate.nativeCommandListCommand(shell: shell,
                                                                           prefix: prefix) else {
            return nil
        }
        let key = "\(shell.rawValue)|\(prefix)"
        let all = await load(nativeCommandCache, key: key, command: command,
                             ttl: Self.nativeCommandTTL,
                             parse: RemoteSuggestionParser.nativeCommands(from:))
        return filter(all, prefix: prefix)
    }

    // MARK: 通用加载/过滤

    private func load(_ cache: CompletionCache<[RemoteCandidate]>,
                      key: String, command: String, ttl: TimeInterval,
                      parse: (String) -> [RemoteCandidate]) async -> [RemoteCandidate]? {
        if let cached = await cache.value(forKey: key) { return cached }
        guard let output = await run(command) else { return nil }
        let parsed = parse(output)
        guard !parsed.isEmpty else { return nil }
        await cache.store(parsed, forKey: key, ttl: ttl)
        return parsed
    }

    /// 前缀过滤（动态列表可能很大；控制器只展示有限条）
    private func filter(_ candidates: [RemoteCandidate]?, prefix: String) -> [RemoteCandidate]? {
        guard let candidates else { return nil }
        let matched = prefix.isEmpty
            ? candidates
            : candidates.filter { $0.insertText.lowercased().hasPrefix(prefix.lowercased()) }
        guard !matched.isEmpty else { return nil }
        return Array(matched.prefix(200))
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
