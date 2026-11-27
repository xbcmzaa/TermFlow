import Testing
import Foundation
@testable import TermFlow

// MARK: - TF-DIAGNOSTIC-LOGGING 自动化测试
//
// 覆盖：级别过滤、结构化写入、关联 ID 稳定性、轮转、保留/容量清理、
// 并发写入、写入失败降级、独立脱敏器、导出 ZIP 内容安全。
// 全部使用临时目录，不触碰真实用户日志与凭证。

private func makeTemporaryLogDirectory() -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("TFDiagnosticTests-\(UUID().uuidString)", isDirectory: true)
}

private func makeManager(directory: URL,
                         minimumLevel: DiagnosticLevel = .debug,
                         maxFileSize: Int = 1_048_576,
                         maxTotalSize: Int = 10_485_760,
                         retentionDays: Int = 7) -> DiagnosticLogManager {
    let config = DiagnosticLogConfig(directoryURL: directory,
                                     minimumLevel: minimumLevel,
                                     maxFileSize: maxFileSize,
                                     maxTotalSize: maxTotalSize,
                                     retentionDays: retentionDays,
                                     appVersion: "0.0.0-test",
                                     osVersion: "macOS test",
                                     isAppBundle: false)
    return DiagnosticLogManager(config: config)
}

private func logFiles(in directory: URL) -> [URL] {
    let urls = (try? FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]
    )) ?? []
    return urls.filter {
        $0.lastPathComponent.hasPrefix(DiagnosticLogConfig.filePrefix) && $0.pathExtension == "log"
    }
    .sorted { $0.lastPathComponent < $1.lastPathComponent }
}

private func readLogLines(in directory: URL) -> [String] {
    logFiles(in: directory).flatMap { url -> [String] in
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
    }
}

private func jsonObject(from line: String) -> [String: Any]? {
    guard let data = line.data(using: .utf8) else { return nil }
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
}

private func cleanup(_ directory: URL) {
    try? FileManager.default.removeItem(at: directory)
}

// MARK: - 基础功能

@Test("级别过滤：生产默认 INFO，DEBUG 不落盘")
func diagnosticLevelFiltering() async {
    let dir = makeTemporaryLogDirectory()
    defer { cleanup(dir) }
    let manager = makeManager(directory: dir, minimumLevel: .info)

    manager.log(.debug, module: .ssh, event: "debug_event", message: "debug message")
    manager.log(.info, module: .ssh, event: "info_event", message: "info message")
    manager.log(.error, module: .ssh, event: "error_event", message: "error message")

    await manager.flush()

    let lines = readLogLines(in: dir)
    #expect(lines.count == 2)
    let events = lines.compactMap { jsonObject(from: $0)?["event"] as? String }
    #expect(events.contains("info_event"))
    #expect(events.contains("error_event"))
    #expect(!events.contains("debug_event"))
}

@Test("结构化字段写入并按敏感性脱敏")
func diagnosticStructuredFieldRedaction() async {
    let dir = makeTemporaryLogDirectory()
    defer { cleanup(dir) }
    let manager = makeManager(directory: dir)

    manager.log(.info, module: .ssh, event: "test_event",
                message: "contact alice@example.com from 10.20.30.40 at /Users/alice/secret.txt password=hunter2",
                errorCode: "connection_timeout",
                correlationKey: UUID(),
                fields: [
                    .secret("token", "super-secret-token"),
                    .hostName("host", "db.internal.example.com"),
                    .userName("username", "alice"),
                    .localPath("path", "/Users/alice/private/data.db"),
                    .fileName("filename", "private-report.pdf"),
                    .count("attempt", 3),
                ])
    await manager.flush()

    guard let line = readLogLines(in: dir).first,
          let object = jsonObject(from: line),
          let fields = object["fields"] as? [String: String],
          let message = object["message"] as? String else {
        Issue.record("未读到结构化日志")
        return
    }

    #expect(fields["token"] == "[REDACTED]")
    #expect(fields["host"] == "[HOST]")
    #expect(fields["username"] == "[USER]")
    #expect(fields["path"] == "[PATH]")
    #expect(fields["filename"] == "[FILE]")
    #expect(fields["attempt"] == "3")
    #expect(object["error_code"] as? String == "connection_timeout")
    #expect(!message.contains("alice@example.com"))
    #expect(!message.contains("10.20.30.40"))
    #expect(!message.contains("/Users/alice"))
    #expect(!message.contains("hunter2"))
    #expect(message.contains("[EMAIL]"))
    #expect(message.contains("[IP]"))
    #expect(message.contains("[LOCAL_PATH]"))
}

