import Testing
import Foundation
@testable import TermFlow

// MARK: - 传输中心增强（P8-D）单元测试
//
// 覆盖：D1 筛选状态映射、D2 稳定排序、D3 五种分组、D5 详情字段真实性、
// D6 扫描活动与进度回调的真实计数。

@MainActor
@Suite("传输筛选映射（P8-D1）")
struct TransferFilterMappingTests {

    private func job(_ state: TransferJob.State) -> TransferJob {
        var job = TransferJob(kind: .upload, sourceName: "f.bin", destination: "/tmp/f.bin", totalBytes: 10)
        job.state = state
        return job
    }

    @Test("全部状态 → 五类筛选的映射")
    func stateMapping() {
        let cases: [(TransferJob.State, Set<TransferFilter>)] = [
            (.queued, [.all, .queued]),
            (.running, [.all, .running]),
            (.pausing, [.all, .running]),
            (.cancelling, [.all, .running]),
            (.paused, [.all, .running]),          // 暂停不得归入排队
            (.interrupted, [.all, .attention]),   // 中断需要用户恢复
            (.done, [.all, .done]),
            (.failed("x"), [.all, .attention, .failed]),
            (.cancelled, [.all, .cancelled]),
        ]
        for (state, expected) in cases {
            let job = job(state)
            for filter in TransferFilter.allCases {
                #expect(filter.matches(job) == expected.contains(filter),
                        "\(state) 在 \(filter.rawValue) 下的归属不符")
            }
        }
    }

    @Test("暂停任务不归入排队；失败任务不归入已完成")
    func semanticGuards() {
        let paused = job(.paused)
        #expect(!TransferFilter.queued.matches(paused))
        let failed = job(.failed("磁盘满"))
        #expect(!TransferFilter.done.matches(failed))
        #expect(TransferFilter.attention.matches(failed))
    }

    @Test("需要关注 = 失败 + 中断（冲突/异常可被发现）")
    func attentionCovers() {
        #expect(TransferFilter.attention.matches(job(.failed("冲突"))))
        #expect(TransferFilter.attention.matches(job(.interrupted)))
        #expect(!TransferFilter.attention.matches(job(.queued)))
        #expect(!TransferFilter.attention.matches(job(.done)))
    }

    @Test("简化后界面只展示六项筛选且顺序符合任务书")
    func simplifiedVisibleFilters() {
        #expect(TransferFilter.visibleCases.map(\.rawValue)
                == ["全部", "传输中", "等待中", "已完成", "失败", "已取消"])
        #expect(!TransferFilter.visibleCases.contains(.attention),
                "「需要关注」不再占用主界面入口")
    }

    @Test("筛选并集覆盖全部九种状态（不丢任务）")
    func unionCoversAll() {
        let states: [TransferJob.State] = [.queued, .running, .pausing, .cancelling,
                                           .paused, .interrupted, .done,
                                           .failed("e"), .cancelled]
        let nonAll = TransferFilter.allCases.filter { $0 != .all }
        for state in states {
            let job = job(state)
            #expect(nonAll.contains { $0.matches(job) }, "\(state) 未被任何筛选覆盖")
        }
    }
}

@MainActor
@Suite("传输排序（P8-D2）")
struct TransferSortOrderTests {

    private func job(name: String, at date: Date, id: UUID = UUID()) -> TransferJob {
        var job = TransferJob(id: id, kind: .upload, sourceName: name, destination: "/t", totalBytes: nil)
        job.createdAt = date
        return job
    }

    @Test("最新 / 最早优先基于真实 createdAt")
    func orderByCreatedAt() {
        let early = job(name: "early", at: Date(timeIntervalSince1970: 1_000))
        let late = job(name: "late", at: Date(timeIntervalSince1970: 2_000))
        let newest = TransferSortOrder.newest.sorted([early, late])
        #expect(newest.map(\.sourceName) == ["late", "early"])
        let oldest = TransferSortOrder.oldest.sorted([early, late])
        #expect(oldest.map(\.sourceName) == ["early", "late"])
    }

