import Foundation
import XCTest
@testable import TermFlow

/// 性能基准：日志目录扫描、回放读取与 ANSI 清洗。
/// 用 `swift test --filter PerformanceTests` 运行，输出各用例墙钟均值。
final class PerformanceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-perf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// 构造 N 条 SSH 日志（.log + .json sidecar），模拟长期使用后的目录规模。
    private func makeLogs(_ count: Int) throws {
        let fm = FileManager.default
        let body = String(repeating: "line of terminal output\n", count: 64)
        for i in 0..<count {
            let dir = root.appendingPathComponent(
                "SSH/host\(i % 40)-\(String(format: "%08x", i))/", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let log = dir.appendingPathComponent(
                "2026-11-30T10-\(String(format: "%02d", i % 60))-\(String(format: "%02d", i % 60)).log")
            try Data(body.utf8).write(to: log)
            var config = SessionConfig()
            config.proto = .ssh
            config.host = "10.0.0.\(i % 250)"
            config.username = "user\(i % 12)"
            config.name = "host\(i % 40)"
            ConnectionLogArchive.writeSessionMetadata(for: log, config: config,
                                                      startedAt: Date(timeIntervalSince1970: 1_800_000_000 + Double(i)))
            ConnectionLogArchive.finalizeSessionMetadata(for: log, endedAt: Date(timeIntervalSince1970: 1_800_000_100 + Double(i)))
        }
    }

    /// 全目录扫描：日志页每次刷新都会走这里。
    func testScanLargeDirectory() throws {
        try makeLogs(1500)
        // 预热一次，避免把首次磁盘缓存未命中算进均值
        _ = ConnectionLogArchive.scan(directory: root)
        measure(metrics: [XCTClockMetric()]) {
            let entries = ConnectionLogArchive.scan(directory: root)
            XCTAssertEqual(entries.count, 1500)
        }
    }

    /// 回放读取：8MB 上限内的整文件读取 + ANSI 清洗。
    func testReplayLoaderThroughput() throws {
        let file = root.appendingPathComponent("huge.log")
        var data = Data()
        let chunk = Data("hello \u{1B}[31mred\u{1B}[0m line\r\n".utf8)
        while data.count < 8 * 1024 * 1024 { data.append(chunk) }
        try data.write(to: file)

        _ = try ConnectionLogReplayLoader.load(url: file)
        measure(metrics: [XCTClockMetric()]) {
            _ = try? ConnectionLogReplayLoader.load(url: file)
        }
    }

    /// ANSI 清洗吞吐：日志回放前对整段字节做一次。
    func testSanitizerThroughput() {
        var raw = Data()
        let chunk = Data("output \u{1B}[32mgreen\u{1B}[0m \u{1B}[2Jmotion\r\n".utf8)
        while raw.count < 8 * 1024 * 1024 { raw.append(chunk) }
        _ = TerminalLogSanitizer.sanitize(raw)
        measure(metrics: [XCTClockMetric()]) {
            _ = TerminalLogSanitizer.sanitize(raw)
        }
    }
}