@Test("关联 ID 在同一会话内稳定，不同会话不同")
func diagnosticCorrelationIDStability() async {
    let dir = makeTemporaryLogDirectory()
    defer { cleanup(dir) }
    let manager = makeManager(directory: dir)
    let first = UUID()
    let second = UUID()

    manager.log(.info, module: .ssh, event: "a", message: "a", correlationKey: first)
    manager.log(.info, module: .ssh, event: "b", message: "b", correlationKey: first)
    manager.log(.info, module: .ssh, event: "c", message: "c", correlationKey: second)
    await manager.flush()

    let ids = readLogLines(in: dir).compactMap { jsonObject(from: $0)?["correlation_id"] as? String }
    #expect(ids.count == 3)
    #expect(ids[0] == ids[1])
    #expect(ids[0] != ids[2])
    #expect(ids[0].hasPrefix("c-"))
}

@Test("按大小轮转并保留 current 文件")
func diagnosticRotationBySize() async {
    let dir = makeTemporaryLogDirectory()
    defer { cleanup(dir) }
    let manager = makeManager(directory: dir, maxFileSize: 400, maxTotalSize: 10_485_760)

    for index in 0..<20 {
        manager.log(.info, module: .sftp, event: "rotate_event",
                    message: "rotation payload \(index) \(String(repeating: "x", count: 80))")
    }
    await manager.flush()

    let files = logFiles(in: dir)
    #expect(files.count > 1)
    #expect(files.contains { $0.lastPathComponent == DiagnosticLogConfig.defaultCurrentFileName })
    #expect(readLogLines(in: dir).count == 20)
}

@Test("过期日志按保留天数清理")
func diagnosticRetentionCleanup() async throws {
    let dir = makeTemporaryLogDirectory()
    defer { cleanup(dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let oldFile = dir.appendingPathComponent("diagnostic-2000-01-01-000000.log")
    try Data("old\n".utf8).write(to: oldFile)
    let oldDate = Date().addingTimeInterval(-30 * 86_400)
    try FileManager.default.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldFile.path)

    let manager = makeManager(directory: dir, retentionDays: 7)
    manager.log(.info, module: .app, event: "trigger", message: "trigger cleanup")
    await manager.flush()

    #expect(!FileManager.default.fileExists(atPath: oldFile.path))
}

@Test("总容量超限时优先删除最旧日志")
func diagnosticTotalSizeCap() async throws {
    let dir = makeTemporaryLogDirectory()
    defer { cleanup(dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

    let older = dir.appendingPathComponent("diagnostic-2026-01-01-000000.log")
    let newer = dir.appendingPathComponent("diagnostic-2026-01-02-000000.log")
    try Data(repeating: 0x41, count: 400).write(to: older)
    try Data(repeating: 0x42, count: 400).write(to: newer)
    let now = Date()
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-7200)],
                                          ofItemAtPath: older.path)
    try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3600)],
                                          ofItemAtPath: newer.path)

    let manager = makeManager(directory: dir, maxFileSize: 1_048_576,
                              maxTotalSize: 500, retentionDays: 7)
    manager.log(.info, module: .app, event: "trigger", message: "trigger cap")
    await manager.flush()

    #expect(!FileManager.default.fileExists(atPath: older.path))
    let stats = await manager.statistics()
    #expect(stats.totalBytes <= 500)
}

@Test("并发写入安全且不丢行")
func diagnosticConcurrentWrites() async {
    let dir = makeTemporaryLogDirectory()
    defer { cleanup(dir) }
    let manager = makeManager(directory: dir)
    let taskCount = 40
    let perTask = 10

    await withTaskGroup(of: Void.self) { group in
        for task in 0..<taskCount {
            group.addTask {
                for index in 0..<perTask {
                    manager.log(.info, module: .transfer, event: "concurrent_event",
                                message: "task \(task) item \(index)")
                }
            }
        }
        await group.waitForAll()
    }
    await manager.flush()

    let lines = readLogLines(in: dir)
    #expect(lines.count == taskCount * perTask)
    #expect(lines.allSatisfy { jsonObject(from: $0) != nil })
}

@Test("目录不可用时写入失败不影响调用方")
func diagnosticWriteFailureDegradesSilently() async throws {
    let dir = makeTemporaryLogDirectory()
    defer { cleanup(dir) }
    // 用同名普通文件占住目录路径，使 createDirectory 失败
    try Data("not a directory".utf8).write(to: dir)

    let manager = makeManager(directory: dir)
    manager.log(.error, module: .app, event: "should_not_crash", message: "no crash")
    await manager.flush()

    let stats = await manager.statistics()
    #expect(stats.fileCount == 0)
}

