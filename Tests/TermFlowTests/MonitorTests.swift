import Testing
import Foundation
import Crypto
import Citadel
import NIO
import NIOFoundationCompat
import NIOSSH
@testable import TermFlow

/// 服务器监控：解析器样例 + 真实 SSH exec 采集一轮
@MainActor
struct MonitorTests {

    // MARK: - 解析器（Linux 样例文本）

    @Test func 解析LinuxUptime负载() {
        // 真实命令输出带尾换行
        let text = " 21:32:01 up 12 days,  3:22,  5 users,  load average: 0.52, 0.58, 0.59\n"
        let (l1, l5, l15) = MonitorSession.parseLoad(text)
        #expect(l1 == 0.52)
        #expect(l5 == 0.58)
        #expect(l15 == 0.59)
    }

    @Test func 解析macOSUptime负载() {
        let text = "21:32 up 12 days,  3:22, 5 users, load averages: 1.85 2.07 2.23\n"
        let (l1, l5, l15) = MonitorSession.parseLoad(text)
        #expect(l1 == 1.85)
        #expect(l5 == 2.07)
        #expect(l15 == 2.23)
    }

    @Test func 解析ProcUptime与Meminfo() {
        #expect(MonitorSession.parseProcUptime("1039802.73 4079118.44") == 1_039_802)
        #expect(MonitorSession.parseProcUptime("") == nil)

        let meminfo = """
        MemTotal:       16263588 kB
        MemFree:         1234567 kB
        MemAvailable:    8123456 kB
        Buffers:          234567 kB
        """
        let (used, total) = MonitorSession.parseMeminfo(meminfo)
        #expect(total == 16_263_588 * 1024)
        #expect(used == (16_263_588 - 8_123_456) * 1024)

        // 空输出（非 Linux 主机）→ 不伪造
        #expect(MonitorSession.parseMeminfo("").total == nil)
    }

    @Test func 解析多挂载点磁盘用量() {
        let df = """
        Filesystem     1024-blocks      Used Available Capacity Mounted on
        /dev/sda1        51474912  24011152  24810240      50% /
        tmpfs              1024000        64   1023936       1% /dev/shm
        /dev/sdb1       103219312  53219312  44739200      55% /data
        overlay           20971520  20971520        0     100% /var/lib/docker/overlay2/abc/merged
        /dev/sdc1         51474900   4011152  44739200       9% /var
        map auto_home            0         0         0     100% /home
        """
        let disks = MonitorSession.parseDisks(df)
        #expect(disks.count == 3, "伪文件系统（tmpfs/overlay/map）应过滤，实际: \(disks.map(\.mount))")
        #expect(disks.first?.mount == "/", "根目录应优先展示")
        #expect(disks.first?.percent == 50)
        #expect(disks.first?.device == "/dev/sda1")
        #expect(disks.first?.totalBytes == 51_474_912 * 1024)
        #expect(disks.first?.usedBytes == 24_011_152 * 1024)
        #expect(disks[1].mount == "/data" && disks[1].device == "/dev/sdb1", "其余按挂载点路径排序")
        #expect(disks[2].mount == "/var")
        // 挂载点含空格（-P 保证单行，挂载点在末字段）
        let spaces = """
        Filesystem 1024-blocks Used Available Capacity Mounted on
        /dev/sdd1 1000 500 500 50% /mnt/my data
        """
        #expect(MonitorSession.parseDisks(spaces).first?.mount == "/mnt/my data")
        // 空输出 / 纯坏行：不伪造
        #expect(MonitorSession.parseDisks("").isEmpty)
        #expect(MonitorSession.parseDisks("bad").isEmpty)
    }

