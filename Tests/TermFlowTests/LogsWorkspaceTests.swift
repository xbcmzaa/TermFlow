import AppKit
import SwiftUI
import XCTest
@testable import TermFlow

final class LogsWorkspaceTests: XCTestCase {
    func testNotesEntryIsBeforeLogsInRail() throws {
        let items = RailItem.allCases
        let notes = try XCTUnwrap(items.firstIndex(of: .notes))
        let logs = try XCTUnwrap(items.firstIndex(of: .logs))
        XCTAssertLessThan(notes, logs, "笔记应排在日志上面，日志位于其下方")
        XCTAssertEqual(RailItem.notes.label, "笔记")
        XCTAssertEqual(RailItem.logs.label, "日志")
    }

    func testSanitizerKeepsTextAndColorButDropsScreenControl() {
        let raw = "hello \u{1B}[31mred\u{1B}[0m\n"
            + "\u{1B}[2J\u{1B}[Hoverwritten\r\n"
            + "\u{1B}]0;title\u{07}done\n"
        let output = String(decoding: TerminalLogSanitizer.sanitize(Data(raw.utf8)),
                            as: UTF8.self)
        XCTAssertTrue(output.contains("hello \u{1B}[31mred\u{1B}[0m\n"))
        XCTAssertTrue(output.contains("overwritten"))
        XCTAssertTrue(output.contains("done"))
        XCTAssertFalse(output.contains("[2J"))
        XCTAssertFalse(output.contains("[H"))
        XCTAssertFalse(output.contains("title"))
    }

    func testScanReadsSidecarMetadataAndFallsBackWithoutIt() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tf-logs-\(UUID().uuidString)")
        let sshDir = root.appendingPathComponent("SSH/MyServer-12345678", isDirectory: true)
        let rdpDir = root.appendingPathComponent("RDP/MyDesktop-deadbeef", isDirectory: true)
        try fm.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: rdpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let logURL = sshDir.appendingPathComponent("2026-11-30T10-20-30.log")
        try Data("hello\n".utf8).write(to: logURL)
        var config = SessionConfig()
        config.proto = .ssh
        config.host = "10.0.0.8"
        config.port = 2222
        config.username = "alice"
        config.name = "MyServer"
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        ConnectionLogArchive.writeSessionMetadata(for: logURL, config: config, startedAt: start)
        ConnectionLogArchive.finalizeSessionMetadata(for: logURL, endedAt: start.addingTimeInterval(125))

        let rdpURL = rdpDir.appendingPathComponent("2026-11-29T08-00-00.mp4")
        try Data(repeating: 0, count: 64).write(to: rdpURL)

        let entries = ConnectionLogArchive.scan(directory: root, fileManager: fm)
        XCTAssertEqual(entries.count, 2)

        let log = try XCTUnwrap(entries.first { $0.kind == .terminal })
        XCTAssertEqual(log.displayName, "MyServer")
        XCTAssertEqual(log.host, "10.0.0.8")
        XCTAssertEqual(log.username, "alice")
        XCTAssertEqual(log.duration ?? 0, 125, accuracy: 0.1)
        XCTAssertFalse(log.saved)

