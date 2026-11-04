import Foundation
import Combine

// MARK: - TermFlow Mock 数据引擎（V2.0 UI Phase 1）
// 驱动三栏 UI 的动态演示数据：60s 滑动窗口指标 / 终端心跳 / 传输队列推进 / 智能目录跟随演示
// Phase 2/3 替换为真实 Session 层后本文件整体移除；接口边界见 docs/UI_PHASE_1_ARCHITECTURE.md

@MainActor
final class MockDataEngine: ObservableObject {

    // MARK: 发布数据

    @Published private(set) var servers: [MockServer] = []
    @Published private(set) var terminals: [MockTerminalSession] = []
    @Published private(set) var fileRoots: [MockFileNode] = []
    @Published private(set) var histories: [UUID: [MockMetricFrame]] = [:]
    @Published private(set) var processes: [UUID: [MockProcess]] = [:]
    @Published private(set) var partitions: [UUID: [MockDiskPartition]] = [:]
    @Published private(set) var transfers: [MockTransfer] = []
    @Published private(set) var snippets: [MockSnippet] = []
    @Published private(set) var lastUpdated: Date?
    @Published var paused = false

    /// 采集间隔（秒，5.2：1/2/5/10/30，默认 2）
    @Published var interval: TimeInterval = 2 {
        didSet { metricAccumulator = 0 }
    }

    // MARK: 私有

    private var timer: AnyCancellable?
    private var metricAccumulator: TimeInterval = 0
    private var tickCount = 0
    private var phase: [UUID: Double] = [:]

    /// 目录跟随演示轮换（"用户在终端 cd，左栏自动跟随"的动态效果）
    private let cwdDemo: [String] = [
        "/home/user",
        "/var/www",
        "/etc/nginx",
        "/var/log",
        "/home/user/projects/web-app",
    ]
    private var cwdIndex = 0

    init() {
        buildServers()
        buildTerminals()
        buildFileTree()
        buildProcesses()
        buildPartitions()
        buildTransfers()
        buildSnippets()
        seedHistories()
        startTicking()
    }


    // MARK: 外部动作

    func refreshNow() {
        pushMetricFrame()
    }

    func selectServer(_ id: UUID) {
        if servers.contains(where: { $0.id == id }) {
            objectWillChange.send()
        }
    }

    /// 快捷命令填入终端（4.8：默认只填入不执行；autoRun 片段由调用方决定是否回车）
    func typeCommand(into terminalID: UUID, snippet: MockSnippet) {
        guard let idx = terminals.firstIndex(where: { $0.id == terminalID }) else { return }
        if snippet.autoRun {
            appendLine(to: idx, text: "$ \(snippet.command)", kind: .command)
            appendAutoRunOutput(to: idx, snippet: snippet)
            terminals[idx].pendingCommand = nil
        } else {
            terminals[idx].pendingCommand = snippet.command
        }
    }

    /// 真实片段库（SnippetStore）填入（Phase 2）：语义同上，一律"填入不执行"（§7.5）
    func typeRaw(into terminalID: UUID, name: String, command: String) {
        typeCommand(
            into: terminalID,
            snippet: MockSnippet(name: name, command: command, category: "", showInQuickBar: false, autoRun: false)
        )
    }

    /// 用户按 Enter：执行已填入的命令 → 输出对应演示结果
    func confirmPendingCommand(into terminalID: UUID) {
        guard let idx = terminals.firstIndex(where: { $0.id == terminalID }),
              let cmd = terminals[idx].pendingCommand else { return }
        terminals[idx].pendingCommand = nil
        appendLine(to: idx, text: "$ \(cmd)", kind: .command)
        appendAutoRunOutput(to: idx, snippet: MockSnippet(name: "", command: cmd, category: "", showInQuickBar: false, autoRun: true))
    }

    // MARK: 构建 Mock 场景