    @Test func 解析Top进程并按CPU排序() {
        let ps = """
          PID %CPU %MEM COMMAND
          101  3.2  1.1 /usr/sbin/coreaudiod
            5 99.0  0.5 kernel_task
          312  0.1  2.2 /Applications/TermFlow.app/Contents/MacOS/TermFlow
        """
        let top = MonitorSession.parseTopProcesses(ps, limit: 2)
        #expect(top.count == 2)
        #expect(top.first?.command.contains("kernel_task") == true)
        #expect(top.first?.cpu == 99.0)
        #expect(top.last?.pid == 101)

        // v0.19.0：内存榜——按 %MEM 排序
        let byMem = MonitorSession.parseTopProcesses(ps, limit: 2, sortByMem: true)
        #expect(byMem.count == 2)
        #expect(byMem.first?.pid == 312 && byMem.first?.mem == 2.2)
        #expect(byMem.last?.pid == 101)
    }

    // MARK: - v0.7.1 新增解析器：CPU 差分 / Swap / 网络 / 分段

    @Test func 解析ProcStat聚合行() {
        let stat = """
        cpu  35206 504 18368 7614523 12110 0 744 0 0 0

        """
        guard let parsed = MonitorSession.parseCpuStat(stat) else {
            Issue.record("应解析出聚合行")
            return
        }
        // total = 35206+504+18368+7614523+12110+0+744+0+0+0 = 7681455；idle = 7614523+12110 = 7626633
        #expect(parsed.total == 7_681_455)
        #expect(parsed.idle == 7_626_633)
        #expect(MonitorSession.parseCpuStat("non-cpu") == nil)
        #expect(MonitorSession.parseCpuStat("cpu 1 2 3") == nil)
    }

    @Test func CPU差分占用率计算() {
        // 全忙：Δtotal=1000，Δidle=0 → 100%
        #expect(MonitorSession.cpuDeltaPercent(prev: (10000, 5000), cur: (11000, 5000)) == 100)
        // 全闲：Δtotal=1000，Δidle=1000 → 0%
        #expect(MonitorSession.cpuDeltaPercent(prev: (10000, 5000), cur: (11000, 6000)) == 0)
        // 半忙：Δbusy=500/1000 → 50%
        #expect(MonitorSession.cpuDeltaPercent(prev: (10000, 5000), cur: (11000, 5500)) == 50)
        // 计数器未增长/回绕 → nil
        #expect(MonitorSession.cpuDeltaPercent(prev: (11000, 5000), cur: (11000, 5000)) == nil)
        #expect(MonitorSession.cpuDeltaPercent(prev: (12000, 5000), cur: (11000, 5000)) == nil)
    }

    @Test func 解析Swap有与无() {
        let withSwap = """
        MemTotal:       16263588 kB
        SwapTotal:       2097148 kB
        SwapFree:         123456 kB
        """
        #expect(MonitorSession.parseSwap(withSwap).total == 2_097_148 * 1024)
        #expect(MonitorSession.parseSwap(withSwap).used == (2_097_148 - 123_456) * 1024)

        // 无交换分区（SwapTotal: 0）→ 不伪造
        let noSwap = """
        SwapTotal:             0 kB
        SwapFree:              0 kB
        """
        #expect(MonitorSession.parseSwap(noSwap).total == nil)
        // 空（非 Linux）
        #expect(MonitorSession.parseSwap("").total == nil)
    }

    @Test func 解析NetDev排除lo() {
        let netdev = """
        Inter-|   Receive                                                |  Transmit
         face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets
          lo: 999999    1000    0    0    0     0          0         0  888888     900
         eth0: 1234567    800    0    0    0     0          0         0   987654     700
        """
        guard let parsed = MonitorSession.parseNetDev(netdev) else {
            Issue.record("应解析出网络计数")
            return
        }
        // lo 不计入
        #expect(parsed.rx == 1_234_567)
        #expect(parsed.tx == 987_654)
        // 非表头格式 / 空
        #expect(MonitorSession.parseNetDev("bad") == nil)
    }

