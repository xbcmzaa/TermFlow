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

    private var descriptor: Int32 = -1
    private var readSource: DispatchSourceRead?
    private let ioQueue = DispatchQueue(label: "termflow.serial.io", qos: .userInitiated)
    private var outputSink: (([UInt8]) -> Void)?

    init(config: SessionConfig) {
        self.config = config
        self.title = config.displayName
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

        let path = config.protoSettings.serialPath
        let fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            phase = .failed(String(cString: strerror(errno)))
            return
        }

        if !configure(fd: fd) {
            let message = String(cString: strerror(errno))
            close(fd)
            phase = .failed("串口参数设置失败：\(message)")
            return
        }

        descriptor = fd
        phase = .connected

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.readAvailableBytes()
        }
        source.setCancelHandler {
            close(fd)
        }
        readSource = source
        source.resume()
    }

    func send(_ bytes: [UInt8]) {
        guard descriptor >= 0, !bytes.isEmpty else { return }
        ioQueue.async { [descriptor] in
            var offset = 0
            while offset < bytes.count {
                let written = bytes.withUnsafeBytes { pointer -> Int in
                    guard let base = pointer.baseAddress else { return -1 }
                    return Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                }
                if written > 0 {
                    offset += written
                } else if written < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                    usleep(2_000)
                } else {
                    break
                }
            }
        }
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

    // MARK: - 读取

    private func readAvailableBytes() {
        guard descriptor >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 8192)
        let capacity = buffer.count
        let count = buffer.withUnsafeMutableBytes { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return Darwin.read(descriptor, base, capacity)
        }
        guard count > 0 else {
            if count == 0 {
                Task { @MainActor in self.phase = .closed }
            } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                let message = String(cString: strerror(errno))
                Task { @MainActor in
                    self.phase = .failed(message)
                    self.disconnect()
                }
            }
            return
        }
        let bytes = Array(buffer.prefix(count))
        Task { @MainActor in
            self.outputSink?(bytes)
        }
    }

    // MARK: - termios

    private func configure(fd: Int32) -> Bool {
        var options = termios()
        guard tcgetattr(fd, &options) == 0 else { return false }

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

        guard tcsetattr(fd, TCSANOW, &options) == 0 else { return false }

        setBaudRate(fd: fd, rate: config.protoSettings.baudRate)
        tcflush(fd, TCIOFLUSH)
        return true
    }

    private func setBaudRate(fd: Int32, rate: Int) {
        if let speed = Self.standardSpeed(rate) {
            var options = termios()
            if tcgetattr(fd, &options) == 0 {
                cfsetspeed(&options, speed)
                tcsetattr(fd, TCSANOW, &options)
            }
            return
        }
        // 非标准波特率（460800 / 921600 等）：macOS 走 IOSSIOSPEED
        // _IOW('T', 2, speed_t)，speed_t = unsigned long（8 字节）= 0x80085402
        var value = speed_t(rate)
        _ = ioctl(fd, 0x8008_5402, &value)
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
