import Testing
import Foundation
import Crypto
import Citadel
import NIO
import NIOFoundationCompat
import NIOSSH
@testable import XTerm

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
          312  0.1  2.2 /Applications/XTerm.app/Contents/MacOS/XTerm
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
}
