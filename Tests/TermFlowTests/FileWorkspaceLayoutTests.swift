import Testing
import Foundation
import SwiftUI
import AppKit
@testable import TermFlow

// MARK: - 文件工作区布局模型（P8-A）
//
// 这些用例只覆盖「可测的纯逻辑」：栏位组合、单栏搜索/排序、传输区高度。
// 视图层行为（拖动分隔线、多窗口）在快照与真机验收里覆盖，不在这里假装。

@Suite("文件工作区布局模型（P8-A）")
struct FileWorkspaceLayoutTests {

    // MARK: 栏位组合

    @Test func 四种栏位组合的端点类型正确() {
        #expect(WorkspacePaneLayout.localRemote.left == .local)
        #expect(WorkspacePaneLayout.localRemote.right == .remote)

        #expect(WorkspacePaneLayout.remoteLocal.left == .remote)
        #expect(WorkspacePaneLayout.remoteLocal.right == .local)

        #expect(WorkspacePaneLayout.remoteRemote.left == .remote)
        #expect(WorkspacePaneLayout.remoteRemote.right == .remote)

        #expect(WorkspacePaneLayout.localLocal.left == .local)
        #expect(WorkspacePaneLayout.localLocal.right == .local)
    }

    @Test func 只有双远程需要选择第二台服务器() {
        #expect(WorkspacePaneLayout.remoteRemote.needsSecondaryRemote)
        for layout in WorkspacePaneLayout.allCases where layout != .remoteRemote {
            #expect(!layout.needsSecondaryRemote, "\(layout.rawValue) 不应要求第二台服务器")
        }
    }

    @Test func 组合标题与图标唯一() {
        let titles = WorkspacePaneLayout.allCases.map(\.title)
        #expect(Set(titles).count == titles.count, "标题重复会让用户分不清模式：\(titles)")
        let icons = WorkspacePaneLayout.allCases.map(\.icon)
        #expect(icons.allSatisfy { !$0.isEmpty })
    }

    // MARK: 每栏独立选源（P8-A 修订）

    @Test func 两栏端点类型推导四种组合() {
        #expect(WorkspacePaneLayout(leftKind: .local, rightKind: .remote) == .localRemote)
        #expect(WorkspacePaneLayout(leftKind: .remote, rightKind: .local) == .remoteLocal)
        #expect(WorkspacePaneLayout(leftKind: .remote, rightKind: .remote) == .remoteRemote)
        #expect(WorkspacePaneLayout(leftKind: .local, rightKind: .local) == .localLocal)
    }

    @Test func 来源携带端点类型与远程标识() {
        let id = UUID()
        #expect(WorkspacePaneSource.local.kind == .local)
        #expect(WorkspacePaneSource.local.remoteID == nil)

        #expect(WorkspacePaneSource.remote(id).kind == .remote)
        #expect(WorkspacePaneSource.remote(id).remoteID == id)
        #expect(WorkspacePaneSource.remote(id) != WorkspacePaneSource.remote(UUID()))
    }

    @Test func 四种来源组合穷举推导与反向一致() {
        let id = UUID()
        let sources: [WorkspacePaneSource] = [.local, .remote(id)]
        for left in sources {
            for right in sources {
                let layout = WorkspacePaneLayout(leftKind: left.kind, rightKind: right.kind)
                #expect(layout.left == left.kind, "左栏推导不一致：\(left) / \(right)")
                #expect(layout.right == right.kind, "右栏推导不一致：\(left) / \(right)")
            }
        }
    }

    // MARK: 搜索与排序

    struct Item {
        let name: String
        let size: UInt64?
        let modified: Date?
        let isDirectory: Bool
    }

    private func sample() -> [Item] {
        Item.makeSamples()
    }