    private func buildServers() {
        servers = [
            MockServer(
                name: "生产-数据库", host: "192.168.1.127", username: "root",
                status: .connected,
                osName: "Ubuntu 22.04.4 LTS", hostname: "prod-db-01",
                kernel: "5.15.0-112-generic", arch: "x86_64",
                bootTime: "11-01 09:12", uptimeText: "2 天 21 小时"
            ),
            MockServer(
                name: "生产-Web", host: "192.168.1.128", username: "deploy",
                status: .connected,
                osName: "Debian 12 (bookworm)", hostname: "prod-web-01",
                kernel: "6.1.0-18-amd64", arch: "x86_64",
                bootTime: "11-02 14:40", uptimeText: "1 天 16 小时"
            ),
            MockServer(
                name: "测试机", host: "10.0.0.30", username: "root",
                status: .connecting,
                osName: "CentOS 7.9", hostname: "dev-30",
                kernel: "3.10.0-1160.el7", arch: "x86_64",
                bootTime: "未知", uptimeText: "未知"
            ),
            MockServer(
                name: "备份机", host: "10.0.0.41", username: "root",
                status: .failed,
                osName: "未知", hostname: "backup-41",
                kernel: "未知", arch: "未知",
                bootTime: "未知", uptimeText: "未知"
            ),
        ]
        phase = Dictionary(uniqueKeysWithValues: servers.map { ($0.id, Double.random(in: 0...(2 * .pi))) })
    }

    private func buildTerminals() {
        guard let db = servers.first, let web = servers.dropFirst().first else { return }
        terminals = [
            terminal(server: db, title: "shell 1", cwd: "/root", seed: .shell),
            terminal(server: db, title: "mysql", cwd: "/root", seed: .mysql),
            terminal(server: db, title: "logs", cwd: "/var/log", seed: .logs),
            terminal(server: web, title: "shell 1", cwd: "/home/deploy", seed: .shell),
            terminal(server: web, title: "docker", cwd: "/home/deploy", seed: .docker),
        ]
    }

    private func terminal(server: MockServer, title: String, cwd: String, seed: TerminalSeed) -> MockTerminalSession {
        MockTerminalSession(
            id: UUID(), title: title, serverID: server.id, cwd: cwd,
            lines: Self.seedLines(for: seed), pendingCommand: nil
        )
    }

    private enum TerminalSeed { case shell, mysql, logs, docker }

    private static func seedLines(for seed: TerminalSeed) -> [MockLine] {
        switch seed {
        case .shell:
            return [
                MockLine(text: "Last login: Tue Nov  4 09:21:03 2026 from 192.168.1.10", kind: .comment),
                MockLine(text: "root@prod-db-01:~# ", kind: .prompt),
                MockLine(text: " 系统就绪。输入命令或从底部快捷栏选择。", kind: .plain),
                MockLine(text: " 运维手册: https://runbook.example.com/prod-db", kind: .url),
                MockLine(text: " 配置参考: /etc/mysql/my.cnf", kind: .path),
                MockLine(text: " WARNING: slow query ratio 2.1% (阈值 2%)，建议检查 orders 索引", kind: .error),
            ]
        case .mysql:
            return [
                MockLine(text: "Welcome to the MySQL monitor.  Commands end with ; or \\g.", kind: .plain),
                MockLine(text: "Server version: 8.0.36-0ubuntu0.22.04.1 (Ubuntu)", kind: .comment),
                MockLine(text: "mysql> ", kind: .prompt),
            ]
        case .logs:
            return [
                MockLine(text: "==> tail -f /var/log/syslog <==", kind: .comment),
                MockLine(text: "Nov  4 09:20:41 prod-db-01 CRON[1874]: (root) CMD (/usr/bin/backup.sh)", kind: .plain),
                MockLine(text: "Nov  4 09:21:02 prod-db-01 systemd[1]: Started Daily apt upgrade.", kind: .plain),
            ]
        case .docker:
            return [
                MockLine(text: "CONTAINER ID   IMAGE            STATUS         PORTS                    NAMES", kind: .plain),
                MockLine(text: "f3a9c2e81b04   nginx:alpine     Up 6 days      0.0.0.0:80->80/tcp       web", kind: .success),
                MockLine(text: "9d21ab77c0e2   redis:7          Up 6 days      6379/tcp                 cache", kind: .success),
                MockLine(text: "deploy@prod-web-01:~$ ", kind: .prompt),
            ]
        }
    }

