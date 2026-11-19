import Foundation

// MARK: - 远程文本编解码（TF-FMTS Phase 6-D）
//
// 编辑的语义要求：打开时记住编码、BOM、换行符与权限；保存时原样还原。
// 这一层刻意与网络/SFTP 解耦——纯 Data ↔ String 变换，便于对
// UTF-8 / 带 BOM / CRLF / LF / UTF-16 做穷举测试，而不必起服务器。

/// 支持的文本编码（首期范围：TXT / MD / JSON / YAML / XML / INI / 常见脚本与配置）
enum RemoteTextEncoding: String, CaseIterable, Sendable {
    case utf8
    case utf8BOM
    case utf16LE
    case utf16BE
    case latin1

    var displayName: String {
        switch self {
        case .utf8: return "UTF-8"
        case .utf8BOM: return "UTF-8 (BOM)"
        case .utf16LE: return "UTF-16 LE"
        case .utf16BE: return "UTF-16 BE"
        case .latin1: return "ISO-8859-1"
        }
    }

    var byteOrderMark: Data? {
        switch self {
        case .utf8BOM: return Data([0xEF, 0xBB, 0xBF])
        case .utf16LE: return Data([0xFF, 0xFE])
        case .utf16BE: return Data([0xFE, 0xFF])
        case .utf8, .latin1: return nil
        }
    }

    var stringEncoding: String.Encoding {
        switch self {
        case .utf8, .utf8BOM: return .utf8
        case .utf16LE: return .utf16LittleEndian
        case .utf16BE: return .utf16BigEndian
        case .latin1: return .isoLatin1
        }
    }
}

/// 换行符风格
enum RemoteLineEnding: String, Sendable {
    case lf
    case crlf
    case cr
    /// 混合：保存时统一为主风格（LF），并在 UI 标注，避免悄悄改动用户文件
    case mixed

    var separator: String {
        switch self {
        case .lf, .mixed: return "\n"
        case .crlf: return "\r\n"
        case .cr: return "\r"
        }
    }

    var displayName: String {
        switch self {
        case .lf: return "LF"
        case .crlf: return "CRLF"
        case .cr: return "CR"
        case .mixed: return "混合（保存为 LF）"
        }
    }
}

/// 解码结果：文本在内存中一律归一化为 LF，保存时按 `lineEnding` 还原
struct RemoteTextDocument: Equatable {
    let text: String
    let encoding: RemoteTextEncoding
    let lineEnding: RemoteLineEnding
    /// 原文是否以换行结尾（保存时同样保留，避免“多加一个换行”的经典 diff）
    let endsWithNewline: Bool
}

enum RemoteTextCodec {

    /// 只在前 8KB 里找控制字符：整文件扫描对大文件没有额外收益
    private static let probeWindow = 8192

    /// BOM 识别（必须最先做：UTF-16 的字节里天然含 0x00，否则会被误判为二进制）
    static func detectEncoding(_ data: Data) -> RemoteTextEncoding? {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8BOM }
        if data.starts(with: [0xFF, 0xFE]) { return .utf16LE }
        if data.starts(with: [0xFE, 0xFF]) { return .utf16BE }

        let prefix = data.prefix(probeWindow)
        if prefix.contains(0x00) { return nil }          // 无 BOM 且有 NUL：按二进制处理
        if String(data: data, encoding: .utf8) != nil { return .utf8 }
        return .latin1
    }

    /// 是否按二进制处理（继续走只读预览/下载）
    static func looksBinary(_ data: Data) -> Bool {
        guard !data.isEmpty else { return false }
        guard let encoding = detectEncoding(data) else { return true }
        // UTF-16 的 0x00 是正常编码的一部分，但若解码失败仍是二进制
        if encoding == .utf16LE || encoding == .utf16BE {
            return String(data: data, encoding: .utf16) == nil
        }
        // latin1 永远“能解码”，UTF-8 也可能恰好接受二进制里的字节序列；
        // 两者都要靠控制字符比例兜底（排除 \t \n \v \f \r 与 ESC）。
        if encoding == .latin1 || encoding == .utf8 || encoding == .utf8BOM {
            let prefix = data.prefix(probeWindow)
            let controls = prefix.filter { byte in
                byte < 0x09 || (byte > 0x0D && byte < 0x20 && byte != 0x1B)
            }.count
            return Double(controls) / Double(max(prefix.count, 1)) > 0.05
        }
        return false
    }

    static func decode(_ data: Data) -> RemoteTextDocument? {
        guard !looksBinary(data) else { return nil }
        guard let encoding = detectEncoding(data) else { return nil }

        let body: Data
        if let bom = encoding.byteOrderMark, data.starts(with: bom) {
            body = data.dropFirst(bom.count)
        } else {
            body = data
        }

        guard let raw = String(data: body, encoding: encoding.stringEncoding) else { return nil }
        let (normalized, lineEnding) = normalize(raw)
        return RemoteTextDocument(
            text: normalized,
            encoding: encoding,
            lineEnding: lineEnding,
            endsWithNewline: normalized.hasSuffix("\n") || raw.hasSuffix("\r")
        )
    }

    static func encode(_ text: String,
                       encoding: RemoteTextEncoding,
                       lineEnding: RemoteLineEnding) -> Data? {
        // 先确保内存文本是 LF，再按目标风格还原（幂等：重复调用不会叠加 \r）
        var body = text.replacingOccurrences(of: "\r\n", with: "\n")
                         .replacingOccurrences(of: "\r", with: "\n")
        if lineEnding != .lf {
            body = body.replacingOccurrences(of: "\n", with: lineEnding.separator)
        }

        guard var data = body.data(using: encoding.stringEncoding) else { return nil }
        if let bom = encoding.byteOrderMark {
            data = bom + data
        }
        return data
    }

    /// 检测换行风格并归一化为 LF
    static func normalize(_ text: String) -> (String, RemoteLineEnding) {
        var crlf = 0
        var lf = 0
        var cr = 0
        var pendingCR = false

        // 必须遍历 unicodeScalars：Swift 的 Character 会把 "\r\n" 当成**一个**
        // grapheme cluster，直接比较 "\n" 永远为 false，CRLF 文件会被误判为 mixed。
        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                if pendingCR { crlf += 1 } else { lf += 1 }
                pendingCR = false
            } else if scalar == "\r" {
                if pendingCR { cr += 1 }
                pendingCR = true
            } else if pendingCR {
                cr += 1
                pendingCR = false
            }
        }
        if pendingCR { cr += 1 }

        let style: RemoteLineEnding
        if crlf > 0 && lf == 0 && cr == 0 {
            style = .crlf
        } else if lf > 0 && crlf == 0 && cr == 0 {
            style = .lf
        } else if cr > 0 && crlf == 0 && lf == 0 {
            style = .cr
        } else if crlf == 0 && lf == 0 && cr == 0 {
            style = .lf      // 单行无换行：保存时用 LF 不会破坏内容
        } else {
            style = .mixed
        }

        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
                              .replacingOccurrences(of: "\r", with: "\n")
        return (normalized, style)
    }
}

// 远程文件身份（RemoteFileSnapshot / RemoteFileFingerprint）见 RemoteFileFingerprint.swift：
// Phase 7-1 把指纹从裸 String 改成带算法与范围信息的类型，避免不同算法被直接比较。