    @Test("时间相同用 id 作稳定次级排序（不依赖输入顺序）")
    func stableTiebreak() {
        let date = Date(timeIntervalSince1970: 5_000)
        let a = job(name: "a", at: date, id: UUID())
        let b = job(name: "b", at: date, id: UUID())
        let firstID = min(a.id.uuidString, b.id.uuidString)
        // 两种输入顺序产生同一结果
        let r1 = TransferSortOrder.newest.sorted([a, b])
        let r2 = TransferSortOrder.newest.sorted([b, a])
        #expect(r1.map(\.id) == r2.map(\.id))
        #expect(r1[0].id.uuidString == firstID)
    }
}

@MainActor
@Suite("传输分组（P8-D3）")
struct TransferTaskGroupingTests {

    private func job(name: String,
                     kind: TransferJob.Kind = .upload,
                     sourceLabel: String = "",
                     targetLabel: String = "",
                     sourceConn: UUID? = nil,
                     targetConn: UUID? = nil,
                     createdAt: Date = Date()) -> TransferJob {
        var job = TransferJob(kind: kind, sourceName: name, destination: "/t/\(name)", totalBytes: nil)
        job.sourceLabel = sourceLabel
        job.targetLabel = targetLabel
        job.sourceConnectionID = sourceConn
        job.targetConnectionID = targetConn
        job.createdAt = createdAt
        return job
    }

    private let connA = UUID()
    private let connB = UUID()

    @Test("按类型分组：四种类型正确归类，空类型不输出")
    func kindGrouping() {
        let jobs = [
            job(name: "u", kind: .upload),
            job(name: "d", kind: .download),
            job(name: "r", kind: .remoteToRemote),
            job(name: "c", kind: .localCopy),
            job(name: "u2", kind: .upload),
        ]
        let groups = TransferTaskGrouping.groups(jobs, mode: .kind)
        #expect(groups.map(\.title) == ["上传", "下载", "主机间中继", "本机复制"])
        #expect(groups[0].jobs.count == 2)
        #expect(groups.map(\.jobs.count).reduce(0, +) == 5)
        // 空类型（如只有上传）不输出空组
        let onlyUpload = TransferTaskGrouping.groups([job(name: "x", kind: .upload)], mode: .kind)
        #expect(onlyUpload.count == 1 && onlyUpload[0].title == "上传")
    }

    @Test("按来源分组：连接标识稳定、本机统一、未知如实")
    func sourceGrouping() {
        let remote = job(name: "a", sourceLabel: "root@10.1.1.5:/data", sourceConn: connA)
        let sameServer = job(name: "b", sourceLabel: "root@10.1.1.5:/logs", sourceConn: connA)
        let otherServer = job(name: "c", sourceLabel: "ops@10.1.1.9:/x", sourceConn: connB)
        let local = job(name: "d", sourceLabel: "/Users/t/file", sourceConn: nil)
        let unknown = job(name: "e", sourceLabel: "", sourceConn: nil)

        let groups = TransferTaskGrouping.groups([remote, sameServer, otherServer, local, unknown], mode: .source)
        #expect(groups.count == 4)   // A、B、本机、未知
        #expect(groups[0].title == "root@10.1.1.5")
        #expect(groups[0].jobs.count == 2)   // 同一连接标识的任务归同组
        #expect(groups[2].title == "本机")
        #expect(groups[3].title == "未知来源")
    }

    @Test("按目标分组：标签为空但有连接标识时显示「远端主机」")
    func targetGroupingFallbackTitle() {
        let job = job(name: "a", targetLabel: "", targetConn: connA)
        let groups = TransferTaskGrouping.groups([job], mode: .target)
        #expect(groups.count == 1)
        #expect(groups[0].title == "远端主机")
    }

    @Test("本机复制任务两端都归入「本机」")
    func localCopyBothSides() {
        let copy = job(name: "c", kind: .localCopy,
                       sourceLabel: "/Users/t/a.zip", targetLabel: "/Volumes/b/a.zip")
        #expect(TransferEndpointIdentity.source(of: copy).title == "本机")
        #expect(TransferEndpointIdentity.target(of: copy).title == "本机")
        let sourceGroups = TransferTaskGrouping.groups([copy], mode: .source)
        let targetGroups = TransferTaskGrouping.groups([copy], mode: .target)
        #expect(sourceGroups[0].title == "本机")
        #expect(targetGroups[0].title == "本机")
    }

