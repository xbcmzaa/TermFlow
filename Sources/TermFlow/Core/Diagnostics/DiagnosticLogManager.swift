import Foundation
import AppKit

// MARK: - TF-DIAGNOSTIC-LOGGING 统一诊断日志管理器
//
// 职责：级别过滤、结构化写入、关联 ID、按日期 + 大小轮转、总量控制、过期清理、统计。
// 约束：
//  - 所有磁盘 IO 在单串行队列执行，不阻塞主线程；
//  - 写入失败只置降级标记并停止后续写入，绝不递归记录日志；
//  - 日志目录：~/Library/Application Support/TermFlow/Logs/（测试环境自动落临时目录）。

final class DiagnosticLogManager: @unchecked Sendable {

    static let shared = DiagnosticLogManager()

    let config: DiagnosticLogConfig

    private let ioQueue = DispatchQueue(label: "com.termflow.diagnostic-log.io", qos: .utility)
    private let stateLock = NSLock()

    // 跨线程只读 / 加锁状态
    private var minimumLevel: DiagnosticLevel
    private var correlationMap: [UUID: String] = [:]
    private var didLogAppLaunch = false

    // 仅 ioQueue 访问
    private var fileHandle: FileHandle?
    private var currentDayKey = ""
    private var currentBytes = 0
    private var retainedOtherBytes: Int64 = 0
    private var prepared = false
    private var degraded = false

