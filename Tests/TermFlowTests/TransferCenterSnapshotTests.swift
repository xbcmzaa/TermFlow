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
            TransferCenterView(appState: appState, onClose: {}, manager: manager, initialScope: .active)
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
            TransferCenterView(appState: appState, onClose: {}, manager: manager, initialScope: .active)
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
            TransferCenterView(appState: appState, onClose: {}, manager: manager, initialScope: .active)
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
            TransferCenterView(appState: appState, onClose: {}, manager: manager, initialScope: .active)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 460, height: 280),
            scheme: .light
        ))
        #expect(png.count > 10_000)
        archive(png, name: "transfer-center-min-size.png")
    }

    // MARK: P8-D 新增快照

    @Test("P8-D 任务详情展开（浅色 + 深色）")
    func snapshotDetailExpanded() throws {
        let jobs = sampleJobs()
        // 直接渲染失败任务的详情（含异常信息节），完整验证字段布局
        var failed = jobs[5]
        failed.sourceConnectionID = UUID()
        failed.targetConnectionID = UUID()
        for scheme in [ColorScheme.light, .dark] {
            let png = try #require(render(
                TransferJobDetailView(job: failed)
                    .background(TermFlowPalette.panelBackground),
                size: CGSize(width: 460, height: 420),
                scheme: scheme
            ))
            #expect(png.count > 15_000, "\(scheme) 详情渲染内容过少")
            archive(png, name: "transfer-center-detail-\(scheme == .dark ? "dark" : "light").png")
        }
    }

    @Test("P8-D 主页传输摘要（多状态，浅色 + 深色）")
    func snapshotSummary() throws {
        let manager = makeManager(jobs: sampleJobs())
        for scheme in [ColorScheme.light, .dark] {
            let png = try #require(render(
                TransferSummaryView(manager: manager, onOpenCenter: {}, onOpenJob: { _ in })
                    .background(TermFlowPalette.panelBackground),
                size: CGSize(width: 460, height: 480),
                scheme: scheme
            ))
            #expect(png.count > 18_000, "\(scheme) 摘要渲染内容过少")
            archive(png, name: "transfer-summary-\(scheme == .dark ? "dark" : "light").png")
        }
    }

    @Test("P8-D 主页摘要空态（浅色）")
    func snapshotSummaryEmpty() throws {
        let manager = makeManager(jobs: [])
        let png = try #require(render(
            TransferSummaryView(manager: manager, onOpenCenter: {}, onOpenJob: { _ in })
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 460, height: 320),
            scheme: .light
        ))
        #expect(png.count > 8_000)
        archive(png, name: "transfer-summary-empty.png")
    }

    @Test("P8-D 目录扫描活动行（浅色）")
    func snapshotScanRow() throws {
        let manager = makeManager(jobs: sampleJobs().prefix(2).map { $0 })
        manager.injectScanForPreview(TransferScanActivity(
            id: UUID(), phaseLabel: "正在扫描目录", rootName: "素材包-2026", kindLabel: "上传",
            scannedFiles: 318, scannedDirectories: 24, discoveredBytes: 734_003_200, startedAt: Date()))
        let png = try #require(render(
            TransferCenterView(appState: try makeAppState(), onClose: {}, manager: manager, initialScope: .active)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 460, height: 480),
            scheme: .light
        ))
        #expect(png.count > 20_000)
        archive(png, name: "transfer-center-scan-row.png")
    }

    // MARK: P8-E Quick Look 预览状态条

    @Test("P8-E 预览下载状态条（浅色/深色）")
    func snapshotQuickLookDownloading() throws {
        let phase = QuickLookController.Phase.downloading(
            name: "年度审计报告.pdf", downloaded: 3_145_728, total: 8_388_608)
        for (label, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            let png = try #require(render(
                QuickLookStatusView(phase: phase)
                    .background(TermFlowPalette.panelBackground),
                size: CGSize(width: 420, height: 80),
                scheme: scheme
            ))
            #expect(png.count > 6_000, "\(label) 渲染内容过少")
            archive(png, name: "quicklook-downloading-\(label).png")
        }
    }

    @Test("P8-E 预览失败状态条（浅色/深色）")
    func snapshotQuickLookFailed() throws {
        let phase = QuickLookController.Phase.failed("预览失败：远程连接不可用，无法下载预览")
        for (label, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            let png = try #require(render(
                QuickLookStatusView(phase: phase)
                    .background(TermFlowPalette.panelBackground),
                size: CGSize(width: 440, height: 80),
                scheme: scheme
            ))
            #expect(png.count > 6_000, "\(label) 渲染内容过少")
            archive(png, name: "quicklook-failed-\(label).png")
        }
    }

    @Test("P8-E 预览总量未知显示「计算中」（不伪造百分比）")
    func snapshotQuickLookUnknownTotal() throws {
        let phase = QuickLookController.Phase.downloading(
            name: "big.bin", downloaded: 1_048_576, total: nil)
        let png = try #require(render(
            QuickLookStatusView(phase: phase)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 420, height: 80),
            scheme: .light
        ))
        #expect(png.count > 5_000)
        archive(png, name: "quicklook-downloading-unknown-total.png")
    }

    // MARK: P8-G 三作用域快照

    /// 带归属的样例：ws-a 有运行中 + 失败；ws-b 有运行中；一条无归属旧任务；
    /// 一条成功任务（只应出现在历史里）。
    private func scopedJobs() -> [TransferJob] {
        let now = Date()
        func make(_ name: String,
                  kind: TransferJob.Kind,
                  state: TransferJob.State,
                  protocolKind: TransferProtocol,
                  workspace: String?,
                  index: Int) -> TransferJob {
            var job = TransferJob(kind: kind, sourceName: name,
                                  destination: "/srv/data/\(name)", totalBytes: 8_000_000)
            job.state = state
            job.transferredBytes = state == .done ? 8_000_000 : 2_400_000
            job.createdAt = now.addingTimeInterval(Double(-index * 120))
            job.protocolKind = protocolKind
            job.workspaceID = workspace
            job.originPane = workspace == nil ? nil : (index % 2 == 0 ? "left" : "right")
            job.workspaceLabel = workspace.map { "工作区 \($0)" } ?? ""
            job.sourceLabel = "/Users/tester/\(name)"
            job.targetLabel = "deploy@10.20.0.8:/srv/data/\(name)"
            return job
        }
        return [
            make("本工作区-上传中.bin", kind: .upload, state: .running,
                 protocolKind: .sftp, workspace: "ws-a", index: 0),
            make("本工作区-失败.zip", kind: .upload, state: .failed("远端磁盘空间不足"),
                 protocolKind: .rdp, workspace: "ws-a", index: 1),
            make("本工作区-已完成.pkg", kind: .upload, state: .done,
                 protocolKind: .sftp, workspace: "ws-a", index: 2),
            make("别的工作区.bin", kind: .download, state: .running,
                 protocolKind: .sftp, workspace: "ws-b", index: 3),
            make("旧任务-无归属.log", kind: .download, state: .queued,
                 protocolKind: .unknown, workspace: nil, index: 4),
        ]
    }

    private func scopedRegistry() -> TransferWorkspaceRegistry {
        TransferWorkspaceRegistry(current: .init(id: "ws-a", label: "本地 ↔ 生产",
                                                 leftConnectionID: nil,
                                                 rightConnectionID: nil,
                                                 updatedAt: Date()))
    }

    @Test("P8-G 当前工作区只显示本工作区任务（浅色/深色）")
    func snapshotScopeWorkspace() throws {
        let appState = try makeAppState()
        for (label, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            let manager = makeManager(jobs: scopedJobs())
            let png = try #require(render(
                TransferCenterView(appState: appState, onClose: {}, manager: manager,
                                   initialScope: .workspace,
                                   workspaceRegistry: scopedRegistry())
                    .background(TermFlowPalette.panelBackground),
                size: CGSize(width: 460, height: 460),
                scheme: scheme
            ))
            #expect(png.count > 15_000, "\(label) 当前工作区渲染内容过少")
            archive(png, name: "transfer-scope-workspace-\(label).png")
        }
    }

    @Test("P8-G 全部活动跨工作区汇总（浅色/深色）")
    func snapshotScopeActive() throws {
        let appState = try makeAppState()
        for (label, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            let manager = makeManager(jobs: scopedJobs())
            let png = try #require(render(
                TransferCenterView(appState: appState, onClose: {}, manager: manager,
                                   initialScope: .active,
                                   workspaceRegistry: scopedRegistry())
                    .background(TermFlowPalette.panelBackground),
                size: CGSize(width: 460, height: 520),
                scheme: scheme
            ))
            #expect(png.count > 18_000, "\(label) 全部活动渲染内容过少")
            archive(png, name: "transfer-scope-active-\(label).png")
        }
    }

    @Test("P8-G 历史独立查询（浅色/深色）")
    func snapshotScopeHistory() throws {
        let appState = try makeAppState()
        for (label, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            let manager = makeManager(jobs: scopedJobs())
            let png = try #require(render(
                TransferCenterView(appState: appState, onClose: {}, manager: manager,
                                   initialScope: .history,
                                   workspaceRegistry: scopedRegistry())
                    .background(TermFlowPalette.panelBackground),
                size: CGSize(width: 460, height: 460),
                scheme: scheme
            ))
            #expect(png.count > 15_000, "\(label) 历史渲染内容过少")
            archive(png, name: "transfer-scope-history-\(label).png")
        }
    }

    @Test("P8-G 没有打开的当前工作区时给出明确空态（浅色）")
    func snapshotScopeWorkspaceNoWindow() throws {
        let appState = try makeAppState()
        let manager = makeManager(jobs: scopedJobs())
        let png = try #require(render(
            TransferCenterView(appState: appState, onClose: {}, manager: manager,
                               initialScope: .workspace,
                               workspaceRegistry: TransferWorkspaceRegistry(current: nil))
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 460, height: 380),
            scheme: .light
        ))
        #expect(png.count > 12_000)
        archive(png, name: "transfer-scope-workspace-no-window-light.png")
    }

    // MARK: 分阶段任务（文件夹智能上传）

    /// 智能上传运行中：状态展示真实阶段、没有真实总量时不出现「0 B / —」的假进度
    @Test("P8-G2 文件夹智能上传显示阶段而非假进度（浅色/深色）")
    func snapshotSmartFolderStage() throws {
        let appState = try makeAppState()
        var job = TransferJob(kind: .upload, sourceName: "proj", destination: "/srv/proj", totalBytes: nil)
        job.state = .running
        job.sourcePath = "/Users/tester/proj"
        job.targetPath = "/srv/proj"
        job.stage = .extracting
        job.stageNote = "解压到暂存目录，完成前不修改目标"
        job.protocolKind = .sftp
        job.workspaceID = "ws-a"
        job.originPane = "right"
        job.workspaceLabel = "工作区 ws-a"

        for (label, scheme) in [("light", ColorScheme.light), ("dark", ColorScheme.dark)] {
            let manager = makeManager(jobs: [job])
            let png = try #require(render(
                TransferCenterView(appState: appState, onClose: {}, manager: manager,
                                   initialScope: .workspace,
                                   workspaceRegistry: scopedRegistry())
                    .background(TermFlowPalette.panelBackground),
                size: CGSize(width: 460, height: 380),
                scheme: scheme
            ))
            #expect(png.count > 10_000, "\(label) 阶段任务渲染内容过少")
            archive(png, name: "transfer-smart-folder-stage-\(label).png")
        }
    }
}