    private func buildFileTree() {
        fileRoots = [
            MockFileNode(name: "home", isDirectory: true, kind: .folder, isHidden: false, sizeText: "—", children: [
                MockFileNode(name: "user", isDirectory: true, kind: .folder, isHidden: false, sizeText: "—", children: [
                    MockFileNode(name: ".cache", isDirectory: true, kind: .folder, isHidden: true, sizeText: "—", children: []),
                    MockFileNode(name: ".config", isDirectory: true, kind: .folder, isHidden: true, sizeText: "—", children: [
                        MockFileNode(name: "nginx", isDirectory: true, kind: .folder, isHidden: true, sizeText: "—", children: []),
                    ]),
                    MockFileNode(name: "projects", isDirectory: true, kind: .folder, isHidden: false, sizeText: "—", children: [
                        MockFileNode(name: "web-app", isDirectory: true, kind: .folder, isHidden: false, sizeText: "—", children: [
                            MockFileNode(name: "app.swift", isDirectory: false, kind: .code, isHidden: false, sizeText: "12.4KB", children: nil),
                            MockFileNode(name: "config.yaml", isDirectory: false, kind: .config, isHidden: false, sizeText: "1.1KB", children: nil),
                            MockFileNode(name: "deploy.sh", isDirectory: false, kind: .script, isHidden: false, sizeText: "842B", children: nil),
                            MockFileNode(name: "logo.png", isDirectory: false, kind: .image, isHidden: false, sizeText: "96KB", children: nil),
                            MockFileNode(name: "backup.tar.gz", isDirectory: false, kind: .archive, isHidden: false, sizeText: "1.2GB", children: nil),
                        ]),
                        MockFileNode(name: "api-gateway", isDirectory: true, kind: .folder, isHidden: false, sizeText: "—", children: []),
                    ]),
                    MockFileNode(name: "applications", isDirectory: true, kind: .folder, isHidden: false, sizeText: "—", children: []),
                    MockFileNode(name: ".bashrc", isDirectory: false, kind: .config, isHidden: true, sizeText: "3.7KB", children: nil),
                    MockFileNode(name: ".zshrc", isDirectory: false, kind: .config, isHidden: true, sizeText: "5.2KB", children: nil),
                    MockFileNode(name: "notes.txt", isDirectory: false, kind: .file, isHidden: false, sizeText: "2.0KB", children: nil),
                ]),
            ]),
        ]
    }

    private func buildProcesses() {
        for server in servers where server.status == .connected {
            let base: [(String, String, Double, Double, String, String)] = [
                ("mysqld", "mysql", 18.4, 24.6, "11-01 09:13", "/usr/sbin/mysqld"),
                ("nginx", "www-data", 6.2, 3.1, "11-01 09:15", "nginx: master process"),
                ("node", "deploy", 12.8, 9.4, "11-02 14:42", "node /srv/web-app/server.js"),
                ("redis-server", "redis", 2.1, 1.8, "11-01 09:16", "/usr/bin/redis-server 127.0.0.1:6379"),
                ("systemd-journald", "root", 1.4, 0.9, "11-01 09:12", "/lib/systemd/systemd-journald"),
                ("sshd", "root", 0.3, 0.4, "11-01 09:12", "sshd: /usr/sbin/sshd -D"),
                ("prometheus", "prometheus", 4.6, 5.2, "11-01 09:20", "/usr/bin/prometheus --config.file=…"),
                ("filebeat", "root", 1.9, 2.4, "11-01 09:21", "/usr/share/filebeat/bin/filebeat"),
                ("cron", "root", 0.1, 0.2, "11-01 09:12", "/usr/sbin/cron -f"),
                ("dockerd", "root", 3.3, 4.1, "11-01 09:12", "/usr/bin/dockerd -H fd://"),
            ]
            processes[server.id] = base.enumerated().map { idx, p in
                MockProcess(
                    pid: 1200 + idx * 137,
                    user: p.1,
                    name: p.0,
                    cpu: p.2,
                    mem: p.3,
                    started: p.4,
                    command: p.5
                )
            }
        }
    }

