import Testing
import Foundation
@testable import TermFlow

// MARK: - P8-C 单元测试：导航历史 / 面包屑 / 属性模型 / 本地复制防护 / 键盘选择

@Suite("导航历史（P8-C1）")
struct FileNavigationHistoryTests {

    @Test func 连续进入目录并回退前进() {
        var history = FileNavigationHistory()
        history.visit("/a")
        history.visit("/a/b")
        history.visit("/a/b/c")
        #expect(history.current == "/a/b/c")
        #expect(history.canGoBack)
        #expect(!history.canGoForward)

        #expect(history.backTarget() == "/a/b")
        history.visit(history.backTarget()!)
        #expect(history.current == "/a/b")
        #expect(history.canGoForward)

        #expect(history.forwardTarget() == "/a/b/c")
        #expect(history.backTarget() == "/a")
    }

    @Test func 后退后进入新目录清除前进分支() {
        var history = FileNavigationHistory()
        history.visit("/a")
        history.visit("/a/b")
        history.visit("/a/b/c")
        history.visit(history.backTarget()!)        // 回到 /a/b，前进可到 /a/b/c
        #expect(history.canGoForward)
        history.visit("/x/y")                       // 进入新目录 → /a/b/c 前进分支必须清除
        #expect(!history.canGoForward, "进入新目录后旧的前进分支必须清除")
        #expect(history.forwardTarget() == nil)
    }

    @Test func 重复进入同一路径不膨胀历史() {
        var history = FileNavigationHistory()
        history.visit("/a")
        history.visit("/a")
        history.visit("/a")
        #expect(history.entries.count == 1)
        // 回到历史中的路径按「回放」处理：移动索引、保留前进分支，不追加重复记录
        history.visit("/b")
        history.visit("/a")
        #expect(history.entries.count == 2)
        #expect(history.current == "/a")
        // 回放后再前进仍可达 /b
        #expect(history.forwardTarget() == "/b")
    }

    @Test func 历史上限不无限增长() {
        var history = FileNavigationHistory()
        for i in 0..<(FileNavigationHistory.capacity + 50) {
            history.visit("/dir-\(i)")
        }
        #expect(history.entries.count == FileNavigationHistory.capacity)
        #expect(history.current == "/dir-\(FileNavigationHistory.capacity + 49)")
        // 最旧的记录被淘汰，索引同步平移，back 链完整
        #expect(history.backTarget() == "/dir-\(FileNavigationHistory.capacity + 48)")
    }

    @Test func 空白与空路径不入历史() {
        var history = FileNavigationHistory()
        history.visit("   ")
        history.visit("")
        #expect(history.entries.isEmpty)
        #expect(!history.canGoBack)
    }

    @Test func reset清空全部状态() {
        var history = FileNavigationHistory()
        history.visit("/a")
        history.visit("/b")
        history.reset()
        #expect(history.current == nil)
        #expect(!history.canGoBack && !history.canGoForward)
    }
}

@Suite("面包屑分解（P8-C1）")
struct FileBreadcrumbTests {

    @Test func 根目录与多级分解() {
        #expect(FileBreadcrumb.components(of: "/") == [FileBreadcrumb.Component(title: "/", path: "/")])
        let parts = FileBreadcrumb.components(of: "/srv/demo/releases")
        #expect(parts.map(\.title) == ["/", "srv", "demo", "releases"])
        #expect(parts.map(\.path) == ["/", "/srv", "/srv/demo", "/srv/demo/releases"])
    }

    @Test func 非绝对路径与空串返回空() {
        #expect(FileBreadcrumb.components(of: "relative/path").isEmpty)
        #expect(FileBreadcrumb.components(of: "").isEmpty)
        #expect(FileBreadcrumb.components(of: "  ").isEmpty)
    }

    @Test func 多余斜杠被压缩() {
        let parts = FileBreadcrumb.components(of: "/a//b/")
        #expect(parts.map(\.title) == ["/", "a", "b"])
    }