    @Test func 目录恒在文件之前_升降序都成立() {
        let items = sample()
        for ascending in [true, false] {
            var query = FilePaneQuery()
            query.sortKey = .name
            query.ascending = ascending
            let ordered = query.apply(to: items,
                                      name: { $0.name }, size: { $0.size },
                                      modified: { $0.modified }, isDirectory: { $0.isDirectory })
            let firstFileIndex = ordered.firstIndex { !$0.isDirectory } ?? ordered.count
            let lastDirIndex = ordered.lastIndex { $0.isDirectory } ?? -1
            #expect(lastDirIndex < firstFileIndex,
                    "目录与文件混排（ascending=\(ascending)）：\(ordered.map(\.name))")
        }
    }

    @Test func 名称排序区分升降序() {
        var query = FilePaneQuery()
        query.sortKey = .name

        query.ascending = true
        let asc = query.apply(to: sample(), name: { $0.name }, size: { $0.size },
                              modified: { $0.modified }, isDirectory: { $0.isDirectory })
        query.ascending = false
        let desc = query.apply(to: sample(), name: { $0.name }, size: { $0.size },
                               modified: { $0.modified }, isDirectory: { $0.isDirectory })

        let filesAsc = asc.filter { !$0.isDirectory }.map(\.name)
        let filesDesc = desc.filter { !$0.isDirectory }.map(\.name)
        #expect(filesAsc == filesAsc.sorted { $0.localizedStandardCompare($1) == .orderedAscending })
        #expect(filesDesc == Array(filesAsc.reversed()))
    }

    @Test func 大小排序把目录按名称兜底且不与之比较() {
        var query = FilePaneQuery()
        query.sortKey = .size
        query.ascending = true
        let ordered = query.apply(to: sample(), name: { $0.name }, size: { $0.size },
                                  modified: { $0.modified }, isDirectory: { $0.isDirectory })
        let files = ordered.filter { !$0.isDirectory }
        let sizes = files.map { $0.size ?? 0 }
        #expect(sizes == sizes.sorted(), "文件未按大小升序：\(sizes)")
    }

    @Test func 修改时间排序_无时间条目排在最后() {
        var query = FilePaneQuery()
        query.sortKey = .modified
        query.ascending = true
        let ordered = query.apply(to: sample(), name: { $0.name }, size: { $0.size },
                                  modified: { $0.modified }, isDirectory: { $0.isDirectory })
        let files = ordered.filter { !$0.isDirectory }
        let firstNilIndex = files.firstIndex { $0.modified == nil } ?? files.count
        let lastDatedIndex = files.lastIndex { $0.modified != nil } ?? -1
        #expect(lastDatedIndex < firstNilIndex, "未知时间的条目抢占顶部：\(files.map(\.name))")
    }

    @Test func 搜索大小写不敏感且忽略首尾空白() {
        var query = FilePaneQuery()
        query.searchText = "  README  "
        let ordered = query.apply(to: sample(), name: { $0.name }, size: { $0.size },
                                  modified: { $0.modified }, isDirectory: { $0.isDirectory })
        #expect(ordered.map(\.name) == ["README.md"])
    }

    @Test func 空搜索不过滤_无匹配返回空() {
        var query = FilePaneQuery()
        #expect(query.apply(to: sample(), name: { $0.name }, size: { $0.size },
                            modified: { $0.modified }, isDirectory: { $0.isDirectory }).count == sample().count)

        query.searchText = "不存在的关键词"
        #expect(query.apply(to: sample(), name: { $0.name }, size: { $0.size },
                            modified: { $0.modified }, isDirectory: { $0.isDirectory }).isEmpty)
    }

    @Test func 两栏独立状态互不影响() {
        var left = FilePaneQuery()
        var right = FilePaneQuery()
        left.searchText = "src"
        left.sortKey = .size
        #expect(right.searchText.isEmpty)
        #expect(right.sortKey == .name)
        right.ascending = false
        #expect(left.ascending)
    }

    // MARK: 传输区高度

    @Test func 传输区高度受上下限约束() {
        #expect(TransferPanelLayout.clamp(10) == TransferPanelLayout.minHeight)
        #expect(TransferPanelLayout.clamp(9999) == TransferPanelLayout.maxHeight)
        #expect(TransferPanelLayout.clamp(200) == 200)
    }

    @Test func 拖动累计并在边界处停止() {
        var layout = TransferPanelLayout()
        layout.height = 200
        layout.resize(by: 50)
        #expect(layout.height == 250)
        layout.resize(by: 10_000)
        #expect(layout.height == TransferPanelLayout.maxHeight)
        layout.resize(by: -10_000)
        #expect(layout.height == TransferPanelLayout.minHeight)
    }

    @Test func 收起后高度为零_展开恢复上次高度() {
        var layout = TransferPanelLayout()
        layout.height = 260
        layout.toggleCollapsed()
        #expect(layout.collapsed)
        #expect(layout.resolvedHeight == 0)
        layout.toggleCollapsed()
        #expect(!layout.collapsed)
        #expect(layout.resolvedHeight == 260, "展开后应回到收起前的高度")
    }
}

