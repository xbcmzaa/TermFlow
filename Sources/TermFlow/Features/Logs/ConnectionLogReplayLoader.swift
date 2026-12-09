import Foundation

/// 日志回放的安全读取：只读文件尾部、限制字节数，损坏/超大文件也不会把
/// 整个文件读进内存或生成无界的 ANSI 序列。
enum ConnectionLogReplayLoader {
    /// 最多读取的原始字节数（从文件尾部取）。
    static let maxReadBytes = 8 * 1024 * 1024
    /// 清洗后最多送入终端的字节数，避免一次 feed 造成长时间卡顿。
    static let maxOutputBytes = 6 * 1024 * 1024

    static func load(url: URL) throws -> Data {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        let values = try url.resourceValues(forKeys: keys)
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw LoadError.notRegularFile
        }
        let total = Int64(values.fileSize ?? 0)
        guard total > 0 else { return Data() }

        let readCount = Int(min(total, Int64(maxReadBytes)))
        let offset = total - Int64(readCount)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if offset > 0 {
            try handle.seek(toOffset: UInt64(offset))
        }
        guard var raw = try handle.read(upToCount: readCount), !raw.isEmpty else {
            return Data()
        }

        // 从文件中间开始时丢弃第一行残片，避免半个 ANSI 序列或半个 UTF-8 字符。
        if offset > 0, let newline = raw.firstIndex(of: 0x0A) {
            let keepFrom = raw.index(after: newline)
            raw = Data(raw[keepFrom...])
        }

        var sanitized = TerminalLogSanitizer.sanitize(raw, limit: maxOutputBytes)
        // 非 UTF-8 字节统一替换，损坏日志也不会让终端解析器进入异常状态。
        sanitized = Data(String(decoding: sanitized, as: UTF8.self).utf8)
        if offset > 0 {
            let notice = "\u{1B}[33m[日志较大，仅显示最近 \(maxReadBytes / (1024 * 1024)) MB]\u{1B}[0m\r\n"
            sanitized = Data(notice.utf8) + sanitized
        }
        return sanitized
    }

    enum LoadError: LocalizedError {
        case notRegularFile

        var errorDescription: String? {
            switch self {
            case .notRegularFile: return "该日志不是普通文件，已跳过。"
            }
        }
    }
}