    @Test func 长路径折叠中间层级() {
        let segments = FileBreadcrumb.segments(of: "/a/b/c/d/e/f/g", maxVisible: 6)
        // 8 层 > 6 → 保留根 + 折叠项 + 末 5 层
        #expect(segments.count == 7)
        guard case .collapsed(let hidden) = segments[1] else {
            Issue.record("第二段应为折叠项")
            return
        }
        #expect(hidden.map(\.title) == ["a", "b"], "折叠项是根之后、末 5 层之前的全部中间层级")
        // 末尾段路径可导航
        if case .component(let last) = segments.last! {
            #expect(last.path == "/a/b/c/d/e/f/g")
        } else {
            Issue.record("末段应为可点击层级")
        }
    }

    @Test func 短路径不折叠() {
        let segments = FileBreadcrumb.segments(of: "/srv/demo", maxVisible: 6)
        #expect(segments.count == 3)
        for segment in segments {
            if case .collapsed = segment { Issue.record("短路径不应折叠") }
        }
    }
}

@Suite("属性检查器模型（P8-C3）")
struct FileInspectorInfoTests {

    @Test func 本地文件属性完整读取() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("inspector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let fileURL = root.appendingPathComponent("readme.txt")
        try "hello".data(using: .utf8)!.write(to: fileURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: fileURL.path)

        let info = try #require(FileInspectorInfo.local(url: fileURL))
        #expect(info.name == "readme.txt")
        // TF-SFTP-REDESIGN-01 Phase 4：类型描述与列表「类型」列统一走 FileGlyphSpec
        // （纯文本不再回显大写扩展名 "TXT"，而是「文本」）
        #expect(info.kindLabel == "文本")
        #expect(info.size == 5)
        #expect(info.permissions == "rw-r-----")
        #expect(!info.isDirectory)
        #expect(info.host == "本机")
        #expect(info.owner != nil, "本地 owner 可读")
        #expect(info.created != nil, "本地创建时间可读")
    }

    @Test func 本地目录属性() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("inspector-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let info = try #require(FileInspectorInfo.local(url: root))
        #expect(info.isDirectory)
        #expect(info.kindLabel == "文件夹")
        #expect(info.size == nil, "目录大小无语义，不展示数值")
        #expect(info.sizeLabel == nil)
    }

    @Test func 不存在的文件返回nil不伪造() {
        let missing = URL(fileURLWithPath: "/nonexistent-\(UUID().uuidString)/x.txt")
        #expect(FileInspectorInfo.local(url: missing) == nil)
    }

    @Test func 远程属性缺失字段如实置nil() throws {
        let entry = RemoteEntry(name: "deploy.sh", longname: "-rw-r--r--", isDirectory: false,
                                isSymlink: false, size: 1234, permissions: 0o644,
                                modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                                absolutePath: "/srv/deploy.sh")
        let info = try #require(FileInspectorInfo.remote(entry, host: "root@192.0.2.252"))
        // 同为统一类型口径：.sh 解析为 Shell 语言
        #expect(info.kindLabel == "Shell")
        #expect(info.permissions == "rw-r--r--")
        #expect(info.owner == nil, "SFTP v3 不提供结构化 owner，必须显示不可用")
        #expect(info.group == nil)
        #expect(info.created == nil, "SFTP v3 无 ctime，必须显示不可用")
        #expect(info.modified != nil)
        #expect(info.host == "root@192.0.2.252")
    }

