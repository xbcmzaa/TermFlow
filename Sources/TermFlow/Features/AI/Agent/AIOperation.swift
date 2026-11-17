import Foundation

// MARK: - 操作分类（Phase 7A）
//
// 命令分类是权限网关的第一道防线：**只有明确识别为只读的命令才按只读处理**，
// 其余一律视为变更操作（未知命令按高风险处理）。
// 分类只做保守判断，不会因为参数看起来温和就放宽权限。

enum AIOperationKind: String, Codable, Equatable, Sendable {
    case readOnly
    case fileWrite
    case packageChange
    case serviceChange
    case deployment
    case destructive
    case privilegeEscalation
    /// 无法可靠识别：按变更操作处理
    case unknown

    var isMutating: Bool { self != .readOnly }
}

enum AIRiskLevel: String, Codable, CaseIterable, Comparable, Sendable {
    case low
    case medium
    case high
    case critical

    private var order: Int {
        switch self {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        case .critical: return 3
        }
    }

    static func < (lhs: AIRiskLevel, rhs: AIRiskLevel) -> Bool {
        lhs.order < rhs.order
    }

    var label: String {
        switch self {
        case .low: return "低"
        case .medium: return "中"
        case .high: return "高"
        case .critical: return "极高"
        }
    }
}

struct AIOperation: Equatable, Sendable {
    let kind: AIOperationKind
    let risk: AIRiskLevel
    /// 面向用户的简短说明（不含完整命令）
    let summary: String
    /// 是否包含权限提升（sudo/doas/su）
    let isPrivileged: Bool

    static func readOnly(_ summary: String = "只读查询") -> AIOperation {
        AIOperation(kind: .readOnly, risk: .low, summary: summary, isPrivileged: false)
    }
}

// MARK: - 命令分析

enum AICommandAnalyzer {

    /// 只读命令白名单（命令名 → 允许的只读子命令约束）
    /// 不在名单中的命令一律视为变更操作。
    private static let readOnlyCommands: Set<String> = [
        "ls", "cat", "head", "tail", "grep", "wc", "sort", "uniq", "cut", "tr", "nl",
        "stat", "file", "readlink", "realpath", "basename", "dirname", "pwd",
        "df", "du", "free", "uptime", "ps", "vmstat", "iostat", "mpstat", "sar",
        "ss", "netstat", "ip", "ifconfig", "arp", "route",
        "uname", "hostname", "whoami", "id", "groups", "date", "nproc", "getconf",
        "lsblk", "blkid", "lscpu", "lspci", "lsusb", "mount", "findmnt",
        "which", "type", "command", "whereis",
        "journalctl", "dmesg", "last", "who", "w",
        "dig", "nslookup", "host", "ping", "traceroute", "tracepath",
        "echo", "printf", "true", "false", "test",
        "awk", "sed", "find", "xargs", "diff", "cmp", "md5sum", "sha256sum",
        "rpm", "dpkg", "apk", "pacman", "pip", "pip3", "npm", "node", "python",
        "python3", "java", "javac", "go", "docker", "podman", "nginx", "apachectl",
        "mysql", "psql", "redis-cli", "systemctl", "service", "kubectl",
        "timedatectl", "hostnamectl", "localectl", "loginctl",
        "curl", "wget", "sh", "bash"
    ]

    /// 明确禁止出现在只读命令中的危险参数/写法
    private static let destructiveTokens: Set<String> = [
        "mkfs", "mkfs.ext4", "mkfs.xfs", "fdisk", "sfdisk", "parted", "wipefs",
        "dd", "shred", "truncate", "mkswap", "swapon", "swapoff",
        "shutdown", "reboot", "poweroff", "halt", "init",
        "userdel", "groupdel", "passwd", "chpasswd", "visudo",
        "kill", "killall", "pkill",
        "iptables", "ip6tables", "nft", "ufw", "firewall-cmd",
        "setenforce", "semanage",
        "crontab",
        "rm", "rmdir", "unlink",
        "mv", "cp", "chmod", "chown", "chgrp", "ln", "touch", "mkdir",
        "tee", "install", "rsync", "tar", "unzip", "zip", "cpio",
        "sed", "awk", "perl", "python", "python3", "node", "ruby",
        "systemctl", "service", "docker", "podman", "kubectl", "helm",
        "apt", "apt-get", "aptitude", "dnf", "yum", "zypper", "apk", "pacman",
        "snap", "flatpak", "brew",
        "pip", "pip3", "npm", "yarn", "gem", "composer", "go",
        "git", "curl", "wget", "nc", "ncat", "socat", "telnet"
    ]