    @Test("跨主机中继：来源与目标分属不同主机")
    func relayHosts() {
        let relay = job(name: "r", kind: .remoteToRemote,
                        sourceLabel: "root@10.1.1.5:/a", targetLabel: "root@10.2.2.7:/b")
        #expect(TransferEndpointIdentity.source(of: relay).title == "root@10.1.1.5")
        #expect(TransferEndpointIdentity.target(of: relay).title == "root@10.2.2.7")
    }

    @Test("时间分组复用日期分组；不分组为单一全量组")
    func timeAndNone() {
        let now = Date()
        let today = job(name: "t", createdAt: now)
        let yesterday = job(name: "y",
                            createdAt: Calendar.current.date(byAdding: .day, value: -1, to: now)!)

        let timeGroups = TransferTaskGrouping.groups([today, yesterday], mode: .time)
        #expect(timeGroups.count == 2)
        #expect(timeGroups[0].title == "今天")

        let none = TransferTaskGrouping.groups([today, yesterday], mode: .none)
        #expect(none.count == 1 && none[0].jobs.count == 2)

        #expect(TransferTaskGrouping.groups([], mode: .time).isEmpty)
        #expect(TransferTaskGrouping.groups([], mode: .none).isEmpty)
    }

    @Test("空分组不输出；任务字段变化后分组随之更新")
    func noEmptyGroupsAndUpdates() {
        let a = job(name: "a", sourceConn: connA)
        var b = job(name: "b", sourceConn: connB)
        let groups = TransferTaskGrouping.groups([a, b], mode: .source)
        #expect(groups.count == 2)

        // 任务改挂到 connA → 分组合并为一个（模拟任务更新后移动分组）
        b.sourceConnectionID = connA
        b.sourceLabel = "root@10.1.1.5:/data"
        let updated = TransferTaskGrouping.groups([a, b], mode: .source)
        #expect(updated.count == 1)
        #expect(updated[0].jobs.count == 2)
    }
}

@MainActor
@Suite("任务详情字段真实性（P8-D5）")
struct TransferJobDetailContentTests {

    private func runningJob(total: UInt64?, transferred: UInt64, speed: Double) -> TransferJob {
        var job = TransferJob(kind: .upload, sourceName: "big.iso", destination: "/srv/big.iso", totalBytes: total)
        job.state = .running
        job.transferredBytes = transferred
        job.bytesPerSecond = speed
        job.startedAt = Date().addingTimeInterval(-30)
        return job
    }

    @Test("未知总大小：进行中显示「计算中」，终态显示「不可用」，不显示 0")
    func unknownTotal() {
        let running = runningJob(total: nil, transferred: 100, speed: 0)
        let stats = TransferJobDetailContent.stats(for: running)
        let totalRow = stats.first { $0.id == "total" }
        #expect(totalRow?.value == "计算中")

        var failed = runningJob(total: nil, transferred: 0, speed: 0)
        failed.state = .failed("中断")
        let failedStats = TransferJobDetailContent.stats(for: failed)
        #expect(failedStats.first { $0.id == "total" }?.value == "不可用")
    }

    @Test("速度与剩余时间只在有真实采样时出现")
    func speedAndEtaOnlyWhenSampled() {
        let withSpeed = runningJob(total: 1_000_000, transferred: 400_000, speed: 200_000)
        let rows = TransferJobDetailContent.stats(for: withSpeed)
        #expect(rows.contains { $0.id == "speed" })
        #expect(rows.contains { $0.id == "eta" })

        let noSpeed = runningJob(total: 1_000_000, transferred: 0, speed: 0)
        let noRows = TransferJobDetailContent.stats(for: noSpeed)
        #expect(!noRows.contains { $0.id == "speed" })
        #expect(!noRows.contains { $0.id == "eta" })
    }

    @Test("无异常任务不产生异常信息节；失败任务含错误与可重试")
    func issues() {
        let done = TransferJob(kind: .upload, sourceName: "a", destination: "/a", totalBytes: nil)
        #expect(TransferJobDetailContent.issues(for: done).isEmpty)

        var failed = done
        failed.state = .failed("磁盘空间不足")
        failed.retryCount = 1
        let rows = TransferJobDetailContent.issues(for: failed)
        #expect(rows.contains { $0.id == "error" && $0.value == "磁盘空间不足" })
        #expect(rows.contains { $0.id == "retryable" })
        #expect(rows.contains { $0.id == "retries" })
    }