// MARK: - 独立脱敏器

@Test("脱敏器替换密码、Token、邮箱、IP、路径与私钥")
func redactorRemovesSensitiveContent() {
    let redactor = DiagnosticLogRedactor()
    let line = """
    {"timestamp":"2026-11-27T10:00:00Z","level":"INFO","module":"SSH","event":"test","message":"contact bob@corp.example.com from 10.1.2.3 and 192.168.1.9 at /Users/bob/secret.txt password=hunter2 -----BEGIN RSA PRIVATE KEY----- MIIEow -----END RSA PRIVATE KEY-----","correlation_id":"c-12345678-1234-1234-1234-123456789abc","app_version":"0.40.1","os_version":"macOS 26.0","fields":{"token":"abc123456789","host":"db.internal","user":"bob","path":"/home/bob/x","file":"secret.pdf"}}
    """
    guard let redacted = redactor.redactLine(line),
          let object = jsonObject(from: redacted),
          let message = object["message"] as? String,
          let fields = object["fields"] as? [String: String] else {
        Issue.record("脱敏输出不可解析")
        return
    }

    #expect(!message.contains("bob@corp.example.com"))
    #expect(!message.contains("10.1.2.3"))
    #expect(!message.contains("192.168.1.9"))
    #expect(!message.contains("/Users/bob"))
    #expect(!message.contains("hunter2"))
    #expect(!message.contains("MIIEow"))
    #expect(message.contains("[EMAIL]"))
    #expect(message.contains("[IP]"))
    #expect(message.contains("[LOCAL_PATH]"))
    #expect(message.contains("[REDACTED_PRIVATE_KEY]"))

    #expect(fields["token"] == "[REDACTED]")
    #expect(fields["host"] == "host-1")
    #expect(fields["user"] == "user-1")
    #expect(fields["path"] == "path-1")
    #expect(fields["file"] == "file-1")
    #expect(object["correlation_id"] as? String == "c-12345678-1234-1234-1234-123456789abc")
}