    private static let packageManagers: Set<String> = [
        "apt", "apt-get", "aptitude", "dnf", "yum", "zypper", "apk", "pacman",
        "snap", "flatpak", "brew", "pip", "pip3", "npm", "yarn", "gem", "composer", "go"
    ]

    private static let packageMutatingVerbs: Set<String> = [
        "install", "remove", "purge", "uninstall", "upgrade", "dist-upgrade",
        "update", "autoremove", "add", "del", "delete", "erase", "reinstall",
        "refresh", "sync", "-s", "-u", "-r"
    ]

    private static let serviceMutatingVerbs: Set<String> = [
        "start", "stop", "restart", "reload", "enable", "disable", "mask",
        "unmask", "daemon-reload", "daemon-reexec", "kill", "isolate", "set-default"
    ]

    private static let sensitivePathMarkers: [String] = [
        "/etc/", "/boot/", "/root/", "/.ssh/", "/var/lib/", "/usr/lib/systemd",
        "/lib/systemd", "/sys/", "/proc/", "/dev/"
    ]

    /// 分析一条 shell 命令或脚本。`isScript` 为 true 时按整段脚本逐行/分段分析。
    static func analyze(_ command: String, isScript: Bool = false) -> AIOperation {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return AIOperation(kind: .unknown, risk: .high,
                               summary: "空命令", isPrivileged: false)
        }

        // 反引号 / $() 命令替换与 heredoc 使静态分析不可靠：按未知高风险处理
        if trimmed.contains("$(") || trimmed.contains("`") {
            return AIOperation(kind: .unknown, risk: .high,
                               summary: "包含命令替换，无法静态确认行为", isPrivileged: false)
        }
        if trimmed.contains("<<") {
            return AIOperation(kind: .fileWrite, risk: .high,
                               summary: "包含 heredoc 写入", isPrivileged: false)
        }

        let segments = splitSegments(trimmed)
        guard !segments.isEmpty else {
            return AIOperation(kind: .unknown, risk: .high,
                               summary: "无法解析命令", isPrivileged: false)
        }

        var privileged = false
        var kind: AIOperationKind = .readOnly
        var risk: AIRiskLevel = .low
        var summaries: [String] = []
        var sawReadOnly = false
        var sawUnknown = false

        for segment in segments {
            let analysis = analyzeSegment(segment)
            privileged = privileged || analysis.privileged
            if analysis.kind != .readOnly { sawReadOnly = false }
            if analysis.kind == .readOnly { sawReadOnly = true }
            if analysis.kind == .unknown { sawUnknown = true }

            if analysis.risk > risk { risk = analysis.risk }
            if analysis.kind != .readOnly {
                kind = merge(kind: kind, with: analysis.kind)
            }
            if !analysis.summary.isEmpty { summaries.append(analysis.summary) }
        }

        if privileged {
            kind = .privilegeEscalation
            risk = .critical
        }
        if kind == .readOnly, sawUnknown {
            kind = .unknown
            risk = .high
        }
        // 只读命令同时出现重定向写入等会由分段分析提升类型；
        // 整段脚本但未识别出任何风险时仍按脚本执行，按变更处理。
        if isScript, kind == .readOnly {
            kind = .unknown
            risk = .high
        }
        _ = sawReadOnly