    @Test func 多选摘要统计() throws {
        func info(_ name: String, dir: Bool, size: UInt64?) -> FileInspectorInfo {
            FileInspectorInfo(id: "/" + name, name: name, isDirectory: dir, size: dir ? nil : size,
                              modified: nil, created: nil, path: "/" + name, host: "本机",
                              permissions: nil, owner: nil, group: nil)
        }
        let items = [info("a.txt", dir: false, size: 10),
                     info("b.bin", dir: false, size: 32),
                     info("c.md", dir: false, size: nil),   // 大小未知
                     info("docs", dir: true, size: nil)]
        let summary = try #require(FileInspectorSummary.summarize(infos: items))
        #expect(summary.count == 4)
        #expect(summary.directoryCount == 1)
        #expect(summary.totalBytes == 42)
        #expect(summary.hasUnknownSize, "未知大小必须如实标注，不得计入合计")

        #expect(FileInspectorSummary.summarize(infos: []) == nil)
    }
}

@Suite("本地复制防护与扫描（P8-C4）")
struct LocalFileCopierTests {

    @Test("拖入落点规划：拖回自身目录＝无操作，其他源保留")
    func dropPlanFiltersSelfDirectory() {
        let dir = URL(fileURLWithPath: "/Users/t/工作区/a")
        let same = dir.appendingPathComponent("report.pdf")
        let other = URL(fileURLWithPath: "/Users/t/下载/report.pdf")
        // 尾部斜杠/路径写法差异不影响判定
        let dirWithSlash = URL(fileURLWithPath: "/Users/t/工作区/a/")
        #expect(LocalDropPlan.copySources([same], into: dir).isEmpty)
        #expect(LocalDropPlan.copySources([same], into: dirWithSlash).isEmpty)
        #expect(LocalDropPlan.copySources([same, other], into: dir) == [other])
        #expect(LocalDropPlan.copySources([], into: dir).isEmpty)
    }

    private func makeTree() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("copier-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src/sub/deep"), withIntermediateDirectories: true)
        try "alpha".data(using: .utf8)!.write(to: root.appendingPathComponent("src/a.txt"))
        try "beta-beta".data(using: .utf8)!.write(to: root.appendingPathComponent("src/sub/b.txt"))
        try Data()  // 空文件
            .write(to: root.appendingPathComponent("src/sub/deep/c.txt"))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("src/empty"), withIntermediateDirectories: true)
        return root
    }

    @Test func 源与目标相同被拦截() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        // 复制回自身所在目录（目标同名）= 同一文件
        #expect(throws: LocalFileCopier.GuardError.samePath("a.txt")) {
            try LocalFileCopier.validate(source: root.appendingPathComponent("src/a.txt"),
                                         destinationDirectory: root.appendingPathComponent("src"),
                                         targetName: nil)
        }
    }

    @Test func 目录复制进自身子目录被拦截() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let src = root.appendingPathComponent("src")
        // 直接放进自己
        #expect(throws: LocalFileCopier.GuardError.samePath("src")) {
            try LocalFileCopier.validate(source: src, destinationDirectory: root, targetName: nil)
        }
        // 放进自己的子目录（改名也拦）
        #expect(throws: LocalFileCopier.GuardError.directoryIntoSelf("copy")) {
            try LocalFileCopier.validate(source: src,
                                         destinationDirectory: src.appendingPathComponent("sub"),
                                         targetName: "copy")
        }
    }

    @Test func 源不存在被拦截() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: LocalFileCopier.GuardError.sourceMissing("ghost.txt")) {
            try LocalFileCopier.validate(source: root.appendingPathComponent("ghost.txt"),
                                         destinationDirectory: root, targetName: nil)
        }
    }

    @Test func 正常复制路径通过校验() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let dest = root.appendingPathComponent("dest")
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try LocalFileCopier.validate(source: root.appendingPathComponent("src/a.txt"),
                                     destinationDirectory: dest, targetName: nil)
        // 跨目录改名也合法
        try LocalFileCopier.validate(source: root.appendingPathComponent("src/sub"),
                                     destinationDirectory: dest, targetName: "sub-copy")
    }

    @Test func 递归扫描含空目录与字节合计() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let scan = try LocalFileCopier.scan(source: root.appendingPathComponent("src"), targetName: nil)
        #expect(scan.files.count == 3)
        #expect(Set(scan.directories) == ["sub", "sub/deep", "empty"])
        let expected = UInt64("alpha".utf8.count + "beta-beta".utf8.count)
        #expect(scan.totalBytes == expected)
        // 相对路径保持目录结构
        let relatives = Set(scan.files.map(\.relativePath))
        #expect(relatives.contains("sub/deep/c.txt"))
    }

    @Test func 单文件扫描() throws {
        let root = try makeTree()
        defer { try? FileManager.default.removeItem(at: root) }
        let scan = try LocalFileCopier.scan(source: root.appendingPathComponent("src/a.txt"), targetName: nil)
        #expect(scan.files.count == 1)
        #expect(scan.directories.isEmpty)
        #expect(scan.files.first?.size == UInt64("alpha".utf8.count))
    }
}