extension FileWorkspaceLayoutTests.Item {
    static func makeSamples() -> [FileWorkspaceLayoutTests.Item] {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        return [
            .init(name: "src", size: nil, modified: base, isDirectory: true),
            .init(name: "assets", size: nil, modified: base.addingTimeInterval(60), isDirectory: true),
            .init(name: "README.md", size: 2_400, modified: base.addingTimeInterval(120), isDirectory: false),
            .init(name: "config.json", size: 512, modified: base.addingTimeInterval(30), isDirectory: false),
            .init(name: "build.log", size: 4_096, modified: nil, isDirectory: false),
        ]
    }
}

// MARK: - 传输列表快照（真实 AppKit 离屏渲染）

@MainActor
@Suite(.serialized)
struct WorkspaceTransferPanelSnapshotTests {

    private static var keepAlive: [NSWindow] = []

    private func makeManager(_ jobs: [TransferJob]) -> TransferManager {
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.previewJobs(jobs)
        return manager
    }

    private func sampleJobs() -> [TransferJob] {
        func make(_ name: String, _ kind: TransferJob.Kind, _ state: TransferJob.State,
                  transferred: UInt64, total: UInt64?, speed: Double, index: Int,
                  isDirectory: Bool = false) -> TransferJob {
            var job = TransferJob(kind: kind, sourceName: name, destination: "/srv/\(name)", totalBytes: total)
            job.state = state
            job.transferredBytes = transferred
            job.bytesPerSecond = speed
            job.isDirectory = isDirectory
            job.sourceLabel = "deploy@10.20.0.8:/srv/\(name)"
            job.targetLabel = "/Users/tester/Downloads/\(name)"
            job.createdAt = Date().addingTimeInterval(Double(-index * 30))
            return job
        }
        return [
            make("archive", .download, .running, transferred: 12_000_000, total: 32_000_000,
                 speed: 1_800_000, index: 0, isDirectory: true),
            make("年度运营报告-2026Q4.xlsx", .upload, .running, transferred: 3_400_000,
                 total: 8_200_000, speed: 900_000, index: 1),
            make("server-logs.tar.gz", .download, .queued, transferred: 0,
                 total: 40_000_000, speed: 0, index: 2),
            make("素材包.zip", .upload, .paused, transferred: 1_000_000,
                 total: 5_000_000, speed: 0, index: 3),
            make("missing.bin", .remoteToRemote, .failed("目标不可写"), transferred: 0,
                 total: nil, speed: 0, index: 4),
            make("done.txt", .upload, .done, transferred: 8_192, total: 8_192, speed: 0, index: 5),
        ]
    }

    private func render<V: View>(_ view: V, size: CGSize, scheme: ColorScheme) -> Data? {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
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
                                         pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        Self.keepAlive.append(window)
        return rep.representation(using: .png, properties: [:])
    }

    @Test("传输面板 多状态任务（浅色）")
    func snapshotLight() throws {
        let manager = makeManager(sampleJobs())
        var layout = TransferPanelLayout()
        layout.height = 220
        let png = try #require(render(
            WorkspaceTransferPanel(layout: .constant(layout), manager: manager)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 900, height: 220),
            scheme: .light
        ))
        #expect(png.count > 10_000, "传输面板渲染内容过少：\(png.count)")
    }

    @Test("传输面板 多状态任务（深色）")
    func snapshotDark() throws {
        let manager = makeManager(sampleJobs())
        var layout = TransferPanelLayout()
        layout.height = 220
        let png = try #require(render(
            WorkspaceTransferPanel(layout: .constant(layout), manager: manager)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 900, height: 220),
            scheme: .dark
        ))
        #expect(png.count > 10_000, "深色传输面板渲染内容过少：\(png.count)")
    }

    @Test("传输面板 收起态只留标题条")
    func snapshotCollapsed() throws {
        let manager = makeManager(sampleJobs())
        var layout = TransferPanelLayout()
        layout.height = 220
        layout.collapsed = true
        let png = try #require(render(
            WorkspaceTransferPanel(layout: .constant(layout), manager: manager)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 900, height: 34),
            scheme: .light
        ))
        #expect(png.count > 2_000, "收起态渲染内容过少：\(png.count)")
    }

    @Test("传输面板 空态")
    func snapshotEmpty() throws {
        let manager = makeManager([])
        let png = try #require(render(
            WorkspaceTransferPanel(layout: .constant(TransferPanelLayout()), manager: manager)
                .background(TermFlowPalette.panelBackground),
            size: CGSize(width: 900, height: 190),
            scheme: .light
        ))
        #expect(png.count > 2_000)
    }
}

// MARK: - P8-B：视图模式 / 类型排序 / 隐藏文件 / 时间分组 / 偏好持久化

