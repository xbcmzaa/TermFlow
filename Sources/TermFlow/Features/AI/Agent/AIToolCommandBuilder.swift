import Foundation

// MARK: - 敏感数据与路径防护

enum AISensitiveDataGuard {

    /// 命令中一旦出现这些模式，直接拒绝（凭据/环境变量/私钥/敏感账户文件）。
    private static let deniedPatterns: [String] = [
        "/etc/shadow", "/etc/gshadow", "/etc/sudoers", "/etc/sudoers.d",
        "/etc/pam.d", "/etc/ld.so.preload",
        "/.ssh/", "/root/.ssh", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519",
        "/proc/", "/environ", "printenv",
        "aws_secret", "aws_access_key", "private_key", "private key",
        ".env", "credentials", "secret_key", "api_key", "apikey",
        "authorized_keys", "/etc/master.passwd", "/etc/security/opasswd"
    ]

    static func containsSensitiveReference(_ command: String) -> Bool {
        let lower = command.lowercased()
        if deniedPatterns.contains(where: { lower.contains($0) }) {
            return true
        }
        // 直接导出环境变量（env / export）同样视为凭据泄露
        if lower.range(of: #"(^|[;&|]\s*|\n\s*)env(\s|$)"#,
                       options: .regularExpression) != nil {
            return true
        }
        if lower.range(of: #"(^|[;&|]\s*|\n\s*)export\s"#,
                       options: .regularExpression) != nil {
            return true
        }
        return false
    }

    /// 写入路径的硬性禁止列表（即使完全访问也不允许 AI 修改）。
    private static let writeDeniedPrefixes: [String] = [
        "/etc/shadow", "/etc/gshadow", "/etc/sudoers", "/etc/passwd",
        "/etc/group", "/etc/security/", "/etc/pam.d/", "/etc/ld.so.preload",
        "/root/.ssh", "/etc/ssh/ssh_host_", "/boot/", "/dev/", "/proc/",
        "/sys/", "/etc/master.passwd"
    ]

    /// 写入需要高风险确认的关键路径。
    private static let writeHighRiskPrefixes: [String] = [
        "/etc/ssh/", "/etc/fstab", "/etc/netplan/", "/etc/network/",
        "/etc/resolv.conf", "/etc/hosts", "/etc/crontab", "/etc/cron.",
        "/etc/systemd/system/", "/usr/lib/systemd/", "/lib/systemd/",
        "/etc/default/grub", "/etc/security/limits"
    ]

    static func isWriteDenied(_ path: String) -> Bool {
        let value = path.lowercased()
        return writeDeniedPrefixes.contains { value.hasPrefix($0) || value.contains($0) }
    }

    static func writeRisk(_ path: String) -> AIRiskLevel {
        let value = path.lowercased()
        if writeHighRiskPrefixes.contains(where: { value.hasPrefix($0) || value.contains($0) }) {
            return .high
        }
        return .medium
    }

    /// 只读读取也禁止凭据类文件。
    private static let readDeniedPrefixes: [String] = [
        "/etc/shadow", "/etc/gshadow", "/etc/sudoers", "/etc/sudoers.d",
        "/root/.ssh", "/etc/ssh/ssh_host_", "/proc/", "/sys/", "/dev/",
        "/etc/security/opasswd", "/etc/master.passwd"
    ]

    static func isReadDenied(_ path: String) -> Bool {
        let value = path.lowercased()
        if value.contains("/environ") || value.contains("id_rsa")
            || value.contains("id_ed25519") || value.contains(".pem")
            || value.contains(".key") || value.contains(".env") {
            return true
        }
        return readDeniedPrefixes.contains { value.hasPrefix($0) }
    }
}

enum AISafeRemotePath {

    static func readPath(_ raw: String) throws -> String {
        let path = try normalize(raw)
        guard !AISensitiveDataGuard.isReadDenied(path) else {
            throw AIToolPlanError.denied("禁止读取凭据、私钥、环境变量或系统敏感文件：\(path)")
        }
        return path
    }