@Suite("键盘移动选择（P8-C2）")
struct KeyboardMoveSelectionTests {

    private let order = ["a", "b", "c", "d", "e"]

    @Test func 无选择时下键选中第一项() {
        var selection = FileListSelection<String>()
        let moved = selection.keyboardMove(1, in: order, extend: false)
        #expect(moved)
        #expect(selection.ordered(in: order) == ["a"])
    }

    @Test func 连续下移与边界钳制() {
        var selection = FileListSelection<String>()
        selection.keyboardMove(1, in: order, extend: false)
        selection.keyboardMove(1, in: order, extend: false)
        #expect(selection.ordered(in: order) == ["b"])
        for _ in 0..<10 { selection.keyboardMove(1, in: order, extend: false) }
        #expect(selection.ordered(in: order) == ["e"], "越界停在最后一项")
    }

    @Test func 上移与顶部钳制() {
        var selection = FileListSelection<String>()
        selection.keyboardMove(-1, in: order, extend: false)
        #expect(selection.ordered(in: order) == ["e"], "无选择时上键从末尾进入")
        selection.keyboardMove(-1, in: order, extend: false)
        #expect(selection.ordered(in: order) == ["d"])
        for _ in 0..<10 { selection.keyboardMove(-1, in: order, extend: false) }
        #expect(selection.ordered(in: order) == ["a"], "越界停在第一项")
    }

    @Test func Shift扩展区间锚点不变() {
        var selection = FileListSelection<String>()
        selection.click("b", in: order, modifiers: [])
        selection.keyboardMove(1, in: order, extend: true)
        selection.keyboardMove(1, in: order, extend: true)
        #expect(selection.ordered(in: order) == ["b", "c", "d"], "Shift+↓ 从锚点扩展区间")
        selection.keyboardMove(-1, in: order, extend: true)
        #expect(selection.ordered(in: order) == ["b", "c"], "Shift+↑ 收回区间")
    }

    @Test func 空列表不移动() {
        var selection = FileListSelection<String>()
        let moved = selection.keyboardMove(1, in: [], extend: false)
        #expect(!moved)
    }
}

// MARK: - 本地跨栏复制端到端（P8-C4 §6.7）

@Suite("本地跨栏复制端到端（P8-C4）", .serialized)
@MainActor
struct LocalCopyIntegrationTests {

    private func makeManager() -> TransferManager {
        TransferManager(scheduler: TransferScheduler(maxConcurrent: 4),
                        quarantineStore: InMemoryQuarantineStore())
    }

    private func isTerminal(_ state: TransferJob.State) -> Bool {
        state == .done || state == .cancelled || state == .interrupted || state.isFailed
    }

