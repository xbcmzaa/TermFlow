import Foundation
import Combine
import Network

/// 终端型会话的通用接口（Telnet / 串口复用同一套 SwiftTerm 视图）
@MainActor
enum RawConnectionPhase: Equatable {
    case idle
    case connecting
    case connected
    case failed(String)
    case closed
}

@MainActor
protocol RawTerminalSession: AnyObject, Identifiable {
    var id: UUID { get }
    var title: String { get }
    var statusText: String { get }
    var config: SessionConfig { get }
    /// v0.33.3：连接过程展示（阶段/日志/耗时）
    var connectionPhase: RawConnectionPhase { get }
    var connectStage: Int { get }
    var connectStartedAt: Date? { get }
    var connectLog: [ConnectionProgressEntry] { get }
    func attachOutputSink(_ sink: @escaping ([UInt8]) -> Void)
    func detachOutputSink()
    func start()
    func reconnect()
    func send(_ bytes: [UInt8])
    func resize(cols: Int, rows: Int)
    func disconnect()

    /// 连接相位变化信号（B3-C 生命周期补齐）
    ///
    /// Telnet / Serial 与 SSH 走同一套补全控制器，但 SSH 有 `session.$phase` 可订阅、
    /// Raw 没有 —— 结果是 Raw 断开 / 重连时 `resetDetectionState()` 从不触发，
    /// 提示符检测器与 CLI 模式观察值会**跨连接残留**（新连接可能停在 user-view，
    /// 面板却仍按上一轮的 system-view 过滤）。
    ///
    /// 默认实现返回 `nil`（其余实现——测试替身/快照替身——不订阅，行为与 B3 前一致）。
    var phaseChanges: AnyPublisher<RawConnectionPhase, Never>? { get }
}

extension RawTerminalSession {
    /// 默认不提供相位信号（不改变任何既有实现的编译与行为）
    var phaseChanges: AnyPublisher<RawConnectionPhase, Never>? { nil }
}

/// Telnet 会话（v0.26.0）
/// - TCP + IAC 选项协商（TTYPE / NAWS / SGA / ECHO）
/// - 支持 UTF-8 / GBK / GB18030 / Big5 / ISO-8859-1 编码
/// - 可选登录用户名/密码：识别 login:/Password: 提示后自动填写一次
@MainActor
final class TelnetSession: ObservableObject, Identifiable, RawTerminalSession {

    enum Phase: Equatable {
        case idle
        case connecting
        case connected
        case failed(String)
        case closed
    }

    nonisolated let id = UUID()
    let config: SessionConfig
    private let password: String?

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var title: String
    @Published private(set) var connectStage: Int = 0
    @Published private(set) var connectStartedAt: Date?
    @Published private(set) var connectLog: [ConnectionProgressEntry] = []
    private var loggedFirstOutput = false

    var connectionPhase: RawConnectionPhase {
        switch phase {
        case .idle: return .idle
        case .connecting: return .connecting
        case .connected: return .connected
        case .failed(let message): return .failed(message)
        case .closed: return .closed
        }
    }

    /// B3-C：把 `@Published phase` 暴露为相位信号（控制器据此在断开/重连时清理检测状态）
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

    private var connection: NWConnection?
    private var outputSink: (([UInt8]) -> Void)?
    private var parser = TelnetIACParser()
    private var decoder: TelnetTextDecoder
    private var autoLoginBuffer = ""
    private var sentUsername = false
    private var sentPassword = false
    private var lastSize: (cols: Int, rows: Int) = (80, 24)

    init(config: SessionConfig, password: String?) {
        self.config = config
        self.password = password
        self.title = config.displayName
        self.decoder = TelnetTextDecoder(encodingName: config.protoSettings.terminalEncoding)
    }