    private func buildPartitions() {
        let template: [(String, String, Double, Double, Double)] = [
            ("/dev/sda1", "/", 98.4, 41.2, 42.0),
            ("/dev/sdb1", "/data", 1928.0, 1204.5, 62.6),
            ("tmpfs", "/run", 3.9, 0.2, 5.1),
            ("/dev/sdc1", "/backup", 3846.0, 722.8, 18.8),
        ]
        for server in servers where server.status == .connected {
            partitions[server.id] = template.map {
                MockDiskPartition(filesystem: $0.0, mount: $0.1, totalGB: $0.2, usedGB: $0.3, percent: $0.4)
            }
        }
    }

    private func buildTransfers() {
        transfers = [
            MockTransfer(filename: "web-app.tar.gz", direction: true, state: .running, progress: 0.42, speedText: "12.4MB/s"),
            MockTransfer(filename: "nginx.conf.bak", direction: false, state: .paused, progress: 0.78, speedText: "—"),
            MockTransfer(filename: "logs-2026-11-03.zip", direction: false, state: .queued, progress: 0, speedText: "—"),
        ]
    }

    private func buildSnippets() {
        snippets = [
            MockSnippet(name: "容器状态", command: "docker ps", category: "运维", showInQuickBar: true, autoRun: false),
            MockSnippet(name: "服务状态", command: "systemctl status nginx", category: "运维", showInQuickBar: true, autoRun: false),
            MockSnippet(name: "实时日志", command: "tail -f /var/log/syslog", category: "监控", showInQuickBar: true, autoRun: false),
            MockSnippet(name: "内存", command: "free -h", category: "监控", showInQuickBar: true, autoRun: false),
            MockSnippet(name: "磁盘", command: "df -h", category: "监控", showInQuickBar: true, autoRun: false),
            MockSnippet(name: "连接数", command: "ss -s", category: "网络", showInQuickBar: true, autoRun: false),
            MockSnippet(name: "当前目录", command: "pwd && ls -l", category: "运维", showInQuickBar: true, autoRun: false),
            MockSnippet(
                name: "备份脚本(自动执行)", command: "/usr/local/bin/backup.sh --daily",
                category: "部署", showInQuickBar: true, autoRun: true
            ),
        ]
    }

    // MARK: 指标模拟（60 点滑动窗口）

    private func seedHistories() {
        for server in servers {
            histories[server.id] = []
            for _ in 0..<30 {
                pushFrame(for: server.id)
            }
        }
        lastUpdated = Date()
    }

    private func pushMetricFrame() {
        for server in servers where server.status == .connected {
            pushFrame(for: server.id)
        }
        lastUpdated = Date()
    }