        let summary = summaries.isEmpty
            ? (kind == .readOnly ? "只读查询" : "变更操作")
            : summaries.prefix(3).joined(separator: "；")
        return AIOperation(kind: kind, risk: risk, summary: summary, isPrivileged: privileged)
    }

    // MARK: 分段

    private struct SegmentAnalysis {
        var kind: AIOperationKind = .readOnly
        var risk: AIRiskLevel = .low
        var summary: String = ""
        var privileged: Bool = false
    }

    /// 按 `;`、换行、`&&`、`||`、`|` 切分（引号内的分隔符不切分）。
    private static func splitSegments(_ text: String) -> [String] {
        var segments: [String] = []
        var current = ""
        var quote: Character?
        var index = text.startIndex

        func flush() {
            let value = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty { segments.append(value) }
            current = ""
        }

        while index < text.endIndex {
            let ch = text[index]
            if let active = quote {
                current.append(ch)
                if ch == active { quote = nil }
                index = text.index(after: index)
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                current.append(ch)
                index = text.index(after: index)
                continue
            }
            let next = text.index(after: index)
            if ch == "&", next < text.endIndex, text[next] == "&" {
                flush()
                index = text.index(after: next)
                continue
            }
            if ch == "|", next < text.endIndex, text[next] == "|" {
                flush()
                index = text.index(after: next)
                continue
            }
            if ch == ";" || ch == "|" || ch == "\n" {
                flush()
                index = next
                continue
            }
            current.append(ch)
            index = next
        }
        flush()
        return segments
    }

    // MARK: 单段分析

    private static func analyzeSegment(_ raw: String) -> SegmentAnalysis {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var analysis = SegmentAnalysis()

        // 前置环境变量：FOO=bar cmd
        while let range = text.range(of: #"^[A-Za-z_][A-Za-z0-9_]*=[^\s]*\s+"#,
                                     options: .regularExpression) {
            text.removeSubrange(range)
        }

        // 权限提升
        let lower = text.lowercased()
        if lower.hasPrefix("sudo ") || lower == "sudo"
            || lower.hasPrefix("doas ") || lower == "doas"
            || lower.hasPrefix("su ") || lower == "su" {
            analysis.privileged = true
            analysis.kind = .privilegeEscalation
            analysis.risk = .critical
            analysis.summary = "权限提升操作"
            // 继续分析实际命令以合并风险
            let stripped = lower
                .replacingOccurrences(of: #"^(sudo|doas|su)\s+(-[^\s]+\s+)*"#,
                                      with: "",
                                      options: .regularExpression)
            if !stripped.isEmpty, stripped != lower {
                let inner = analyzeSegment(stripped)
                analysis.risk = max(analysis.risk, inner.risk)
            }
            return analysis
        }

        // 重定向写入（>、>>）到非 /dev/null：文件写入
        if let redirect = text.range(of: #">\s*(&)?\s*(/dev/null|/dev/stdout|/dev/stderr)?"#,
                                     options: .regularExpression) {
            let matched = String(text[redirect])
            let targetsNull = matched.contains("/dev/null")
                || matched.contains("/dev/stdout") || matched.contains("/dev/stderr")
            if !targetsNull {
                // `2>&1` 之类不算写入
                let isFdRedirect = matched.contains("&1") || matched.contains("&2")
                if !isFdRedirect {
                    analysis.kind = .fileWrite
                    analysis.risk = .medium
                    analysis.summary = "重定向写入文件"
                }
            }
        }

        let tokens = tokenize(text)
        guard let firstToken = tokens.first else { return analysis }
        let command = (firstToken as NSString).lastPathComponent
        let args = Array(tokens.dropFirst())

        // mkfs 系列（mkfs.ext4 / mkfs.xfs …）不可逆
        if command.hasPrefix("mkfs") {
            analysis.kind = .destructive
            analysis.risk = .critical
            analysis.summary = "格式化文件系统"
            return analysis
        }

        // 明确的高危命令
        if destructiveTokens.contains(command) {
            switch command {
            case "rm", "rmdir", "unlink":
                analysis.kind = .destructive
                analysis.risk = args.contains(where: { $0.hasPrefix("-") && $0.contains("r") })
                    ? .critical : .high
                analysis.summary = "删除文件或目录"
                return analysis
            case "mv", "cp", "chmod", "chown", "chgrp", "ln", "touch", "mkdir",
                 "tee", "install", "rsync", "tar", "unzip", "zip", "cpio":
                analysis.kind = .fileWrite
                analysis.risk = .medium
                analysis.summary = "修改文件系统"
                if affectsSensitivePath(args) {
                    analysis.risk = .high
                    analysis.summary = "修改敏感路径"
                }
                return analysis
            case "systemctl":
                return analyzeSystemctl(args, base: analysis)
            case "service":
                return analyzeService(args, base: analysis)
            case "docker", "podman":
                return analyzeContainer(args, base: analysis)
            case "kubectl", "helm":
                analysis.kind = .deployment
                analysis.risk = .high
                analysis.summary = "集群资源变更"
                return analysis
            case "apt", "apt-get", "aptitude", "dnf", "yum", "zypper", "apk",
                 "pacman", "snap", "flatpak", "brew", "pip", "pip3", "npm",
                 "yarn", "gem", "composer":
                return analyzePackage(command: command, args: args, base: analysis)
            case "mkfs", "fdisk", "sfdisk", "parted", "wipefs", "dd", "shred",
                 "truncate", "mkswap", "swapon", "swapoff":
                analysis.kind = .destructive
                analysis.risk = .critical
                analysis.summary = "磁盘/分区/不可逆操作"
                return analysis
            case "shutdown", "reboot", "poweroff", "halt", "init":
                analysis.kind = .destructive
                analysis.risk = .critical
                analysis.summary = "关机或重启"
                return analysis
            case "userdel", "groupdel", "passwd", "chpasswd", "visudo":
                analysis.kind = .destructive
                analysis.risk = .critical
                analysis.summary = "账户或权限变更"
                return analysis
            case "kill", "killall", "pkill":
                analysis.kind = .serviceChange
                analysis.risk = .high
                analysis.summary = "终止进程"
                return analysis
            case "iptables", "ip6tables", "nft", "ufw", "firewall-cmd",
                 "setenforce", "semanage":
                analysis.kind = .destructive
                analysis.risk = .critical
                analysis.summary = "防火墙或安全策略变更"
                return analysis
            case "crontab":
                analysis.kind = .fileWrite
                analysis.risk = .high
                analysis.summary = "修改计划任务"
                return analysis
            case "sed", "awk", "perl":
                if isInlineEdit(command: command, args: args) {
                    analysis.kind = .fileWrite
                    analysis.risk = .medium
                    analysis.summary = "就地修改文件"
                    return analysis
                }
                if command == "sed", args.first?.hasPrefix("-n") == true
                    || args.contains("-n") {
                    analysis.kind = .readOnly
                    analysis.summary = "文本筛选"
                    return analysis
                }
                analysis.kind = .unknown
                analysis.risk = .high
                analysis.summary = "脚本解释执行"
                return analysis
            case "python", "python3", "node", "ruby":
                analysis.kind = .unknown
                analysis.risk = .high
                analysis.summary = "脚本解释执行"
                return analysis
            case "git":
                return analyzeGit(args, base: analysis)
            case "curl", "wget":
                if isReadOnlyHTTP(command: command, args: args) {
                    analysis.kind = .readOnly
                    analysis.summary = "只读网络请求"
                    return analysis
                }
                analysis.kind = .unknown
                analysis.risk = .high
                analysis.summary = "可能产生副作用的网络请求"
                return analysis
            case "nc", "ncat", "socat", "telnet":
                analysis.kind = .unknown
                analysis.risk = .high
                analysis.summary = "网络连接工具"
                return analysis
            default:
                break
            }
        }

        // OpenSSL：只允许读取证书/版本信息；其余子命令按未知处理
        if command == "openssl" {
            let sub = args.first ?? ""
            if ["x509", "s_client", "version", "verify", "crl"].contains(sub) {
                analysis.kind = .readOnly
                analysis.risk = .low
                analysis.summary = "读取证书信息"
                return analysis
            }
            analysis.kind = .unknown
            analysis.risk = .high
            analysis.summary = "OpenSSL 未知子命令"
            return analysis
        }

        // 只读白名单命令：仍需检查危险参数
        if readOnlyCommands.contains(command) {
            // 重定向写入等已在前面识别：不得被命令名降级为只读
            if analysis.kind != .readOnly {
                return analysis
            }
            if command == "systemctl" {
                return analyzeSystemctl(args, base: analysis)
            }
            if command == "service" {
                return analyzeService(args, base: analysis)
            }
            if command == "docker" || command == "podman" {
                return analyzeContainer(args, base: analysis)
            }
            if command == "kubectl" {
                let verb = args.first ?? ""
                if ["get", "describe", "logs", "top", "explain", "version", "api-resources"]
                    .contains(verb) {
                    analysis.kind = .readOnly
                    return analysis
                }
                analysis.kind = .deployment
                analysis.risk = .high
                analysis.summary = "集群资源变更"
                return analysis
            }
            if command == "find" {
                if args.contains(where: { $0 == "-delete" || $0 == "-exec" || $0 == "-execdir" || $0 == "-ok" }) {
                    analysis.kind = .destructive
                    analysis.risk = .high
                    analysis.summary = "查找并删除/执行"
                    return analysis
                }
                analysis.summary = "文件查找"
                return analysis
            }
            if command == "xargs" {
                analysis.kind = .unknown
                analysis.risk = .high
                analysis.summary = "批量执行"
                return analysis
            }
            if command == "sh" || command == "bash" {
                // sh -n 语法检查只读；其他解释执行按未知处理
                if args.count >= 2, args[0] == "-n" {
                    analysis.kind = .readOnly
                    analysis.summary = "脚本语法检查"
                    return analysis
                }
                analysis.kind = .unknown
                analysis.risk = .high
                analysis.summary = "Shell 解释执行"
                return analysis
            }
            if command == "curl" || command == "wget" {
                if isReadOnlyHTTP(command: command, args: args) {
                    analysis.summary = "只读网络请求"
                    return analysis
                }
                analysis.kind = .unknown
                analysis.risk = .high
                analysis.summary = "可能产生副作用的网络请求"
                return analysis
            }
            if command == "mount" {
                analysis.kind = .destructive
                analysis.risk = .high
                analysis.summary = "挂载操作"
                return analysis
            }
            if command == "systemctl" {
                return analyzeSystemctl(args, base: analysis)
            }
            if command == "dpkg" || command == "rpm" || command == "apk"
                || command == "pacman" || command == "pip" || command == "pip3"
                || command == "npm" {
                // 查询类才允许；其余走包管理分析
                return analyzePackage(command: command, args: args, base: analysis)
            }
            analysis.kind = .readOnly
            analysis.summary = "只读查询"
            if affectsSensitivePath(args) {
                analysis.summary = "读取敏感路径"
            }
            return analysis
        }

        // 未识别命令：变更高风险（保守）
        if analysis.kind == .readOnly {
            analysis.kind = .unknown
            analysis.risk = .high
            analysis.summary = "未识别命令"
        }
        return analysis
    }

    // MARK: 子分析

    private static func analyzeSystemctl(_ args: [String], base: SegmentAnalysis) -> SegmentAnalysis {
        var result = base
        let verbs = args.filter { !$0.hasPrefix("-") }
        guard let verb = verbs.first else {
            result.kind = .readOnly
            result.summary = "systemctl 查询"
            return result
        }
        if ["status", "is-active", "is-enabled", "is-failed", "list-units",
            "list-unit-files", "show", "cat", "list-dependencies", "help", "get-default"]
            .contains(verb) {
            result.kind = .readOnly
            result.summary = "systemd 状态查询"
            return result
        }
        if serviceMutatingVerbs.contains(verb) {
            result.kind = .serviceChange
            result.risk = .medium
            result.summary = "修改 systemd 服务状态"
            return result
        }
        result.kind = .unknown
        result.risk = .high
        result.summary = "未识别的 systemctl 子命令"
        return result
    }

    private static func analyzeService(_ args: [String], base: SegmentAnalysis) -> SegmentAnalysis {
        var result = base
        guard let verb = args.first else {
            result.kind = .readOnly
            result.summary = "service 查询"
            return result
        }
        if verb == "status" {
            result.kind = .readOnly
            result.summary = "服务状态查询"
            return result
        }
        if serviceMutatingVerbs.contains(verb) {
            result.kind = .serviceChange
            result.risk = .medium
            result.summary = "修改服务状态"
            return result
        }
        result.kind = .unknown
        result.risk = .high
        result.summary = "未识别的 service 子命令"
        return result
    }

    private static func analyzeContainer(_ args: [String], base: SegmentAnalysis) -> SegmentAnalysis {
        var result = base
        guard let verb = args.first else {
            result.kind = .readOnly
            result.summary = "容器查询"
            return result
        }
        if ["ps", "images", "logs", "inspect", "version", "info", "stats",
            "top", "port", "diff", "history", "compose"].contains(verb) {
            if verb == "compose" {
                let sub = args.dropFirst().first ?? ""
                if ["ps", "logs", "config", "version", "top"].contains(sub) {
                    result.kind = .readOnly
                    result.summary = "Compose 查询"
                    return result
                }
                result.kind = .deployment
                result.risk = .high
                result.summary = "Compose 变更"
                return result
            }
            result.kind = .readOnly
            result.summary = "容器查询"
            return result
        }
        if ["run", "start", "stop", "restart", "rm", "rmi", "kill", "pull",
            "build", "push", "exec", "create", "update", "compose"].contains(verb) {
            result.kind = verb == "rm" || verb == "rmi" ? .destructive : .deployment
            result.risk = verb == "rm" || verb == "rmi" ? .high : .medium
            result.summary = "容器或镜像变更"
            return result
        }
        result.kind = .unknown
        result.risk = .high
        result.summary = "未识别的容器命令"
        return result
    }

    private static func analyzePackage(command: String,
                                       args: [String],
                                       base: SegmentAnalysis) -> SegmentAnalysis {
        var result = base
        let verb = args.first ?? ""
        let readOnlyQueries: Set<String> = [
            "list", "show", "info", "search", "policy", "ls", "-l", "-q", "-Q",
            "installed", "check-update", "list-installed", "--version", "-v"
        ]
        // `npm ls` / `pip list` 等只读
        if readOnlyQueries.contains(verb)
            || args.contains("--installed")
            || (command == "rpm" && args.contains("-qa")) {
            result.kind = .readOnly
            result.summary = "软件包查询"
            return result
        }
        if packageManagers.contains(command), packageMutatingVerbs.contains(verb) {
            result.kind = .packageChange
            result.risk = .medium
            result.summary = "安装/卸载/升级软件包"
            return result
        }
        result.kind = .unknown
        result.risk = .high
        result.summary = "未识别的软件包命令"
        return result
    }

    private static func analyzeGit(_ args: [String], base: SegmentAnalysis) -> SegmentAnalysis {
        var result = base
        guard let verb = args.first else {
            result.kind = .readOnly
            result.summary = "git 查询"
            return result
        }
        if ["status", "log", "diff", "show", "branch", "remote", "rev-parse",
            "describe", "tag", "config"].contains(verb) {
            // git config 可能写入；仅 --get/--list 视为只读
            if verb == "config", !args.contains(where: { $0 == "--get" || $0 == "--list" || $0 == "-l" }) {
                result.kind = .fileWrite
                result.risk = .medium
                result.summary = "修改 git 配置"
                return result
            }
            result.kind = .readOnly
            result.summary = "git 查询"
            return result
        }
        result.kind = .fileWrite
        result.risk = .medium
        result.summary = "git 仓库变更"
        return result
    }

    private static func isInlineEdit(command: String, args: [String]) -> Bool {
        switch command {
        case "sed":
            return args.contains(where: { $0 == "-i" || $0.hasPrefix("-i") })
        case "perl":
            return args.contains(where: { $0.hasPrefix("-i") })
        case "awk":
            // awk 本身不写文件（除非重定向，已在前面处理）
            return false
        default:
            return false
        }
    }

    private static func isReadOnlyHTTP(command: String, args: [String]) -> Bool {
        if command == "wget" {
            // wget 基本都会写文件
            return false
        }
        let mutatingFlags: Set<String> = [
            "-X", "--request", "-d", "--data", "--data-raw", "--data-binary",
            "-F", "--form", "-T", "--upload-file", "-o", "--output",
            "-O", "--remote-name", "-c", "--cookie-jar"
        ]
        for arg in args where mutatingFlags.contains(arg) {
            _ = arg
            return false
        }
        if let index = args.firstIndex(of: "-X"),
           args.indices.contains(index + 1),
           args[index + 1].uppercased() != "GET" {
            return false
        }
        return true
    }

    private static func affectsSensitivePath(_ args: [String]) -> Bool {
        args.contains { arg in
            let value = arg.lowercased()
            return sensitivePathMarkers.contains { value.contains($0) }
        }
    }

    private static func tokenize(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        for ch in text {
            if let active = quote {
                if ch == active { quote = nil } else { current.append(ch) }
                continue
            }
            if ch == "'" || ch == "\"" {
                quote = ch
                continue
            }
            if ch == " " || ch == "\t" {
                if !current.isEmpty { tokens.append(current); current = "" }
                continue
            }
            current.append(ch)
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func merge(kind: AIOperationKind, with other: AIOperationKind) -> AIOperationKind {
        if other == .readOnly { return kind }
        if kind == .readOnly { return other }
        // 风险更高的类别优先：destructive > privilege > deployment > service > package > file > unknown
        let priority: [AIOperationKind: Int] = [
            .destructive: 7, .privilegeEscalation: 6, .deployment: 5,
            .serviceChange: 4, .packageChange: 3, .fileWrite: 2, .unknown: 1,
            .readOnly: 0
        ]
        return (priority[other] ?? 0) > (priority[kind] ?? 0) ? other : kind
    }
}
