import AVFoundation
import XCTest
@testable import TermFlow

/// 连接日志 / 截图 / 录屏的纯文件与编码路径测试（不启动真实 RDP 会话）。
final class SessionLoggingTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlowLogTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testSafeSegmentStripsPathAndControlCharacters() {
        XCTAssertEqual(ConnectionLogStore.safeSegment("Office / PC", fallback: "session"),
                       "Office _ PC")
        let pathLike = ConnectionLogStore.safeSegment("../../etc/passwd", fallback: "session")
        XCTAssertFalse(pathLike.contains("/"), "不得保留路径分隔符")
        XCTAssertFalse(pathLike.isEmpty)
        XCTAssertEqual(ConnectionLogStore.safeSegment("  ", fallback: "session"), "session")
        XCTAssertEqual(ConnectionLogStore.safeSegment("a\u{0}b", fallback: "session"), "a_b")
        XCTAssertLessThanOrEqual(
            ConnectionLogStore.safeSegment(String(repeating: "x", count: 100), fallback: "s").count,
            48)
    }

    func testPruneExpiredAndCapacityKeepsActiveFiles() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let now = Date()

        func makeFile(_ name: String, ageDays: Double, bytes: Int) -> URL {
            let url = root.appendingPathComponent(name)
            try? Data(repeating: 0x41, count: bytes).write(to: url)
            try? fm.setAttributes(
                [.modificationDate: now.addingTimeInterval(-ageDays * 24 * 60 * 60)],
                ofItemAtPath: url.path)
            return url
        }

        let expired = makeFile("old.log", ageDays: 40, bytes: 10)
        let activeExpired = makeFile("active.log", ageDays: 40, bytes: 10)
        _ = makeFile("new.log", ageDays: 1, bytes: 10)
        let large1 = makeFile("a-large.mp4", ageDays: 3, bytes: 400)
        let large2 = makeFile("b-large.mp4", ageDays: 2, bytes: 400)

        let deleted = ConnectionLogStore.prune(
            directory: root, retentionDays: 30,
            maxBytes: 500, activePaths: [activeExpired.path], now: now)

        XCTAssertGreaterThanOrEqual(deleted, 2)
        XCTAssertFalse(fm.fileExists(atPath: expired.path), "超过保留天数应删除")
        XCTAssertTrue(fm.fileExists(atPath: activeExpired.path), "活跃文件不得删除")
        XCTAssertFalse(fm.fileExists(atPath: large1.path), "容量超限时先删最旧")
        XCTAssertTrue(fm.fileExists(atPath: large2.path))
    }

    func testTextLoggerWritesBytesWithPrivatePermissions() throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("session.log")
        let logger = try SessionTextLogger(url: url)
        let bytes = Array("hello \u{1B}[31mred\u{1B}[0m\n".utf8)
        logger.append(bytes)

        let finished = expectation(description: "logger finished")
        logger.finish { finished.fulfill() }
        wait(for: [finished], timeout: 3)

        XCTAssertEqual(try Data(contentsOf: url), Data(bytes))
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(permissions & 0o777, 0o600)
    }

    func testPNGEncodesBGRAFrame() throws {
        let width = 4, height = 2
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            pixels[index] = 0x20   // B
            pixels[index + 1] = 0x80 // G
            pixels[index + 2] = 0xE0 // R
            pixels[index + 3] = 0xFF // A
        }
        let png = try XCTUnwrap(RDPFrameImage.pngData(
            width: width, height: height, stride: width * 4, data: Data(pixels)))
        XCTAssertEqual(Array(png.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        let image = try XCTUnwrap(RDPFrameImage.makeCGImage(
            data: Data(pixels), width: width, height: height, stride: width * 4))
        XCTAssertEqual(image.width, width)
        XCTAssertEqual(image.height, height)
    }

    func testVideoRecorderWritesMP4FromSyntheticFrames() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let finalURL = root.appendingPathComponent("test.mp4")
        let partURL = URL(fileURLWithPath: finalURL.path + ".part")
        let recorder = RDPVideoRecorder(partURL: partURL, finalURL: finalURL)

        let width = 65, height = 65, bytesPerRow = 65 * 4
        let start = CACurrentMediaTime()
        for frame in 0..<4 {
            var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
            for index in 0..<pixels.count where index % 4 == 0 {
                pixels[index] = UInt8(40 * frame)
                pixels[index + 1] = 120
                pixels[index + 2] = 200
                pixels[index + 3] = 255
            }
            recorder.append(data: Data(pixels), width: width, height: height,
                            stride: bytesPerRow, hostTime: start + Double(frame) / 30.0)
        }

        let outcome: (URL?, String?) = await withCheckedContinuation { continuation in
            recorder.finish { result in
                switch result {
                case .success(let (url, stats)):
                    XCTAssertEqual(stats.frames, 4)
                    XCTAssertEqual(stats.width, 64, "H.264 奇数宽高应内缩到偶数")
                    continuation.resume(returning: (url, nil))
                case .failure(let error):
                    continuation.resume(returning: (nil, error.localizedDescription))
                }
            }
        }

        let url = try XCTUnwrap(outcome.0, "录制失败：\(outcome.1 ?? "unknown")")
        XCTAssertEqual(url.pathExtension, "mp4")
        XCTAssertFalse(FileManager.default.fileExists(atPath: partURL.path))
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber
        XCTAssertGreaterThan(size?.intValue ?? 0, 1000)

        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0)
    }

    /// 录制开销观察：1080p 逐帧内存拷贝 + 硬件 H.264 编码（不参与通过/失败阈值判断）。
    func testRecordingOverhead1080p() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let finalURL = root.appendingPathComponent("bench.mp4")
        let partURL = URL(fileURLWithPath: finalURL.path + ".part")
        let recorder = RDPVideoRecorder(partURL: partURL, finalURL: finalURL)

        let width = 1920, height = 1080, bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 96, count: bytesPerRow * height)
        let frameCount = 20
        let start = CACurrentMediaTime()
        var copyMs = 0.0
        for frame in 0..<frameCount {
            pixels[0] = UInt8(frame)
            let copyStart = CACurrentMediaTime()
            let data = Data(pixels)
            copyMs += (CACurrentMediaTime() - copyStart) * 1000
            recorder.append(data: data, width: width, height: height,
                            stride: bytesPerRow, hostTime: start + Double(frame) / 30.0)
        }

        let stats: RDPRecordingStats? = await withCheckedContinuation { continuation in
            recorder.finish { result in
                if case .success(let (_, stats)) = result {
                    continuation.resume(returning: stats)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
        let result = try XCTUnwrap(stats)
        let wallMs = (CACurrentMediaTime() - start) * 1000
        print("RDP_RECORD_BENCH frames=\(result.frames) copy_ms=\(String(format: "%.2f", copyMs / Double(frameCount))) "
              + "encode_ms=\(String(format: "%.2f", result.averageEncodeMs)) "
              + "wall_ms=\(String(format: "%.1f", wallMs))")
        XCTAssertEqual(result.frames, frameCount)
    }
}
