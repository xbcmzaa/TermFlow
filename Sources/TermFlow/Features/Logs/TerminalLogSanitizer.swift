import Foundation

/// 日志回放清洗：日志是原始 ANSI 流，直接喂给终端会执行清屏/光标定位，
/// 导致早期输出被覆盖（Netcatty 的 replay sanitizer 也处理同类问题）。
///
/// 这里保留 SGR 颜色与文本、换行/制表，丢弃光标移动、清屏、OSC 标题、
/// 备用屏切换等控制序列，让日志按时间顺序完整可读。
enum TerminalLogSanitizer {
    static func sanitize(_ data: Data, limit: Int = ConnectionLogReplayLoader.maxOutputBytes) -> Data {
        let bytes = [UInt8](data)
        var output: [UInt8] = []
        output.reserveCapacity(min(bytes.count, max(0, limit)))
        let count = bytes.count
        var i = 0

        while i < count {
            guard output.count < limit else { break }
            let byte = bytes[i]
            if byte == 0x1B {
                i = skipEscape(bytes, from: i, limit: limit, output: &output)
                continue
            }
            // 可打印 ASCII 连续段一次性追加，避免逐字节 append 的分支与边界检查
            if byte >= 0x20, byte != 0x7F {
                let allowed = limit - output.count
                var end = i + 1
                let upper = min(count, i + allowed)
                while end < upper {
                    let next = bytes[end]
                    if next < 0x20 || next == 0x7F || next == 0x1B { break }
                    end += 1
                }
                output.append(contentsOf: bytes[i..<end])
                i = end
                continue
            }
            switch byte {
            case 0x0A, 0x0D, 0x09:
                output.append(byte)
            default:
                break
            }
            i += 1
        }
        return Data(output)
    }

    /// 返回下一段未处理字节的下标。
    private static func skipEscape(_ bytes: [UInt8],
                                   from index: Int,
                                   limit: Int,
                                   output: inout [UInt8]) -> Int {
        guard index + 1 < bytes.count else { return bytes.count }
        let kind = bytes[index + 1]

        // CSI：ESC [ ... final(0x40...0x7E)
        if kind == 0x5B {
            var i = index + 2
            while i < bytes.count {
                let b = bytes[i]
                if b >= 0x40, b <= 0x7E {
                    // 只保留长度受控且参数合法的 SGR。损坏日志可能塞入数 MB
                    // 的 CSI 伪序列，原样交给终端的解析器会无界分配。
                    if b == 0x6D, i - index <= 256 {
                        // 内联参数校验，避免每条序列创建闭包
                        var valid = true
                        var k = index + 2
                        while k < i {
                            let p = bytes[k]
                            if p < 0x20 || p > 0x3F { valid = false; break }
                            k += 1
                        }
                        if valid, output.count + (i - index + 1) <= limit {
                            output.append(contentsOf: bytes[index...i])
                        }
                    }
                    return i + 1
                }
                i += 1
            }
            return bytes.count
        }

        // OSC：ESC ] ... BEL 或 ESC \
        if kind == 0x5D {
            var i = index + 2
            while i < bytes.count {
                if bytes[i] == 0x07 { return i + 1 }
                if bytes[i] == 0x1B, i + 1 < bytes.count, bytes[i + 1] == 0x5C {
                    return i + 2
                }
                i += 1
            }
            return bytes.count
        }

        // DCS/PM/APC/SOS：ESC P/_/^/X ... ST
        if kind == 0x50 || kind == 0x5F || kind == 0x5E || kind == 0x58 {
            var i = index + 2
            while i < bytes.count {
                if bytes[i] == 0x1B, i + 1 < bytes.count, bytes[i + 1] == 0x5C {
                    return i + 2
                }
                i += 1
            }
            return bytes.count
        }

        // 其它双字节转义（字符集选择等）整体丢弃。
        return min(index + 2, bytes.count)
    }
}
