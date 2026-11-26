import Foundation

// MARK: - OSC 133 / OSC 7 流式解析（TF-SSH-COMMAND-BLOCKS）
//
// 只观察输出字节流，不修改、不拦截：
// - OSC 133;A/B/C/D 提供提示符、输入、执行、结束边界（Shell Integration 标准）
// - OSC 7 提供远端工作目录
// - CSI ?1049h/l 等提供备用屏（交互式程序）切换信号
//
// 解析器必须跨 SSH 分片工作：一个 OSC 序列可能被拆到多个 TCP 包，
// 因此内部只保留“未完成的序列”，其余字节立即放行给调用方。

enum ShellIntegrationEvent: Equatable, Sendable {
    case promptStart
    case inputStart
    case commandStart
    case commandFinished(exitCode: Int32?)
    case workingDirectory(String)
    case alternateScreen(Bool)
    /// 已看到任何 OSC 133 标记：从此可以信任命令边界
    case shellIntegrationSeen
}

final class ShellIntegrationStreamParser {

    private enum State {
        case ground
        case escape
        case osc
        case csi
    }

    private var state: State = .ground
    private var payload: [UInt8] = []
    /// OSC 内遇到 ESC，等待可能是 ST（ESC \）的下一字节
    private var oscSawEscape = false
    private var sawIntegration = false

    /// 单个未完成序列的上限；异常数据不会让解析器无限增长
    private let maxPayloadBytes = 4096

    func reset() {
        state = .ground
        payload.removeAll(keepingCapacity: true)
        oscSawEscape = false
        sawIntegration = false
    }

    /// 消费一段输出。`onEvent` 的第二个参数是该事件在 `bytes` 中结束的位置（下一个待处理下标）。
    func consume(_ bytes: ArraySlice<UInt8>,
                 onEvent: (ShellIntegrationEvent, ArraySlice<UInt8>.Index) -> Void) {
        for index in bytes.indices {
            let byte = bytes[index]
            switch state {
            case .ground:
                if byte == 0x1B {
                    state = .escape
                }
            case .escape:
                switch byte {
                case UInt8(ascii: "]"):
                    state = .osc
                    payload.removeAll(keepingCapacity: true)
                    oscSawEscape = false
                case UInt8(ascii: "["):
                    state = .csi
                    payload.removeAll(keepingCapacity: true)
                case 0x1B:
                    state = .escape
                default:
                    state = .ground
                }
            case .osc:
                if oscSawEscape {
                    oscSawEscape = false
                    if byte == UInt8(ascii: "\\") {
                        finishOSC(offset: bytes.index(after: index), onEvent: onEvent)
                    } else {
                        appendPayload(byte, byteOffset: index)
                    }
                    continue
                }
                switch byte {
                case 0x07:
                    finishOSC(offset: bytes.index(after: index), onEvent: onEvent)
                case 0x1B:
                    oscSawEscape = true
                default:
                    appendPayload(byte, byteOffset: index)
                }
            case .csi:
                if byte >= 0x40, byte <= 0x7E {
                    finishCSI(finalByte: byte, offset: bytes.index(after: index), onEvent: onEvent)
                } else {
                    appendPayload(byte, byteOffset: index)
                }
            }
        }
    }

    private func appendPayload(_ byte: UInt8, byteOffset: ArraySlice<UInt8>.Index) {
        payload.append(byte)
        if payload.count > maxPayloadBytes {
            // 异常序列：放弃本次解析，回到 ground，不阻塞后续输出
            state = .ground
            payload.removeAll(keepingCapacity: true)
            oscSawEscape = false
        }
    }

    private func finishOSC(offset: ArraySlice<UInt8>.Index,
                           onEvent: (ShellIntegrationEvent, ArraySlice<UInt8>.Index) -> Void) {
        defer {
            state = .ground
            payload.removeAll(keepingCapacity: true)
            oscSawEscape = false
        }
        let content = String(decoding: payload, as: UTF8.self)
        guard let semicolon = content.firstIndex(of: ";") else { return }
        let command = String(content[content.startIndex..<semicolon])
        let rest = String(content[content.index(after: semicolon)...])

        switch command {
        case "133":
            emitOSC133(rest, offset: offset, onEvent: onEvent)
        case "7":
            if let path = Self.fileURLPath(rest), !path.isEmpty {
                onEvent(.workingDirectory(path), offset)
            }
        default:
            break
        }
    }

    private func emitOSC133(_ rest: String,
                            offset: ArraySlice<UInt8>.Index,
                            onEvent: (ShellIntegrationEvent, ArraySlice<UInt8>.Index) -> Void) {
        guard let action = rest.first else { return }
        switch action {
        case "A":
            emitIntegrationSeen(offset: offset, onEvent: onEvent)
            onEvent(.promptStart, offset)
        case "B":
            emitIntegrationSeen(offset: offset, onEvent: onEvent)
            onEvent(.inputStart, offset)
        case "C":
            emitIntegrationSeen(offset: offset, onEvent: onEvent)
            onEvent(.commandStart, offset)
        case "D":
            emitIntegrationSeen(offset: offset, onEvent: onEvent)
            let fields = rest.split(separator: ";", omittingEmptySubsequences: false)
            // 133;D 或 133;D;exit
            let code = fields.count >= 2 ? Int32(fields[1]) : nil
            onEvent(.commandFinished(exitCode: code), offset)
        case "P":
            // 属性/自定义标记：只说明已接入，不参与边界判断
            emitIntegrationSeen(offset: offset, onEvent: onEvent)
        default:
            break
        }
    }