    private func pushFrame(for serverID: UUID) {
        let p = (phase[serverID] ?? 0) + Double(tickCount) * 0.35
        let base = servers.first(where: { $0.id == serverID })?.name ?? ""
        let bias = base.contains("数据库") ? 22.0 : 14.0
        let cpu = max(3, min(96, bias + 28 * sin(p) + Double.random(in: -6...6)))
        let user = cpu * 0.62
        let system = cpu * 0.24
        let ioWait = max(0, cpu * 0.08 - 2 + Double.random(in: -1...1))
        let idle = max(0, 100 - user - system - ioWait)
        let cores = (0..<8).map { _ in
            max(2, min(100, cpu + Double.random(in: -18...18)))
        }
        let frame = MockMetricFrame(
            cpuPercent: cpu,
            cpuUser: user, cpuSystem: system, cpuIOWait: ioWait, cpuIdle: idle,
            cpuCores: cores,
            load1: max(0.1, bias / 9 + 1.4 * sin(p * 0.7) + Double.random(in: -0.4...0.4)),
            load5: bias / 10, load15: bias / 11,
            memTotalGB: 64,
            memUsedGB: 41.8 + 2.5 * sin(p * 0.3),
            memAvailableGB: 16.2, memCachedGB: 5.1, memBuffersGB: 1.4,
            swapTotalGB: 8, swapUsedGB: 0.62,
            netRxKB: max(20, 850 + 700 * sin(p * 1.3) + Double.random(in: -140...140)),
            netTxKB: max(15, 420 + 380 * sin(p * 0.9 + 1) + Double.random(in: -90...90)),
            netRxPackets: 8_400_000, netTxPackets: 5_100_000,
            diskReadMB: max(0.4, 8 + 9 * sin(p * 0.6 + 2)),
            diskWriteMB: max(0.3, 6 + 7 * sin(p * 0.5)),
            diskIOPS: Int(max(30, 220 + 180 * sin(p * 0.8))),
            diskDevice: "sdb", netInterface: "eth0"
        )
        var history = histories[serverID] ?? []
        history.append(frame)
        if history.count > 60 { history.removeFirst(history.count - 60) }
        histories[serverID] = history
    }

    // MARK: 定时驱动

    private func startTicking() {
        timer = Timer.publish(every: 1, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                Task { @MainActor in self?.tick() }
            }
    }

    private func tick() {
        tickCount += 1

        // 采集（按用户间隔；暂停时不推进指标，但传输/终端演示继续）
        if !paused {
            metricAccumulator += 1
            if metricAccumulator >= interval {
                metricAccumulator = 0
                pushMetricFrame()
                jitterProcesses()
            }
        }

        // 测试机状态轮转演示：connecting → connected（进入后停止轮转）
        if let idx = servers.firstIndex(where: { $0.name == "测试机" }), servers[idx].status == .connecting, tickCount % 4 == 3 {
            var s = servers[idx]
            s.status = .connected
            s.osName = "CentOS 7.9"; s.bootTime = "10-28 08:02"; s.uptimeText = "6 天 19 小时"
            servers[idx] = s
            processes[s.id] = processes[servers[0].id]
            partitions[s.id] = partitions[servers[0].id]
            pushFrame(for: s.id)
        }

        // 终端心跳（logs 每 2 tick 一行；体现"实时滚动"视觉）
        if tickCount % 2 == 0, let logsIdx = terminals.firstIndex(where: { $0.title == "logs" && $0.cwd == "/var/log" }) {
            appendLine(to: logsIdx, text: Self.randomLogLine(), kind: .plain)
        }

        // 智能目录跟随演示：每 8 tick 模拟一次 cd（展示左栏联动，Phase 3 接 OSC 7 真实实现）
        if tickCount % 8 == 5, let shellIdx = terminals.firstIndex(where: { $0.title == "shell 1" }) {
            cwdIndex = (cwdIndex + 1) % cwdDemo.count
            let target = cwdDemo[cwdIndex]
            terminals[shellIdx].cwd = target
            appendLine(to: shellIdx, text: "root@prod-db-01:\(target.components(separatedBy: "/").last ?? "~")# cd 已自动同步到左侧文件树", kind: .comment)
        }

        // 传输队列推进
        if tickCount % 3 == 0 {
            advanceTransfers()
        }
    }

    private func jitterProcesses() {
        for (serverID, list) in processes {
            processes[serverID] = list.map { p in
                var proc = p
                proc.cpu = max(0, min(99.9, proc.cpu + Double.random(in: -3...3)))
                proc.mem = max(0.1, min(99, proc.mem + Double.random(in: -0.8...0.8)))
                return proc
            }.sorted { $0.cpu > $1.cpu }
        }
    }