@Test("脱敏器对无法解析或字段非法的行直接丢弃")
func redactorFailsClosed() {
    let redactor = DiagnosticLogRedactor()
    #expect(redactor.redactLine("not json") == nil)
    #expect(redactor.redactLine("{\"foo\":1}") == nil)
    #expect(redactor.redactLine("""
    {"timestamp":"2026-11-27T10:00:00Z","level":"PWNED","module":"SSH","event":"test","message":"x","correlation_id":"c-12345678-1234-1234-1234-123456789abc","app_version":"1","os_version":"1"}
    """) == nil)
}

@Test("匿名映射仅在单次导出范围有效")
func redactorAnonymousMappingScope() {
    let first = DiagnosticLogRedactor()
    let lineA = """
    {"timestamp":"2026-11-27T10:00:00Z","level":"INFO","module":"SSH","event":"test","message":"x","correlation_id":"c-12345678-1234-1234-1234-123456789abc","app_version":"1","os_version":"1","fields":{"host":"db.internal","user":"alice","path":"/home/alice","file":"a.txt"}}
    """
    let lineB = lineA.replacingOccurrences(of: "db.internal", with: "other.internal")
        .replacingOccurrences(of: "alice", with: "bob")
        .replacingOccurrences(of: "/home/alice", with: "/home/bob")
        .replacingOccurrences(of: "a.txt", with: "b.txt")

    let firstA = jsonObject(from: first.redactLine(lineA) ?? "")?["fields"] as? [String: String]
    let firstB = jsonObject(from: first.redactLine(lineB) ?? "")?["fields"] as? [String: String]
    #expect(firstA?["host"] == "host-1")
    #expect(firstB?["host"] == "host-2")
    #expect(firstA?["user"] == "user-1")
    #expect(firstB?["user"] == "user-2")

    let second = DiagnosticLogRedactor()
    let secondA = jsonObject(from: second.redactLine(lineA) ?? "")?["fields"] as? [String: String]
    #expect(secondA?["host"] == "host-1")
}

@Test("敏感键即使值不含规则特征也强制替换")
func redactorSensitiveKeyAlwaysRedacted() {
    let redactor = DiagnosticLogRedactor()
    let line = """
    {"timestamp":"2026-11-27T10:00:00Z","level":"INFO","module":"AI","event":"test","message":"x","correlation_id":"c-12345678-1234-1234-1234-123456789abc","app_version":"1","os_version":"1","fields":{"password":"plain","api_key":"plain","authorization":"plain"}}
    """
    guard let redacted = redactor.redactLine(line),
          let fields = jsonObject(from: redacted)?["fields"] as? [String: String] else {
        Issue.record("脱敏输出不可解析")
        return
    }
    #expect(fields["password"] == "[REDACTED]")
    #expect(fields["api_key"] == "[REDACTED]")
    #expect(fields["authorization"] == "[REDACTED]")
}

// MARK: - 导出

@Test("导出 ZIP 含三件套且不含敏感原文")
func diagnosticExportArchiveIsRedacted() async throws {
    let dir = makeTemporaryLogDirectory()
    defer { cleanup(dir) }
    let manager = makeManager(directory: dir)

    manager.log(.info, module: .ssh, event: "safe_event", message: "plain lifecycle message")
    manager.log(.error, module: .sftp, event: "sensitive_event",
                message: "alice@example.com 10.1.2.3 /Users/alice/secret.txt password=hunter2",
                errorCode: "operation_failed")
    await manager.flush()

    // 直接注入一条损坏行，验证导出时丢弃而不是回退原文
    let crafted = dir.appendingPathComponent("diagnostic-crafted.log")
    try Data("this-is-not-json\n".utf8).write(to: crafted)

    let exporter = DiagnosticLogExporter(manager: manager)
    let payload = try await exporter.makeRedactedArchive()
    defer { try? FileManager.default.removeItem(at: payload.archiveURL.deletingLastPathComponent()) }

    #expect(FileManager.default.fileExists(atPath: payload.archiveURL.path))
    #expect(payload.droppedLineCount >= 1)

    let extractDir = makeTemporaryLogDirectory()
    defer { cleanup(extractDir) }
    try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

    let ditto = Process()
    ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
    ditto.arguments = ["-x", "-k", payload.archiveURL.path, extractDir.path]
    try ditto.run()
    ditto.waitUntilExit()
    #expect(ditto.terminationStatus == 0)

    let folder = extractDir.appendingPathComponent("TermFlow-Diagnostic-Logs", isDirectory: true)
    let logURL = folder.appendingPathComponent("diagnostic.log")
    let infoURL = folder.appendingPathComponent("app-info.json")
    let readmeURL = folder.appendingPathComponent("README.txt")
    #expect(FileManager.default.fileExists(atPath: logURL.path))
    #expect(FileManager.default.fileExists(atPath: infoURL.path))
    #expect(FileManager.default.fileExists(atPath: readmeURL.path))

    let exported = try String(contentsOf: logURL, encoding: .utf8)
    #expect(!exported.contains("alice@example.com"))
    #expect(!exported.contains("10.1.2.3"))
    #expect(!exported.contains("/Users/alice"))
    #expect(!exported.contains("hunter2"))
    #expect(!exported.contains("this-is-not-json"))
    #expect(exported.contains("[EMAIL]"))
    #expect(exported.contains("[IP]"))

    let infoText = try String(contentsOf: infoURL, encoding: .utf8)
    #expect(!infoText.contains("alice"))
    #expect(infoText.contains("app_version"))
    #expect(infoText.contains("os_version"))
}

// MARK: - 性能基准（真实测量，仅用于报告，不作为严格性能断言）

@Test("高并发写入入队延迟与落盘吞吐基准")
func diagnosticWriteLatencyBenchmark() async {
    let dir = makeTemporaryLogDirectory()
    defer { cleanup(dir) }
    let manager = makeManager(directory: dir,
                              maxFileSize: 5 * 1024 * 1024,
                              maxTotalSize: 50 * 1024 * 1024)
    let count = 2_000
    let clock = ContinuousClock()

    let enqueueStart = clock.now
    for index in 0..<count {
        manager.log(.info, module: .sftp, event: "bench_event",
                    message: "benchmark payload \(index)")
    }
    let enqueueDuration = clock.now - enqueueStart

    let flushStart = clock.now
    await manager.flush()
    let flushDuration = clock.now - flushStart

    let lines = readLogLines(in: dir)
    print("DIAG_BENCH enqueue=\(enqueueDuration) flush=\(flushDuration) count=\(count) lines=\(lines.count)")
    #expect(lines.count == count)
    #expect(enqueueDuration < .seconds(2))
    #expect(flushDuration < .seconds(10))
}