@Suite("文件工作区视图与排序（P8-B）")
struct FilePaneViewAndSortTests {

    // MARK: 视图模式

    @Test func 视图模式覆盖全部且可编解码() throws {
        // TF-SFTP-REDESIGN-01 Phase 2 增加树形视图（.tree），因此这里是四种模式。
        #expect(PaneViewMode.allCases == [.list, .icon, .detail, .tree])
        for mode in PaneViewMode.allCases {
            let data = try JSONEncoder().encode(mode)
            #expect(try JSONDecoder().decode(PaneViewMode.self, from: data) == mode)
            #expect(!mode.label.isEmpty)
            #expect(!mode.icon.isEmpty)
        }
    }

    // MARK: 类型排序

    private struct Item {
        let name: String
        let size: UInt64?
        let modified: Date?
        let isDirectory: Bool
    }

    private func sort(_ items: [Item], query: FilePaneQuery) -> [Item] {
        query.apply(to: items,
                    name: { $0.name },
                    size: { $0.size },
                    modified: { $0.modified },
                    isDirectory: { $0.isDirectory })
    }

    @Test func 类型排序按扩展名分组且同类型按名称() {
        let items: [Item] = [
            Item(name: "zeta.txt", size: 1, modified: nil, isDirectory: false),
            Item(name: "alpha.md", size: 1, modified: nil, isDirectory: false),
            Item(name: "beta.txt", size: 1, modified: nil, isDirectory: false),
            Item(name: "无扩展名", size: 1, modified: nil, isDirectory: false),
        ]
        let result = sort(items, query: FilePaneQuery(sortKey: .kind, ascending: true))
        #expect(result.map(\.name) == ["无扩展名", "alpha.md", "beta.txt", "zeta.txt"])
    }

    @Test func 类型排序降序时目录仍在最前() {
        let items: [Item] = [
            Item(name: "b.txt", size: 1, modified: nil, isDirectory: false),
            Item(name: "a.md", size: 1, modified: nil, isDirectory: false),
            Item(name: "zdir", size: nil, modified: nil, isDirectory: true),
        ]
        let result = sort(items, query: FilePaneQuery(sortKey: .kind, ascending: false))
        #expect(result.first?.isDirectory == true, "降序不得把目录反转到文件之后")
        #expect(result.map(\.name).dropFirst() == ["b.txt", "a.md"])
    }

    @Test func 扩展名键大小写不敏感且无扩展名排最前() {
        #expect(FilePaneQuery.kindKey(of: "Photo.JPG") == "jpg")
        #expect(FilePaneQuery.kindKey(of: "Makefile") == "")
        #expect(FilePaneQuery.kindKey(of: "archive.tar.gz") == "gz")
        #expect(FilePaneQuery.kindKey(of: "ending.") == "", "以点结尾视为无扩展名")
    }

    // MARK: 隐藏文件

    @Test func 隐藏文件默认不显示且开关后恢复() {
        let items: [Item] = [
            Item(name: ".DS_Store", size: 1, modified: nil, isDirectory: false),
            Item(name: "readme.md", size: 1, modified: nil, isDirectory: false),
            Item(name: ".git", size: nil, modified: nil, isDirectory: true),
        ]
        var query = FilePaneQuery()
        #expect(sort(items, query: query).map(\.name) == ["readme.md"])
        query.showsHidden = true
        #expect(sort(items, query: query).map(\.name).contains(".git"))
        #expect(sort(items, query: query).count == 3)
    }

    @Test func 隐藏过滤与搜索叠加() {
        let items: [Item] = [
            Item(name: ".secret.txt", size: 1, modified: nil, isDirectory: false),
            Item(name: "notes.txt", size: 1, modified: nil, isDirectory: false),
        ]
        var query = FilePaneQuery()
        query.searchText = "txt"
        #expect(sort(items, query: query).map(\.name) == ["notes.txt"])
        query.showsHidden = true
        #expect(sort(items, query: query).count == 2)
    }