    private func emitIntegrationSeen(offset: ArraySlice<UInt8>.Index,
                                     onEvent: (ShellIntegrationEvent, ArraySlice<UInt8>.Index) -> Void) {
        guard !sawIntegration else { return }
        sawIntegration = true
        onEvent(.shellIntegrationSeen, offset)
    }

    private func finishCSI(finalByte: UInt8,
                           offset: ArraySlice<UInt8>.Index,
                           onEvent: (ShellIntegrationEvent, ArraySlice<UInt8>.Index) -> Void) {
        defer {
            state = .ground
            payload.removeAll(keepingCapacity: true)
        }
        guard finalByte == UInt8(ascii: "h") || finalByte == UInt8(ascii: "l") else { return }
        let params = String(decoding: payload, as: UTF8.self)
        guard params.hasPrefix("?") else { return }
        let modes = params.dropFirst().split(separator: ";").compactMap { Int($0) }
        guard modes.contains(where: { $0 == 1049 || $0 == 1047 || $0 == 47 }) else { return }
        onEvent(.alternateScreen(finalByte == UInt8(ascii: "h")), offset)
    }

    /// OSC 7 形如 `file://host/path`；解析失败返回 nil，不猜测路径。
    static func fileURLPath(_ raw: String) -> String? {
        guard raw.hasPrefix("file://") else { return nil }
        let remainder = raw.dropFirst("file://".count)
        guard let slash = remainder.firstIndex(of: "/") else { return nil }
        let encoded = String(remainder[slash...])
        return encoded.removingPercentEncoding ?? encoded
    }
}

// MARK: - ANSI 剥离（命令块纯文本输出 / 回显捕获）

/// 把带 ANSI 转义的输出转换成纯文本：忽略 CSI/OSC，保留换行；
/// CR 视为回到行首（覆盖本行已有内容），退格删除一个字符。
struct TerminalPlainTextAccumulator {

    private enum State { case ground, escape, osc, csi }

    private var state: State = .ground
    private var oscSawEscape = false
    private var bytes: [UInt8] = []
    private var maxBytes: Int
    /// 分片恰好切在 CR 之后：等下一个字节判断是 CRLF 还是单独 CR
    private var pendingCarriageReturn = false

    init(maxBytes: Int = 1 << 20) {
        self.maxBytes = maxBytes
    }

    var text: String { String(decoding: bytes, as: UTF8.self) }
    /// 是否因超出上限丢弃过早期内容
    private(set) var truncated = false

    mutating func reset(maxBytes: Int? = nil) {
        if let maxBytes { self.maxBytes = maxBytes }
        state = .ground
        oscSawEscape = false
        bytes.removeAll(keepingCapacity: true)
        truncated = false
        pendingCarriageReturn = false
    }

    mutating func consume(_ input: ArraySlice<UInt8>) {
        var index = input.startIndex

        if pendingCarriageReturn {
            pendingCarriageReturn = false
            if index < input.endIndex, input[index] == 0x0A {
                append(0x0A)
                index = input.index(after: index)
            } else {
                truncateCurrentLine()
            }
        }

        while index < input.endIndex {
            let byte = input[index]
            index = input.index(after: index)
            switch state {
            case .ground:
                switch byte {
                case 0x1B:
                    state = .escape
                case 0x0D:
                    if index < input.endIndex, input[index] == 0x0A {
                        append(0x0A)
                        index = input.index(after: index)
                    } else if index == input.endIndex {
                        pendingCarriageReturn = true
                    } else {
                        truncateCurrentLine()
                    }
                case 0x0A:
                    append(byte)
                case 0x08, 0x7F:
                    removeLastCharacter()
                case 0x00...0x1F:
                    break
                default:
                    append(byte)
                }
            case .escape:
                if byte == UInt8(ascii: "]") {
                    state = .osc
                    oscSawEscape = false
                } else if byte == UInt8(ascii: "[") {
                    state = .csi
                } else if byte == 0x1B {
                    state = .escape
                } else {
                    state = .ground
                }
            case .osc:
                if oscSawEscape {
                    oscSawEscape = false
                    if byte == UInt8(ascii: "\\") {
                        state = .ground
                    }
                } else if byte == 0x07 {
                    state = .ground
                } else if byte == 0x1B {
                    oscSawEscape = true
                }
            case .csi:
                if byte >= 0x40, byte <= 0x7E {
                    state = .ground
                }
            }
        }
    }

    private mutating func truncateCurrentLine() {
        if let lastNewline = bytes.lastIndex(of: 0x0A) {
            bytes.removeSubrange(bytes.index(after: lastNewline)..<bytes.endIndex)
        } else {
            bytes.removeAll(keepingCapacity: true)
        }
    }

    private mutating func append(_ byte: UInt8) {
        bytes.append(byte)
        guard bytes.count > maxBytes else { return }
        truncated = true
        // 保留尾部（最近输出更有诊断价值）；从合法 UTF-8 边界开始，避免半个字符
        var start = bytes.count - maxBytes / 2
        while start < bytes.count, bytes[start] & 0b1100_0000 == 0b1000_0000 {
            start += 1
        }
        bytes.removeFirst(start)
    }

    /// 删除最后一个 UTF-8 字符（含多字节序列）
    private mutating func removeLastCharacter() {
        guard let last = bytes.last else { return }
        var count = 1
        if last & 0b1000_0000 != 0 {
            while count < 4, bytes.count > count,
                  bytes[bytes.count - count] & 0b1100_0000 == 0b1000_0000 {
                count += 1
            }
        }
        bytes.removeLast(min(count, bytes.count))
    }
}