    @Test func 探测脚本输出分段() {
        let output = """
        ___XT_0___
        cpu  100 20 30 500 10
        ___XT_1___
         21:32:01 up 12 days,  3:22,  load average: 0.52, 0.58, 0.59
        ___XT_2___

        ___XT_3___
        MemTotal:       100 kB
        """
        let sections = MonitorSession.splitProbeSections(output)
        #expect(sections[0]?.hasPrefix("cpu") == true)
        #expect(sections[1]?.contains("load average") == true)
        #expect(sections[2] == "")
        #expect(sections[3]?.contains("MemTotal") == true)
        #expect(sections[7] == nil)   // 未出现该段

        // 无任何分段标记 = 无效输出（真实故障判定依据，转采集失败计数）
        #expect(MonitorSession.splitProbeSections("").isEmpty)
        #expect(MonitorSession.splitProbeSections("ps: command not found\n").isEmpty)
    }

    // MARK: - v0.18.3：探测脚本与登录 shell 无关 + 退出码恒零

    /// 探测脚本必须包在 sh -c '...' 且 || true 收尾：
    /// - fish/csh 等非 POSIX 登录 shell 下裸脚本的 if/fi、$() 会直接语法错误 → 永久拿不到数据
    /// - Citadel executeCommand 对非零退出码抛 CommandFailed → 任何一段非零退出都会丢弃整轮数据
    @Test func 探测脚本与登录Shell无关且退出码恒零() {
        let script = MonitorSession.probeScript
        #expect(script.hasPrefix("sh -c '"), "应包在 sh -c 单引号里")
        #expect(script.hasSuffix("' || true"), "应 || true 收尾保证退出码恒零")
        // 包裹部分不得含单引号（否则会提前闭合引号破坏脚本）
        let inner = script.dropFirst("sh -c '".count).dropLast("' || true".count)
        #expect(!inner.contains("'"), "内部脚本不得含单引号：\(script)")
        // 九个分段标记齐全
        for n in 0...8 {
            #expect(inner.contains("___XT_\(n)___"), "缺少分段标记 \(n)")
        }
        // 内部变量/参数展开（$out、$(...)）被外层单引号保护，由内层 sh 求值
        #expect(inner.contains("$out"))
    }

    // MARK: - v0.18.3：采集卡死 → 超时 → 连续失败转态（不得永久加载）

    /// 永不结束的 exec（模拟受限 shell / 网络黑洞：通道开了但永不返回 EOF）
    private final class HangingExec: ExecDelegate {
        struct NeverProcess: ExecCommandContext {
            func terminate() async throws {}
        }
        func start(command: String, outputHandler: ExecOutputHandler) async throws -> ExecCommandContext {
            NeverProcess()   // 不调用 succeed → executeCommand 永不返回
        }
        func setEnvironmentValue(_ value: String, forKey key: String) async throws {}
    }