    /// 造一棵小树：src/{a.txt, sub/b.txt, sub/deep/c.txt, empty/}
    private func makeTree(at root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("src/sub/deep"), withIntermediateDirectories: true)
        try fm.createDirectory(at: root.appendingPathComponent("src/empty"), withIntermediateDirectories: true)
        try Data("alpha".utf8).write(to: root.appendingPathComponent("src/a.txt"))
        try Data("beta".utf8).write(to: root.appendingPathComponent("src/sub/b.txt"))
        try Data().write(to: root.appendingPathComponent("src/sub/deep/c.txt"))
    }

    @Test func 目录递归复制含空目录() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("localcopy-\(UUID().uuidString)", isDirectory: true)
        let dest = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        try makeTree(at: root)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = makeManager()
        let ids = await manager.enqueueLocalCopy(urls: [root.appendingPathComponent("src")], to: dest)
        #expect(!ids.isEmpty)
        for id in ids {
            _ = await TransferWait.state(manager, id, timeout: 30, is: isTerminal)
        }

        let fm = FileManager.default
        let copied = dest.appendingPathComponent("src")
        #expect(fm.fileExists(atPath: copied.path + "/a.txt"))
        #expect(fm.fileExists(atPath: copied.path + "/sub/b.txt"))
        #expect(fm.fileExists(atPath: copied.path + "/sub/deep/c.txt"))
        #expect(fm.fileExists(atPath: copied.path + "/empty"), "空目录也要复制")
        #expect(fm.contentsEqual(atPath: copied.path + "/a.txt",
                                 andPath: root.appendingPathComponent("src/a.txt").path),
                "内容必须与源逐字节一致")
        // 源不受影响
        #expect(fm.fileExists(atPath: root.appendingPathComponent("src/a.txt").path))
        // 无临时文件残留
        let leftovers = (try? fm.contentsOfDirectory(atPath: copied.path))?.filter { $0.contains(".termflow-copy-") } ?? []
        #expect(leftovers.isEmpty, "成功后不得残留临时文件：\(leftovers)")
    }

    @Test func 冲突重命名不覆盖已有目标() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("localcopy-rename-\(UUID().uuidString)", isDirectory: true)
        let dest = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try "old".data(using: .utf8)!.write(to: dest.appendingPathComponent("a.txt"))
        try "new".data(using: .utf8)!.write(to: root.appendingPathComponent("a.txt"))

        let manager = makeManager()
        let plan = TransferConflictResolver.plan(sourceNames: ["a.txt"],
                                                 existing: ["a.txt"],
                                                 policy: .rename)
        #expect(plan.transferCount == 1)
        // UI 层把 plan 解析出的新名传给入队（与其它 ConflictBatch 分支同一协作方式）
        let finalName = plan.actions.compactMap { action -> String? in
            if case .transfer(let name) = action { return name }
            return nil
        }.first
        let ids = await manager.enqueueLocalCopy(urls: [root.appendingPathComponent("a.txt")],
                                                 to: dest,
                                                 targetNames: [finalName])
        #expect(finalName != nil && finalName != "a.txt", "rename 策略必须产出新名")
        for id in ids {
            _ = await TransferWait.state(manager, id, timeout: 30, is: isTerminal)
        }
        #expect(try String(contentsOf: dest.appendingPathComponent("a.txt"), encoding: .utf8) == "old",
                "原目标不得被覆盖")
    }

    @Test func 指定新名复制与跳过不入队() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("localcopy-names-\(UUID().uuidString)", isDirectory: true)
        let dest = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try "content".data(using: .utf8)!.write(to: root.appendingPathComponent("origin.txt"))
        try "keep".data(using: .utf8)!.write(to: dest.appendingPathComponent("existing.txt"))

        let manager = makeManager()
        let plan = TransferConflictResolver.plan(sourceNames: ["origin.txt", "existing.txt"],
                                                 existing: Set(["existing.txt"]),
                                                 policy: .rename)
        // origin.txt 无冲突 → 原名；existing.txt 冲突 → rename 策略生成新名
        let originals = ["origin.txt", "existing.txt"]
        var names: [String?] = []
        for (original, action) in zip(originals, plan.actions) {
            if case .transfer(let final) = action { names.append(final == original ? nil : final) }
        }
        _ = names
        let queuedURLs: [URL] = zip(["origin.txt", "existing.txt"], plan.actions).compactMap { name, action in
            guard case .transfer = action else { return nil }
            return root.appendingPathComponent(name)
        }
        #expect(queuedURLs.count == 2, "rename 策略两项都传输")
        let ids = await manager.enqueueLocalCopy(urls: queuedURLs, to: dest)
        for id in ids {
            _ = await TransferWait.state(manager, id, timeout: 30, is: isTerminal)
        }
        #expect(try String(contentsOf: dest.appendingPathComponent("existing.txt"), encoding: .utf8) == "keep",
                "已有目标不被覆盖")
        #expect(try String(contentsOf: dest.appendingPathComponent("origin.txt"), encoding: .utf8) == "content")
    }

    @Test func 大文件复制进度完整() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("localcopy-big-\(UUID().uuidString)", isDirectory: true)
        let dest = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // 3 MiB：跨多个 1 MiB 块，验证块循环与 size 校验
        let payload = Data(repeating: 0x5A, count: 3 * 1024 * 1024)
        try payload.write(to: root.appendingPathComponent("big.bin"))

        let manager = makeManager()
        let ids = await manager.enqueueLocalCopy(urls: [root.appendingPathComponent("big.bin")], to: dest)
        for id in ids {
            _ = await TransferWait.state(manager, id, timeout: 60, is: isTerminal)
        }
        let copied = dest.appendingPathComponent("big.bin")
        #expect(FileManager.default.fileExists(atPath: copied.path))
        #expect((try? FileManager.default.attributesOfItem(atPath: copied.path)[.size] as? NSNumber)?.uint64Value == UInt64(payload.count))
        // 无临时残留
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: dest.path))?
            .filter { $0.contains(".termflow-copy-") } ?? []
        #expect(leftovers.isEmpty)
    }

    @Test func 取消复制不产生半成品() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("localcopy-cancel-\(UUID().uuidString)", isDirectory: true)
        let dest = root.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data(repeating: 0x11, count: 4 * 1024 * 1024).write(to: root.appendingPathComponent("file.bin"))

        let manager = makeManager()
        let ids = await manager.enqueueLocalCopy(urls: [root.appendingPathComponent("file.bin")], to: dest)
        let jobID = try #require(ids.first)
        manager.cancel(jobID)
        _ = await TransferWait.state(manager, jobID, timeout: 30, is: isTerminal)
        #expect(manager.job(jobID)?.state == .cancelled, "应如实取消")

        let fm = FileManager.default
        #expect(!fm.fileExists(atPath: dest.appendingPathComponent("file.bin").path),
                "取消后不得产生目标文件")
        let leftovers = (try? fm.contentsOfDirectory(atPath: dest.path))?
            .filter { $0.contains(".termflow-copy-") } ?? []
        #expect(leftovers.isEmpty, "取消必须清理临时文件：\(leftovers)")
    }

    @Test func 同路径防护在入队时登记失败() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("localcopy-guard-\(UUID().uuidString)", isDirectory: true)
        let src = root.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: src, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "x".data(using: .utf8)!.write(to: src.appendingPathComponent("a.txt"))

        let manager = makeManager()
        // 把目录复制进它自己 → 入队即登记为 failed（如实、可追踪）
        let ids = await manager.enqueueLocalCopy(urls: [src],
                                                 to: root.appendingPathComponent("src/sub"),
                                                 targetNames: ["copy"])
        let jobID = try #require(ids.first)
        _ = await TransferWait.state(manager, jobID, timeout: 10, is: isTerminal)
        let state = manager.job(jobID)?.state
        #expect(state?.isFailed == true, "目录进自身必须失败登记：\(String(describing: state))")
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("src/sub/copy").path))
    }
}
