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
        /// 文件系统类型（df -T 可用时；否则空）
        var fstype: String = ""
        var id: String { mount }
    }

    /// 主机静态信息（v0.28.1：实时监控主机卡；v0.31.1：加 init/shell 探测）
    struct HostInfo: Equatable, Sendable {
        var osName: String?         // PRETTY_NAME（如 Ubuntu 22.04.4 LTS）
        var kernelRelease: String?  // uname -r
        var hostname: String?
        var arch: String?           // uname -m
        var bootTime: String?       // uptime -s（如 2026-01-21 16:55:30）
        /// CPU 型号（阶段 4：/proc/cpuinfo 的 model name / Hardware；拿不到保持 nil）
        var modelName: String?
        /// init 系统（v0.31.1 命令中心：PID 1 进程名实测，如 systemd / init / openrc）
        var initSystem: String?
        /// 登录 Shell（v0.31.1 命令中心：$SHELL 实测，如 bash / zsh / sh）
        var loginShell: String?
    }

    /// /proc/stat 聚合行全字段（jiffies 累计；阶段 4：CPU 分段数据源）
    struct CpuTimes: Equatable, Sendable {
        let user: UInt64
        let nice: UInt64
        let system: UInt64
        let idleRaw: UInt64
        let iowait: UInt64
        let irq: UInt64
        let softirq: UInt64
        let steal: UInt64

        /// 空闲口径 = idle + iowait（与既有 cpuDeltaPercent 一致）
        var idle: UInt64 { idleRaw + iowait }
        var total: UInt64 { user + nice + system + idle + irq + softirq + steal }
    }

    /// CPU 分段占比（两次采样差分，%；四段之和为 100）
    struct CpuBreakdown: Equatable, Sendable {
        var user: Double      // user + nice
        var system: Double    // system + irq + softirq + steal
        var ioWait: Double    // iowait
        var idle: Double      // idle
    }

    /// 单网卡明细（阶段 4：/proc/net/dev；lo 不计）
    struct NetInterface: Equatable, Sendable, Identifiable {
        let name: String
        var rxBytes: UInt64
        var txBytes: UInt64
        var rxErrors: UInt64
        var txErrors: UInt64
        var rxDropped: UInt64
        var txDropped: UInt64
        /// 速率（字节/秒；首轮预热无值）
        var rxRate: Double?
        var txRate: Double?
        var id: String { name }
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
        /// 每核心使用率（与 cpu0…cpuN 顺序一致；首轮无差分 → 空）
        var cpuCores: [Double] = []
        /// CPU 分段（阶段 4：user/system/iowait/idle；首轮无差分 → nil）
        var cpuBreakdown: CpuBreakdown?
        /// 主机静态信息（v0.28.1）
        var host = HostInfo()
        /// 网络累计字节（不含 lo）
        var netRxBytes: UInt64?
        var netTxBytes: UInt64?
        /// 网络速率（字节/秒；首轮预热无值）
        var netRxRate: Double?
        var netTxRate: Double?
        /// 网卡明细（阶段 4：/proc/net/dev，含 errs/drop；不含 lo）
        var interfaces: [NetInterface] = []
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
        /// 探测命令的往返耗时（毫秒，TF-OPS-01 Phase 5：SSH 命令 RTT，不是 ICMP）
        var commandRTTMilliseconds: Double?
        /// 运行中进程总数（v0.28.1）
        var processCount: Int?

        static func == (lhs: Metrics, rhs: Metrics) -> Bool {
            lhs.load1 == rhs.load1 && lhs.memTotalBytes == rhs.memTotalBytes
                && lhs.diskUsedPercent == rhs.diskUsedPercent && lhs.disks == rhs.disks
                && lhs.topByCPU.count == rhs.topByCPU.count && lhs.topByMem.count == rhs.topByMem.count
                && lhs.cpuPercent == rhs.cpuPercent && lhs.cpuCount == rhs.cpuCount
                && lhs.cpuBreakdown == rhs.cpuBreakdown
                && lhs.swapTotalBytes == rhs.swapTotalBytes
                && lhs.netRxBytes == rhs.netRxBytes && lhs.netRxRate == rhs.netRxRate
                && lhs.interfaces == rhs.interfaces
                && lhs.host == rhs.host
                && lhs.processCount == rhs.processCount
                && lhs.commandRTTMilliseconds == rhs.commandRTTMilliseconds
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
    /// SSH 命令 RTT 历史（毫秒，最近 60 点；TF-OPS-01 Phase 5）
    @Published private(set) var rttHistory: [Double] = []

    nonisolated let id = UUID()
    nonisolated let config: SessionConfig
    nonisolated let credentials: TerminalSession.Credentials
    nonisolated let hostKeyDecider: @Sendable (HostKeyChallenge) async -> Bool
    /// 跳板连接计划（v0.7.0；默认直连）
    nonisolated let jumpPlan: SSHJumpPlan
    /// TF-OPS-01 Phase 3：目标会话的代理路由
    nonisolated let proxyRoute: SSHProxyRoute

    /// 主机规格捕获回调（v0.28.2：cpuCount/memTotal 齐备且变化时触发一次，
    /// UI 层回写会话库——中央服务器表格未连接时展示缓存规格的数据源；
    /// v0.28.5：追加 osName——表格名称列 OS 图标数据源）
    /// v0.31.1：扩展 init 系统与登录 Shell 实测值（命令中心识别来源；nil = 未探测到）
    var onHostSpecCaptured: (@MainActor (Int, UInt64, String?, String?, String?) -> Void)?

    /// 采集间隔（秒；运行期可调——循环每轮读取，变更下一轮生效）
    nonisolated(unsafe) var interval: TimeInterval = 5
    /// 单轮采集超时（秒）：exec 通道在受限 shell / 网络黑洞下可能永不返回，
    /// 必须有超时，否则 UI 永远停在“等待采集”（Citadel 的 executeCommand 只对开通道有 15s 超时，
    /// 对命令执行/输出无任何超时）
    var sampleTimeout: TimeInterval = 10
    /// 连续失败阈值：达到后转 failed（可见的重试卡片），不再无声等待
    nonisolated static let maxConsecutiveFailures = 3
    /// 连接超时（秒）；超时后转 failed，UI 不再无限等待
    nonisolated let connectTimeout: TimeInterval

    nonisolated static let log = Logger(subsystem: "com.termflow.mac", category: "monitor")

    private var samplingTask: Task<Void, Never>?
    /// 连接看门狗：12 秒仍未 connected 就转为失败，避免界面永远停在“连接中”
    private var connectTimeoutTask: Task<Void, Never>?
    /// NIO 线程安全实例：nonisolated(unsafe)（与 TerminalSession 同论证：仅在采集任务域内访问，关闭由 stop 统一路径处理）
    nonisolated(unsafe) private var sshClient: SSHClient?
    /// 跳板链（关闭联动；空 = 直连）
    nonisolated(unsafe) private var bastions: [SSHClient] = []
    /// 本地代理桥（关闭联动）
    nonisolated(unsafe) private var proxyBridges: [LocalProxyBridge] = []
    private var userStopped = false

    /// 差分基线（采集任务串行访问；网络域 nonisolated(unsafe)，与 sshClient 同模式）
    private nonisolated(unsafe) var lastCpu: (total: UInt64, idle: UInt64)?
    /// 上一次 /proc/stat 全字段（阶段 4：CPU 分段差分）
    private nonisolated(unsafe) var lastCpuTimes: CpuTimes?
    /// 上一轮逐核 CpuTimes（cpu0…cpuN 顺序）
    private nonisolated(unsafe) var lastCoreTimes: [CpuTimes] = []
    private nonisolated(unsafe) var lastNet: (rx: UInt64, tx: UInt64)?
    /// 每网卡上一次累计（阶段 4：接口速率差分）
    private nonisolated(unsafe) var lastNetInterfaces: [String: (rx: UInt64, tx: UInt64)]?
    /// 磁盘 I-O 差分基线（v0.28.1）
    private nonisolated(unsafe) var lastDiskIO: (read: UInt64, write: UInt64)?
    /// 磁盘 I-O 独立采样时刻——不能复用 lastSampleInstant：网络段在本轮会先把
    /// lastSampleInstant 推进到「本轮 now」，磁盘段再用就会得到 dt≈0，
    /// 差分始终 < 1 s → 速率永远为 nil（界面一直显示「待第二轮采集」）。
    private nonisolated(unsafe) var lastDiskIOInstant: ContinuousClock.Instant?
    private nonisolated(unsafe) var lastSampleInstant: ContinuousClock.Instant?
    /// 慢档 / 容量档上次采集时刻（阶段 4：分档采集）
    private nonisolated(unsafe) var lastSlowSample: ContinuousClock.Instant?
    private nonisolated(unsafe) var lastCapacitySample: ContinuousClock.Instant?
    /// 上一轮完整指标（阶段 4：慢档/容量档本轮跳过时沿用缓存值，不伪造也不清零）
    private nonisolated(unsafe) var cachedMetrics = Metrics()
    /// 连续采集失败计数（采集任务串行访问；连接重建时清零）
    private nonisolated(unsafe) var consecutiveFailures = 0
    /// 最近上报过的规格（去重；采集任务串行访问；v0.28.5 含 osName）
    private nonisolated(unsafe) var lastReportedSpec: (Int, UInt64, String?, String?, String?)?

    /// 采集分档周期（阶段 4；任务书 §3.2 默认建议）
    nonisolated static let slowTierSeconds: TimeInterval = 5
    nonisolated static let capacityTierSeconds: TimeInterval = 30

    /// 历史时间戳（与公开数组一一对应；仅 MainActor 访问）
    private var loadHistoryStamps: [Date] = []
    private var cpuHistoryStamps: [Date] = []
    private var netHistoryStamps: [Date] = []
    private var diskIOHistoryStamps: [Date] = []
    private var rttHistoryStamps: [Date] = []

    init(config: SessionConfig, credentials: TerminalSession.Credentials,
         hostKeyDecider: @Sendable @escaping (HostKeyChallenge) async -> Bool,
         jumpPlan: SSHJumpPlan = .direct,
         proxyRoute: SSHProxyRoute = .direct,
         connectTimeout: TimeInterval = 12) {
        self.config = config
        self.credentials = credentials
        self.hostKeyDecider = hostKeyDecider
        self.jumpPlan = jumpPlan
        self.proxyRoute = proxyRoute
        self.connectTimeout = connectTimeout
    }

    var isEnded: Bool {
        switch phase {
        case .closed, .failed: return true
        default: return false
        }
    }

    // MARK: - 分档新鲜度（只读）

    /// 只读返回快档 / 慢档 / 容量档的采集时间、年龄与有效性。
    /// 不触发采集、不修改采集周期，也不依赖 `lastUpdated` 的统一时间。
    func sessionFreshness() -> MonitorSessionFreshness {
        let fastStaleAfter = MonitorFreshnessPolicy.fastStaleAfter(monitorInterval: interval)
        let fastHasData = metrics.cpuPercent != nil
            || metrics.netRxBytes != nil
            || metrics.diskReadRate != nil
            || metrics.diskWriteRate != nil
        let slowHasData = metrics.load1 != nil
            || metrics.memTotalBytes != nil
            || metrics.processCount != nil
            || metrics.uptimeSeconds != nil
        let capacityHasData = metrics.cpuCount != nil
            || !metrics.disks.isEmpty
            || metrics.host.osName != nil
            || metrics.host.hostname != nil

        return MonitorSessionFreshness(
            fast: makeTierFreshness(tier: .fast, instant: lastSampleInstant,
                                    staleAfter: fastStaleAfter, hasData: fastHasData),
            slow: makeTierFreshness(tier: .slow, instant: lastSlowSample,
                                    staleAfter: MonitorFreshnessPolicy.slowStaleAfter,
                                    hasData: slowHasData),
            capacity: makeTierFreshness(tier: .capacity, instant: lastCapacitySample,
                                        staleAfter: MonitorFreshnessPolicy.capacityStaleAfter,
                                        hasData: capacityHasData)
        )
    }

    private func makeTierFreshness(tier: MonitorTier,
                                   instant: ContinuousClock.Instant?,
                                   staleAfter: TimeInterval,
                                   hasData: Bool) -> MonitorTierFreshness {
        guard let instant else {
            return MonitorTierFreshness(
                tier: tier,
                sampledAt: nil,
                age: nil,
                staleAfter: staleAfter,
                isValid: false,
                isExpired: true,
                invalidReason: "尚未采集"
            )
        }
        let age = max(0, instant.duration(to: .now).timeIntervalSeconds)
        let sampledAt = Date().addingTimeInterval(-age)
        if !hasData {
            return MonitorTierFreshness(
                tier: tier,
                sampledAt: sampledAt,
                age: age,
                staleAfter: staleAfter,
                isValid: false,
                isExpired: true,
                invalidReason: "该档位暂无可用指标"
            )
        }
        return MonitorTierFreshness(
            tier: tier,
            sampledAt: sampledAt,
            age: age,
            staleAfter: staleAfter,
            isValid: true,
            isExpired: age > staleAfter,
            invalidReason: nil
        )
    }

#if DEBUG
    /// 单元测试注入：仅调整三档采样时刻，不启动采集、不建立 SSH。
    func debugSetTierAges(fast: TimeInterval?, slow: TimeInterval?, capacity: TimeInterval?) {
        let now = ContinuousClock.now
        func instant(for age: TimeInterval?) -> ContinuousClock.Instant? {
            guard let age else { return nil }
            return now.advanced(by: .nanoseconds(-Int64(age * 1_000_000_000)))
        }
        lastSampleInstant = instant(for: fast)
        lastSlowSample = instant(for: slow)
        lastCapacitySample = instant(for: capacity)
    }
#endif

    // MARK: - 生命周期

    func start() {
        guard samplingTask == nil, !userStopped else { return }
        phase = .connecting
        let sampleTimeout = self.sampleTimeout
        samplingTask = Task {
            await self.runLoop(sampleTimeout: sampleTimeout)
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
    private nonisolated func runLoop(sampleTimeout: TimeInterval) async {
        do {
            try await performConnect()
            await setPhase(.connected)
            Self.log.notice("监控连接成功 → \(self.config.host, privacy: .public)")
            var didWarmUp = false
            loop: while true {
                if Task.isCancelled { break }
                if await isUserStopped() { break }
                var delay = max(interval, 0.1)
                do {
                    let sample = try await sampleOnce(timeout: sampleTimeout)
                    consecutiveFailures = 0
                    await apply(sample)
                    // 首轮没有差分基线（CPU/网络/磁盘 I/O 依赖两次采样）：
                    // 成功后 0.8s 立即补采一轮，让数据尽快出现，而不是干等一个采集间隔
                    if !didWarmUp {
                        didWarmUp = true
                        delay = 0.8
                    }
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
                // 每轮重新读取：用户改采集间隔后下一轮立即生效（无需重连）
                try? await Task.sleep(for: .seconds(delay))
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
        let bridges = proxyBridges
        proxyBridges = []
        for bridge in bridges {
            bridge.stop()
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
        let now = Date()
        cpuHistoryStamps = Array(repeating: now, count: cpu.count)
        netHistoryStamps = Array(repeating: now, count: net.count)
        diskIOHistoryStamps = Array(repeating: now, count: diskIO.count)
    }
    #endif

    private func apply(_ sample: Metrics) {
        metrics = sample
        let now = Date()
        lastUpdated = now
        let window = TerminalSettings.configuredHistoryWindow()
        if let load1 = sample.load1 {
            Self.appendWindowed(load1, values: &loadHistory, stamps: &loadHistoryStamps,
                                now: now, window: window)
        }
        if let cpu = sample.cpuPercent {
            Self.appendWindowed(cpu, values: &cpuHistory, stamps: &cpuHistoryStamps,
                                now: now, window: window)
        }
        if let rx = sample.netRxRate, let tx = sample.netTxRate {
            Self.appendWindowed((rx: rx, tx: tx), values: &netHistory,
                                stamps: &netHistoryStamps, now: now, window: window)
        }
        if let rtt = sample.commandRTTMilliseconds {
            Self.appendWindowed(rtt, values: &rttHistory, stamps: &rttHistoryStamps,
                                now: now, window: window)
        }
        // v0.28.2：规格首次齐全（或变化）时上报——CPU 核数 + 内存总量；
        // v0.28.5：osName 同批上报（PRETTY_NAME 常见迟于首轮，到达即补报）；
        // v0.31.1：init 系统与登录 Shell 实测值同批上报（命令中心识别来源）
        if let cores = sample.cpuCount, let mem = sample.memTotalBytes,
           lastReportedSpec?.0 != cores || lastReportedSpec?.1 != mem || lastReportedSpec?.2 != sample.host.osName
           || lastReportedSpec?.3 != sample.host.initSystem || lastReportedSpec?.4 != sample.host.loginShell {
            lastReportedSpec = (cores, mem, sample.host.osName, sample.host.initSystem, sample.host.loginShell)
            onHostSpecCaptured?(cores, mem, sample.host.osName, sample.host.initSystem, sample.host.loginShell)
        }
        if let read = sample.diskReadRate, let write = sample.diskWriteRate {
            Self.appendWindowed((read: read, write: write), values: &diskIOHistory,
                                stamps: &diskIOHistoryStamps, now: now, window: window)
        }
    }

    /// 追加一条历史并按时间窗口裁剪（阶段 4：60 s 窗口；时间戳由 date 决定）
    nonisolated static func appendWindowed<T>(_ value: T, values: inout [T],
                                              stamps: inout [Date], now: Date,
                                              window: TimeInterval = 60) {
        values.append(value)
        stamps.append(now)
        trimHistory(values: &values, stamps: &stamps, now: now, window: window)
    }

    /// 按时间戳裁剪历史：只保留 [now - window, now]；时间戳数量不一致时按当前时刻重建
    nonisolated static func trimHistory<T>(values: inout [T], stamps: inout [Date],
                                           now: Date, window: TimeInterval = 60) {
        if stamps.count != values.count {
            stamps = Array(repeating: now, count: values.count)
        }
        let cutoff = now.addingTimeInterval(-window)
        let keepFrom = stamps.firstIndex { $0 >= cutoff } ?? stamps.count
        if keepFrom > 0 {
            values.removeFirst(keepFrom)
            stamps.removeFirst(keepFrom)
        }
        // 兜底上限：高频采集 + 时钟回拨时也不让数组无限增长
        let cap = 300
        if values.count > cap {
            values.removeFirst(values.count - cap)
            stamps.removeFirst(stamps.count - cap)
        }
    }

    // MARK: - nonisolated 采集域

    /// 连接并保存到 nonisolated(unsafe) 属性（不跨隔离域返回 SSHClient）
    /// 同时清空差分基线与失败计数：断开期间上次的计数无意义，避免重启后速率虚高
    private nonisolated func performConnect() async throws {
        let targetHop = SSHHop(config: config, credentials: credentials,
                               hostKeyDecider: hostKeyDecider, proxy: proxyRoute)
        let conn = try await SSHConnectionFactory.connect(target: targetHop, plan: jumpPlan)
        sshClient = conn.client
        bastions = conn.bastions
        proxyBridges = conn.bridges
        lastCpu = nil
        lastCpuTimes = nil
        lastCoreTimes = []
        lastNet = nil
        lastNetInterfaces = nil
        lastDiskIO = nil
        lastDiskIOInstant = nil
        lastSampleInstant = nil
        lastSlowSample = nil
        lastCapacitySample = nil
        cachedMetrics = Metrics()
        consecutiveFailures = 0
    }

    /// 单轮采集失败（timeout / exec 报错 / 无有效输出）
    private struct SampleFailure: Error, CustomStringConvertible {
        let description: String
    }

    /// 单轮采集：一条合并探测命令（每轮仅 1 个 exec 通道）。
    /// 输出以 ___XT_n___ 标记分段；任一段解析失败不影响其他段（不伪造，保持 nil）。
    /// 阶段 4 分档：快档每轮（CPU/网络/磁盘 I/O）、慢档 ≥5 s（内存/进程/负载）、
    /// 容量档 ≥30 s（磁盘容量/核数/主机信息/CPU 型号）——跳过的档位不写入分段，
    /// 直接从上一轮缓存沿用（仍是真实旧值，不清零也不伪造）。
    /// v0.18.3：任何卡死/报错都以 SampleFailure 抛出由循环计数——不再静默吞掉
    private nonisolated func sampleOnce(timeout: TimeInterval) async throws -> Metrics {
        guard let client = sshClient else {
            throw SampleFailure(description: "SSH 连接不可用")
        }
        let tierNow = ContinuousClock.now
        let slowDue = lastSlowSample.map {
            $0.duration(to: tierNow) >= .seconds(Self.slowTierSeconds)
        } ?? true
        let capacityDue = lastCapacitySample.map {
            $0.duration(to: tierNow) >= .seconds(Self.capacityTierSeconds)
        } ?? true
        let script = Self.makeProbeScript(includeSlow: slowDue, includeCapacity: capacityDue)
        let output: ByteBuffer
        let probeStartedAt = Date()
        do {
            // SSHClient 非 Sendable：与本文件 sshClient 属性同模式（nonisolated(unsafe) 传递）
            nonisolated(unsafe) let captured = client
            output = try await withTimeout(seconds: timeout) {
                try await captured.executeCommand(script)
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
        if slowDue { lastSlowSample = tierNow }
        if capacityDue { lastCapacitySample = tierNow }
        // 从上一轮结果起步：本轮跳过的慢档/容量档字段自然保留旧值
        var m = cachedMetrics
        // TF-OPS-01 Phase 5：一次完整探测命令的往返耗时（含服务端执行开销）
        m.commandRTTMilliseconds = Date().timeIntervalSince(probeStartedAt) * 1000

        // 0：快档 /proc/stat 全字段 → CPU 差分占用率 + 分段
        if let text = sections[0], let times = Self.parseCpuStat(text) {
            m.cpuPercent = lastCpu.flatMap {
                Self.cpuDeltaPercent(prev: $0, cur: (times.total, times.idle))
            }
            m.cpuBreakdown = lastCpuTimes.flatMap { Self.cpuBreakdownDelta(prev: $0, cur: times) }
            // 每核心：逐核与上一轮差分（核数变化时按序号对齐，缺项跳过）
            let cores = Self.parseCoreStats(text)
            if cores.count == lastCoreTimes.count {
                m.cpuCores = zip(lastCoreTimes, cores).compactMap {
                    Self.cpuDeltaPercent(prev: ($0.total, $0.idle), cur: ($1.total, $1.idle))
                }
            } else {
                m.cpuCores = []
            }
            if !cores.isEmpty { m.cpuCount = cores.count }
            lastCoreTimes = cores
            lastCpu = (times.total, times.idle)
            lastCpuTimes = times
        } else {
            m.cpuPercent = nil
            m.cpuBreakdown = nil
            m.cpuCores = []
            lastCpu = nil
            lastCpuTimes = nil
            lastCoreTimes = []
        }

        // 1：慢档 uptime 负载
        if let text = sections[1] {
            let (l1, l5, l15) = Self.parseLoad(text)
            m.load1 = l1; m.load5 = l5; m.load15 = l15
        }

        // 2：慢档 /proc/uptime
        if let text = sections[2] {
            m.uptimeSeconds = Self.parseProcUptime(text)
        }

        // 3：慢档 /proc/meminfo（内存 + 缓存 + Swap）
        if let text = sections[3] {
            let (used, total) = Self.parseMeminfo(text)
            m.memUsedBytes = used; m.memTotalBytes = total
            m.memCachedBytes = Self.parseMemCached(text)
            let (sUsed, sTotal) = Self.parseSwap(text)
            m.swapUsedBytes = sUsed; m.swapTotalBytes = sTotal
        }

        // 4：容量档 df -kP 全量 → 多挂载点磁盘（根目录优先）
        if let text = sections[4] {
            if text.isEmpty {
                m.disks = []
                m.diskUsedPercent = nil
            } else {
                m.disks = Self.parseDisks(text)
                m.diskUsedPercent = m.disks.first(where: { $0.mount == "/" })?.percent
            }
        }

        // 5：快档 /proc/net/dev → 总速率 + 接口明细（首轮仅记基线，无值不伪造）
        if let text = sections[5], let (rx, tx) = Self.parseNetDev(text) {
            m.netRxBytes = rx
            m.netTxBytes = tx
            var interfaces = Self.parseNetDevInterfaces(text)
            let now = ContinuousClock.now
            if let last = lastNet, let lastAt = lastSampleInstant {
                let c = lastAt.duration(to: now).components
                let dt = Double(c.seconds) + Double(c.attoseconds) * 1e-18
                if dt >= 1, rx >= last.rx, tx >= last.tx {
                    m.netRxRate = Double(rx - last.rx) / dt
                    m.netTxRate = Double(tx - last.tx) / dt
                } else {
                    m.netRxRate = nil
                    m.netTxRate = nil
                }
                if dt >= 1, let prev = lastNetInterfaces {
                    for i in interfaces.indices {
                        if let p = prev[interfaces[i].name],
                           interfaces[i].rxBytes >= p.rx, interfaces[i].txBytes >= p.tx {
                            interfaces[i].rxRate = Double(interfaces[i].rxBytes - p.rx) / dt
                            interfaces[i].txRate = Double(interfaces[i].txBytes - p.tx) / dt
                        }
                    }
                }
            } else {
                m.netRxRate = nil
                m.netTxRate = nil
            }
            m.interfaces = interfaces
            lastNet = (rx, tx)
            lastNetInterfaces = Dictionary(uniqueKeysWithValues: interfaces.map {
                ($0.name, (rx: $0.rxBytes, tx: $0.txBytes))
            })
            lastSampleInstant = now
        } else {
            m.netRxBytes = nil
            m.netTxBytes = nil
            m.netRxRate = nil
            m.netTxRate = nil
            m.interfaces = []
            lastNet = nil
            lastNetInterfaces = nil
            lastSampleInstant = nil
        }

        // 6：容量档 CPU 核心数（取最后一个可解析整数：兼容 grep 多行/回退 nproc 拼接）
        if let text = sections[6] {
            let candidates = text.split(separator: "\n").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
            m.cpuCount = candidates.last
        }

        // 7：慢档 CPU 占用榜（远程 --sort=-pcpu 已排序；受限环境 fallback 全量由本地再排）
        if let text = sections[7] {
            m.topByCPU = text.isEmpty ? [] : Self.parseTopProcesses(text, limit: 8)
        }

        // 8：慢档内存占用榜（远程 --sort=-pmem；fallback 全量由本地按内存再排）
        if let text = sections[8] {
            m.topByMem = text.isEmpty ? [] : Self.parseTopProcesses(text, limit: 8, sortByMem: true)
        }

        // 9：容量档主机静态信息（os-release / 内核 / 主机名 / 架构 / 启动时间）
        if let text = sections[9] {
            var host = Self.parseHostInfo(text)
            // CPU 型号在 12 段；9 段覆盖时不丢缓存值
            if host.modelName == nil { host.modelName = m.host.modelName }
            m.host = host
        }

        // 10：快档 /proc/diskstats → 磁盘 I/O 差分速率（首轮仅记基线）
        if let text = sections[10], let (read, write) = Self.parseDiskStats(text) {
            let now = ContinuousClock.now
            if let last = lastDiskIO, let lastAt = lastDiskIOInstant {
                let c = lastAt.duration(to: now).components
                let dt = Double(c.seconds) + Double(c.attoseconds) * 1e-18
                if dt >= 1, read >= last.read, write >= last.write {
                    m.diskReadRate = Double(read - last.read) / dt
                    m.diskWriteRate = Double(write - last.write) / dt
                } else {
                    m.diskReadRate = nil
                    m.diskWriteRate = nil
                }
            } else {
                m.diskReadRate = nil
                m.diskWriteRate = nil
            }
            lastDiskIO = (read, write)
            lastDiskIOInstant = now
        } else {
            m.diskReadRate = nil
            m.diskWriteRate = nil
            lastDiskIO = nil
            lastDiskIOInstant = nil
        }

        // 11：慢档全量进程列表 + 总数（首行 XT_TOTAL_n，其后 ps 表）
        if let text = sections[11] {
            if text.isEmpty {
                m.processCount = nil
                m.processes = []
            } else {
                let (count, list) = Self.parseProcessList(text)
                m.processCount = count
                m.processes = list
            }
        }

        // 12：容量档 CPU 型号（/proc/cpuinfo model name；ARM 回退 Hardware）
        if let text = sections[12] {
            m.host.modelName = Self.parseCpuModel(text)
        }

        cachedMetrics = m
        Self.log.notice("单轮采集完成 load1=\(m.load1.map { String($0) } ?? "nil") cpu=\(m.cpuPercent.map { String(format: "%.1f", $0) } ?? "nil") disks=\(m.disks.count) ifaces=\(m.interfaces.count) cpuTop=\(m.topByCPU.count) memTop=\(m.topByMem.count)")
        return m
    }

    /// 带超时执行：用于采样阶段（Citadel executeCommand 对命令执行无超时，
    /// 受限 shell / 网络黑洞下永不返回，必须自行加闸）。
    /// v0.18.3 实现：op 与定时器均为【非结构化任务】，经 RaceGate continuation
    /// 竞速，谁先完成谁唤醒 withTimeout 返回——不依赖任何对挂死任务的等待。
    /// TF-CODE-QUALITY Phase 5 重构：
    /// 1. 结果通路并入 opTask 自身（op 完成时直接 offer）——原来独立 watcher 任务
    ///    `await opTask.value` 在 op 挂死时同样永久滞留，现在滞留任务数 2 → 1；
    /// 2. 保存 timeoutTask 句柄：op 提前完成立即取消定时器（不再睡满 5s/30s），
    ///    调用方被外部取消时同时取消 opTask 与定时器——无滞留定时器；
    /// 3. RaceGate 单结果语义不变：被取消的定时器醒来后不再 offer；
    /// 4. 不破坏 Citadel 超时隔离：仍不用任务组（挂死的 executeCommand 不响应取消，
    ///    任务组退出会永久等待）；超时胜出后 opTask cancel 仍为 best-effort，
    ///    真正卡死的执行随监控连接关闭自然回收。
    /// internal（Phase 5）：供超时生命周期测试直接驱动。
    nonisolated func withTimeout<T: Sendable>(
        seconds: TimeInterval, _ op: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let gate = RaceGate<T>()
        let opTask = Task<T, Error> {
            do {
                let value = try await op()
                _ = gate.offer(.success(value))
                return value
            } catch {
                _ = gate.offer(.failure(error))
                throw error
            }
        }
        let timeout = SampleFailure(description: "采集超时（\(Int(seconds.rounded(.up))) 秒）：命令未返回，可能受限 shell 或网络异常")
        let timeoutTask = Task<Void, Never> {
            do { try await Task.sleep(for: .seconds(seconds)) }
            catch { return } // 定时器被取消（op 提前完成/调用方退出）——不 offer
            if gate.offer(.failure(timeout)) {
                opTask.cancel()
            }
        }
        do {
            let value = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { gate.attach($0) }
            } onCancel: {
                _ = gate.offer(.failure(CancellationError()))
            }
            // op 提前完成：立即撤掉定时器（Phase 5 前定时器会睡满设定时长滞留）
            timeoutTask.cancel()
            return value
        } catch {
            // 调用方取消/超时/错误：同时撤定时器并 best-effort 取消原操作
            timeoutTask.cancel()
            opTask.cancel()
            throw error
        }
    }

    /// 合并探测脚本（v0.18.3，v0.19.0 扩展，阶段 4 分档）：
    /// 1. 整体包在 `sh -c '...'`：探测脚本与用户登录 shell 无关（fish/csh 等非 POSIX
    ///    登录 shell 会让裸脚本的 if/fi、$() 直接语法错误→永久拿不到数据）；
    /// 2. 尾部 `|| true`：无论内部如何失败，退出码恒为 0——Citadel 的 executeCommand
    ///    对非零退出码抛 CommandFailed，裸脚本任何一段非零退出都会丢弃整轮数据；
    ///    真实失败改由“分段标记为空”判定。
    /// 各段：0=/proc/stat 聚合行（快档）；1=uptime；2=/proc/uptime；3=meminfo；
    /// 4=全量 df -kP；5=/proc/net/dev（快档）；6=CPU 核心数；
    /// 7=CPU 进程榜；8=内存进程榜；9=主机静态信息；
    /// 10=/proc/diskstats（快档）；11=全量进程列表 + 总数；12=CPU 型号。
    /// 分档：慢档（1/2/3/7/8/11）≥5 s，容量档（4/6/9/12）≥30 s；
    /// 跳过的档位不输出标记，采集端沿用上一轮缓存值。
    nonisolated static let probeScript = makeProbeScript(includeSlow: true, includeCapacity: true)

    /// 按档位生成探测脚本（每轮仍只执行 1 条命令；跳过的段不产生任何命令）
    nonisolated static func makeProbeScript(includeSlow: Bool, includeCapacity: Bool) -> String {
        var lines: [String] = []
        func add(_ index: Int, _ body: [String]) {
            lines.append("echo ___XT_\(index)___")
            lines.append(contentsOf: body)
        }
        add(0, ["grep ^cpu /proc/stat 2>/dev/null"])
        if includeSlow {
            add(1, ["uptime 2>/dev/null"])
            add(2, ["cat /proc/uptime 2>/dev/null"])
            add(3, ["grep -E \"MemTotal|MemAvailable|SwapTotal|SwapFree|Cached:|Buffers:|SReclaimable\" /proc/meminfo 2>/dev/null"])
        }
        if includeCapacity {
            add(4, ["df -kPT 2>/dev/null || df -kP 2>/dev/null || df -k 2>/dev/null"])
        }
        add(5, ["cat /proc/net/dev 2>/dev/null"])
        if includeCapacity {
            add(6, ["grep -c ^processor /proc/cpuinfo 2>/dev/null || true",
                    "nproc 2>/dev/null || true"])
        }
        if includeSlow {
            add(7, ["out=$(ps -Ao pid,pcpu,pmem,comm --sort=-pcpu 2>/dev/null | head -10); if [ -n \"$out\" ]; then echo \"$out\"; else ps -Ao pid,pcpu,pmem,comm 2>/dev/null | head -100; fi"])
            add(8, ["out=$(ps -Ao pid,pcpu,pmem,comm --sort=-pmem 2>/dev/null | head -10); if [ -n \"$out\" ]; then echo \"$out\"; else ps -Ao pid,pcpu,pmem,comm 2>/dev/null | head -100; fi"])
        }
        if includeCapacity {
            add(9, [
                "echo \"XT_OS_$(grep PRETTY_NAME /etc/os-release 2>/dev/null)\"",
                "echo \"XT_KERNEL_$(uname -r 2>/dev/null)\"",
                "echo \"XT_HOST_$(hostname 2>/dev/null)\"",
                "echo \"XT_ARCH_$(uname -m 2>/dev/null)\"",
                "echo \"XT_BOOT_$(uptime -s 2>/dev/null)\"",
                // v0.31.1 命令中心：init 系统与 Shell 实测（PID 1 进程名 / $SHELL）；
                // 失败静默为空标记，不凭发行版名称推断 systemd 或 Shell
                "echo \"XT_INIT_$(cat /proc/1/comm 2>/dev/null)\"",
                "echo \"XT_SHELL_$(basename $SHELL 2>/dev/null)\"",
            ])
        }
        add(10, ["cat /proc/diskstats 2>/dev/null"])
        if includeSlow {
            add(11, [
                "echo \"XT_TOTAL_$(ps -A --no-headers 2>/dev/null | wc -l)\"",
                "ps -Ao pid,pcpu,pmem,comm --sort=-pcpu 2>/dev/null | head -51",
            ])
        }
        if includeCapacity {
            add(12, ["grep -m1 -E \"model name|Hardware\" /proc/cpuinfo 2>/dev/null"])
        }
        lines.append("true")
        return "sh -c '" + lines.joined(separator: "\n") + "' || true"
    }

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
    /// 阶段 4：保留全部字段（缺字段按 0；字段不足 5 个视为无效）
    nonisolated static func parseCpuStat(_ text: String) -> CpuTimes? {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard let first = lines.first, first.hasPrefix("cpu") else { return nil }
        let fields = first.split(separator: " ", omittingEmptySubsequences: true)
            .compactMap { UInt64($0) }
        guard fields.count >= 5 else { return nil }
        func value(_ index: Int) -> UInt64 { index < fields.count ? fields[index] : 0 }
        let times = CpuTimes(user: value(0), nice: value(1), system: value(2), idleRaw: value(3),
                             iowait: value(4), irq: value(5), softirq: value(6), steal: value(7))
        guard times.total > 0 else { return nil }
        return times
    }

    /// 逐核 cpu0…cpuN（不含汇总行 cpu）
    nonisolated static func parseCoreStats(_ text: String) -> [CpuTimes] {
        text.split(separator: "\n").compactMap { line in
            guard line.hasPrefix("cpu"), !line.hasPrefix("cpu ") else { return nil }
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
                .compactMap { UInt64($0) }
            guard fields.count >= 5 else { return nil }
            func value(_ index: Int) -> UInt64 { index < fields.count ? fields[index] : 0 }
            return CpuTimes(user: value(0), nice: value(1), system: value(2), idleRaw: value(3),
                             iowait: value(4), irq: value(5), softirq: value(6), steal: value(7))
        }
    }

    /// 两次采样差分 → CPU 分段占比（user+nice / system+irq+softirq+steal / iowait / idle）
    /// 计数器回绕或任意字段倒退 → nil（不伪造）
    nonisolated static func cpuBreakdownDelta(prev: CpuTimes, cur: CpuTimes) -> CpuBreakdown? {
        guard cur.total > prev.total,
              cur.user >= prev.user, cur.nice >= prev.nice, cur.system >= prev.system,
              cur.idleRaw >= prev.idleRaw, cur.iowait >= prev.iowait,
              cur.irq >= prev.irq, cur.softirq >= prev.softirq, cur.steal >= prev.steal else {
            return nil
        }
        let total = Double(cur.total - prev.total)
        func percent(_ delta: UInt64) -> Double {
            min(max(Double(delta) / total * 100, 0), 100)
        }
        return CpuBreakdown(
            user: percent((cur.user - prev.user) + (cur.nice - prev.nice)),
            system: percent((cur.system - prev.system) + (cur.irq - prev.irq)
                            + (cur.softirq - prev.softirq) + (cur.steal - prev.steal)),
            ioWait: percent(cur.iowait - prev.iowait),
            idle: percent(cur.idleRaw - prev.idleRaw)
        )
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

    /// /proc/net/dev 接口明细（阶段 4）：排除 lo，按接口名排序，含 errs/drop 计数。
    /// 字段序：rx_bytes packets errs drop fifo frame compressed multicast |
    ///         tx_bytes packets errs drop ...（至少 12 个字段才有效）
    nonisolated static func parseNetDevInterfaces(_ text: String) -> [NetInterface] {
        let lines = text.split(separator: "\n").dropFirst(2)
        var result: [NetInterface] = []
        for rawLine in lines {
            let line = String(rawLine)
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name != "lo" else { continue }
            let fields = lineFields(after: colon, of: line)
            guard fields.count >= 12,
                  let rx = UInt64(fields[0]), let rxErrors = UInt64(fields[2]),
                  let rxDropped = UInt64(fields[3]), let tx = UInt64(fields[8]),
                  let txErrors = UInt64(fields[10]), let txDropped = UInt64(fields[11]) else { continue }
            result.append(NetInterface(name: name, rxBytes: rx, txBytes: tx,
                                       rxErrors: rxErrors, txErrors: txErrors,
                                       rxDropped: rxDropped, txDropped: txDropped))
        }
        return result.sorted { $0.name < $1.name }
    }

    /// /proc/cpuinfo 型号（阶段 4）：x86 取 "model name"，ARM 回退 "Hardware"；
    /// 无该行（或值为空）→ nil，不拿架构名冒充型号
    nonisolated static func parseCpuModel(_ text: String) -> String? {
        let keys: Set<String> = ["model name", "hardware", "cpu model"]
        for line in text.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard keys.contains(key) else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !value.isEmpty { return value }
        }
        return nil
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
        let lines = text.split(separator: "\n")
        guard let header = lines.first else { return [] }
        // df -PT（GNU）比 -P 多一列 Type；按表头自适应，兼容两种输出
        let hasType = header.split(separator: " ", omittingEmptySubsequences: true)
            .contains { $0.lowercased() == "type" }
        var result: [DiskUsage] = []
        for line in lines.dropFirst() {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            let minimum = hasType ? 7 : 6
            guard fields.count >= minimum else { continue }
            let offset = hasType ? 1 : 0
            guard let totalKB = UInt64(fields[1 + offset]),
                  let usedKB = UInt64(fields[2 + offset]) else { continue }
            let device = fields[0]
            let fstype = hasType ? fields[1] : ""
            // 伪文件系统过滤（fs 名单 + macOS autofs “map …”）
            if pseudoFilesystems.contains(device) || device.hasPrefix("map ") { continue }
            // 容量列带 %（“50%”）；异常时按 used/total 兜底计算
            let capacity = fields[4 + offset]
            var percent = Double(capacity.dropLast(capacity.hasSuffix("%") ? 1 : 0)) ?? 0
            if percent <= 0, totalKB > 0 { percent = Double(usedKB) * 100 / Double(totalKB) }
            let mount = fields[(5 + offset)...].joined(separator: " ")
            guard !mount.isEmpty else { continue }
            result.append(DiskUsage(mount: mount, device: device,
                                    usedBytes: usedKB * 1024, totalBytes: totalKB * 1024,
                                    percent: percent, fstype: fstype))
        }
        let root = result.filter { $0.mount == "/" }
        let others = result.filter { $0.mount != "/" }.sorted { $0.mount < $1.mount }
        // 上限 12：覆盖 /home、/var、/usr、/opt、/data、/boot 等常见重点挂载点
        return Array((root + others).prefix(12))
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
            } else if line.hasPrefix("XT_INIT_"), let v = parseHostValue(line, after: "XT_INIT_") {
                info.initSystem = v
            } else if line.hasPrefix("XT_SHELL_"), let v = parseHostValue(line, after: "XT_SHELL_") {
                info.loginShell = v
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