    var statusText: String {
        switch phase {
        case .idle: return "待连接"
        case .connecting: return "连接中…"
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
        guard connection == nil else { return }
        switch phase {
        case .idle, .failed:
            break
        default:
            return
        }
        phase = .connecting
        connectStage = 1
        connectStartedAt = Date()
        connectLog = []
        loggedFirstOutput = false
        appendConnectLog("开始 TCP 连接 \(config.host):\(config.port)")

        guard let port = NWEndpoint.Port(rawValue: UInt16(clamping: config.port)) else {
            connectLog.append(ConnectionProgressEntry("端口无效", level: .failure))
            phase = .failed("端口无效")
            return
        }
        let parameters = NWParameters.tcp
        let connection = NWConnection(
            host: NWEndpoint.Host(config.host),
            port: port,
            using: parameters
        )
        self.connection = connection

        connection.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                self?.handleState(state)
            }
        }
        connection.start(queue: .global(qos: .userInitiated))
        receiveLoop(on: connection)
    }

    private func handleState(_ state: NWConnection.State) {
        switch state {
        case .ready:
            connectStage = 2
            appendConnectLog("TCP 已建立，发送 Telnet 选项协商", level: .success)
            phase = .connected
            sendInitialNegotiation()
            sendWindowSize()
        case .failed(let error):
            connectStage = 2
            appendConnectLog("连接失败：\(error.localizedDescription)", level: .failure)
            phase = .failed(error.localizedDescription)
            cleanup()
        case .cancelled:
            if phase != .closed { phase = .closed }
        default:
            break
        }
    }

    private func receiveLoop(on connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            if let data, !data.isEmpty {
                let bytes = [UInt8](data)
                Task { @MainActor in
                    self?.handleIncoming(bytes)
                }
            }
            if let error {
                let message = error.localizedDescription
                Task { @MainActor in
                    self?.appendConnectLog("接收失败：\(message)", level: .failure)
                    self?.phase = .failed(message)
                    self?.cleanup()
                }
                return
            }
            if isComplete {
                Task { @MainActor in
                    self?.phase = .closed
                    self?.cleanup()
                }
                return
            }
            Task { @MainActor in
                self?.receiveLoop(on: connection)
            }
        }
    }

    // MARK: - 发送

    func send(_ bytes: [UInt8]) {
        guard let connection, !bytes.isEmpty else { return }
        // Telnet 数据中的 0xFF 必须转义为 0xFF 0xFF
        var escaped: [UInt8] = []
        escaped.reserveCapacity(bytes.count)
        for byte in bytes {
            escaped.append(byte)
            if byte == 0xFF { escaped.append(0xFF) }
        }
        connection.send(content: Data(escaped), completion: .contentProcessed { _ in })
    }

    func resize(cols: Int, rows: Int) {
        lastSize = (max(1, cols), max(1, rows))
        sendWindowSize()
    }

    func disconnect() {
        phase = .closed
        cleanup()
    }

    /// 失败后重试（从 closed 恢复为 idle 再建连）
    func reconnect() {
        cleanup()
        phase = .idle
        start()
    }

    private func cleanup() {
        connection?.cancel()
        connection = nil
    }

    private func appendConnectLog(_ text: String, level: ConnectionProgressEntry.Level = .info) {
        connectLog.append(ConnectionProgressEntry(text, level: level))
    }

    // MARK: - IAC 协商

    private func sendInitialNegotiation() {
        sendCommand([255, 251, 24])   // WILL TTYPE
        sendCommand([255, 251, 31])   // WILL NAWS
        sendCommand([255, 251, 3])    // WILL SGA
        sendCommand([255, 253, 3])    // DO SGA
        sendCommand([255, 253, 1])    // DO ECHO
    }

    private func sendWindowSize() {
        let cols = UInt16(clamping: lastSize.cols)
        let rows = UInt16(clamping: lastSize.rows)
        sendCommand([255, 250, 31,
                     UInt8(cols >> 8), UInt8(cols & 0xFF),
                     UInt8(rows >> 8), UInt8(rows & 0xFF),
                     255, 240])
    }

    private func sendSubnegotiation(option: UInt8, payload: [UInt8]) {
        sendCommand([255, 250, option] + payload + [255, 240])
    }

    private func sendCommand(_ bytes: [UInt8]) {
        guard let connection else { return }
        connection.send(content: Data(bytes), completion: .contentProcessed { _ in })
    }

    private func handleIncoming(_ bytes: [UInt8]) {
        if !loggedFirstOutput, !bytes.isEmpty {
            loggedFirstOutput = true
            connectStage = 3
            appendConnectLog("已收到首屏输出（\(bytes.count) 字节）", level: .success)
        }
        let events = parser.consume(bytes)

        for event in events {
            switch event {
            case .data(let payload):
                deliver(payload)
            case .willOption(let option):
                handleWill(option)
            case .doOption(let option):
                handleDo(option)
            case .wontOption(let option):
                sendCommand([255, 254, option])
            case .dontOption(let option):
                sendCommand([255, 252, option])
            case .subnegotiation(let option, let payload):
                handleSubnegotiation(option, payload)
            }
        }
    }

    private func handleWill(_ option: UInt8) {
        switch option {
        case 1: sendCommand([255, 253, 1])    // ECHO → DO
        case 3: sendCommand([255, 253, 3])    // SGA → DO
        default: sendCommand([255, 254, option]) // DONT
        }
    }

    private func handleDo(_ option: UInt8) {
        switch option {
        case 1: sendCommand([255, 251, 1])    // ECHO → WILL
        case 3: sendCommand([255, 251, 3])    // SGA → WILL
        case 24: sendCommand([255, 251, 24])  // TTYPE → WILL
        case 31:
            sendCommand([255, 251, 31])       // NAWS → WILL
            sendWindowSize()
        default:
            sendCommand([255, 252, option])   // WONT
        }
    }

    private func handleSubnegotiation(_ option: UInt8, _ payload: [UInt8]) {
        guard option == 24, payload.first == 1 else { return } // TTYPE SEND
        let type = Array(config.protoSettings.terminalType.utf8)
        sendSubnegotiation(option: 24, payload: [0] + type)     // TTYPE IS
    }

    // MARK: - 输出与自动登录

    private func deliver(_ bytes: [UInt8]) {
        let utf8 = decoder.decode(bytes)
        guard !utf8.isEmpty else { return }
        outputSink?(utf8)
        detectLoginPrompt(utf8)
    }

    private func detectLoginPrompt(_ utf8: [UInt8]) {
        guard !config.username.isEmpty || password?.isEmpty == false else { return }
        guard let text = String(bytes: utf8, encoding: .utf8) else { return }
        autoLoginBuffer.append(text.lowercased())
        if autoLoginBuffer.count > 4096 {
            autoLoginBuffer = String(autoLoginBuffer.suffix(2048))
        }

        if !sentUsername, !config.username.isEmpty,
           autoLoginBuffer.contains("login:") || autoLoginBuffer.contains("username:") {
            sentUsername = true
            send(Array((config.username + "\r\n").utf8))
            autoLoginBuffer = ""
            return
        }
        if sentUsername, !sentPassword, let password, !password.isEmpty,
           autoLoginBuffer.contains("password:") {
            sentPassword = true
            send(Array((password + "\r\n").utf8))
            autoLoginBuffer = ""
        }
    }
}

