import Foundation
import Citadel
import NIO
import os

/// 服务器监控会话：复用 SSH exec 通道周期采集系统指标
///
/// 原则（任务书）：
/// - 不伪造数据：某项采集命令在该主机不可用/无输出 → 该指标保持 nil，UI 显示"暂无"
/// - 采集域在 nonisolated（SSH 网络），指标经 Sendable 结构回 MainActor
@MainActor
final class MonitorSession: ObservableObject, Identifiable {

    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
        case closed
    }

    struct ProcessSample: Identifiable, Equatable {
        let pid: Int
        let cpu: Double
        let mem: Double
        let command: String
        var id: String { "\(pid)-\(command)" }
    }

    struct Metrics: Equatable, Sendable {
        var load1: Double?
        var load5: Double?
        var load15: Double?
        var memUsedBytes: UInt64?
        var memTotalBytes: UInt64?
        var swapUsedBytes: UInt64?
        var swapTotalBytes: UInt64?
        var diskUsedPercent: Double?
        var uptimeSeconds: Int?
        var cpuPercent: Double?
        var cpuCount: Int?
        /// 网络累计字节（不含 lo）
        var netRxBytes: UInt64?
        var netTxBytes: UInt64?
        /// 网络速率（字节/秒；首轮预热无值）
        var netRxRate: Double?
        var netTxRate: Double?
        var top: [ProcessSample] = []

        static func == (lhs: Metrics, rhs: Metrics) -> Bool {
            lhs.load1 == rhs.load1 && lhs.memTotalBytes == rhs.memTotalBytes
                && lhs.diskUsedPercent == rhs.diskUsedPercent && lhs.top.count == rhs.top.count
                && lhs.cpuPercent == rhs.cpuPercent && lhs.cpuCount == rhs.cpuCount
                && lhs.swapTotalBytes == rhs.swapTotalBytes
                && lhs.netRxBytes == rhs.netRxBytes && lhs.netRxRate == rhs.netRxRate
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var metrics = Metrics()
    @Published private(set) var lastUpdated: Date?
    /// 负载 1min 历史（sparkline，最近 60 点）
    @Published private(set) var loadHistory: [Double] = []
    /// CPU 使用率历史（最近 60 点）
    @Published private(set) var cpuHistory: [Double] = []
    /// 网络速率历史（(rx, tx) 字节/秒，最近 60 点）
    @Published private(set) var netHistory: [(rx: Double, tx: Double)] = []

    nonisolated let id = UUID()
    nonisolated let config: SessionConfig
    nonisolated let credentials: TerminalSession.Credentials
    nonisolated let hostKeyDecider: @Sendable (HostKeyChallenge) async -> Bool
    /// 跳板连接计划（v0.7.0；默认直连）
    nonisolated let jumpPlan: SSHJumpPlan

    /// 采集间隔（秒）
    var interval: TimeInterval = 5
    /// 连接超时（秒）；超时后转 failed，UI 不再无限等待
    nonisolated let connectTimeout: TimeInterval

    nonisolated static let log = Logger(subsystem: "com.xterm.mac", category: "monitor")

    private var samplingTask: Task<Void, Never>?
    /// 连接看门狗：12 秒仍未 connected 就转为失败，避免界面永远停在“连接中”
    private var connectTimeoutTask: Task<Void, Never>?
    /// NIO 线程安全实例：nonisolated(unsafe)（与 TerminalSession 同论证：仅在采集任务域内访问，关闭由 stop 统一路径处理）
    nonisolated(unsafe) private var sshClient: SSHClient?
    /// 跳板链（关闭联动；空 = 直连）
    nonisolated(unsafe) private var bastions: [SSHClient] = []
    private var userStopped = false

    /// 差分基线（采集任务串行访问；网络域 nonisolated(unsafe)，与 sshClient 同模式）
    private nonisolated(unsafe) var lastCpu: (total: UInt64, idle: UInt64)?
    private nonisolated(unsafe) var lastNet: (rx: UInt64, tx: UInt64)?
    private nonisolated(unsafe) var lastSampleInstant: ContinuousClock.Instant?

    init(config: SessionConfig, credentials: TerminalSession.Credentials,
         hostKeyDecider: @Sendable @escaping (HostKeyChallenge) async -> Bool,
         jumpPlan: SSHJumpPlan = .direct,
         connectTimeout: TimeInterval = 12) {
        self.config = config
        self.credentials = credentials
        self.hostKeyDecider = hostKeyDecider
        self.jumpPlan = jumpPlan
        self.connectTimeout = connectTimeout
    }

    var isEnded: Bool {
        switch phase {
        case .closed, .failed: return true
        default: return false
        }
    }

    // MARK: - 生命周期

    func start() {
        guard samplingTask == nil, !userStopped else { return }
        phase = .connecting
        let interval = self.interval
        samplingTask = Task {
            await self.runLoop(interval: interval)
        }
        connectTimeoutTask?.cancel()
        connectTimeoutTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: .seconds(self.connectTimeout))
            guard !Task.isCancelled, self.phase == .connecting else { return }
            self.phase = .failed("连接超时（\(Int(self.connectTimeout)) 秒）：请检查网络、凭据或跳板配置")
            self.samplingTask?.cancel()
            self.samplingTask = nil
        }
    }

    /// 采集循环：nonisolated 执行域（与 SFTPSession 同模式，SSHClient 全程留在 nonisolated 域）
    private nonisolated func runLoop(interval: TimeInterval) async {
        do {
            try await performConnect()
            await setPhase(.connected)
            Self.log.notice("监控连接成功 → \(self.config.host, privacy: .public)")
            loop: while true {
                if Task.isCancelled { break }
                if await isUserStopped() { break }
                if let sample = await sampleOnce() {
                    await apply(sample)
                }
                try? await Task.sleep(for: .seconds(interval))
            }
        } catch {
            if !(await isUserStopped()) {
                let message = error is HostKeyRejected
                    ? "主机密钥校验失败：连接被拒绝"
                    : error.localizedDescription
                await setPhase(.failed(message))
            }
        }
        // 统一退出路径：无论正常/失败/取消，关闭连接 + 跳板链（nonisolated 域内直接 await，无闭包捕获）
        let client = sshClient
        sshClient = nil
        let chain = bastions
        bastions = []
        try? await client?.close()
        for bastion in chain.reversed() {
            try? await bastion.close()
        }
    }

    @MainActor private func setPhase(_ newPhase: Phase) {
        phase = newPhase
        if newPhase == .connected {
            connectTimeoutTask?.cancel()
            connectTimeoutTask = nil
        }
    }
    @MainActor private func isUserStopped() -> Bool { userStopped }

    func stop() {
        userStopped = true
        samplingTask?.cancel()
        samplingTask = nil
        connectTimeoutTask?.cancel()
        connectTimeoutTask = nil
        phase = .closed
        // 连接由 runLoop 统一退出路径关闭（不在 MainActor 捕获 SSHClient）
    }

    private func apply(_ sample: Metrics) {
        metrics = sample
        lastUpdated = Date()
        if let load1 = sample.load1 {
            loadHistory.append(load1)
            if loadHistory.count > 60 { loadHistory.removeFirst(loadHistory.count - 60) }
        }
        if let cpu = sample.cpuPercent {
            cpuHistory.append(cpu)
            if cpuHistory.count > 60 { cpuHistory.removeFirst(cpuHistory.count - 60) }
        }
        if let rx = sample.netRxRate, let tx = sample.netTxRate {
            netHistory.append((rx, tx))
            if netHistory.count > 60 { netHistory.removeFirst(netHistory.count - 60) }
        }
    }

    // MARK: - nonisolated 采集域

    /// 连接并保存到 nonisolated(unsafe) 属性（不跨隔离域返回 SSHClient）
    /// 同时清空差分基线：断开期间上次的计数无意义，避免重启后速率虚高
    private nonisolated func performConnect() async throws {
        let targetHop = SSHHop(config: config, credentials: credentials, hostKeyDecider: hostKeyDecider)
        let conn = try await SSHConnectionFactory.connect(target: targetHop, plan: jumpPlan)
        sshClient = conn.client
        bastions = conn.bastions
        lastCpu = nil
        lastNet = nil
        lastSampleInstant = nil
    }

    /// 单轮采集：一条合并探测命令（每轮仅 1 个 exec 通道，此前为 5 个）。
    /// 输出以 ___XT_n___ 标记分段；任一段解析失败不影响其他段（不伪造，保持 nil）
    private nonisolated func sampleOnce() async -> Metrics? {
        guard let client = sshClient else {
            Self.log.error("采集失败：sshClient 为空")
            return nil
        }
        guard let output = try? await client.executeCommand(Self.probeScript) else { return nil }
        let sections = Self.splitProbeSections(String(buffer: output))
        var m = Metrics()

        // 0：/proc/stat 聚合行 → CPU 差分占用率
        if let text = sections[0], let (total, idle) = Self.parseCpuStat(text) {
            if let last = lastCpu {
                m.cpuPercent = Self.cpuDeltaPercent(prev: last, cur: (total, idle))
            }
            lastCpu = (total, idle)
        } else {
            lastCpu = nil
        }

        // 1：uptime 负载
        if let text = sections[1] {
            let (l1, l5, l15) = Self.parseLoad(text)
            m.load1 = l1; m.load5 = l5; m.load15 = l15
        }

        // 2：/proc/uptime
        if let text = sections[2], let seconds = Self.parseProcUptime(text) {
            m.uptimeSeconds = seconds
        }

        // 3：/proc/meminfo（内存 + Swap）
        if let text = sections[3] {
            let (used, total) = Self.parseMeminfo(text)
            m.memUsedBytes = used; m.memTotalBytes = total
            let (sUsed, sTotal) = Self.parseSwap(text)
            m.swapUsedBytes = sUsed; m.swapTotalBytes = sTotal
        }

        // 4：df -k /
        if let text = sections[4] {
            m.diskUsedPercent = Self.parseDisk(text)
        }

        // 5：/proc/net/dev → 差分速率（首轮仅记基线，无值不伪造）
        if let text = sections[5], let (rx, tx) = Self.parseNetDev(text) {
            m.netRxBytes = rx
            m.netTxBytes = tx
            let now = ContinuousClock.now
            if let last = lastNet, let lastAt = lastSampleInstant {
                let c = lastAt.duration(to: now).components
                let dt = Double(c.seconds) + Double(c.attoseconds) * 1e-18
                if dt >= 1, rx >= last.rx, tx >= last.tx {
                    m.netRxRate = Double(rx - last.rx) / dt
                    m.netTxRate = Double(tx - last.tx) / dt
                }
            }
            lastNet = (rx, tx)
            lastSampleInstant = now
        } else {
            lastNet = nil
            lastSampleInstant = nil
        }

        // 6：CPU 核心数（取最后一个可解析整数：兼容 grep 多行/回退 nproc 拼接输出）
        if let text = sections[6] {
            let candidates = text.split(separator: "\n").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            m.cpuCount = candidates.last
        }

        // 7：Top 进程（远程已按 CPU 排序；无排序时本地兜底排序）
        if let text = sections[7] {
            m.top = Self.parseTopProcesses(text, limit: 8)
        }

        Self.log.notice("单轮采集完成 load1=\(m.load1.map { String($0) } ?? "nil") cpu=\(m.cpuPercent.map { String(format: "%.1f", $0) } ?? "nil") top=\(m.top.count)")
        return m
    }

    /// 合并探测脚本（_POSIX sh；各段独立失败互不影响）：
    /// 0=/proc/stat 聚合行；1=uptime；2=/proc/uptime；3=meminfo(内存+Swap)；4=df；5=/proc/net/dev；6=CPU 核心数；7=Top 进程
    nonisolated static let probeScript = """
    echo ___XT_0___
    head -1 /proc/stat 2>/dev/null
    echo ___XT_1___
    uptime 2>/dev/null
    echo ___XT_2___
    cat /proc/uptime 2>/dev/null
    echo ___XT_3___
    grep -E 'MemTotal|MemAvailable|SwapTotal|SwapFree' /proc/meminfo 2>/dev/null
    echo ___XT_4___
    df -k / 2>/dev/null
    echo ___XT_5___
    cat /proc/net/dev 2>/dev/null
    echo ___XT_6___
    grep -c ^processor /proc/cpuinfo 2>/dev/null || true
    nproc 2>/dev/null || true
    echo ___XT_7___
    out=$(ps -Ao pid,pcpu,pmem,comm --sort=-pcpu 2>/dev/null | head -12); if [ -n "$out" ]; then echo "$out"; else ps -Ao pid,pcpu,pmem,comm | head -60; fi
    """

    // MARK: - 解析（纯函数，可测）

    /// 探测脚本输出分段：___XT_n___ 行为界，返回 段号 → 该段文本（含尾换行）
    nonisolated static func splitProbeSections(_ text: String) -> [Int: String] {
        var result: [Int: String] = [:]
        var current: Int? = nil
        var buffer: [Substring] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("___XT_"), trimmed.hasSuffix("___"),
               let n = Int(trimmed.dropFirst(6).dropLast(3)) {
                if let cur = current {
                    result[cur] = buffer.joined(separator: "\n")
                }
                current = n
                buffer = []
            } else if current != nil {
                buffer.append(line)
            }
        }
        if let cur = current {
            result[cur] = buffer.joined(separator: "\n")
        }
        return result
    }

    /// /proc/stat 聚合行："cpu  user nice system idle iowait irq softirq steal ..."
    /// idle = idle + iowait；total = 全部字段之和
    nonisolated static func parseCpuStat(_ text: String) -> (total: UInt64, idle: UInt64)? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = lines.first, first.hasPrefix("cpu") else { return nil }
        let fields = first.split(separator: " ", omittingEmptySubsequences: true)
            .compactMap { UInt64($0) }
        guard fields.count >= 5 else { return nil }
        let total = fields.reduce(0, +)
        let idle = fields[3] + fields[4]
        guard total > 0 else { return nil }
        return (total, idle)
    }

    /// 两次采样差分 → CPU 使用率%（0-100；计数器回绕/未增长 → nil）
    nonisolated static func cpuDeltaPercent(prev: (total: UInt64, idle: UInt64),
                                            cur: (total: UInt64, idle: UInt64)) -> Double? {
        guard cur.total > prev.total, cur.idle >= prev.idle else { return nil }
        let busy = Double(cur.total - prev.total - (cur.idle - prev.idle))
            / Double(cur.total - prev.total)
        return min(max(busy * 100, 0), 100)
    }

    /// meminfo：SwapTotal/SwapFree（kB）→ (used, total)；非 Linux 主机或无 Swap（SwapTotal: 0）→ 均为 nil
    nonisolated static func parseSwap(_ text: String) -> (used: UInt64?, total: UInt64?) {
        var total: UInt64?, free: UInt64?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("SwapTotal:"), let v = firstNumber(line) { total = v * 1024 }
            if line.hasPrefix("SwapFree:"), let v = firstNumber(line) { free = v * 1024 }
        }
        guard let total, total > 0, let free else { return (nil, nil) }
        return (total - min(free, total), total)
    }

    /// /proc/net/dev：求和非 lo 接口的 rx/tx 累计字节（表头两行，其后每行 "iface: rx_bytes ..."）
    nonisolated static func parseNetDev(_ text: String) -> (rx: UInt64, tx: UInt64)? {
        let lines = text.split(separator: "\n").dropFirst(2)
        var rx: UInt64 = 0, tx: UInt64 = 0, found = false
        for rawLine in lines {
            let line = String(rawLine)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let iface = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !iface.isEmpty, iface != "lo" else { continue }
            // 字段序（冒号后）：rx_bytes packets errs drop fifo ... | tx_bytes packets ...（tx_bytes = 第 8 位）
            let fields = lineFields(after: colon, of: line)
            guard fields.count >= 9,
                  let r = UInt64(fields[0]),
                  let t = UInt64(fields[8]) else { continue }
            rx += r
            tx += t
            found = true
        }
        guard found else { return nil }
        return (rx, tx)
    }

    /// net/dev 行冒号后按空白切分的字段（rx_bytes 在 0，tx_bytes 在 8 位置）
    nonisolated private static func lineFields(after colon: String.Index, of line: String) -> [String] {
        String(line[line.index(after: colon)...])
            .split(separator: " ", omittingEmptySubsequences: true)
            .map(String.init)
    }

    /// uptime 负载解析：兼容 "load average: 1.5, 2.5, 3.5"（Linux）/ "load averages: 1.5 2.5 3.5"（macOS）
    nonisolated static func parseLoad(_ text: String) -> (Double?, Double?, Double?) {
        guard let range = text.range(of: "load average") else { return (nil, nil, nil) }
        // 真实命令输出带尾换行，须一并作为分隔符（"3.58\n" 否则无法转 Double）
        let tail = String(text[range.upperBound...])
        let numbers = tail.split(whereSeparator: { ", \n\r".contains($0) }).compactMap { Double($0) }
        guard numbers.count >= 3 else { return (nil, nil, nil) }
        return (numbers[0], numbers[1], numbers[2])
    }

    /// /proc/uptime：首字段为秒数
    nonisolated static func parseProcUptime(_ text: String) -> Int? {
        let first = text.split(separator: " ").first.flatMap { Double($0) }
        return first.map { Int($0) }
    }

    /// /proc/meminfo：MemTotal + MemAvailable（kB）
    nonisolated static func parseMeminfo(_ text: String) -> (used: UInt64?, total: UInt64?) {
        guard !text.isEmpty else { return (nil, nil) }
        var total: UInt64?, available: UInt64?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("MemTotal:"), let v = firstNumber(line) { total = v * 1024 }
            if line.hasPrefix("MemAvailable:"), let v = firstNumber(line) { available = v * 1024 }
        }
        guard let total, let available else { return (nil, nil) }
        return (total - min(available, total), total)
    }

    /// df -k /：最后一行第 5 列为容量百分比
    nonisolated static func parseDisk(_ text: String) -> Double? {
        let lines = text.split(separator: "\n")
        guard lines.count >= 2 else { return nil }
        let fields = lines.last!.split(separator: " ").map(String.init)
        guard fields.count >= 5 else { return nil }
        let percent = fields[4]
        guard percent.hasSuffix("%"), let value = Double(percent.dropLast()) else { return nil }
        return value
    }

    /// ps 输出：表头 + 行（PID %CPU %MEM COMMAND），本地按 CPU 排序取前 N
    nonisolated static func parseTopProcesses(_ text: String, limit: Int) -> [ProcessSample] {
        var samples: [ProcessSample] = []
        for line in text.split(separator: "\n").dropFirst() {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard fields.count >= 4,
                  let pid = Int(fields[0]),
                  let cpu = Double(fields[1]),
                  let mem = Double(fields[2]) else { continue }
            let command = fields[3...].joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            samples.append(ProcessSample(pid: pid, cpu: cpu, mem: mem, command: command))
        }
        return Array(samples.sorted { $0.cpu > $1.cpu }.prefix(limit))
    }

    private nonisolated static func firstNumber<S: StringProtocol>(_ line: S) -> UInt64? {
        for token in line.split(whereSeparator: { " \t".contains($0) }) {
            if let v = UInt64(token) { return v }
        }
        return nil
    }
}
