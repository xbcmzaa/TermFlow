import Foundation
import Citadel
import NIO
import os

// MARK: - 超时竞速闸门（file-private）

/// 超时竞速闸门：op 与定时器谁先完成谁唤醒等待方，只允许一次，后到结果丢弃。
/// 为什么必须用 continuation 竞速而不用任务组：任务组在 body 退出时会隐式
/// cancel 并【等待】所有未完成子任务，而挂死的 executeCommand（内部
/// AsyncThrowingStream 的 for-await）与 `await Task.value` 均【不响应取消】，
/// 任何一个作为子任务（或等待非结构化任务的 awaiter）都会让组永远退不出去。
private final class RaceGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var stashed: Result<T, Error>?
    private var finished = false

    /// 提交竞速结果；返回 true 表示该结果生效（胜出方据此决定是否取消对方）
    func offer(_ outcome: Result<T, Error>) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !finished, stashed == nil else { return false }
        if let continuation {
            finished = true
            continuation.resume(with: outcome)
            return true
        }
        stashed = outcome
        return true
    }

    /// 挂接等待 continuation；若已有先行结果则立即唤醒
    func attach(_ cont: CheckedContinuation<T, Error>) {
        lock.lock(); defer { lock.unlock() }
        if let stashed {
            finished = true
            self.stashed = nil
            cont.resume(with: stashed)
            return
        }
        guard !finished else { return }
        continuation = cont
    }
}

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

    /// 单挂载点磁盘用量（v0.19.0：多挂载点）
    struct DiskUsage: Equatable, Sendable, Identifiable {
        let mount: String
        let device: String
        let usedBytes: UInt64
        let totalBytes: UInt64
        let percent: Double
        var id: String { mount }
    }

    /// 主机静态信息（v0.28.1：实时监控主机卡）
    struct HostInfo: Equatable, Sendable {
        var osName: String?         // PRETTY_NAME（如 Ubuntu 22.04.4 LTS）
        var kernelRelease: String?  // uname -r
        var hostname: String?
        var arch: String?           // uname -m
        var bootTime: String?       // uptime -s（如 2026-01-21 16:55:30）
    }

    struct Metrics: Equatable, Sendable {
        var load1: Double?
        var load5: Double?
        var load15: Double?
        var memUsedBytes: UInt64?
        var memTotalBytes: UInt64?
        /// 缓存内存（v0.28.1：Cached+Buffers+SReclaimable——分段条中段）
        var memCachedBytes: UInt64?
        var swapUsedBytes: UInt64?
        var swapTotalBytes: UInt64?
        var diskUsedPercent: Double?
        var uptimeSeconds: Int?
        var cpuPercent: Double?
        var cpuCount: Int?
        /// 主机静态信息（v0.28.1）
        var host = HostInfo()
        /// 网络累计字节（不含 lo）
        var netRxBytes: UInt64?
        var netTxBytes: UInt64?
        /// 网络速率（字节/秒；首轮预热无值）
        var netRxRate: Double?
        var netTxRate: Double?
        /// 磁盘 I/O 速率（字节/秒；首轮预热无值；v0.28.1）
        var diskReadRate: Double?
        var diskWriteRate: Double?
        /// 磁盘用量（v0.19.0：df -kP 多挂载点；根目录优先，伪文件系统过滤，上限 8）
        var disks: [DiskUsage] = []
        /// CPU 占用榜（前 8）
        var topByCPU: [ProcessSample] = []
        /// 内存占用榜（前 8）
        var topByMem: [ProcessSample] = []
        /// 全量进程列表（按 CPU 降序，上限 50；v0.28.1）
        var processes: [ProcessSample] = []
        /// 运行中进程总数（v0.28.1）
        var processCount: Int?

        static func == (lhs: Metrics, rhs: Metrics) -> Bool {
            lhs.load1 == rhs.load1 && lhs.memTotalBytes == rhs.memTotalBytes
                && lhs.diskUsedPercent == rhs.diskUsedPercent && lhs.disks == rhs.disks
                && lhs.topByCPU.count == rhs.topByCPU.count && lhs.topByMem.count == rhs.topByMem.count
                && lhs.cpuPercent == rhs.cpuPercent && lhs.cpuCount == rhs.cpuCount
                && lhs.swapTotalBytes == rhs.swapTotalBytes
                && lhs.netRxBytes == rhs.netRxBytes && lhs.netRxRate == rhs.netRxRate
                && lhs.processCount == rhs.processCount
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
    /// 磁盘 I-O 速率历史（(read, write) 字节/秒，最近 60 点；v0.28.1）
    @Published private(set) var diskIOHistory: [(read: Double, write: Double)] = []

    nonisolated let id = UUID()
    nonisolated let config: SessionConfig
    nonisolated let credentials: TerminalSession.Credentials
    nonisolated let hostKeyDecider: @Sendable (HostKeyChallenge) async -> Bool
    /// 跳板连接计划（v0.7.0；默认直连）
    nonisolated let jumpPlan: SSHJumpPlan

    /// 主机规格捕获回调（v0.28.2：cpuCount/memTotal 齐备且变化时触发一次，
    /// UI 层回写会话库——中央服务器表格未连接时展示缓存规格的数据源；
    /// v0.28.5：追加 osName——表格名称列 OS 图标数据源）
    var onHostSpecCaptured: (@MainActor (Int, UInt64, String?) -> Void)?

    /// 采集间隔（秒）
    var interval: TimeInterval = 5
    /// 单轮采集超时（秒）：exec 通道在受限 shell / 网络黑洞下可能永不返回，
    /// 必须有超时，否则 UI 永远停在“等待采集”（Citadel 的 executeCommand 只对开通道有 15s 超时，
    /// 对命令执行/输出无任何超时）
    var sampleTimeout: TimeInterval = 10
    /// 连续失败阈值：达到后转 failed（可见的重试卡片），不再无声等待
    nonisolated static let maxConsecutiveFailures = 3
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
    /// 磁盘 I-O 差分基线（v0.28.1）
    private nonisolated(unsafe) var lastDiskIO: (read: UInt64, write: UInt64)?
    private nonisolated(unsafe) var lastSampleInstant: ContinuousClock.Instant?
    /// 连续采集失败计数（采集任务串行访问；连接重建时清零）
    private nonisolated(unsafe) var consecutiveFailures = 0
    /// 最近上报过的规格（去重；采集任务串行访问；v0.28.5 含 osName）
    private nonisolated(unsafe) var lastReportedSpec: (Int, UInt64, String?)?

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
        let sampleTimeout = self.sampleTimeout
        samplingTask = Task {
            await self.runLoop(interval: interval, sampleTimeout: sampleTimeout)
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
    /// v0.18.3：单轮超时 + 连续失败计数——任一轮卡死/报错都不会再无声等待，
    /// 连续 maxConsecutiveFailures 轮失败转 failed（可见重试），不再永远停在“加载中”
    private nonisolated func runLoop(interval: TimeInterval, sampleTimeout: TimeInterval) async {
        do {
            try await performConnect()
            await setPhase(.connected)
            Self.log.notice("监控连接成功 → \(self.config.host, privacy: .public)")
            loop: while true {
                if Task.isCancelled { break }
                if await isUserStopped() { break }
                do {
                    let sample = try await sampleOnce(timeout: sampleTimeout)
                    consecutiveFailures = 0
                    await apply(sample)
                } catch {
                    // 用户主动停止/任务取消不是采集故障：不计入熔断，避免停止瞬间误转 failed
                    if Task.isCancelled { break }
                    if await isUserStopped() { break }
                    consecutiveFailures += 1
                    let reason = "\(error)"
                    Self.log.error("采集失败（连续 \(self.consecutiveFailures)/\(Self.maxConsecutiveFailures)）：\(reason)")
                    if consecutiveFailures >= Self.maxConsecutiveFailures {
                        await setPhase(.failed("连续 \(Self.maxConsecutiveFailures) 轮采集失败：\(reason)\n可点重试重建监控连接"))
                        break
                    }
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

    #if DEBUG
    /// 快照测试注入（渲染验证用）：跳过真实采集直接呈现样例指标与历史
    func debugInjectMetrics(_ sample: Metrics,
                            cpu: [Double], net: [(rx: Double, tx: Double)],
                            diskIO: [(read: Double, write: Double)]) {
        phase = .connected
        metrics = sample
        lastUpdated = Date()
        cpuHistory = cpu
        netHistory = net
        diskIOHistory = diskIO
    }
    #endif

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
        // v0.28.2：规格首次齐全（或变化）时上报——CPU 核数 + 内存总量；
        // v0.28.5：osName 同批上报（PRETTY_NAME 常见迟于首轮，到达即补报）
        if let cores = sample.cpuCount, let mem = sample.memTotalBytes,
           lastReportedSpec?.0 != cores || lastReportedSpec?.1 != mem || lastReportedSpec?.2 != sample.host.osName {
            lastReportedSpec = (cores, mem, sample.host.osName)
            onHostSpecCaptured?(cores, mem, sample.host.osName)
        }
        if let read = sample.diskReadRate, let write = sample.diskWriteRate {
            diskIOHistory.append((read, write))
            if diskIOHistory.count > 60 { diskIOHistory.removeFirst(diskIOHistory.count - 60) }
        }
    }

    // MARK: - nonisolated 采集域

    /// 连接并保存到 nonisolated(unsafe) 属性（不跨隔离域返回 SSHClient）
    /// 同时清空差分基线与失败计数：断开期间上次的计数无意义，避免重启后速率虚高
    private nonisolated func performConnect() async throws {
        let targetHop = SSHHop(config: config, credentials: credentials, hostKeyDecider: hostKeyDecider)
        let conn = try await SSHConnectionFactory.connect(target: targetHop, plan: jumpPlan)
        sshClient = conn.client
        bastions = conn.bastions
        lastCpu = nil
        lastNet = nil
        lastDiskIO = nil
        lastSampleInstant = nil
        consecutiveFailures = 0
    }

    /// 单轮采集失败（timeout / exec 报错 / 无有效输出）
    private struct SampleFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// 单轮采集：一条合并探测命令（每轮仅 1 个 exec 通道，此前为 5 个）。
    /// 输出以 ___XT_n___ 标记分段；任一段解析失败不影响其他段（不伪造，保持 nil）。
    /// v0.18.3：任何卡死/报错都以 SampleFailure 抛出由循环计数——不再静默吞掉
    private nonisolated func sampleOnce(timeout: TimeInterval) async throws -> Metrics {
        guard let client = sshClient else {
            throw SampleFailure(description: "SSH 连接不可用")
        }
        let output: ByteBuffer
        do {
            // SSHClient 非 Sendable：与本文件 sshClient 属性同模式（nonisolated(unsafe) 传递）
            nonisolated(unsafe) let captured = client
            output = try await withTimeout(seconds: timeout) {
                try await captured.executeCommand(Self.probeScript)
            }
        } catch {
            // CommandFailed（退出码非零）/ 通道错误 / 超时——如实抛出原因，不再吞
            throw SampleFailure(description: "采集命令失败：\(error)")
        }
        let sections = Self.splitProbeSections(String(buffer: output))
        guard !sections.isEmpty else {
            // 无任何分段标记：登录 shell 不兼容 / sh 缺失 / 受限环境——这是真实故障，必须暴露
            throw SampleFailure(description: "探测脚本无有效输出（登录 shell 不兼容或环境受限）")
        }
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

        // 3：/proc/meminfo（内存 + 缓存 + Swap；v0.28.1 扩展 Cached/Buffers/SReclaimable）
        if let text = sections[3] {
            let (used, total) = Self.parseMeminfo(text)
            m.memUsedBytes = used; m.memTotalBytes = total
            m.memCachedBytes = Self.parseMemCached(text)
            let (sUsed, sTotal) = Self.parseSwap(text)
            m.swapUsedBytes = sUsed; m.swapTotalBytes = sTotal
        }

        // 4：df -kP 全量 → 多挂载点磁盘（本地过滤伪文件系统，根目录优先）
        if let text = sections[4], !text.isEmpty {
            m.disks = Self.parseDisks(text)
            m.diskUsedPercent = m.disks.first(where: { $0.mount == "/" })?.percent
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

        // 7：CPU 占用榜（远程 --sort=-pcpu 已排序；受限环境 fallback 全量由本地再排）
        if let text = sections[7], !text.isEmpty {
            m.topByCPU = Self.parseTopProcesses(text, limit: 8)
        }

        // 8：内存占用榜（远程 --sort=-pmem；fallback 全量由本地按内存再排）
        if let text = sections[8], !text.isEmpty {
            m.topByMem = Self.parseTopProcesses(text, limit: 8, sortByMem: true)
        }

        // 9：主机静态信息（v0.28.1：os-release / 内核 / 主机名 / 架构 / 启动时间）
        if let text = sections[9] {
            m.host = Self.parseHostInfo(text)
        }

        // 10：/proc/diskstats → 磁盘 I/O 差分速率（v0.28.1；首轮仅记基线）
        if let text = sections[10], let (read, write) = Self.parseDiskStats(text) {
            let now = ContinuousClock.now
            if let last = lastDiskIO, let lastAt = lastSampleInstant {
                let c = lastAt.duration(to: now).components
                let dt = Double(c.seconds) + Double(c.attoseconds) * 1e-18
                if dt >= 1, read >= last.read, write >= last.write {
                    m.diskReadRate = Double(read - last.read) / dt
                    m.diskWriteRate = Double(write - last.write) / dt
                }
            }
            lastDiskIO = (read, write)
        } else {
            lastDiskIO = nil
        }

        // 11：全量进程列表 + 总数（v0.28.1；首行 XT_TOTAL_n，其后 ps 表）
        if let text = sections[11], !text.isEmpty {
            let (count, list) = Self.parseProcessList(text)
            m.processCount = count
            m.processes = list
        }

        Self.log.notice("单轮采集完成 load1=\(m.load1.map { String($0) } ?? "nil") cpu=\(m.cpuPercent.map { String(format: "%.1f", $0) } ?? "nil") disks=\(m.disks.count) cpuTop=\(m.topByCPU.count) memTop=\(m.topByMem.count)")
        return m
    }

    /// 带超时执行：用于采样阶段（Citadel executeCommand 对命令执行无超时，
    /// 受限 shell / 网络黑洞下永不返回，必须自行加闸）。
    /// v0.18.3 实现：op 与定时器均为【非结构化任务】，经 RaceGate continuation
    /// 竞速，谁先完成谁唤醒 withTimeout 返回——不依赖任何对挂死任务的等待：
    /// 超时胜出后 opTask best-effort cancel（Citadel 现版本不响应取消，无害）；
    /// 真正卡死的执行随监控连接关闭自然回收（runLoop 熔断退出时关闭连接）。
    /// 调用方被取消时立即以 CancellationError 唤醒，不会拖到超时。
    private nonisolated func withTimeout<T: Sendable>(
        seconds: TimeInterval, _ op: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = RaceGate<T>()
        let opTask = Task<T, Error> { try await op() }
        Task<Void, Never> {
            // op 卡死时本任务随之挂起，但无人等待它（无任务组），随连接关闭自然回收
            do { _ = gate.offer(.success(try await opTask.value)) }
            catch { _ = gate.offer(.failure(error)) }
        }
        let timeout = SampleFailure(description: "采集超时（\(Int(seconds.rounded(.up))) 秒）：命令未返回，可能受限 shell 或网络异常")
        Task<Void, Never> {
            try? await Task.sleep(for: .seconds(seconds))
            if gate.offer(.failure(timeout)) {
                opTask.cancel()
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { gate.attach($0) }
        } onCancel: {
            _ = gate.offer(.failure(CancellationError()))
        }
    }

    /// 合并探测脚本（v0.18.3，v0.19.0 扩展）：
    /// 1. 整体包在 `sh -c '...'`：探测脚本与用户登录 shell 无关（fish/csh 等非 POSIX
    ///    登录 shell 会让裸脚本的 if/fi、$() 直接语法错误→永久拿不到数据）；
    /// 2. 尾部 `|| true`：无论内部如何失败，退出码恒为 0——Citadel 的 executeCommand
    ///    对非零退出码抛 CommandFailed，裸脚本任何一段非零退出都会丢弃整轮数据；
    ///    真实失败改由“分段标记为空”判定。
    /// 各段：0=/proc/stat 聚合行；1=uptime；2=/proc/uptime；3=meminfo(内存+缓存+Swap)；
    /// 4=全量 df -kP（多挂载点，本地过滤伪文件系统）；5=/proc/net/dev；6=CPU 核心数；
    /// 7=CPU 进程榜（--sort=-pcpu，受限环境回退全量本地排）；8=内存进程榜（--sort=-pmem）；
    /// 9=主机静态信息（v0.28.1）；10=/proc/diskstats（v0.28.1 磁盘 I/O 差分）；
    /// 11=全量进程列表 + 总数（v0.28.1）
    nonisolated static let probeScript = "sh -c '" + """
    echo ___XT_0___
    head -1 /proc/stat 2>/dev/null
    echo ___XT_1___
    uptime 2>/dev/null
    echo ___XT_2___
    cat /proc/uptime 2>/dev/null
    echo ___XT_3___
    grep -E "MemTotal|MemAvailable|SwapTotal|SwapFree|Cached:|Buffers:|SReclaimable" /proc/meminfo 2>/dev/null
    echo ___XT_4___
    df -kP 2>/dev/null || df -k 2>/dev/null
    echo ___XT_5___
    cat /proc/net/dev 2>/dev/null
    echo ___XT_6___
    grep -c ^processor /proc/cpuinfo 2>/dev/null || true
    nproc 2>/dev/null || true
    echo ___XT_7___
    out=$(ps -Ao pid,pcpu,pmem,comm --sort=-pcpu 2>/dev/null | head -10); if [ -n "$out" ]; then echo "$out"; else ps -Ao pid,pcpu,pmem,comm 2>/dev/null | head -100; fi
    echo ___XT_8___
    out=$(ps -Ao pid,pcpu,pmem,comm --sort=-pmem 2>/dev/null | head -10); if [ -n "$out" ]; then echo "$out"; else ps -Ao pid,pcpu,pmem,comm 2>/dev/null | head -100; fi
    echo ___XT_9___
    echo "XT_OS_$(grep PRETTY_NAME /etc/os-release 2>/dev/null)"
    echo "XT_KERNEL_$(uname -r 2>/dev/null)"
    echo "XT_HOST_$(hostname 2>/dev/null)"
    echo "XT_ARCH_$(uname -m 2>/dev/null)"
    echo "XT_BOOT_$(uptime -s 2>/dev/null)"
    echo ___XT_10___
    cat /proc/diskstats 2>/dev/null
    echo ___XT_11___
    echo "XT_TOTAL_$(ps -A --no-headers 2>/dev/null | wc -l)"
    ps -Ao pid,pcpu,pmem,comm --sort=-pcpu 2>/dev/null | head -51
    true
    """ + "' || true"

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

    /// df -kP 输出 → 多挂载点用量列表（v0.19.0）：
    /// - 过滤伪文件系统（tmpfs/overlay/squashfs/map 等——容器宿主 df 常见几十行 overlay 噪音）；
    /// - 根目录优先展示，其余按挂载点路径排序，上限 8 个；
    /// - 输出格式（-P POSIX 保证单行）：Filesystem 1024-blocks Used Available Capacity Mounted on；
    ///   挂载点可能含空格，取末字段后的全部内容合并。
    nonisolated static func parseDisks(_ text: String) -> [DiskUsage] {
        let pseudoFilesystems: Set<String> = [
            "tmpfs", "devtmpfs", "overlay", "squashfs", "shm", "udev", "devfs", "lxcfs",
            "nsfs", "tracefs", "debugfs", "securityfs", "configfs", "pstorefs", "bpf",
            "autofs", "mqueue", "hugetlbfs", "none"
        ]
        var result: [DiskUsage] = []
        for line in text.split(separator: "\n").dropFirst() {   // 去头行
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard fields.count >= 6,
                  let totalKB = UInt64(fields[1]), let usedKB = UInt64(fields[2]) else { continue }
            let device = fields[0]
            // 伪文件系统过滤（fs 名单 + macOS autofs “map …”）
            if pseudoFilesystems.contains(device) || device.hasPrefix("map ") { continue }
            // 容量列带 %（“50%”）；异常时按 used/total 兜底计算
            var percent = Double(fields[4].dropLast(fields[4].hasSuffix("%") ? 1 : 0)) ?? 0
            if percent <= 0, totalKB > 0 { percent = Double(usedKB) * 100 / Double(totalKB) }
            let mount = fields[5...].joined(separator: " ")
            guard !mount.isEmpty else { continue }
            result.append(DiskUsage(mount: mount, device: device,
                                    usedBytes: usedKB * 1024, totalBytes: totalKB * 1024,
                                    percent: percent))
        }
        let root = result.filter { $0.mount == "/" }
        let others = result.filter { $0.mount != "/" }.sorted { $0.mount < $1.mount }
        return Array((root + others).prefix(8))
    }

    /// ps 输出：表头 + 行（PID %CPU %MEM COMMAND），本地排序取前 N
    /// （v0.19.0：sortByMem 内存榜；远程 --sort 不可用时回退全量由本地排序）
    nonisolated static func parseTopProcesses(_ text: String, limit: Int, sortByMem: Bool = false) -> [ProcessSample] {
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
        let sorted = samples.sorted { sortByMem ? $0.mem > $1.mem : $0.cpu > $1.cpu }
        return Array(sorted.prefix(limit))
    }

    /// meminfo：Cached + Buffers + SReclaimable（kB → 字节；v0.28.1 分段条缓存段）
    /// 行首精确前缀匹配（SwapCached 不误伤）
    nonisolated static func parseMemCached(_ text: String) -> UInt64? {
        var total: UInt64 = 0
        var found = false
        for line in text.split(separator: "\n") {
            let prefixes: Set<String> = ["Cached:", "Buffers:", "SReclaimable:"]
            guard let hit = prefixes.first(where: { line.hasPrefix($0) }),
                  let v = firstNumber(line) else { continue }
            _ = hit
            total += v * 1024
            found = true
        }
        return found ? total : nil
    }

    /// 主机静态信息段（v0.28.1）：每行带 XT_OS_/XT_KERNEL_/XT_HOST_/XT_ARCH_/XT_BOOT_
    /// 前缀标记——缺项（无 os-release / 非 Linux 无 uptime -s）只影响该项，不会错位
    nonisolated static func parseHostInfo(_ text: String) -> HostInfo {
        var info = HostInfo()
        for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("XT_OS_") {
                // 原始形如 XT_OS_PRETTY_NAME="Ubuntu 22.04.4 LTS" → 去键去引号
                if let v = parseHostValue(line, after: "XT_OS_") {
                    if v.hasPrefix("PRETTY_NAME=") {
                        let value = v.dropFirst("PRETTY_NAME=".count)
                            .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                        if !value.isEmpty { info.osName = value }
                    } else {
                        info.osName = v   // 容错：直接跟版本串的写法
                    }
                }
            } else if line.hasPrefix("XT_KERNEL_"), let v = parseHostValue(line, after: "XT_KERNEL_") {
                info.kernelRelease = v
            } else if line.hasPrefix("XT_HOST_"), let v = parseHostValue(line, after: "XT_HOST_") {
                info.hostname = v
            } else if line.hasPrefix("XT_ARCH_"), let v = parseHostValue(line, after: "XT_ARCH_") {
                info.arch = v
            } else if line.hasPrefix("XT_BOOT_"), let v = parseHostValue(line, after: "XT_BOOT_") {
                info.bootTime = v
            }
        }
        return info
    }

    private nonisolated static func parseHostValue(_ line: String, after prefix: String) -> String? {
        let value = String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }

    /// /proc/diskstats → 物理设备扇区读写累计（v0.28.1；差分速率的累计基线）
    /// 格式：major minor name reads_completed reads_merged sectors_read ms_reading
    ///        writes_completed writes_merged sectors_written ms_writing ...
    /// 设备过滤：物理盘（sd*/nvme*n*/vd*/xvd*/hd*，不含分区尾号）；无匹配时回退
    /// 聚合全部非 loop/ram/dm 设备（虚拟环境磁盘命名千差万别，宁可多算不可漏算）。
    /// 返回 (读取字节, 写入字节)（扇区 ×512）。
    nonisolated static func parseDiskStats(_ text: String) -> (read: UInt64, write: UInt64)? {
        var physicalRead: UInt64 = 0, physicalWrite: UInt64 = 0
        var fallbackRead: UInt64 = 0, fallbackWrite: UInt64 = 0
        var physicalFound = false, anyFound = false
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard fields.count >= 10, let sectorsRead = UInt64(fields[5]),
                  let sectorsWritten = UInt64(fields[9]) else { continue }
            let name = fields[2]
            anyFound = true
            if isPhysicalDevice(name) {
                physicalRead += sectorsRead * 512
                physicalWrite += sectorsWritten * 512
                physicalFound = true
            } else if !name.hasPrefix("loop") && !name.hasPrefix("ram") && !name.hasPrefix("dm-") {
                fallbackRead += sectorsRead * 512
                fallbackWrite += sectorsWritten * 512
            }
        }
        guard anyFound else { return nil }
        return physicalFound ? (physicalRead, physicalWrite) : (fallbackRead, fallbackWrite)
    }

    /// 物理整盘判定（无分区尾号：sda ✓ sda1 ✗ nvme0n1 ✓ nvme0n1p2 ✗ vda ✓ vda2 ✗）
    nonisolated private static func isPhysicalDevice(_ name: String) -> Bool {
        let patterns: [(prefix: String, maxBody: Int)] = [
            ("sd", 3),    // sda / sdb / sdaa
            ("vd", 1),    // vda
            ("xvd", 1),   // xvda
            ("hd", 1),    // hda
        ]
        for (prefix, maxBody) in patterns where name.hasPrefix(prefix) {
            let body = name.dropFirst(prefix.count)
            guard body.count <= maxBody, body.allSatisfy({ $0.isLetter }) else { continue }
            return true
        }
        // nvme0n1（nvme + 数字 + n + 数字，无 p 分区尾）
        if name.hasPrefix("nvme") {
            let tail = name.dropFirst(4)
            if tail.allSatisfy({ $0.isNumber || $0 == "n" }), tail.contains("n"), !tail.hasSuffix("p") {
                return true
            }
        }
        return false
    }

    /// 进程列表段（v0.28.1）：首行 XT_TOTAL_<n>（总数），其后 ps 表（表头 + 行）
    /// 返回 (总数, 列表)。总数解析失败时退化为列表行数。
    nonisolated static func parseProcessList(_ text: String) -> (count: Int?, list: [ProcessSample]) {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var count: Int?
        var tableLines = lines
        if let first = lines.first, first.hasPrefix("XT_TOTAL_"),
           let n = Int(first.dropFirst("XT_TOTAL_".count)) {
            count = n
            tableLines = Array(lines.dropFirst())
        }
        let list = parseTopProcesses(tableLines.joined(separator: "\n"), limit: 50)
        return (count, list)
    }

    private nonisolated static func firstNumber<S: StringProtocol>(_ line: S) -> UInt64? {
        for token in line.split(whereSeparator: { " \t".contains($0) }) {
            if let v = UInt64(token) { return v }
        }
        return nil
    }
}
