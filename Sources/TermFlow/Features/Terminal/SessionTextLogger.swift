import Foundation
import os

/// SSH 会话文本日志写入器：原始字节（保留 ANSI 颜色）按到达顺序落盘。
/// 所有文件 I/O 在独立串行队列，不阻塞终端输出泵。
final class SessionTextLogger: @unchecked Sendable {
    let url: URL
    private let queue = DispatchQueue(label: "termflow.session-log", qos: .utility)
    private let handle: FileHandle
    private var closed = false
    private let log = Logger(subsystem: "com.termflow.mac", category: "session-log")

    /// 写入失败回调（主线程）。
    var onError: ((Error) -> Void)?

    init(url: URL) throws {
        self.url = url
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let created = FileManager.default.createFile(
            atPath: url.path, contents: Data(),
            attributes: [.posixPermissions: 0o600])
        guard created else {
            throw NSError(domain: "TermFlow.SessionLog", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "无法创建会话日志文件"])
        }
        handle = try FileHandle(forWritingTo: url)
    }

    func append(_ bytes: [UInt8]) {
        guard !bytes.isEmpty else { return }
        queue.async { [weak self] in
            guard let self, !self.closed else { return }
            do {
                try self.handle.write(contentsOf: Data(bytes))
            } catch {
                self.closed = true
                self.log.error("会话日志写入失败：\(error.localizedDescription, privacy: .public)")
                DispatchQueue.main.async { self.onError?(error) }
            }
        }
    }

    /// 关闭文件（已入队的写入先完成）。
    func finish(completion: (() -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                if let completion { DispatchQueue.main.async(execute: completion) }
                return
            }
            if !self.closed {
                self.closed = true
                try? self.handle.synchronize()
                try? self.handle.close()
            }
            if let completion { DispatchQueue.main.async(execute: completion) }
        }
    }
}