    private let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter
    }()

    init(config: DiagnosticLogConfig = .production()) {
        self.config = config
        self.minimumLevel = config.minimumLevel
    }

    // MARK: - 级别管理

    var currentMinimumLevel: DiagnosticLevel {
        stateLock.lock()
        defer { stateLock.unlock() }
        return minimumLevel
    }

    func setMinimumLevel(_ level: DiagnosticLevel) {
        stateLock.lock()
        minimumLevel = level
        stateLock.unlock()
    }

    // MARK: - 关联 ID

    /// 会话 UUID → 进程内随机匿名关联 ID（跨导出不可还原，重启后重新生成）。
    func correlationID(for key: UUID) -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        if let existing = correlationMap[key] { return existing }
        let identifier = "c-" + UUID().uuidString.lowercased()
        // 防止长期运行无限增长；超出后整体重建（仅影响旧会话的跨行关联）
        if correlationMap.count >= 4096 { correlationMap.removeAll(keepingCapacity: true) }
        correlationMap[key] = identifier
        return identifier
    }

    // MARK: - 写入

    func log(_ level: DiagnosticLevel,
             module: DiagnosticModule,
             event: String,
             message: String,
             errorCode: String? = nil,
             correlationKey: UUID? = nil,
             fields: [DiagnosticField] = []) {
        guard level >= currentMinimumLevel else { return }
        let correlationID = correlationKey.map { self.correlationID(for: $0) } ?? "-"
        let record = DiagnosticRecord(timestamp: Date(),
                                      level: level,
                                      module: module,
                                      event: event,
                                      message: message,
                                      errorCode: errorCode,
                                      correlationID: correlationID,
                                      fields: fields)
        ioQueue.async { [weak self] in
            self?.appendOnQueue(record)
        }
    }

    /// 应用启动事件：每个进程只记录一次，且仅在正式 App Bundle 下记录。
    func logAppLaunchOnce() {
        guard config.isAppBundle else { return }
        stateLock.lock()
        if didLogAppLaunch {
            stateLock.unlock()
            return
        }
        didLogAppLaunch = true
        stateLock.unlock()
        log(.info, module: .app, event: "app_launched",
            message: "TermFlow application started",
            fields: [.publicValue("app_version", config.appVersion)])
    }

    // MARK: - 统计 / 导出支持

    /// 等待此前所有写入落盘（导出前调用）。
    func flush() async {
        await withCheckedContinuation { continuation in
            ioQueue.async { continuation.resume() }
        }
    }

    func statistics() async -> DiagnosticLogStatistics {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                let files = Self.listLogFiles(in: self.config.directoryURL)
                let total = files.reduce(Int64(0)) { $0 + Self.fileSize($1) }
                continuation.resume(returning: DiagnosticLogStatistics(
                    fileCount: files.count,
                    totalBytes: total,
                    directoryURL: self.config.directoryURL
                ))
            }
        }
    }

    /// 读取当前全部日志文件快照（导出使用；已按队列顺序等待先前写入）。
    func snapshotFiles() async -> [DiagnosticLogFileSnapshot] {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                let files = Self.listLogFiles(in: self.config.directoryURL)
                var snapshots: [DiagnosticLogFileSnapshot] = []
                for url in files {
                    if let data = try? Data(contentsOf: url) {
                        snapshots.append(DiagnosticLogFileSnapshot(fileName: url.lastPathComponent,
                                                                   data: data))
                    }
                }
                continuation.resume(returning: snapshots)
            }
        }
    }

    /// 打开日志目录（不存在时先创建）。
    @MainActor
    func openLogDirectory() async {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                try? FileManager.default.createDirectory(at: self.config.directoryURL,
                                                         withIntermediateDirectories: true,
                                                         attributes: [.posixPermissions: 0o700])
                continuation.resume()
            }
        }
        NSWorkspace.shared.open(config.directoryURL)
    }

    // MARK: - 队列内实现

    private var currentFileURL: URL {
        config.directoryURL.appendingPathComponent(DiagnosticLogConfig.defaultCurrentFileName,
                                                   isDirectory: false)
    }

    private func appendOnQueue(_ record: DiagnosticRecord) {
        guard !degraded else { return }
        if !prepared {
            prepareOnQueue()
            guard !degraded else { return }
        }

        let now = Date()
        let dayKey = Self.dayKey(for: now)
        let line = jsonLine(for: record)
        let payload = Data((line + "\n").utf8)

        if dayKey != currentDayKey
            || (currentBytes > 0 && currentBytes + payload.count > config.maxFileSize) {
            rotateOnQueue(fallbackDate: now)
            guard !degraded else { return }
        }

        guard let handle = fileHandle else {
            degraded = true
            return
        }
        do {
            try handle.write(contentsOf: payload)
            currentBytes += payload.count
            // 超出总容量时立刻清理，保证目录占用受控（当前写入行最多造成一行瞬时超出）
            if retainedOtherBytes + Int64(currentBytes) > Int64(config.maxTotalSize) {
                cleanupOnQueue()
            }
        } catch {
            // 写失败：停止后续写入，绝不影响业务，也不递归记录
            degraded = true
            try? handle.close()
            fileHandle = nil
        }
    }

    private func prepareOnQueue() {
        guard !prepared else { return }
        prepared = true
        do {
            try FileManager.default.createDirectory(at: config.directoryURL,
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            degraded = true
            return
        }

        currentDayKey = Self.dayKey(for: Date())
        let fm = FileManager.default
        if fm.fileExists(atPath: currentFileURL.path) {
            let attributes = try? fm.attributesOfItem(atPath: currentFileURL.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            let modificationDate = (attributes?[.modificationDate] as? Date) ?? Date()
            currentBytes = size
            if Self.dayKey(for: modificationDate) != currentDayKey {
                rotateOnQueue(fallbackDate: modificationDate)
            } else {
                openCurrentForAppend()
            }
        } else {
            currentBytes = 0
            createCurrentFile()
        }
        cleanupOnQueue()
    }

    private func openCurrentForAppend() {
        do {
            let handle = try FileHandle(forWritingTo: currentFileURL)
            try handle.seekToEnd()
            fileHandle = handle
        } catch {
            degraded = true
        }
    }

    private func createCurrentFile() {
        let fm = FileManager.default
        guard fm.createFile(atPath: currentFileURL.path,
                            contents: nil,
                            attributes: [.posixPermissions: 0o600]) else {
            degraded = true
            return
        }
        openCurrentForAppend()
    }

    private func rotateOnQueue(fallbackDate: Date) {
        try? fileHandle?.close()
        fileHandle = nil

        let fm = FileManager.default
        if fm.fileExists(atPath: currentFileURL.path) {
            let attributes = try? fm.attributesOfItem(atPath: currentFileURL.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            let date = (attributes?[.modificationDate] as? Date) ?? fallbackDate
            if size > 0 {
                let stamp = Self.fileStamp(for: date)
                var target = config.directoryURL
                    .appendingPathComponent("\(DiagnosticLogConfig.filePrefix)\(stamp).log")
                var suffix = 2
                while fm.fileExists(atPath: target.path) {
                    target = config.directoryURL
                        .appendingPathComponent("\(DiagnosticLogConfig.filePrefix)\(stamp)-\(suffix).log")
                    suffix += 1
                }
                try? fm.moveItem(at: currentFileURL, to: target)
            } else {
                try? fm.removeItem(at: currentFileURL)
            }
        }

        currentBytes = 0
        currentDayKey = Self.dayKey(for: Date())
        createCurrentFile()
        cleanupOnQueue()
    }

    private func cleanupOnQueue() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-Double(config.retentionDays) * 86_400)
        var entries: [(url: URL, size: Int64, date: Date)] = []

        for url in Self.listLogFiles(in: config.directoryURL) {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.contentModificationDate ?? .distantPast
            if url.path != currentFileURL.path, date < cutoff {
                try? fm.removeItem(at: url)
                continue
            }
            entries.append((url, size, date))
        }

        var total = entries.reduce(Int64(0)) { $0 + $1.size }
        if total > Int64(config.maxTotalSize) {
            for entry in entries.sorted(by: { $0.date < $1.date }) {
                if total <= Int64(config.maxTotalSize) { break }
                if entry.url.path == currentFileURL.path { continue }
                try? fm.removeItem(at: entry.url)
                total -= entry.size
            }
        }
        retainedOtherBytes = max(0, total - Int64(currentBytes))
    }

    // MARK: - JSON 编码

    private func jsonLine(for record: DiagnosticRecord) -> String {
        var object: [String: Any] = [
            "timestamp": timestampFormatter.string(from: record.timestamp),
            "level": record.level.rawValue,
            "module": record.module.rawValue,
            "event": Self.safeToken(record.event, fallback: "unknown_event"),
            "message": DiagnosticLogRedactor.sanitizeText(record.message),
            "correlation_id": record.correlationID,
            "app_version": config.appVersion,
            "os_version": config.osVersion,
        ]
        if let errorCode = record.errorCode {
            object["error_code"] = Self.safeToken(errorCode, fallback: "unknown_error")
        }
        var fields: [String: String] = [:]
        for field in record.fields {
            guard Self.isSafeKey(field.key),
                  let value = DiagnosticLogRedactor.valueForWrite(field) else { continue }
            fields[field.key] = value
        }
        if !fields.isEmpty {
            object["fields"] = fields
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            // 编码失败：写入最小安全记录，保留关联性（仍不包含任何原始字段）
            return "{\"timestamp\":\"\(timestampFormatter.string(from: record.timestamp))\","
                + "\"level\":\"\(record.level.rawValue)\",\"module\":\"\(record.module.rawValue)\","
                + "\"event\":\"encode_fallback\",\"message\":\"log record encoding failed\","
                + "\"correlation_id\":\"\(record.correlationID)\","
                + "\"app_version\":\"\(config.appVersion)\",\"os_version\":\"\(config.osVersion)\"}"
        }
        return text
    }

    private static func safeToken(_ value: String, fallback: String) -> String {
        guard (1...64).contains(value.count),
              value.range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil else {
            return fallback
        }
        return value
    }

    private static func isSafeKey(_ value: String) -> Bool {
        (1...64).contains(value.count)
            && value.range(of: "^[a-z0-9_]+$", options: .regularExpression) != nil
    }

    // MARK: - 文件系统辅助

    private static func listLogFiles(in directory: URL) -> [URL] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls.filter {
            $0.lastPathComponent.hasPrefix(DiagnosticLogConfig.filePrefix)
                && $0.pathExtension == "log"
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private static func fileSize(_ url: URL) -> Int64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    private static func dayKey(for date: Date) -> String {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d",
                      components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }

    private static func fileStamp(for date: Date) -> String {
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second], from: date
        )
        return String(format: "%04d-%02d-%02d-%02d%02d%02d",
                      components.year ?? 0, components.month ?? 0, components.day ?? 0,
                      components.hour ?? 0, components.minute ?? 0, components.second ?? 0)
    }
}

