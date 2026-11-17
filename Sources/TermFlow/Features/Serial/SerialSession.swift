import Foundation
import Combine
import Darwin

/// 串口会话（v0.26.0）
/// - 使用 POSIX termios 配置波特率/数据位/停止位/校验/流控
/// - 读循环走 DispatchSourceRead，字节直接喂给 SwiftTerm
@MainActor
final class SerialSession: ObservableObject, Identifiable, RawTerminalSession {

    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
        case closed
    }

    nonisolated let id = UUID()
    let config: SessionConfig

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var title: String
    /// 驱动实际接受的波特率（用于识别「配置 115200 但端口仍在 9600」这类乱码根因）
    @Published private(set) var appliedBaudRate: Int?
    @Published private(set) var connectStage: Int = 0
    @Published private(set) var connectStartedAt: Date?
    @Published private(set) var connectLog: [ConnectionProgressEntry] = []
    /// v0.33.9：已接收字节数——「已连接但画面空白」时用于区分「设备没发数据」与「应用没收数据」
    @Published private(set) var receivedByteCount: Int = 0
    @Published private(set) var lastReceiveAt: Date?
    /// v0.34.0：发送统计与链路阶段（诊断面板/零接收检测使用）
    @Published private(set) var transmittedByteCount: Int = 0
    @Published private(set) var lastTransmitAt: Date?
    @Published private(set) var lastWriteFailure: String?
    @Published private(set) var openedAt: Date?
    @Published private(set) var configuredAt: Date?
    /// 明确的「发送测试」后开始等待回应；收到任意字节即清除
    @Published private(set) var awaitingResponseSince: Date?

    var connectionPhase: RawConnectionPhase {
        switch phase {
        case .idle: return .idle
        case .connecting: return .connecting
        case .connected: return .connected
        case .failed(let message): return .failed(message)
        case .closed: return .closed
        }
    }

    /// B3-C：串口与 Telnet 同构——断开 / 重连时清理提示符检测与 CLI 模式观察值
    var phaseChanges: AnyPublisher<RawConnectionPhase, Never>? {
        $phase.map { phase in
            switch phase {
            case .idle: return RawConnectionPhase.idle
            case .connecting: return .connecting
            case .connected: return .connected
            case .failed(let message): return .failed(message)
            case .closed: return .closed
            }
        }
        .eraseToAnyPublisher()
    }

    private var descriptor: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let ioQueue = DispatchQueue(label: "termflow.serial.io", qos: .userInitiated)
    private var outputSink: (([UInt8]) -> Void)?

    init(config: SessionConfig) {
        self.config = config
        self.title = config.displayName
    }

    /// 驱动确认的实际波特率与配置不一致（乱码最常见根因）
    var baudRateMismatch: Bool {
        guard let appliedBaudRate else { return false }
        return appliedBaudRate != config.protoSettings.baudRate
    }

    var baudRateText: String {
        "\(appliedBaudRate ?? config.protoSettings.baudRate) bps"
    }

    var hasReceivedData: Bool { receivedByteCount > 0 }

    /// 诊断用的链路输入（纯值类型，交给 SerialLinkDiagnostics 解析状态）
    func linkInput(settings: SerialDiagnosticsSettings = .load()) -> SerialLinkInput {
        SerialLinkInput(
            phase: linkPhase,
            openedAt: openedAt,
            configuredAt: configuredAt,
            lastReceiveAt: lastReceiveAt,
            lastTransmitAt: lastTransmitAt,
            receivedBytes: receivedByteCount,
            transmittedBytes: transmittedByteCount,
            awaitingResponseSince: awaitingResponseSince,
            observationSeconds: settings.observationSeconds,
            responseTimeoutSeconds: settings.responseTimeoutSeconds
        )
    }

    func linkState(settings: SerialDiagnosticsSettings = .load()) -> SerialLinkState {
        SerialLinkDiagnostics.resolve(linkInput(settings: settings))
    }

    var linkPhase: SerialLinkInput.SessionPhase {
        switch phase {
        case .idle: return .idle
        case .connecting: return openedAt == nil ? .connecting : .opened
        case .connected: return .connected
        case .failed(let message): return .failed(message)
        case .closed: return .closed
        }
    }

    /// 当前线路参数（波特率取驱动确认值，便于报告反映实际生效值）
    var lineConfiguration: SerialLineConfiguration {
        SerialLineConfiguration(
            baudRate: appliedBaudRate ?? config.protoSettings.baudRate,
            dataBits: config.protoSettings.dataBits,
            stopBits: config.protoSettings.stopBits,
            parity: config.protoSettings.parity,
            flowControl: config.protoSettings.flowControl
        )
    }

    /// 状态栏展示的接收量（0 B / 1.2 KB）
    var receivedByteCountText: String {
        if receivedByteCount < 1024 { return "\(receivedByteCount) B" }
        return String(format: "%.1f KB", Double(receivedByteCount) / 1024)
    }

    var statusText: String {
        switch phase {
        case .idle: return "待连接"
        case .connecting: return "打开串口…"
        case .connected: return "已连接"
        case .failed(let message): return "失败：\(message)"
        case .closed: return "已断开"
        }
    }

    func attachOutputSink(_ sink: @escaping ([UInt8]) -> Void) {
        outputSink = sink
    }

    func detachOutputSink() {
        outputSink = nil
    }

    func start() {
        guard descriptor < 0 else { return }
        switch phase {
        case .idle, .failed:
            break
        default:
            return
        }
        phase = .connecting
        appliedBaudRate = nil
        receivedByteCount = 0
        lastReceiveAt = nil
        transmittedByteCount = 0
        lastTransmitAt = nil
        lastWriteFailure = nil
        openedAt = nil
        configuredAt = nil
        awaitingResponseSince = nil
        connectStage = 1
        connectStartedAt = Date()
        connectLog = []

        let path = config.protoSettings.serialPath
        let settings = config.protoSettings
        connectLog.append(ConnectionProgressEntry("打开设备 \(path)"))
        let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            let message = String(cString: strerror(errno))
            connectLog.append(ConnectionProgressEntry("打开失败：\(message)", level: .failure))
            phase = .failed(message)
            return
        }
        // 节点已打开（尚未应用参数）：链路状态里对应「已打开」
        openedAt = Date()

        let parityText = ["none": "无校验", "even": "偶校验", "odd": "奇校验"][settings.parity] ?? settings.parity
        let flowText = ["none": "无流控", "hardware": "RTS/CTS", "software": "XON/XOFF"][settings.flowControl] ?? settings.flowControl
        connectStage = 2
        connectLog.append(ConnectionProgressEntry(
            "应用 \(settings.baudRate) bps · \(settings.dataBits) 数据位 · \(parityText) · \(flowText)",
            level: .success))

        if let error = configure(fd: fd) {
            close(fd)
            connectLog.append(ConnectionProgressEntry("参数设置失败：\(error)", level: .failure))
            phase = .failed("串口参数设置失败：\(error)")
            return
        }

        descriptor = fd
        configuredAt = Date()
        connectStage = 3
        connectLog.append(ConnectionProgressEntry("串口已就绪（驱动确认 \(baudRateText)）", level: .success))
        phase = .connected

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        // 稳定性修复（v0.32.0 验收补充；该缺陷自 v0.26.0 起存在）：
        // 事件闭包必须显式 nonisolated（@Sendable）——
        // DispatchSource 在 ioQueue 回调；若闭包继承 @MainActor 隔离，运行时会
        // 在 termflow.serial.io 上执行 dispatch_assert_queue(MainActor) → SIGTRAP。
        // 读在 io 队列完成，结果经 Task 显式回到 MainActor 更新状态/投递字节。
        let readHandler: @Sendable () -> Void = { [weak self] in
            let outcome = SerialSession.readChunk(fd: fd)
            Task { @MainActor [weak self] in
                self?.applyReadOutcome(outcome, fd: fd)
            }
        }
        source.setEventHandler(handler: readHandler)
        let cancelHandler: @Sendable () -> Void = { close(fd) }
        source.setCancelHandler(handler: cancelHandler)
        readSource = source
        source.resume()
    }

    func send(_ bytes: [UInt8]) {
        guard descriptor >= 0, !bytes.isEmpty else { return }
        let fd = descriptor
        ioQueue.async { [fd] in
            let written = SerialSession.writeAll(fd: fd, bytes: bytes)
            Task { @MainActor [weak self] in
                self?.applyWriteResult(written: written, expected: bytes.count, fd: fd)
            }
        }
    }

    /// 明确的数据链路探测（诊断入口使用）：发送 CR 并开始等待回应。
    /// 普通按键不触发应答超时判定——避免「设备不回显」被误判为通信异常。
    func sendProbe(_ bytes: [UInt8] = [0x0D]) {
        guard phase == .connected else { return }
        awaitingResponseSince = Date()
        send(bytes)
    }

    /// 写结果回到主线程：按实际写入字节计数，失败如实记录
    private func applyWriteResult(written: Int, expected: Int, fd: Int32) {
        guard descriptor == fd else { return }
        if written > 0 {
            transmittedByteCount += written
            lastTransmitAt = Date()
        }
        lastWriteFailure = written < expected
            ? "仅写入 \(max(0, written))/\(expected) 字节"
            : nil
    }

    func resize(cols: Int, rows: Int) {
        // 串口无窗口尺寸协商
    }

    func disconnect() {
        phase = .closed
        readSource?.cancel()
        readSource = nil
        descriptor = -1
    }

    /// 失败后重试：等待旧 fd 的 cancel handler 关闭后再重开，避免 fd 号复用竞态
    func reconnect() {
        disconnect()
        phase = .idle
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.start()
        }
    }

    // MARK: - 读取

    /// io 队列读取结果（跨执行器传递的值类型；不含任何隔离状态）
    private enum ReadOutcome: Sendable {
        case bytes([UInt8])
        case eof
        case wouldBlock
        case failure(String)
    }

    /// 在 io 队列执行的非阻塞读（nonisolated：不访问任何 MainActor 状态）。
    private nonisolated static func readChunk(fd: Int32) -> ReadOutcome {
        var buffer = [UInt8](repeating: 0, count: 8192)
        let capacity = buffer.count
        let count = buffer.withUnsafeMutableBytes { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return Darwin.read(fd, base, capacity)
        }
        if count > 0 {
            return .bytes(Array(buffer.prefix(count)))
        }
        if count == 0 {
            return .eof
        }
        let code = errno
        if code == EAGAIN || code == EWOULDBLOCK || code == EINTR {
            return .wouldBlock
        }
        return .failure(String(cString: strerror(code)))
    }

    /// 回到 MainActor 后应用读结果（fd 校验丢弃断开/重连后的迟到事件）。
    private func applyReadOutcome(_ outcome: ReadOutcome, fd: Int32) {
        guard descriptor == fd else { return }
        switch outcome {
        case .bytes(let bytes):
            receivedByteCount += bytes.count
            lastReceiveAt = Date()
            // 收到任何字节即视为链路有反应，取消「等待回应」判定
            awaitingResponseSince = nil
            outputSink?(bytes)
        case .eof:
            // 设备拔出/对端关闭：必须取消读源并由 cancel handler 关闭 fd；
            // 仅置 phase 会让 level-triggered 的读源持续触发 EOF。
            disconnect()
        case .wouldBlock:
            break
        case .failure(let message):
            // 先释放 fd，再保留失败原因（disconnect 默认置 .closed）
            disconnect()
            phase = .failed(message)
        }
    }

    /// io 队列写全部字节（nonisolated：只访问传入的 fd 与字节）。返回实际写入字节数。
    private nonisolated static func writeAll(fd: Int32, bytes: [UInt8]) -> Int {
        var offset = 0
        while offset < bytes.count {
            let written = bytes.withUnsafeBytes { pointer -> Int in
                guard let base = pointer.baseAddress else { return -1 }
                return Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                usleep(2_000)
            } else {
                break
            }
        }
        return offset
    }

    // MARK: - termios

    /// 返回 nil 表示成功；否则为可展示的错误原因
    private func configure(fd: Int32) -> String? {
        var options = termios()
        guard tcgetattr(fd, &options) == 0 else {
            return String(cString: strerror(errno))
        }

        cfmakeraw(&options)
        options.c_cflag |= tcflag_t(CLOCAL | CREAD)
        options.c_cflag &= ~tcflag_t(CSIZE)

        switch config.protoSettings.dataBits {
        case 5: options.c_cflag |= tcflag_t(CS5)
        case 6: options.c_cflag |= tcflag_t(CS6)
        case 7: options.c_cflag |= tcflag_t(CS7)
        default: options.c_cflag |= tcflag_t(CS8)
        }

        switch config.protoSettings.stopBits {
        case 2: options.c_cflag |= tcflag_t(CSTOPB)
        default: options.c_cflag &= ~tcflag_t(CSTOPB)
        }

        options.c_cflag &= ~tcflag_t(PARENB)
        options.c_cflag &= ~tcflag_t(PARODD)
        switch config.protoSettings.parity {
        case "even":
            options.c_cflag |= tcflag_t(PARENB)
        case "odd":
            options.c_cflag |= tcflag_t(PARENB | PARODD)
        default:
            break
        }

        options.c_cflag &= ~tcflag_t(CRTSCTS)
        options.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY)
        switch config.protoSettings.flowControl {
        case "hardware":
            options.c_cflag |= tcflag_t(CRTSCTS)
        case "software":
            options.c_iflag |= tcflag_t(IXON | IXOFF)
        default:
            break
        }

        options.c_cc.0 = 1   // VMIN
        options.c_cc.1 = 0   // VTIME

        guard tcsetattr(fd, TCSANOW, &options) == 0 else {
            return String(cString: strerror(errno))
        }

        let rate = config.protoSettings.baudRate
        guard let applied = applyBaudRate(fd: fd, rate: rate) else {
            return "无法设置波特率 \(rate) bps（驱动拒绝）"
        }
        appliedBaudRate = applied
        tcflush(fd, TCIOFLUSH)
        return nil
    }

    /// macOS 上优先用 IOSSIOSPEED（USB 串口驱动普遍只认它；标准速率回退 cfsetspeed）。
    /// 返回驱动确认的实际波特率；两者都失败返回 nil。
    private func applyBaudRate(fd: Int32, rate: Int) -> Int? {
        // IOSSIOSPEED = _IOW('T', 2, speed_t)，speed_t = unsigned long（8 字节）
        var value = speed_t(rate)
        if ioctl(fd, 0x8008_5402, &value) == 0 {
            return rate
        }

        guard let speed = Self.standardSpeed(rate) else { return nil }
        var options = termios()
        guard tcgetattr(fd, &options) == 0 else { return nil }
        _ = cfsetspeed(&options, speed)
        guard tcsetattr(fd, TCSANOW, &options) == 0 else { return nil }

        // 回读校验：部分驱动会静默忽略 cfsetspeed，此时端口仍是旧速率（乱码根因）
        var applied = termios()
        if tcgetattr(fd, &applied) == 0, applied.c_ospeed != 0 {
            return Int(applied.c_ospeed)
        }
        return rate
    }

    private static func standardSpeed(_ rate: Int) -> speed_t? {
        switch rate {
        case 9_600: return speed_t(B9600)
        case 19_200: return speed_t(B19200)
        case 38_400: return speed_t(B38400)
        case 57_600: return speed_t(B57600)
        case 115_200: return speed_t(B115200)
        case 230_400: return speed_t(B230400)
        default: return nil
        }
    }
}