// MARK: - IAC 解析

/// Telnet 命令流解析：剥离 IAC 序列，输出普通数据与协商事件
struct TelnetIACParser {

    enum Event {
        case data([UInt8])
        case willOption(UInt8)
        case wontOption(UInt8)
        case doOption(UInt8)
        case dontOption(UInt8)
        case subnegotiation(UInt8, [UInt8])
    }

    private enum State {
        case data
        case iac
        case negotiation(UInt8)
        case subnegotiationOption
        case subnegotiation(UInt8)
        case subnegotiationIAC(UInt8)
    }

    private var state: State = .data
    private var dataBuffer: [UInt8] = []
    private var subBuffer: [UInt8] = []

    mutating func consume(_ bytes: [UInt8]) -> [Event] {
        var events: [Event] = []
        for byte in bytes {
            switch state {
            case .data:
                if byte == 0xFF {
                    flushData(into: &events)
                    state = .iac
                } else {
                    dataBuffer.append(byte)
                }

            case .iac:
                switch byte {
                case 0xFF:
                    dataBuffer.append(0xFF)
                    state = .data
                case 251, 252, 253, 254:
                    state = .negotiation(byte)
                case 250:
                    subBuffer.removeAll(keepingCapacity: true)
                    state = .subnegotiationOption
                default:
                    state = .data   // 其余单字节命令忽略
                }

            case .negotiation(let verb):
                switch verb {
                case 251: events.append(.willOption(byte))
                case 252: events.append(.wontOption(byte))
                case 253: events.append(.doOption(byte))
                default: events.append(.dontOption(byte))
                }
                state = .data

            case .subnegotiationOption:
                subBuffer = [byte]
                state = .subnegotiation(byte)

            case .subnegotiation(let option):
                if byte == 0xFF {
                    state = .subnegotiationIAC(option)
                } else {
                    subBuffer.append(byte)
                }

            case .subnegotiationIAC(let option):
                if byte == 240 {
                    events.append(.subnegotiation(option, Array(subBuffer.dropFirst())))
                    state = .data
                } else {
                    subBuffer.append(byte)
                    state = .subnegotiation(option)
                }
            }
        }
        flushData(into: &events)
        return events
    }

    private mutating func flushData(into events: inout [Event]) {
        if !dataBuffer.isEmpty {
            events.append(.data(dataBuffer))
            dataBuffer.removeAll(keepingCapacity: true)
        }
    }
}

// MARK: - 编码转换

/// 按设定编码把远端字节转成 UTF-8（SwiftTerm 只接受 UTF-8 文本流）
struct TelnetTextDecoder {

    private let encoding: String.Encoding
    private var carry: [UInt8] = []

    init(encodingName: String) {
        switch encodingName.uppercased() {
        case "GBK", "GB18030":
            let cf = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
            encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        case "BIG5":
            let cf = CFStringEncoding(CFStringEncodings.big5.rawValue)
            encoding = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
        case "ISO-8859-1":
            encoding = .isoLatin1
        default:
            encoding = .utf8
        }
    }

    mutating func decode(_ bytes: [UInt8]) -> [UInt8] {
        guard !bytes.isEmpty else { return [] }
        if encoding == .utf8 {
            return bytes   // 多字节分片由 SwiftTerm 自行拼接
        }

        carry.append(contentsOf: bytes)
        // 从最长前缀开始尝试解码，失败（多为末尾半个字符）则保留到下一包
        for length in stride(from: carry.count, through: 1, by: -1) {
            if let text = String(bytes: carry.prefix(length), encoding: encoding) {
                carry.removeFirst(length)
                if carry.count > 8 { carry.removeAll() }
                return Array(text.utf8)
            }
        }
        if carry.count > 8 { carry.removeAll() }
        return []
    }
}