// MARK: - 各模块统一入口

enum DiagnosticLog {
    static var manager: DiagnosticLogManager { .shared }

    static func log(_ level: DiagnosticLevel,
                    module: DiagnosticModule,
                    event: String,
                    message: String,
                    errorCode: String? = nil,
                    correlation: UUID? = nil,
                    fields: [DiagnosticField] = []) {
        manager.log(level, module: module, event: event, message: message,
                    errorCode: errorCode, correlationKey: correlation, fields: fields)
    }

    static func debug(_ module: DiagnosticModule, event: String, message: String,
                      errorCode: String? = nil, correlation: UUID? = nil,
                      fields: [DiagnosticField] = []) {
        log(.debug, module: module, event: event, message: message,
            errorCode: errorCode, correlation: correlation, fields: fields)
    }

    static func info(_ module: DiagnosticModule, event: String, message: String,
                     errorCode: String? = nil, correlation: UUID? = nil,
                     fields: [DiagnosticField] = []) {
        log(.info, module: module, event: event, message: message,
            errorCode: errorCode, correlation: correlation, fields: fields)
    }

    static func notice(_ module: DiagnosticModule, event: String, message: String,
                       errorCode: String? = nil, correlation: UUID? = nil,
                       fields: [DiagnosticField] = []) {
        log(.notice, module: module, event: event, message: message,
            errorCode: errorCode, correlation: correlation, fields: fields)
    }

    static func warning(_ module: DiagnosticModule, event: String, message: String,
                        errorCode: String? = nil, correlation: UUID? = nil,
                        fields: [DiagnosticField] = []) {
        log(.warning, module: module, event: event, message: message,
            errorCode: errorCode, correlation: correlation, fields: fields)
    }

    static func error(_ module: DiagnosticModule, event: String, message: String,
                      errorCode: String? = nil, correlation: UUID? = nil,
                      fields: [DiagnosticField] = []) {
        log(.error, module: module, event: event, message: message,
            errorCode: errorCode, correlation: correlation, fields: fields)
    }

    static func critical(_ module: DiagnosticModule, event: String, message: String,
                         errorCode: String? = nil, correlation: UUID? = nil,
                         fields: [DiagnosticField] = []) {
        log(.critical, module: module, event: event, message: message,
            errorCode: errorCode, correlation: correlation, fields: fields)
    }

    static func appLaunch() {
        manager.logAppLaunchOnce()
    }
}
