import Foundation

/// IronRDP 会话时间线（诊断用，不参与渲染/协议决策）。
///
/// 输出到 `~/Library/Application Support/TermFlow/Logs/rdp-pipeline-<时间戳>.log`：
/// - 每行前缀 = 自本进程首次写入起的毫秒数；方括号内是来源（rust/swift/metal）；
/// - Rust 侧的 `timeline t+…ms …` 阶段日志、Swift 侧状态/首帧/取帧/上传耗时都会落盘；
/// - 默认开启（单文件、量很小：阶段约十余行，帧事件仅在 TERMFLOW_IRON_TIMELINE 未关时记录）。
///   可用 `TERMFLOW_IRON_TIMELINE=0` 关闭。
public enum RDPIronTimeline {
    public static var isEnabled: Bool {
        ProcessInfo.processInfo.environment["TERMFLOW_IRON_TIMELINE"] != "0"
    }

    /// 供 UI/日志展示：本次进程的时间线文件路径（nil = 不可写）。
    public static let filePath: String? = fileURL?.path

    private static let started = Date()
    private static let lock = NSLock()
    // 由 lock 保护；Swift 并发检查无法推断，显式标记。
    nonisolated(unsafe) private static var handle: FileHandle?

    private static let fileURL: URL? = {
        let fm = FileManager.default
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = base.appendingPathComponent("TermFlow/Logs", isDirectory: true)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: Date())
        return directory.appendingPathComponent("rdp-pipeline-\(stamp).log")
    }()

    /// 线程安全追加一行。已关闭时零开销返回。
    public static func append(_ category: String, _ message: String) {
        guard isEnabled else { return }
        let elapsedMs = Date().timeIntervalSince(started) * 1000
        let line = String(format: "%.1fms [%@] %@\n", elapsedMs, category, message)
        lock.lock()
        defer { lock.unlock() }
        if handle == nil, let fileURL {
            if !FileManager.default.fileExists(atPath: fileURL.path) {
                FileManager.default.createFile(atPath: fileURL.path, contents: nil)
            }
            handle = try? FileHandle(forWritingTo: fileURL)
            handle?.seekToEndOfFile()
        }
        if let handle, let data = line.data(using: .utf8) {
            handle.write(data)
        }
    }
}