    static func writePath(_ raw: String) throws -> String {
        let path = try normalize(raw)
        guard !AISensitiveDataGuard.isWriteDenied(path) else {
            throw AIToolPlanError.denied("禁止修改系统安全关键文件：\(path)")
        }
        return path
    }

    private static func normalize(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.hasPrefix("/") else {
            throw AIToolPlanError.invalid("必须使用绝对路径：\(value)")
        }
        guard !value.contains(".."), !value.contains("\n"), !value.contains("\r"),
              !value.contains("\0") else {
            throw AIToolPlanError.invalid("路径包含非法片段")
        }
        guard value.count <= 1_024 else {
            throw AIToolPlanError.invalid("路径过长")
        }
        // 去掉重复斜杠
        var normalized = value
        while normalized.contains("//") {
            normalized = normalized.replacingOccurrences(of: "//", with: "/")
        }
        if normalized.count > 1, normalized.hasSuffix("/") { normalized.removeLast() }
        return normalized
    }
}

enum AICommandSanitizer {
    /// 远端执行禁止交互式 sudo：统一改写为 `sudo -n`（不回传密码、不挂起等待）。
    /// 若服务器未配置 NOPASSWD，命令会快速失败并如实回报，而不是索取密码。
    static func nonInteractiveSudo(_ command: String) -> String {
        var lines: [String] = []
        for line in command.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(line)
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            if trimmed == "sudo" {
                lines.append(text.replacingOccurrences(of: "sudo", with: "sudo -n"))
            } else if trimmed.hasPrefix("sudo ") {
                let replaced = text.replacingOccurrences(of: "sudo ", with: "sudo -n ")
                lines.append(replaced)
            } else {
                lines.append(text)
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - 工具命令计划

struct AIToolCommandPlan: Equatable, Sendable {
    let toolName: String
    let title: String
    /// 实际下发的 shell 脚本（只在内存中使用，不写入任务记录/审计/日志）
    let command: String
    /// 展示给用户审阅的安全文本（已遮蔽识别到的命令行凭据；批准界面 / 任务记录使用）
    let displayText: String
    /// 识别并遮蔽的敏感参数数量（0 表示未识别到，不代表绝对没有）
    let hiddenSecretCount: Int
    /// 文件类工具的目标路径（用于本地路径策略）；命令类工具为 nil
    let targetPath: String?
    let purpose: String
    let impact: String
    let declaredOperation: AIOperation
    let timeout: TimeInterval

    init(toolName: String,
         title: String,
         command: String,
         displayText: String,
         hiddenSecretCount: Int = 0,
         targetPath: String? = nil,
         purpose: String,
         impact: String,
         declaredOperation: AIOperation,
         timeout: TimeInterval) {
        self.toolName = toolName
        self.title = title
        self.command = command
        self.displayText = displayText
        self.hiddenSecretCount = hiddenSecretCount
        self.targetPath = targetPath
        self.purpose = purpose
        self.impact = impact
        self.declaredOperation = declaredOperation
        self.timeout = timeout
    }
}

enum AIToolCommandBuilder {

    static func plan(tool name: String, arguments: AIToolArguments) throws -> AIToolCommandPlan {
        guard let spec = AIToolCatalog.spec(named: name) else {
            throw AIToolPlanError.invalid("未知工具：\(name)")
        }

        let built: (command: String, display: String, operation: AIOperation)
        var targetPath: String?
        switch name {
        case "get_system_info":
            built = (readOnlySystemInfo(), "", .readOnly("读取系统信息"))
        case "get_cpu_memory":
            built = (readOnlyCPUMemory(), "", .readOnly("读取 CPU/内存"))
        case "get_disk_usage":
            built = (readOnlyDisk(), "", .readOnly("读取磁盘使用"))
        case "get_network_info":
            built = (readOnlyNetwork(), "", .readOnly("读取网络信息"))
        case "get_process_list":
            built = (readOnlyProcesses(), "", .readOnly("读取进程列表"))
        case "get_service_status":
            let unit = try unitName(arguments)
            built = (serviceStatus(unit), "", .readOnly("读取服务状态"))
        case "get_listening_ports":
            built = (readOnlyPorts(), "", .readOnly("读取监听端口"))
        case "get_system_logs":
            let unit = try optionalUnit(arguments)
            let lines = arguments.optionalInt("lines", range: 1...500) ?? 100
            built = (systemLogs(unit: unit, lines: lines), "", .readOnly("读取系统日志"))
        case "get_package_list":
            built = (packageList(), "", .readOnly("读取软件包列表"))
        case "get_runtime_versions":
            built = (runtimeVersions(), "", .readOnly("读取运行时版本"))
        case "get_os_release":
            built = (osRelease(), "", .readOnly("读取发行版信息"))
        case "read_remote_file":
            let path = try AISafeRemotePath.readPath(arguments.requiredString("path"))
            targetPath = path
            let limit = arguments.optionalInt("maxBytes", range: 1_024...131_072) ?? 64 * 1_024
            built = (readFile(path, limit: limit), "", .readOnly("读取文件"))
        case "list_remote_directory":
            let path = try AISafeRemotePath.readPath(arguments.requiredString("path"))
            targetPath = path
            built = (listDirectory(path), "", .readOnly("列目录"))
        case "collect_service_diagnostics":
            let unit = try unitName(arguments)
            let lines = arguments.optionalInt("lines", range: 10...300) ?? 80
            built = (diagnostics(unit, lines: lines), "", .readOnly("收集服务诊断证据"))
        case "verify_deployment":
            let unit = try unitName(arguments)
            let port = try optionalPort(arguments)
            let path = try httpPath(arguments)
            built = (verifyDeployment(unit: unit, port: port, path: path), "",
                     .readOnly("验证部署"))
        case "check_service_health":
            let unit = try unitName(arguments)
            let port = try optionalPort(arguments)
            built = (checkHealth(unit: unit, port: port), "", .readOnly("检查服务健康"))
        case "check_package":
            let package = try packageName(arguments)
            built = (checkPackage(package), "", .readOnly("检查软件包"))
        case "execute_readonly_command":
            let command = try arguments.requiredString("command", maxLength: 8_192)
            let operation = AICommandAnalyzer.analyze(command)
            guard operation.kind == .readOnly, !operation.isPrivileged else {
                throw AIToolPlanError.denied("该命令无法确认为只读，已拒绝；请改用普通命令工具并申请批准")
            }
            guard !AISensitiveDataGuard.containsSensitiveReference(command) else {
                throw AIToolPlanError.denied("命令涉及凭据、环境变量或敏感系统文件，已拒绝")
            }
            built = (command, command, operation)
        case "execute_shell_command":
            let raw = try arguments.requiredString("command", maxLength: 65_536)
            guard !AISensitiveDataGuard.containsSensitiveReference(raw) else {
                throw AIToolPlanError.denied("命令涉及凭据、环境变量或敏感系统文件，已拒绝")
            }
            let command = AICommandSanitizer.nonInteractiveSudo(raw)
            built = (command, command, AICommandAnalyzer.analyze(raw))
        case "execute_script":
            let raw = try arguments.requiredString("script", maxLength: 131_072)
            guard !AISensitiveDataGuard.containsSensitiveReference(raw) else {
                throw AIToolPlanError.denied("脚本涉及凭据、环境变量或敏感系统文件，已拒绝")
            }
            let script = AICommandSanitizer.nonInteractiveSudo(raw)
            built = (script, script, AICommandAnalyzer.analyze(raw, isScript: true))
        case "validate_shell_script":
            let script = try arguments.requiredString("script", maxLength: 131_072)
            built = (validateScript(script), script, .readOnly("检查脚本语法"))
        case "create_remote_file":
            let path = try AISafeRemotePath.writePath(arguments.requiredString("path"))
            targetPath = path
            let content = try arguments.requiredString("content", maxLength: 262_144)
            let createDirs = arguments.bool("createDirectories") ?? false
            let operation = writeOperation(path)
            built = (createFile(path, content: content, createDirectories: createDirs),
                     "创建/覆盖文件：\(path)\n\n\(content)",
                     operation)
        case "update_remote_file":
            let path = try AISafeRemotePath.writePath(arguments.requiredString("path"))
            targetPath = path
            let content = try arguments.requiredString("content", maxLength: 262_144)
            let operation = writeOperation(path)
            built = (updateFile(path, content: content),
                     "更新文件（备份 + diff + 原子替换）：\(path)\n\n\(content)",
                     operation)
        case "backup_remote_file":
            let path = try AISafeRemotePath.writePath(arguments.requiredString("path"))
            targetPath = path
            built = (backupFile(path), "备份文件：\(path)",
                     AIOperation(kind: .fileWrite, risk: .low,
                                 summary: "备份文件", isPrivileged: false))
        case "compare_remote_file":
            let path = try AISafeRemotePath.readPath(arguments.requiredString("path"))
            targetPath = path
            let content = try arguments.requiredString("content", maxLength: 262_144)
            built = (compareFile(path, content: content), "比较文件：\(path)",
                     .readOnly("比较配置差异"))
        case "inspect_config":
            let path = try AISafeRemotePath.readPath(arguments.requiredString("path"))
            targetPath = path
            built = (inspectConfig(path), "", .readOnly("检查配置"))
        case "install_package":
            let package = try packageName(arguments)
            built = (installPackage(package), "安装软件包：\(package)",
                     AIOperation(kind: .packageChange, risk: .medium,
                                 summary: "安装软件包", isPrivileged: false))
        case "remove_package":
            let package = try packageName(arguments)
            built = (removePackage(package), "卸载软件包：\(package)",
                     AIOperation(kind: .destructive, risk: .high,
                                 summary: "卸载软件包", isPrivileged: false))
        case "start_service", "stop_service", "restart_service",
             "enable_service", "disable_service":
            let unit = try unitName(arguments)
            let verb = String(name.split(separator: "_").first ?? "restart")
            built = (serviceAction(verb: verb, unit: unit), "systemctl \(verb) \(unit)",
                     AIOperation(kind: .serviceChange, risk: .medium,
                                 summary: "修改服务状态", isPrivileged: false))
        default:
            throw AIToolPlanError.invalid("未知工具：\(name)")
        }

        let rawDisplay = built.display.isEmpty ? built.command : built.display
        // 安全表示层：执行原文保留在 command；审批展示与持久化只用脱敏文本。
        let masked = AICommandSecretMasker.mask(rawDisplay)
        return AIToolCommandPlan(
            toolName: spec.name,
            title: spec.title,
            command: built.command,
            displayText: masked.text,
            hiddenSecretCount: masked.hiddenCount,
            targetPath: targetPath,
            purpose: spec.purpose,
            impact: spec.impact,
            declaredOperation: built.operation.kind == .readOnly
                ? built.operation
                : AIPermissionPolicy.combinedOperation(declared: spec.declaredOperation,
                                                        commandAnalysis: built.operation),
            timeout: spec.timeout
        )
    }

    // MARK: 参数校验

    private static func unitName(_ arguments: AIToolArguments) throws -> String {
        let value = try arguments.requiredString("unit", maxLength: 100)
        guard value.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.@:-]*$"#,
                          options: .regularExpression) != nil else {
            throw AIToolPlanError.invalid("服务单元名不合法：\(value)")
        }
        return value
    }

    private static func optionalUnit(_ arguments: AIToolArguments) throws -> String? {
        guard let value = arguments.string("unit")?.trimmingCharacters(in: .whitespaces),
              !value.isEmpty else { return nil }
        guard value.range(of: #"^[A-Za-z0-9][A-Za-z0-9_.@:-]*$"#,
                          options: .regularExpression) != nil else {
            throw AIToolPlanError.invalid("服务单元名不合法：\(value)")
        }
        return value
    }

    private static func packageName(_ arguments: AIToolArguments) throws -> String {
        let value = try arguments.requiredString("name", maxLength: 100)
        guard value.range(of: #"^[A-Za-z0-9][A-Za-z0-9.+:=~_-]*$"#,
                          options: .regularExpression) != nil else {
            throw AIToolPlanError.invalid("软件包名不合法：\(value)")
        }
        return value
    }

    private static func optionalPort(_ arguments: AIToolArguments) throws -> Int? {
        guard let port = arguments.int("port") else { return nil }
        guard (1...65_535).contains(port) else {
            throw AIToolPlanError.invalid("端口不合法：\(port)")
        }
        return port
    }

    private static func httpPath(_ arguments: AIToolArguments) throws -> String {
        let value = arguments.string("path")?.trimmingCharacters(in: .whitespaces) ?? "/"
        guard value.hasPrefix("/"), !value.contains(" "), !value.contains("\n"),
              value.count <= 256 else {
            throw AIToolPlanError.invalid("HTTP 路径不合法")
        }
        return value
    }

    private static func writeOperation(_ path: String) -> AIOperation {
        let risk = AISensitiveDataGuard.writeRisk(path)
        if risk == .high {
            return AIOperation(kind: .destructive, risk: .high,
                               summary: "修改关键系统配置", isPrivileged: false)
        }
        return AIOperation(kind: .fileWrite, risk: .medium,
                           summary: "修改远程文件", isPrivileged: false)
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func contentDelimiter() -> String {
        "___XT_CONTENT_" + UUID().uuidString.replacingOccurrences(of: "-", with: "") + "___"
    }

    // MARK: 只读脚本

    private static func readOnlySystemInfo() -> String {
        """
        echo "== uname =="
        uname -a 2>&1
        echo "== os-release =="
        cat /etc/os-release 2>/dev/null || cat /usr/lib/os-release 2>/dev/null || echo "os-release 不可用"
        echo "== hostname =="
        hostname 2>&1
        echo "== uptime =="
        uptime 2>&1
        """
    }

    private static func readOnlyCPUMemory() -> String {
        """
        echo "== cpu cores =="
        nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo "不可用"
        echo "== load =="
        uptime 2>&1
        echo "== meminfo =="
        head -n 5 /proc/meminfo 2>/dev/null || echo "不可用"
        echo "== free =="
        free -m 2>/dev/null || vm_stat 2>/dev/null || echo "不可用"
        """
    }

    private static func readOnlyDisk() -> String {
        """
        echo "== df -h =="
        df -h 2>&1
        echo "== df -i =="
        df -i 2>&1
        echo "== lsblk =="
        lsblk 2>/dev/null || echo "lsblk 不可用"
        """
    }

    private static func readOnlyNetwork() -> String {
        """
        echo "== addresses =="
        ip -br addr 2>/dev/null || ifconfig 2>/dev/null || echo "不可用"
        echo "== routes =="
        ip route 2>/dev/null || route -n 2>/dev/null || echo "不可用"
        echo "== listening =="
        ss -tuln 2>/dev/null || netstat -tuln 2>/dev/null || echo "不可用"
        """
    }

    private static func readOnlyProcesses() -> String {
        """
        echo "== top cpu =="
        if ps aux --sort=-%cpu >/dev/null 2>&1; then
          ps aux --sort=-%cpu | head -n 21
        else
          ps aux 2>/dev/null | head -n 21
        fi
        echo "== top memory =="
        if ps aux --sort=-%mem >/dev/null 2>&1; then
          ps aux --sort=-%mem | head -n 21
        else
          ps aux 2>/dev/null | head -n 21
        fi
        """
    }

    private static func serviceStatus(_ unit: String) -> String {
        """
        systemctl status --no-pager -l \(quote(unit)) 2>&1
        echo "is-active: $(systemctl is-active \(quote(unit)) 2>&1)"
        echo "is-enabled: $(systemctl is-enabled \(quote(unit)) 2>&1)"
        """
    }

    private static func readOnlyPorts() -> String {
        """
        ss -tulnp 2>/dev/null || netstat -tulnp 2>/dev/null || echo "端口工具不可用"
        """
    }

    private static func systemLogs(unit: String?, lines: Int) -> String {
        var command = "journalctl -n \(lines) --no-pager 2>&1"
        if let unit {
            command = "journalctl -u \(quote(unit)) -n \(lines) --no-pager 2>&1"
        }
        return """
        if command -v journalctl >/dev/null 2>&1; then
          \(command)
        else
          echo "journalctl 不可用；未读取其他日志来源"
        fi
        """
    }

    private static func packageList() -> String {
        """
        if command -v dpkg-query >/dev/null 2>&1; then
          dpkg-query -W -f='${Package} ${Version}\\n' 2>/dev/null | head -n 200
        elif command -v rpm >/dev/null 2>&1; then
          rpm -qa 2>/dev/null | head -n 200
        elif command -v apk >/dev/null 2>&1; then
          apk info 2>/dev/null | head -n 200
        elif command -v pacman >/dev/null 2>&1; then
          pacman -Q 2>/dev/null | head -n 200
        else
          echo "无法识别包管理器"
        fi
        """
    }

    private static func runtimeVersions() -> String {
        """
        for cmd in node npm python3 python java go docker nginx mysql psql redis-server git; do
          if command -v "$cmd" >/dev/null 2>&1; then
            echo "== $cmd =="
            ( "$cmd" --version 2>&1 || "$cmd" -v 2>&1 ) | head -n 2
          fi
        done
        """
    }

    private static func osRelease() -> String {
        """
        cat /etc/os-release 2>/dev/null || echo "os-release 不可用"
        echo "== kernel =="
        uname -r 2>&1
        """
    }

    private static func readFile(_ path: String, limit: Int) -> String {
        """
        if [ ! -f \(quote(path)) ]; then echo "文件不存在：\(path)"; exit 1; fi
        echo "bytes: $(wc -c < \(quote(path)) 2>/dev/null)"
        echo "== content =="
        head -c \(limit) \(quote(path)) 2>&1
        """
    }

    private static func listDirectory(_ path: String) -> String {
        """
        if [ ! -d \(quote(path)) ]; then echo "目录不存在：\(path)"; exit 1; fi
        ls -la \(quote(path)) 2>&1 | head -n 200
        """
    }

    private static func diagnostics(_ unit: String, lines: Int) -> String {
        """
        echo "== service =="
        systemctl status --no-pager -l \(quote(unit)) 2>&1 | head -n 60
        echo "is-active: $(systemctl is-active \(quote(unit)) 2>&1)"
        echo "== logs =="
        if command -v journalctl >/dev/null 2>&1; then
          journalctl -u \(quote(unit)) -n \(lines) --no-pager 2>&1 | tail -n \(lines)
        else
          echo "journalctl 不可用"
        fi
        echo "== ports =="
        ss -tuln 2>/dev/null | head -n 60 || echo "不可用"
        echo "== disk =="
        df -h 2>&1 | head -n 20
        echo "== memory =="
        free -m 2>/dev/null || echo "不可用"
        """
    }

    private static func verifyDeployment(unit: String, port: Int?, path: String) -> String {
        var lines: [String] = [
            "echo \"== service ==\"",
            "systemctl is-active \(quote(unit)) 2>&1",
            "systemctl is-enabled \(quote(unit)) 2>&1",
            "echo \"== ports ==\"",
            "ss -tuln 2>/dev/null | head -n 80 || echo \"端口工具不可用\""
        ]
        if let port {
            lines.append("echo \"== port \(port) ==\"")
            lines.append("if ss -tuln 2>/dev/null | grep -q ':\(port) '; then echo \"LISTEN \(port): yes\"; else echo \"LISTEN \(port): no\"; fi")
            lines.append("echo \"== http ==\"")
            lines.append("if command -v curl >/dev/null 2>&1; then curl -fsS --max-time 5 \"http://127.0.0.1:\(port)\(path)\" 2>&1 | head -c 4096; else echo \"curl 不可用\"; fi")
        }
        lines.append("echo \"== verify done ==\"")
        return lines.joined(separator: "\n")
    }

    private static func checkHealth(unit: String, port: Int?) -> String {
        var script = """
        echo "== service =="
        systemctl is-active \(quote(unit)) 2>&1
        systemctl is-enabled \(quote(unit)) 2>&1
        """
        if let port {
            script += """

            echo "== port \(port) =="
            if ss -tuln 2>/dev/null | grep -q ':\(port) '; then echo "LISTEN \(port): yes"; else echo "LISTEN \(port): no"; fi
            """
        }
        return script
    }

    private static func checkPackage(_ package: String) -> String {
        """
        if command -v dpkg-query >/dev/null 2>&1; then
          dpkg-query -W -f='${Status} ${Version}\\n' \(quote(package)) 2>&1
        elif command -v rpm >/dev/null 2>&1; then
          rpm -q \(quote(package)) 2>&1
        elif command -v apk >/dev/null 2>&1; then
          apk info -e \(quote(package)) 2>&1
        elif command -v pacman >/dev/null 2>&1; then
          pacman -Q \(quote(package)) 2>&1
        else
          echo "无法识别包管理器"
        fi
        """
    }

    // MARK: 命令 / 脚本

    private static func validateScript(_ script: String) -> String {
        let delimiter = contentDelimiter()
        return """
        __XT_TMP=$(mktemp 2>/dev/null) || { echo "无法创建临时文件"; exit 97; }
        cat > "$__XT_TMP" <<'\(delimiter)'
        \(script)
        \(delimiter)
        sh -n "$__XT_TMP"
        __XT_CODE=$?
        rm -f "$__XT_TMP"
        echo "sh -n exit: $__XT_CODE"
        exit $__XT_CODE
        """
    }

    // MARK: 文件

    private static func createFile(_ path: String, content: String,
                                   createDirectories: Bool) -> String {
        let delimiter = contentDelimiter()
        var script = ""
        if createDirectories {
            script += "mkdir -p $(dirname \(quote(path))) 2>&1 || exit 1\n"
        }
        script += """
        __XT_TS=$(date +%Y%m%d%H%M%S)
        if [ -e \(quote(path)) ]; then
          cp -p \(quote(path)) "\(path).xt-bak.$__XT_TS" 2>/dev/null && echo "backup: \(path).xt-bak.$__XT_TS"
        fi
        cat > \(quote(path)) <<'\(delimiter)'
        \(content)
        \(delimiter)
        echo "bytes: $(wc -c < \(quote(path)) 2>/dev/null)"
        """
        return script
    }

    private static func updateFile(_ path: String, content: String) -> String {
        let delimiter = contentDelimiter()
        return """
        __XT_TS=$(date +%Y%m%d%H%M%S)
        __XT_DIR=$(dirname \(quote(path)))
        __XT_BAK="\(path).xt-bak.$__XT_TS"
        if [ -f \(quote(path)) ]; then
          cp -p \(quote(path)) "$__XT_BAK" 2>/dev/null && echo "backup: $__XT_BAK"
        fi
        __XT_TMP="$__XT_DIR/.xt-tmp.$$"
        cat > "$__XT_TMP" <<'\(delimiter)'
        \(content)
        \(delimiter)
        echo "== diff =="
        diff -u \(quote(path)) "$__XT_TMP" 2>&1 || true
        mv -f "$__XT_TMP" \(quote(path)) || { echo "替换失败"; rm -f "$__XT_TMP"; exit 1; }
        echo "bytes: $(wc -c < \(quote(path)) 2>/dev/null)"
        """
    }

    private static func backupFile(_ path: String) -> String {
        """
        if [ ! -e \(quote(path)) ]; then echo "文件不存在：\(path)"; exit 1; fi
        __XT_TS=$(date +%Y%m%d%H%M%S)
        __XT_BAK="\(path).xt-bak.$__XT_TS"
        cp -p \(quote(path)) "$__XT_BAK" || exit 1
        echo "backup: $__XT_BAK"
        """
    }

    private static func compareFile(_ path: String, content: String) -> String {
        let delimiter = contentDelimiter()
        return """
        __XT_TMP=$(mktemp 2>/dev/null) || { echo "无法创建临时文件"; exit 97; }
        cat > "$__XT_TMP" <<'\(delimiter)'
        \(content)
        \(delimiter)
        diff -u \(quote(path)) "$__XT_TMP" 2>&1
        __XT_CODE=$?
        rm -f "$__XT_TMP"
        exit $__XT_CODE
        """
    }

    private static func inspectConfig(_ path: String) -> String {
        """
        if [ ! -f \(quote(path)) ]; then echo "文件不存在：\(path)"; exit 1; fi
        echo "lines: $(wc -l < \(quote(path)) 2>/dev/null) bytes: $(wc -c < \(quote(path)) 2>/dev/null)"
        echo "== content (max 16KB) =="
        head -c 16384 \(quote(path)) 2>&1
        """
    }

    // MARK: 软件包 / 服务

    private static func installPackage(_ package: String) -> String {
        """
        if command -v apt-get >/dev/null 2>&1; then
          DEBIAN_FRONTEND=noninteractive apt-get install -y \(quote(package)) 2>&1
        elif command -v dnf >/dev/null 2>&1; then
          dnf install -y \(quote(package)) 2>&1
        elif command -v yum >/dev/null 2>&1; then
          yum install -y \(quote(package)) 2>&1
        elif command -v zypper >/dev/null 2>&1; then
          zypper --non-interactive install \(quote(package)) 2>&1
        elif command -v apk >/dev/null 2>&1; then
          apk add --no-cache \(quote(package)) 2>&1
        elif command -v pacman >/dev/null 2>&1; then
          pacman -S --noconfirm \(quote(package)) 2>&1
        else
          echo "无法识别的包管理器；未执行安装"
          exit 90
        fi
        """
    }

    private static func removePackage(_ package: String) -> String {
        """
        if command -v apt-get >/dev/null 2>&1; then
          DEBIAN_FRONTEND=noninteractive apt-get remove -y \(quote(package)) 2>&1
        elif command -v dnf >/dev/null 2>&1; then
          dnf remove -y \(quote(package)) 2>&1
        elif command -v yum >/dev/null 2>&1; then
          yum remove -y \(quote(package)) 2>&1
        elif command -v zypper >/dev/null 2>&1; then
          zypper --non-interactive remove \(quote(package)) 2>&1
        elif command -v apk >/dev/null 2>&1; then
          apk del \(quote(package)) 2>&1
        elif command -v pacman >/dev/null 2>&1; then
          pacman -R --noconfirm \(quote(package)) 2>&1
        else
          echo "无法识别的包管理器；未执行卸载"
          exit 90
        fi
        """
    }

    private static func serviceAction(verb: String, unit: String) -> String {
        let allowed = ["start", "stop", "restart", "enable", "disable"]
        guard allowed.contains(verb) else {
            return "echo \"不支持的服务操作\"; exit 91"
        }
        return """
        systemctl \(verb) \(quote(unit)) 2>&1
        echo "is-active: $(systemctl is-active \(quote(unit)) 2>&1)"
        """
    }
}
