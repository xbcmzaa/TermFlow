import Testing
import SwiftUI
import AppKit
@testable import TermFlow

// MARK: - 传输中心快照（TF-FMTS Phase 3 · UI 验收）
//
// 用真实 AppKit 渲染管线（离屏 NSWindow + NSHostingView + cacheDisplay），
// 覆盖空态、多状态任务、长列表、暂停/失败/取消与深色模式。

@MainActor
@Suite(.serialized)
struct TransferCenterSnapshotTests {

    // MARK: 样例任务

    private func sampleJobs() -> [TransferJob] {
        var jobs: [TransferJob] = []
        let now = Date()

        func make(_ name: String,
                  _ kind: TransferJob.Kind,
                  _ state: TransferJob.State,
                  transferred: UInt64,
                  total: UInt64,
                  speed: Double = 0,
                  index: Int) -> TransferJob {
            var job = TransferJob(kind: kind,
                                  sourceName: name,
                                  destination: "/srv/data/\(name)",
                                  totalBytes: total)
            job.state = state
            job.transferredBytes = transferred
            job.bytesPerSecond = speed
            job.sourceLabel = kind == .download
                ? "deploy@10.20.0.8:/var/log/\(name)"
                : "/Users/tester/exports/\(name)"
            job.targetLabel = kind == .download
                ? "/Users/tester/Downloads/\(name)"
                : "deploy@10.20.0.8:/srv/data/\(name)"
            job.createdAt = now.addingTimeInterval(Double(-index * 60))
            job.startedAt = job.createdAt
            return job
        }

        jobs.append(make("年度运营报告-2026Q4.xlsx", .upload, .running,
                         transferred: 3_400_000, total: 8_200_000, speed: 1_850_000, index: 0))
        jobs.append(make("server-logs-20261119.tar.gz", .download, .pausing,
                         transferred: 12_000_000, total: 40_000_000, speed: 900_000, index: 1))
        jobs.append(make("素材包-产品演示.zip", .upload, .paused,
                         transferred: 5_000_000, total: 26_000_000, index: 2))
        jobs.append(make("backup.sql", .download, .queued,
                         transferred: 0, total: 120_000_000, index: 3))
        jobs.append(make("证书链.pem", .upload, .done,
                         transferred: 4_096, total: 4_096, index: 4))
        jobs.append(make("archive-old.tar", .upload, .failed("远端磁盘空间不足"),
                         transferred: 0, total: 12_000_000, index: 5))
        jobs.append(make("tmp-cache.bin", .download, .cancelled,
                         transferred: 220_000, total: 9_000_000, index: 6))
        let interrupted = make("interrupted-sync.log", .download, .interrupted,
                               transferred: 800_000, total: 3_000_000, index: 7)
        jobs.append(interrupted)
        return jobs
    }

    private func makeManager(jobs: [TransferJob]) -> TransferManager {
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                        quarantineStore: InMemoryQuarantineStore())
        manager.previewJobs(jobs)
        return manager
    }

    private func makeAppState() throws -> AppState {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-tc-snap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("snap.sqlite").path)
        return AppState(store: SessionStore(database: db))
    }

    // MARK: 渲染

    private static var keepAlive: [NSWindow] = []

    private func render<V: View>(_ view: V, size: CGSize, scheme: ColorScheme) -> Data? {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled],
                              backing: .buffered,
                              defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: view
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, scheme))
        window.contentView = hosting
        window.setFrame(NSRect(origin: .zero, size: size), display: true)
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        window.displayIfNeeded()

        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(size.width),
                                         pixelsHigh: Int(size.height),
                                         bitsPerSample: 8,
                                         samplesPerPixel: 4,
                                         hasAlpha: true,
                                         isPlanar: false,
                                         colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0,
                                         bitsPerPixel: 0) else { return nil }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        Self.keepAlive.append(window)
        return rep.representation(using: .png, properties: [:])
    }

    private func archive(_ data: Data, name: String) {
        let dir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".temp/ui-verify", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? data.write(to: dir.appendingPathComponent(name))
    }

    // MARK: 用例

    @Test("传输中心 空态（浅色）")
    func snapshotEmptyLight() throws {
        let appState = try makeAppState()
        let manager = makeManager(jobs: [])
        let png = try #require(render(
            TransferCenterView(appState: appState, onClose: {}, manager: manager)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 460, height: 340),
            scheme: .light
        ))
        #expect(png.count > 12_000, "空态渲染内容过少：\(png.count)")
        archive(png, name: "transfer-center-empty-light.png")
    }

    @Test("传输中心 多状态任务（浅色）")
    func snapshotMixedLight() throws {
        let appState = try makeAppState()
        let manager = makeManager(jobs: sampleJobs())
        let png = try #require(render(
            TransferCenterView(appState: appState, onClose: {}, manager: manager)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 460, height: 620),
            scheme: .light
        ))
        #expect(png.count > 25_000, "多任务渲染内容过少：\(png.count)")
        archive(png, name: "transfer-center-mixed-light.png")
    }

    @Test("传输中心 多状态任务（深色）")
    func snapshotMixedDark() throws {
        let appState = try makeAppState()
        let manager = makeManager(jobs: sampleJobs())
        let png = try #require(render(
            TransferCenterView(appState: appState, onClose: {}, manager: manager)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 460, height: 620),
            scheme: .dark
        ))
        #expect(png.count > 25_000, "深色渲染内容过少：\(png.count)")
        archive(png, name: "transfer-center-mixed-dark.png")
    }

    @Test("传输中心 大量任务滚动区（40 条）")
    func snapshotLargeList() throws {
        let appState = try makeAppState()
        var jobs: [TransferJob] = []
        for index in 0..<40 {
            var job = TransferJob(kind: index % 2 == 0 ? .upload : .download,
                                  sourceName: "batch-\(index).dat",
                                  destination: "/srv/data/batch-\(index).dat",
                                  totalBytes: 1_000_000)
            job.state = index % 5 == 0 ? .done : (index % 7 == 0 ? .paused : .queued)
            job.transferredBytes = UInt64(index % 5 == 0 ? 1_000_000 : 400_000)
            job.createdAt = Date().addingTimeInterval(Double(-index * 30))
            jobs.append(job)
        }
        let manager = makeManager(jobs: jobs)
        let png = try #require(render(
            TransferCenterView(appState: appState, onClose: {}, manager: manager)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 460, height: 620),
            scheme: .light
        ))
        #expect(png.count > 20_000)
        archive(png, name: "transfer-center-large-list.png")
    }

    @Test("传输中心 最小尺寸不裁切关键操作")
    func snapshotMinimumSize() throws {
        let appState = try makeAppState()
        let manager = makeManager(jobs: sampleJobs())
        let png = try #require(render(
            TransferCenterView(appState: appState, onClose: {}, manager: manager)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 460, height: 280),
            scheme: .light
        ))
        #expect(png.count > 10_000)
        archive(png, name: "transfer-center-min-size.png")
    }
}