    private func advanceTransfers() {
        var updated = transfers
        if let idx = updated.firstIndex(where: { $0.state == .running }) {
            updated[idx].progress = min(1.0, updated[idx].progress + 0.06)
            if updated[idx].progress >= 1.0 {
                updated[idx].state = .done
                updated[idx].speedText = "已完成"
            }
        }
        if let idx = updated.firstIndex(where: { $0.state == .queued }), !updated.contains(where: { $0.state == .running }) {
            updated[idx].state = .running
            updated[idx].speedText = "8.7MB/s"
        }
        transfers = updated
    }

    // MARK: 辅助

    private func appendLine(to index: Int, text: String, kind: MockLineKind) {
        terminals[index].lines.append(MockLine(text: text, kind: kind))
        if terminals[index].lines.count > 400 {
            terminals[index].lines.removeFirst(terminals[index].lines.count - 400)
        }
    }

    /// 命令输出演示（按命令关键词给合理"输出"，纯演示）
    private func appendAutoRunOutput(to index: Int, snippet: MockSnippet) {
        let cmd = snippet.command.lowercased()
        if cmd.contains("docker ps") {
            appendLine(to: index, text: "CONTAINER ID   IMAGE          STATUS        NAMES", kind: .plain)
            appendLine(to: index, text: "f3a9c2e81b04   nginx:alpine   Up 6 days     web", kind: .success)
            appendLine(to: index, text: "9d21ab77c0e2   redis:7        Up 6 days     cache", kind: .success)
        } else if cmd.contains("free") {
            appendLine(to: index, text: "               total   used   free   cached  available", kind: .plain)
            appendLine(to: index, text: "Mem:            64G    42G    21G    5.1G     16G", kind: .plain)
            appendLine(to: index, text: "Swap:          8.0G   632M  7.4G", kind: .comment)
        } else if cmd.contains("df") {
            appendLine(to: index, text: "/dev/sdb1  2.0T  1.2T  698G  63% /data", kind: .plain)
        } else if cmd.contains("tail") || cmd.contains("log") {
            appendLine(to: index, text: "开始跟踪日志…（实时输出见终端滚动）", kind: .comment)
        } else if cmd.contains("systemctl") {
            appendLine(to: index, text: "● nginx.service - A high performance web server", kind: .plain)
            appendLine(to: index, text: "   Active: active (running) since Mon 2026-11-01 09:15:44 CST; 2d ago", kind: .success)
        } else if cmd.contains("ss -s") {
            appendLine(to: index, text: "TCP:   412 (estab 186, closed 118, timewait 62)", kind: .plain)
        } else if cmd.contains("backup") {
            appendLine(to: index, text: "[backup.sh] 开始每日备份…", kind: .comment)
            appendLine(to: index, text: "[backup.sh] 已写入 /backup/db-20261104.sql.gz (2.3GB)", kind: .success)
        } else if cmd.contains("ls") || cmd.contains("pwd") {
            appendLine(to: index, text: "total 48\ndrwxr-xr-x  6 root root 4096 Nov  3 18:22 .\n-rw-r--r--  1 root root 2204 Nov  1 09:20 .bashrc", kind: .plain)
        } else {
            appendLine(to: index, text: "命令已发送（Mock 演示：真实执行将在 Phase 3 接入 SSH 通道）", kind: .comment)
        }
        appendLine(to: index, text: "root@prod-db-01:# ", kind: .prompt)
    }

    private static func randomLogLine() -> String {
        let stamp = Date().formatted(.dateTime.hour().minute().second())
        let events = [
            "prod-db-01 CRON[1874]: (root) CMD (/usr/bin/backup.sh)",
            "prod-db-01 systemd[1]: Starting Docker Application Container Engine…",
            "prod-db-01 kernel: TCP: request_sock_TCP: Possible SYN flooding on port 3306",
            "prod-db-01 mysqld[1204]: Slow query detected (3.2s): SELECT … FROM orders",
            "prod-db-01 nginx: 200 GET /api/health 0.4ms",
        ]
        return "\(stamp) \(events.randomElement()!)"
    }
}