        let rdp = try XCTUnwrap(entries.first { $0.kind == .remoteDesktop })
        XCTAssertEqual(rdp.displayName, "MyDesktop")
        XCTAssertEqual(rdp.byteSize, 64)
    }

    func testSavedFlagAndDeleteRoundTrip() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tf-logs-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("SSH/S-12345678", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let url = dir.appendingPathComponent("2026-11-30T10-20-30.log")
        try Data("x".utf8).write(to: url)
        try ConnectionLogArchive.setSaved(true, for: url)
        XCTAssertTrue(ConnectionLogArchive.scan(directory: root, fileManager: fm).first?.saved == true)

        try ConnectionLogArchive.delete(url, fileManager: fm)
        XCTAssertFalse(fm.fileExists(atPath: url.path))
        XCTAssertFalse(fm.fileExists(atPath: ConnectionLogArchive.sidecarURL(for: url).path))
        XCTAssertTrue(ConnectionLogArchive.scan(directory: root, fileManager: fm).isEmpty)
    }

    /// 超大日志只读尾部，绝不把整个文件读进内存。
    func testReplayLoaderBoundsOversizedLog() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tf-logs-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let url = root.appendingPathComponent("huge.log")
        let size = ConnectionLogReplayLoader.maxReadBytes + 2 * 1024 * 1024
        try Data(repeating: 0x41, count: size).write(to: url)

        let output = try ConnectionLogReplayLoader.load(url: url)
        XCTAssertLessThanOrEqual(output.count,
                                 ConnectionLogReplayLoader.maxOutputBytes + 256)
        XCTAssertTrue(String(decoding: output, as: UTF8.self).contains("仅显示最近"))
    }

    /// 损坏日志中的数 MB 伪 CSI 序列不得原样送入终端。
    func testSanitizerDropsOversizedCorruptCSISequence() {
        var raw = Data([0x1B, 0x5B])
        raw.append(Data(repeating: 0x30, count: 2 * 1024 * 1024))
        raw.append(Data("mtail\n".utf8))
        let output = String(decoding: TerminalLogSanitizer.sanitize(raw), as: UTF8.self)
        XCTAssertLessThan(output.utf8.count, 128)
        XCTAssertTrue(output.contains("tail"))
    }

    /// 损坏/超大 sidecar 不能让目录扫描失败或崩溃。
    func testScanSurvivesCorruptAndOversizedSidecar() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tf-logs-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("SSH/S-12345678", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let broken = dir.appendingPathComponent("2026-11-30T10-20-30.log")
        try Data("broken\n".utf8).write(to: broken)
        try Data("{not-json".utf8).write(to: ConnectionLogArchive.sidecarURL(for: broken))

        let huge = dir.appendingPathComponent("2026-11-30T11-20-30.log")
        try Data("huge\n".utf8).write(to: huge)
        try Data(repeating: 0x7B, count: 700 * 1024)
            .write(to: ConnectionLogArchive.sidecarURL(for: huge))

        let entries = ConnectionLogArchive.scan(directory: root, fileManager: fm)
        XCTAssertEqual(entries.count, 2)
        XCTAssertTrue(entries.allSatisfy { $0.displayName == "S" })
    }

    /// 回归：录像详情曾用 SwiftUI VideoPlayer，首次实例化 AVPlayerView 时
    /// Swift 运行时无法 demangle `So12AVPlayerViewC` 而直接 abort。
    /// 现在改为 AVPlayerLayer 自绘，本测试只负责实例化并布局播放器。
    @MainActor
    func testVideoLogPlayerRendersWithoutAVKitMetadataCrash() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("tf-video-\(UUID().uuidString).mp4")
        try Data(repeating: 0x11, count: 256).write(to: url)
        defer { try? fm.removeItem(at: url) }

        let host = NSHostingView(rootView: LogVideoPlayer(url: url)
            .frame(width: 640, height: 360))
        host.frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        host.layoutSubtreeIfNeeded()
        XCTAssertNotNil(host.layer)
    }

    /// 播放控制契约：静音/音量联动、暂停状态、进度越界钳制。
    @MainActor
    func testPlaybackControlsMuteVolumeAndSeekClamp() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("tf-playback-\(UUID().uuidString).mp4")
        try Data(repeating: 0x22, count: 128).write(to: url)
        defer { try? fm.removeItem(at: url) }

        let model = LogVideoPlaybackModel(url: url)
        model.toggleMute()
        XCTAssertTrue(model.isMuted)
        XCTAssertTrue(model.player.isMuted)

        // 音量>0 自动取消静音（与 UI 的扬声器按钮状态一致）
        model.volume = 0.4
        XCTAssertFalse(model.isMuted)
        XCTAssertEqual(model.player.volume, 0.4, accuracy: 0.001)

        model.pause()
        XCTAssertFalse(model.isPlaying)

        // 无有效时长时任何进度都应钳制到 0，不能把滑杆推到负值
        model.seek(to: 99)
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.001)
        model.seek(to: -5)
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.001)
    }

    /// 进入录像详情不自动播放：只定位首帧，进度停在 0，等用户点击播放。
    @MainActor
    func testVideoLogPreparesPausedFirstFrame() throws {
        let fm = FileManager.default
        let url = fm.temporaryDirectory.appendingPathComponent("tf-firstframe-\(UUID().uuidString).mp4")
        try Data(repeating: 0x33, count: 128).write(to: url)
        defer { try? fm.removeItem(at: url) }

        let model = LogVideoPlaybackModel(url: url)
        model.prepareFirstFrame()
        XCTAssertFalse(model.isPlaying)
        XCTAssertEqual(model.currentTime, 0, accuracy: 0.001)
    }

    /// 本机终端日志：写入 local 协议标记后应被扫描为「本机终端」，可直接回放。
    func testLocalTerminalLogIsClassifiedAndReplayable() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tf-local-logs-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("Local/本机-zsh-12345678", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let file = dir.appendingPathComponent("2026-12-01T10-00-00.log")
        try Data("$ echo hi\r\nhi\r\n".utf8).write(to: file)
        ConnectionLogArchive.writeLocalSessionMetadata(for: file,
                                                       title: "本机 · zsh",
                                                       startedAt: Date())

        let entries = ConnectionLogArchive.scan(directory: root, fileManager: fm)
        let entry = try XCTUnwrap(entries.first)
        XCTAssertEqual(entry.kind, .local)
        XCTAssertEqual(entry.kind.protocolLabel, "本地")
        XCTAssertEqual(entry.displayName, "本机 · zsh")

        let replay = try ConnectionLogReplayLoader.load(url: file)
        XCTAssertTrue(String(decoding: replay, as: UTF8.self).contains("echo hi"))
    }

    /// 符号链接日志不应被扫描或回放，避免循环/越界读取。
    func testScanAndLoaderSkipSymlinks() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tf-logs-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("SSH/S-12345678", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let target = fm.temporaryDirectory.appendingPathComponent("tf-outside-\(UUID().uuidString).log")
        try Data("secret\n".utf8).write(to: target)
        defer { try? fm.removeItem(at: target) }
        let link = dir.appendingPathComponent("2026-11-30T10-20-30.log")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertTrue(ConnectionLogArchive.scan(directory: root, fileManager: fm).isEmpty)
        XCTAssertThrowsError(try ConnectionLogReplayLoader.load(url: link))
    }

    /// 批量收藏/删除走 `notify: false` 的归档路径，写入全部 sidecar 后可一次刷新。
    func testBatchSavedAndDeleteAcrossMultipleLogs() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("tf-logs-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("SSH/S-12345678", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let a = dir.appendingPathComponent("2026-11-30T10-20-30.log")
        let b = dir.appendingPathComponent("2026-11-30T11-20-30.log")
        try Data("a\n".utf8).write(to: a)
        try Data("b\n".utf8).write(to: b)

        try ConnectionLogArchive.setSaved(true, for: a, notify: false)
        try ConnectionLogArchive.setSaved(true, for: b, notify: false)
        let saved = ConnectionLogArchive.scan(directory: root, fileManager: fm)
        XCTAssertEqual(saved.count, 2)
        XCTAssertTrue(saved.allSatisfy(\.saved))

        // withSaved 只改收藏标记，其余字段保持不变
        let first = try XCTUnwrap(saved.first)
        XCTAssertEqual(first.withSaved(false).id, first.id)
        XCTAssertFalse(first.withSaved(false).saved)

        for url in [a, b] {
            try ConnectionLogArchive.delete(url, fileManager: fm, notify: false)
        }
        XCTAssertTrue(ConnectionLogArchive.scan(directory: root, fileManager: fm).isEmpty)
    }
}