    @Test func 采集卡死超时转失败不永久加载() async throws {
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 29500 + Int.random(in: 0...400)
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "monitor", password: "p")
        )
        server.enableExec(withDelegate: HangingExec())

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "monitor"

        let session = MonitorSession(config: config, credentials: .password("p"), hostKeyDecider: { _ in true })
        session.interval = 0.3
        session.sampleTimeout = 0.4
        session.start()

        let connected = await waitUntil { session.phase == .connected }
        #expect(connected, "监控应连上（卡死的是采集而非连接），实际: \(session.phase)")

        // 连续 3 轮超时 → failed（可见重试），绝不永远停在“等待采集”
        let failed = await waitUntil(timeout: 12) {
            if case .failed = session.phase { return true }
            return false
        }
        #expect(failed, "连续采集超时应转 failed，实际: \(session.phase)")
        if case .failed(let message) = session.phase {
            #expect(message.contains("采集失败"), "失败信息应说明原因：\(message)")
        }
        session.stop()

        nonisolated(unsafe) let s = server
        try? await s.close()
    }

    @Test func 展示格式化uptime与速率() {
        #expect(MonitorFormatting.uptimeText(1_043_000) == "12 天 1 小时")   // 12.06 天
        #expect(MonitorFormatting.uptimeText(7200) == "2 小时 0 分")
        #expect(MonitorFormatting.uptimeText(300) == "5 分")
        #expect(MonitorFormatting.uptimeText(86_400) == "1 天")
        #expect(MonitorFormatting.rateText(1_500_000) == "1.4MB/s")
        #expect(MonitorFormatting.rateText(2048) == "2.0KB/s")
        #expect(MonitorFormatting.rateText(500) == "500B/s")
    }

    // MARK: - 集成：真实 SSH exec 采集

    /// 执行真实命令的 exec 代理（macOS 开发主机；Linux-only 指标应如实为 nil）
    private final class RealExec: ExecDelegate {
        struct Context: ExecCommandContext {
            let process: Process
            func terminate() async throws { process.terminate() }
        }

        func start(command: String, outputHandler: ExecOutputHandler) async throws -> ExecCommandContext {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", command]
            process.standardInput = outputHandler.stdinPipe
            process.standardOutput = outputHandler.stdoutPipe
            process.standardError = outputHandler.stderrPipe
            nonisolated(unsafe) let handler = outputHandler
            process.terminationHandler = { p in
                handler.succeed(exitCode: Int(p.terminationStatus))
            }
            try process.run()
            return Context(process: process)
        }

        func setEnvironmentValue(_ value: String, forKey key: String) async throws {}
    }

    private func waitUntil(timeout: TimeInterval = 8, _ condition: @MainActor () -> Bool) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(30))
        }
        return condition()
    }

    /// 不可达主机：连接不得永远停在 .connecting（watchdog 超时 → failed）
    @Test func 监控连接不可达不会永久连接中() async throws {
        var config = SessionConfig()
        config.host = "192.0.2.1"      // TEST-NET-1，保证不可达
        config.port = 22
        config.username = "nobody"

        let session = MonitorSession(
            config: config,
            credentials: .password("x"),
            hostKeyDecider: { _ in false },
            connectTimeout: 0.4
        )
        session.start()

        let settled = await waitUntil(timeout: 5) {
            if case .failed = session.phase { return true }
            return false
        }
        #expect(settled, "连接不可达时应转 failed（超时或网络错误），实际: \(session.phase)")
        session.stop()
    }

    @Test func 监控采集一轮并停止() async throws {
        let hostKey = Curve25519.Signing.PrivateKey()
        let port = 28000 + Int.random(in: 0...1500)  // 避开其他套件的端口段
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "monitor", password: "p")
        )
        server.enableExec(withDelegate: RealExec())

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = port
        config.username = "monitor"

        let session = MonitorSession(config: config, credentials: .password("p"), hostKeyDecider: { _ in true })
        session.interval = 1
        session.start()

        // 连接成功 + 采集到第一轮
        let connected = await waitUntil { session.phase == .connected }
        #expect(connected, "监控应连上 mock 服务器，实际: \(session.phase)")
        let sampled = await waitUntil(timeout: 15) { session.metrics.load1 != nil && !session.metrics.topByCPU.isEmpty }
        #expect(sampled, "应采集到负载与进程，实际: \(session.metrics)")
        // v0.19.0：CPU/内存双榜 + 多挂载点磁盘
        #expect(!session.metrics.topByMem.isEmpty, "内存榜应有数据")
        #expect(!session.metrics.disks.isEmpty, "磁盘列表应有数据")
        #expect(session.metrics.disks.contains { $0.mount == "/" }, "根目录应在磁盘列表首位")

        // macOS 开发主机：uptime 可解析；/proc/* 不存在 → 不伪造（nil）
        #expect(session.metrics.load1 != nil)
        #expect(session.metrics.diskUsedPercent != nil)   // df -kP 根目录行在 macOS 同样可用
        #expect(session.metrics.memTotalBytes == nil)      // 非 Linux 无 /proc/meminfo
        #expect(session.metrics.uptimeSeconds == nil)      // 非 Linux 无 /proc/uptime
        // v0.7.1：CPU 差分 / Swap / 网络同样不伪造
        #expect(session.metrics.cpuPercent == nil)         // 非 Linux 无 /proc/stat
        #expect(session.metrics.swapTotalBytes == nil)
        #expect(session.metrics.netRxBytes == nil)         // 非 Linux 无 /proc/net/dev
        #expect(session.lastUpdated != nil)
        #expect(!session.loadHistory.isEmpty)

        // 停止 → closed；差分基线清空（重启后不残留旧值）
        session.stop()
        #expect(session.phase == .closed)

        nonisolated(unsafe) let s = server
        try? await s.close()
    }

    // MARK: - v0.28.1 新增采集（主机信息 / 内存缓存 / 磁盘 I/O / 全量进程）

    @Test func 解析主机信息_前缀标记全字段() {
        let text = """
        XT_OS_PRETTY_NAME="Ubuntu 22.04.4 LTS"
        XT_KERNEL_5.15.0-125-generic
        XT_HOST_0422454
        XT_ARCH_x86_64
        XT_BOOT_2026-01-21 16:55:30
        """
        let info = MonitorSession.parseHostInfo(text)
        #expect(info.osName == "Ubuntu 22.04.4 LTS")
        #expect(info.kernelRelease == "5.15.0-125-generic")
        #expect(info.hostname == "0422454")
        #expect(info.arch == "x86_64")
        #expect(info.bootTime == "2026-01-21 16:55:30")
    }

    @Test func 解析主机信息_缺项不错位() {
        // 无 os-release（裸内核系统）→ XT_OS_ 空尾；其余字段按前缀各就各位
        let text = """
        XT_OS_
        XT_KERNEL_6.1.0
        XT_HOST_buildbox
        XT_ARCH_aarch64
        """
        let info = MonitorSession.parseHostInfo(text)
        #expect(info.osName == nil)
        #expect(info.kernelRelease == "6.1.0")
        #expect(info.hostname == "buildbox")
        #expect(info.arch == "aarch64")
        #expect(info.bootTime == nil)
    }

    // v0.31.1 命令中心：init 系统与登录 Shell 实测标记（识别来源为 PID 1 与 $SHELL，
    // 不凭发行版名称推断 systemd / Shell）
    @Test func 解析主机信息_含init与shell实测() {
        let text = """
        XT_OS_PRETTY_NAME="Ubuntu 22.04.4 LTS"
        XT_INIT_systemd
        XT_SHELL_bash
        """
        let info = MonitorSession.parseHostInfo(text)
        #expect(info.initSystem == "systemd", "PID 1 实测值（systemd 依赖命令的解锁信号）")
        #expect(info.loginShell == "bash")
    }

    @Test func 解析主机信息_init与shell缺测保持nil() {
        // 受限环境（无 /proc/1/comm 读权限、$SHELL 未设置）→ 空标记 → nil（保守过滤）
        let text = """
        XT_OS_PRETTY_NAME="Debian GNU/Linux 12"
        XT_INIT_
        XT_SHELL_
        """
        let info = MonitorSession.parseHostInfo(text)
        #expect(info.osName == "Debian GNU/Linux 12")
        #expect(info.initSystem == nil)
        #expect(info.loginShell == nil)
    }

    @Test func 解析内存缓存_SwapCached不误伤() {
        let text = """
        MemTotal:        3997 kB
        MemAvailable:    2738 kB
        Cached:          1936 kB
        SwapCached:        12 kB
        Buffers:          160 kB
        SReclaimable:      54 kB
        """
        // Cached+Buffers+SReclaimable = 1936+160+54 = 2150 kB → 字节
        let cached = MonitorSession.parseMemCached(text)
        #expect(cached == 2150 * 1024)
    }

    @Test func 解析磁盘IO_物理盘聚合分区排除() {
        let text = """
        8       0 sda 12345 678 975488 34567 876 54 210944 1234 0 0
        8       1 sda1 9999 678 111111 34567 876 54 22222 1234 0 0
        259     0 nvme0n1 1000 0 2000000 1000 0 0 3000000 2000 0 0
        259     2 nvme0n1p2 500 0 999999 500 0 0 999999 1000 0 0
        7       0 loop0 10 0 100 1 0 0 100 1 0 0
        """
        let io = MonitorSession.parseDiskStats(text)
        #expect(io != nil)
        // 只聚合整盘（sda + nvme0n1）：读 (975488+2000000)*512、写 (210944+3000000)*512
        #expect(io!.read == (975488 + 2_000_000) * 512)
        #expect(io!.write == (210_944 + 3_000_000) * 512)
    }

    @Test func 解析磁盘IO_无物理盘时回退聚合() {
        // 虚拟化环境无 sd/nvme → 回退聚合非 loop/ram/dm 设备
        let text = """
        253     0 vda1 5000 0 800000 5000 0 0 900000 500 0 0
        7       0 loop0 10 0 100 1 0 0 100 1 0 0
        253     1 dm-0 200 0 300 200 0 0 400 20 0 0
        """
        let io = MonitorSession.parseDiskStats(text)
        #expect(io != nil)
        #expect(io!.read == 800_000 * 512)
        #expect(io!.write == 900_000 * 512)
    }

    @Test func 解析进程列表_总数与表格() {
        let text = """
        XT_TOTAL_29
          PID %CPU %MEM COMMAND
            1  0.0  0.2 systemd
         2775293  0.2  0.1 secAgent
         1302038  0.1  0.1 sshd
        """
        let (count, list) = MonitorSession.parseProcessList(text)
        #expect(count == 29)
        #expect(list.count == 3)
        // parseTopProcesses 按 CPU 降序：secAgent(0.2) > sshd(0.1) > systemd(0.0)
        #expect(list[0].pid == 2_775_293)
        #expect(list[0].command == "secAgent")
        #expect(list[0].cpu == 0.2)
        #expect(list[1].command == "sshd")
        #expect(list[2].pid == 1)
        #expect(list[2].command == "systemd")
    }

    @Test func 解析进程列表_无总数行时回退() {
        // 老格式（无 XT_TOTAL_）：count 退化为 nil，列表照常解析
        let text = """
          PID %CPU %MEM COMMAND
            1  0.0  0.2 systemd
        """
        let (count, list) = MonitorSession.parseProcessList(text)
        #expect(count == nil)
        #expect(list.count == 1)
    }

    @Test func 探测脚本_分段与标记结构() {
        let script = MonitorSession.probeScript
        // v0.28.1：12 段（0-11）
        for n in 0...11 {
            #expect(script.contains("___XT_\(n)___"), "探测脚本缺段 \(n)")
        }
        // 主机信息段：前缀标记齐全（缺项安全解析的依赖）
        for prefix in ["XT_OS_", "XT_KERNEL_", "XT_HOST_", "XT_ARCH_", "XT_BOOT_"] {
            #expect(script.contains(prefix), "探测脚本缺主机信息标记 \(prefix)")
        }
        #expect(script.contains("XT_TOTAL_"), "探测脚本缺进程总数标记")
        #expect(script.contains("/proc/diskstats"), "探测脚本缺磁盘 I/O 采集")
        // meminfo 扩展（缓存段数据源）
        #expect(script.contains("SReclaimable"), "探测脚本缺缓存内存采集")
    }

    // MARK: - 阶段 4：CPU 全字段分段 / 网卡明细 / CPU 型号 / 分档脚本 / 时间窗口

    @Test func 解析ProcStat全字段() {
        let stat = """
        cpu  35206 504 18368 7614523 12110 0 744 0 0 0
        cpu0 1000 0 500 8000 100 0 0 0 0 0
        """
        guard let times = MonitorSession.parseCpuStat(stat) else {
            Issue.record("应解析出聚合行全字段")
            return
        }
        #expect(times.user == 35_206)
        #expect(times.nice == 504)
        #expect(times.system == 18_368)
        #expect(times.idleRaw == 7_614_523)
        #expect(times.iowait == 12_110)
        #expect(times.irq == 0)
        #expect(times.softirq == 744)
        #expect(times.steal == 0)
        // idle = idle + iowait；total = 全部字段之和（与既有聚合口径一致）
        #expect(times.idle == 7_626_633)
        #expect(times.total == 7_681_455)
        // 字段缺失（老内核只有 4 个数字）不伪造
        #expect(MonitorSession.parseCpuStat("cpu 1 2 3") == nil)
    }

    @Test func CPU分段差分口径与回绕() {
        let prev = MonitorSession.CpuTimes(user: 1000, nice: 0, system: 500, idleRaw: 8000,
                                           iowait: 100, irq: 0, softirq: 0, steal: 0)
        // Δ总 700：user +100、system +50、iowait +50、idle +500
        let cur = MonitorSession.CpuTimes(user: 1100, nice: 0, system: 550, idleRaw: 8500,
                                          iowait: 150, irq: 0, softirq: 0, steal: 0)
        guard let breakdown = MonitorSession.cpuBreakdownDelta(prev: prev, cur: cur) else {
            Issue.record("应得到 CPU 分段")
            return
        }
        #expect(abs(breakdown.user - 100 * 100 / 700) < 0.01)
        #expect(abs(breakdown.system - 50 * 100 / 700) < 0.01)
        #expect(abs(breakdown.ioWait - 50 * 100 / 700) < 0.01)
        #expect(abs(breakdown.idle - 500 * 100 / 700) < 0.01)
        // 四段自洽：和 = 100（与 cpuDeltaPercent 的“忙 = total - idle”一致）
        let sum = breakdown.user + breakdown.system + breakdown.ioWait + breakdown.idle
        #expect(abs(sum - 100) < 0.01)

        // 计数器回绕 / 字段倒退 → nil（不伪造）
        let wrapped = MonitorSession.CpuTimes(user: 10, nice: 0, system: 500, idleRaw: 8500,
                                              iowait: 150, irq: 0, softirq: 0, steal: 0)
        #expect(MonitorSession.cpuBreakdownDelta(prev: prev, cur: wrapped) == nil)
        #expect(MonitorSession.cpuBreakdownDelta(prev: prev, cur: prev) == nil)
    }

    @Test func 解析网卡接口明细与错误丢包() {
        let netdev = """
        Inter-|   Receive                                                |  Transmit
         face |bytes    packets errs drop fifo frame compressed multicast|bytes    packets errs drop fifo colls carrier compressed
            lo: 1000 10 0 0 0 0 0 0 1000 10 0 0 0 0 0 0
          eth0: 1234567 800 3 5 0 0 0 0 987654 700 1 2 0 0 0 0
         wlan0: 500 5 0 0 0 0 0 0 600 6 0 0 0 0 0 0
        """
        let interfaces = MonitorSession.parseNetDevInterfaces(netdev)
        #expect(interfaces.count == 2, "lo 应排除，实际: \(interfaces.map(\.name))")
        #expect(interfaces.map(\.name) == ["eth0", "wlan0"], "接口按名称排序")
        guard let eth0 = interfaces.first(where: { $0.name == "eth0" }) else {
            Issue.record("应解析出 eth0")
            return
        }
        #expect(eth0.rxBytes == 1_234_567)
        #expect(eth0.txBytes == 987_654)
        #expect(eth0.rxErrors == 3)
        #expect(eth0.rxDropped == 5)
        #expect(eth0.txErrors == 1)
        #expect(eth0.txDropped == 2)
        #expect(eth0.rxRate == nil, "首轮不含速率")
        // 字段不足（老格式缺 transmit 明细）→ 跳过该接口，不伪造 0
        let short = """
        Inter-|   Receive |  Transmit
         face |bytes packets errs drop fifo frame compressed multicast|bytes packets
          eth0: 1 2 3 4 5 6 7 8 9
        """
        #expect(MonitorSession.parseNetDevInterfaces(short).isEmpty)
    }

    @Test func 解析CPU型号x86与ARM() {
        let x86 = """
        processor : 0
        model name : Intel(R) Xeon(R) Gold 6248R CPU @ 3.00GHz
        cpu MHz : 3000.000
        """
        #expect(MonitorSession.parseCpuModel(x86) == "Intel(R) Xeon(R) Gold 6248R CPU @ 3.00GHz")

        let arm = """
        processor : 0
        BogoMIPS : 108.00
        Hardware : BCM2835
        """
        #expect(MonitorSession.parseCpuModel(arm) == "BCM2835")

        // 无型号行（或值为空）→ nil，不用架构名冒充
        #expect(MonitorSession.parseCpuModel("processor : 0\nmodel name :\n") == nil)
        #expect(MonitorSession.parseCpuModel("") == nil)
    }

    @Test func 探测脚本按分档裁剪() {
        // 快档：仅 CPU / 网络 / 磁盘 I/O
        let fastOnly = MonitorSession.makeProbeScript(includeSlow: false, includeCapacity: false)
        #expect(fastOnly.contains("___XT_0___"))
        #expect(fastOnly.contains("___XT_5___"))
        #expect(fastOnly.contains("___XT_10___"))
        #expect(!fastOnly.contains("___XT_3___"), "快档不应含 meminfo")
        #expect(!fastOnly.contains("___XT_4___"), "快档不应含 df")
        #expect(!fastOnly.contains("___XT_12___"), "快档不应含 cpuinfo")

        // 快 + 慢档：内存/进程/负载有，容量档仍无
        let withSlow = MonitorSession.makeProbeScript(includeSlow: true, includeCapacity: false)
        #expect(withSlow.contains("___XT_3___"))
        #expect(withSlow.contains("___XT_11___"))
        #expect(!withSlow.contains("___XT_4___"))

        // 快 + 容量档（慢档到期前的轮次）
        let withCapacity = MonitorSession.makeProbeScript(includeSlow: false, includeCapacity: true)
        #expect(withCapacity.contains("___XT_4___"))
        #expect(withCapacity.contains("___XT_6___"))
        #expect(withCapacity.contains("___XT_12___"))
        #expect(!withCapacity.contains("___XT_7___"))

        // 任意组合都仍是 1 条 sh -c 命令、退出码恒零、内部无单引号
        for script in [fastOnly, withSlow, withCapacity, MonitorSession.probeScript] {
            #expect(script.hasPrefix("sh -c '") && script.hasSuffix("' || true"))
            let inner = script.dropFirst("sh -c '".count).dropLast("' || true".count)
            #expect(!inner.contains("'"), "内部脚本不得含单引号：\(script)")
        }
    }

    @Test func 历史按60秒时间窗口裁剪() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        var values = [1.0, 2.0, 3.0, 4.0]
        var stamps = [now.addingTimeInterval(-90), now.addingTimeInterval(-70),
                      now.addingTimeInterval(-59), now.addingTimeInterval(-50)]
        MonitorSession.trimHistory(values: &values, stamps: &stamps, now: now, window: 60)
        #expect(values == [3.0, 4.0], "窗口外的旧点应被裁掉")
        #expect(stamps.count == 2)

        // 追加后仍按窗口裁剪（而不是固定 60 点）
        MonitorSession.appendWindowed(5.0, values: &values, stamps: &stamps, now: now, window: 60)
        #expect(values == [3.0, 4.0, 5.0])

        // 全部过期 → 清空（不让旧数据冒充当前曲线）
        var expired = [1.0, 2.0]
        var expiredStamps = [now.addingTimeInterval(-120), now.addingTimeInterval(-61)]
        MonitorSession.trimHistory(values: &expired, stamps: &expiredStamps, now: now, window: 60)
        #expect(expired.isEmpty)
        #expect(expiredStamps.isEmpty)
    }
}