    @Test("目录任务与文件任务的类型标注；方向端点如实")
    func kindAndDirection() {
        var dir = TransferJob(kind: .upload, sourceName: "素材包", destination: "/srv/素材包", totalBytes: nil)
        dir.isDirectory = true
        let basics = TransferJobDetailContent.basics(for: dir)
        #expect(basics.first { $0.id == "kind" }?.value == "上传 · 目录")

        var copy = TransferJob(kind: .localCopy, sourceName: "a.zip", destination: "/Volumes/b", totalBytes: nil)
        copy.sourceLabel = "/Users/t/a.zip"
        copy.targetLabel = "/Volumes/b/a.zip"
        let endpoints = TransferJobDetailContent.endpoints(for: copy)
        #expect(endpoints.first { $0.id == "source" }?.value == "本机")
        #expect(endpoints.first { $0.id == "target" }?.value == "本机")
    }

    @Test("详情与列表共用格式：耗时/剩余时间格式化")
    func formatting() {
        #expect(TransferJobFormatting.etaText(30) == "30 秒")
        #expect(TransferJobFormatting.etaText(90) == "1 分")
        #expect(TransferJobFormatting.elapsedText(125) == "2 分 5 秒")
        #expect(TransferJobFormatting.elapsedText(3700) == "1 时 1 分")
    }
}

@MainActor
@Suite("目录扫描活动（P8-D6）")
struct TransferScanActivityTests {

    /// 构造临时目录树：dirs 个子目录 × filesPerDir 个文件（各 32 字节）
    private func makeTree(filesPerDir: Int, dirs: Int) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for d in 0..<max(1, dirs) {
            let sub = root.appendingPathComponent("dir-\(d)", isDirectory: true)
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            for f in 0..<filesPerDir {
                try Data(repeating: 0x41, count: 32).write(to: sub.appendingPathComponent("f-\(f).bin"))
            }
        }
        return root
    }

    @Test("扫描进度回调的最终计数与真实扫描结果一致")
    func scanProgressMatchesResult() throws {
        let root = try makeTree(filesPerDir: 40, dirs: 4)
        defer { try? FileManager.default.removeItem(at: root) }

        nonisolated(unsafe) var last: TransferScanProgress?
        let result = try LocalFileCopier.scan(source: root, targetName: nil) { progress in
            last = progress
        }
        let final = try #require(last, "回调至少触发一次（末尾必有汇总回调）")
        #expect(final.files == result.files.count)
        #expect(final.directories == result.directories.count)
        #expect(final.bytes == result.totalBytes)
        #expect(final.files == 160)
        #expect(final.directories == 4)
        #expect(final.bytes == UInt64(160 * 32))
    }

    @Test("无回调参数时扫描行为不变（兼容既有调用）")
    func scanWithoutCallback() throws {
        let root = try makeTree(filesPerDir: 3, dirs: 1)
        defer { try? FileManager.default.removeItem(at: root) }
        let result = try LocalFileCopier.scan(source: root, targetName: nil)
        #expect(result.files.count == 3)
        #expect(result.directories.count == 1)
    }

    @Test("目录入队后扫描活动已移除，且不残留任何扫描记录")
    func scanActivityCleanedAfterEnqueue() async throws {
        let root = try makeTree(filesPerDir: 5, dirs: 2)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.ensureBootstrap()
        // 目录上传走 enqueueUpload（内部产生并移除扫描活动）
        let session = SFTPSession(config: SessionConfig(), credentials: .password("x"),
                                  hostKeyDecider: { _ in true })
        _ = await manager.enqueueUpload(local: root.appendingPathComponent("dir-0"), to: "/tmp", session: session)
        #expect(manager.scans.isEmpty, "扫描活动是瞬态的，入队完成必须移除")
    }

    @Test("扫描活动摘要行如实拼接真实计数")
    func summaryLine() {
        let activity = TransferScanActivity(id: UUID(), phaseLabel: "正在扫描目录",
                                            rootName: "素材包", kindLabel: "上传",
                                            scannedFiles: 12, scannedDirectories: 3,
                                            discoveredBytes: 4096, startedAt: Date())
        #expect(activity.summaryLine.contains("12 个文件"))
        #expect(activity.summaryLine.contains("3 个目录"))
        #expect(activity.summaryLine.contains(MonitorFormatting.bytesText(4096)))
    }
}
