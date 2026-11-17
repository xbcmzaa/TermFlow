import Foundation

// MARK: - 关键审计事件补写队列（Phase 9 补测）
//
// SQLite 是审计主存储；写入失败时把已脱敏的事件追加到 0600 JSONL 补写文件，
// 后续写入成功或应用重启时回灌。避免关键安全事件只停留在内存或只剩 UI 警告。

@MainActor
final class AISecurityAuditSpool {

    static let shared = AISecurityAuditSpool()

    private let fileURL: URL
    private let lock = NSLock()
    nonisolated(unsafe) private(set) var lastFailure: String?

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            // 与数据库同目录；DEBUG 下 TERMFLOW_DB_DIR 也会隔离补写文件
            self.fileURL = URL.applicationSupportDir.appendingPathComponent("audit-spool.jsonl")
        }
        try? FileManager.default.createDirectory(at: self.fileURL.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
    }

    var path: String { fileURL.path }

    var count: Int {
        loadAll().count
    }

    /// 追加一条事件；返回是否成功写入补写文件
    @discardableResult
    func append(_ event: AISecurityAuditEvent) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        do {
            guard let data = try? JSONEncoder().encode(event) else {
                lastFailure = "审计补写事件编码失败"
                return false
            }
            var line = data
            line.append(0x0A)
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil,
                                               attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: fileURL)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: fileURL.path)
            lastFailure = nil
            return true
        } catch {
            lastFailure = "审计补写文件不可写"
            return false
        }
    }

    func loadAll() -> [AISecurityAuditEvent] {
        guard let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        return text.split(separator: "\n").compactMap { line in
            guard let lineData = line.data(using: .utf8) else { return nil }
            return try? decoder.decode(AISecurityAuditEvent.self, from: lineData)
        }
    }

    /// 用剩余未补写事件重写文件；空数组时删除文件
    func rewrite(_ events: [AISecurityAuditEvent]) {
        lock.lock()
        defer { lock.unlock() }
        if events.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
            return
        }
        let encoder = JSONEncoder()
        var data = Data()
        for event in events {
            if let line = try? encoder.encode(event) {
                data.append(line)
                data.append(0x0A)
            }
        }
        do {
            try data.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: fileURL.path)
            lastFailure = nil
        } catch {
            lastFailure = "审计补写文件重写失败"
        }
    }
}