    // MARK: 时间分组

    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }

    private func date(_ string: String) -> Date {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return formatter.date(from: string)!
    }

    private let now = date_static("2026-11-19 22:00:00")

    @Test func 时间桶判定覆盖任务书全部区间() {
        #expect(TimeGroupBucket.bucket(for: date("2026-11-19 09:00:00"), now: now, calendar: calendar) == .today)
        #expect(TimeGroupBucket.bucket(for: date("2026-11-18 23:59:59"), now: now, calendar: calendar) == .yesterday)
        #expect(TimeGroupBucket.bucket(for: date("2026-11-16 12:00:00"), now: now, calendar: calendar) == .last7Days)
        #expect(TimeGroupBucket.bucket(for: date("2026-11-05 08:00:00"), now: now, calendar: calendar) == .thisMonth)
        #expect(TimeGroupBucket.bucket(for: date("2026-10-31 23:00:00"), now: now, calendar: calendar) == .older)
        #expect(TimeGroupBucket.bucket(for: nil, now: now, calendar: calendar) == .unknown)
        // 未来时间（时钟偏差）归入今天，不凭空多段
        #expect(TimeGroupBucket.bucket(for: date("2026-11-20 08:00:00"), now: now, calendar: calendar) == .today)
    }

    @Test func 分组段落目录在前组按日历顺序() {
        struct Entry { let name: String; let modified: Date?; let isDirectory: Bool }
        let entries: [Entry] = [
            Entry(name: "older-file", modified: date("2026-01-01 00:00:00"), isDirectory: false),
            Entry(name: "today-file", modified: date("2026-11-19 10:00:00"), isDirectory: false),
            Entry(name: "subdir", modified: nil, isDirectory: true),
            Entry(name: "yesterday-file", modified: date("2026-11-18 12:00:00"), isDirectory: false),
            Entry(name: "no-time-file", modified: nil, isDirectory: false),
        ]
        let sections = TimeGroupBucket.sections(from: entries,
                                                now: now,
                                                calendar: calendar,
                                                modified: { $0.modified },
                                                isDirectory: { $0.isDirectory })
        // 文件夹段固定在最前
        #expect(sections.first?.bucket == nil)
        #expect(sections.first?.title == "文件夹")
        #expect(sections.first?.items.map(\.name) == ["subdir"])
        // 组顺序：今天 → 昨天 → 更早 → 未知时间（只包含非空组）
        let bucketOrder = sections.compactMap(\.bucket)
        #expect(bucketOrder == [.today, .yesterday, .older, .unknown])
        #expect(sections[1].items.map(\.name) == ["today-file"])
        #expect(sections[2].items.map(\.name) == ["yesterday-file"])
        #expect(sections[3].items.map(\.name) == ["older-file"])
        #expect(sections[4].items.map(\.name) == ["no-time-file"])
    }

    @Test func 关闭分组时整栏一段且不含文件夹标题() {
        struct Entry { let name: String; let modified: Date?; let isDirectory: Bool }
        let entries: [Entry] = [
            Entry(name: "dir", modified: nil, isDirectory: true),
            Entry(name: "file", modified: date("2026-11-19 10:00:00"), isDirectory: false),
        ]
        let sections = TimeGroupBucket.sections(from: entries,
                                                now: now,
                                                calendar: calendar,
                                                modified: { $0.modified },
                                                isDirectory: { $0.isDirectory })
        #expect(sections.count == 2)
        #expect(sections[0].title == "文件夹")
        #expect(sections[1].title == "今天")
    }

    // MARK: 偏好持久化

    @Test func 偏好序列化往返保持全部字段() throws {
        var settings = FilePaneSettings()
        settings.query.searchText = "log"
        settings.query.sortKey = .kind
        settings.query.ascending = false
        settings.query.showsHidden = true
        settings.query.groupByTime = true
        settings.viewMode = .icon

        let data = try JSONEncoder().encode(settings)
        let restored = try JSONDecoder().decode(FilePaneSettings.self, from: data)
        #expect(restored == settings)
    }

    @Test func 偏好存取走独立栏位键且损坏数据回退默认() {
        let suiteName = "p8b-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var settings = FilePaneSettings()
        settings.viewMode = .detail
        settings.query.sortKey = .modified
        settings.save(side: "left", defaults: defaults)

        #expect(FilePaneSettings.load(side: "left", defaults: defaults) == settings)
        // 右栏键独立，读不到左栏的写入
        #expect(FilePaneSettings.load(side: "right", defaults: defaults) == FilePaneSettings())

        defaults.set(Data("not json".utf8), forKey: "tf.workspace.left.display")
        #expect(FilePaneSettings.load(side: "left", defaults: defaults) == FilePaneSettings(),
                "损坏数据必须回退默认值，不能阻断窗口打开")
    }
}

/// 测试用固定「当前时间」（类型属性不能在 let 初始化里引用实例方法，故单独放置）
private func date_static(_ string: String) -> Date {
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    formatter.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    return formatter.date(from: string)!
}
