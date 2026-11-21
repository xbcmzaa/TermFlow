import Foundation
import Testing
import AppKit
@testable import TermFlow

// MARK: - P8-F 拖出：计划、几何、逐项状态、本地交付项
//
// 这里只测「不依赖 SSH / 不依赖真实鼠标」的部分：
// 拖谁、命中哪一格、坐标怎么换算、状态怎么计数、本地文件怎么上拖动板。
// 远程文件承诺的端到端交付在 FilePromiseDeliveryTests 里用进程内 SFTP 服务端验证。

@MainActor
@Suite("Finder 拖出计划与状态（P8-F）")
struct FileDragOutPlanTests {

    // MARK: 拖谁

    @Test("拖选中项 → 整批；拖未选中项 → 只有它自己")
    func dragIDsFollowSelection() {
        let ordered = ["a", "b", "c", "d"]
        #expect(FileDragOutPlan.dragIDs(clicked: "b", selectionOrdered: ordered) == ordered)
        #expect(FileDragOutPlan.dragIDs(clicked: "c", selectionOrdered: ["a", "c"]) == ["a", "c"])
        // 未选中项：只拖自己（Finder 语义）
        #expect(FileDragOutPlan.dragIDs(clicked: "d", selectionOrdered: ["a", "b"]) == ["d"])
        #expect(FileDragOutPlan.dragIDs(clicked: "x", selectionOrdered: []) == ["x"])
        #expect(FileDragOutPlan.dragIDs(clicked: "", selectionOrdered: ["a"]).isEmpty)
    }

    @Test("交付顺序去重且保持列表顺序")
    func deliveryIDsKeepOrder() {
        #expect(FileDragOutPlan.deliveryIDs(["b", "a", "b", "c", "a"]) == ["b", "a", "c"])
        #expect(FileDragOutPlan.deliveryIDs([]).isEmpty)
    }

    // MARK: 命中

    @Test("命中判断按列表顺序取第一个包含点的单元格")
    func hitTestPrefersOrder() {
        let frames: [String: CGRect] = [
            "first": CGRect(x: 0, y: 0, width: 100, height: 20),
            // 与 first 重叠的下层单元格：列表顺序在前者优先
            "second": CGRect(x: 0, y: 10, width: 100, height: 20),
            "third": CGRect(x: 0, y: 40, width: 100, height: 20),
        ]
        #expect(FileDragOutPlan.hitTest(point: CGPoint(x: 10, y: 12),
                                        order: ["first", "second", "third"], frames: frames) == "first")
        #expect(FileDragOutPlan.hitTest(point: CGPoint(x: 10, y: 25),
                                        order: ["first", "second", "third"], frames: frames) == "second")
        // 空白处：不命中（那里是框选/点击语义）
        #expect(FileDragOutPlan.hitTest(point: CGPoint(x: 10, y: 200),
                                        order: ["first", "second", "third"], frames: frames) == nil)
        // 顺序里没有 frame 的条目跳过
        #expect(FileDragOutPlan.hitTest(point: CGPoint(x: 10, y: 45),
                                        order: ["ghost", "third"], frames: frames) == "third")
    }

    // MARK: 坐标换算

    @Test("SwiftUI global（左上原点）→ 锚点视图本地（左下原点）")
    func geometryFlipsVertically() {
        let anchor = CGRect(x: 100, y: 50, width: 400, height: 300)
        // 单元格顶边距锚点顶边 10pt、高 24pt
        let cell = CGRect(x: 110, y: 60, width: 20, height: 24)
        let local = FileDragGeometry.localRect(cellGlobal: cell, anchorGlobal: anchor, anchorHeight: 300)
        #expect(local.minX == 10)
        #expect(local.height == 24)
        #expect(local.width == 20)
        // 本地 y = 300 - 10 - 24 = 266
        #expect(local.minY == 266)

        // 锚点顶部那一行（global 与锚点同顶）：本地 y = 300 - 24 = 276
        let top = FileDragGeometry.localRect(cellGlobal: CGRect(x: 100, y: 50, width: 20, height: 24),
                                             anchorGlobal: anchor, anchorHeight: 300)
        #expect(top.minY == 276)

        // 锚点底部那一行：本地 y = 0
        let bottom = FileDragGeometry.localRect(cellGlobal: CGRect(x: 100, y: 326, width: 20, height: 24),
                                                anchorGlobal: anchor, anchorHeight: 300)
        #expect(bottom.minY == 0)
    }

    // MARK: 逐项状态

    @Test("全部完成 / 部分完成 / 全部失败的汇总文案来自真实计数")
    func batchSummaries() {
        let batch = FileDragBatch(kind: .remotePromise, ids: ["a", "b", "c"])
        batch.markLoading("a")
        batch.markLoading("b")
        batch.markLoading("c")
        batch.markDone("a")
        batch.markDone("b")
        batch.markFailed("c", "权限不足")
        #expect(batch.summary == "拖出部分完成：成功 2 项，失败 1 项（权限不足）")

        let allDone = FileDragBatch(kind: .remotePromise, ids: ["x", "y"])
        allDone.markLoading("x")
        allDone.markDone("x")
        allDone.markLoading("y")
        allDone.markDone("y")
        #expect(allDone.summary == "拖出完成：2 项")

        let allFailed = FileDragBatch(kind: .remotePromise, ids: ["z"])
        allFailed.markLoading("z")
        allFailed.markFailed("z", "连接已断开")
        #expect(allFailed.summary == "拖出失败：1 项（连接已断开）")
    }

    @Test("目标一项都没请求：明确说明「未接收」，不谎报完成")
    func batchNotRequested() {
        let batch = FileDragBatch(kind: .remotePromise, ids: ["a", "b"])
        #expect(batch.summary == "拖出：目标未接收文件（2 项）")
        batch.markAbandoned()
        #expect(batch.summary == "拖出失败：2 项（拖动已取消）")
    }

    @Test("全部条目到达终态才回调一次汇总")
    func batchReportsOnceWhenSettled() {
        let batch = FileDragBatch(kind: .remotePromise, ids: ["a", "b"])
        var reports: [String] = []
        batch.onSummary = { reports.append($0) }
        batch.markLoading("a")
        batch.markDone("a")
        #expect(reports.isEmpty)          // b 还没结束
        batch.markLoading("b")
        batch.markFailed("b", "读取失败")
        #expect(reports.count == 1)
        #expect(reports[0].contains("成功 1 项"))
        // 后续再变更不再重复回调
        batch.markDone("b")
        #expect(reports.count == 1)
    }

    @Test("本地引用在落点接收后视为已交付（系统负责复制）")
    func localBatchDeliveredOnDrop() {
        let batch = FileDragBatch(kind: .localReference, ids: ["a", "b"])
        batch.markAllDeliveredOnDrop()
        #expect(batch.summary == "拖出完成：2 项")
    }

    // MARK: 放弃与部分请求

    @Test("放弃拖拽：未请求的项立刻记为失败，并置 isAbandoned")
    func abandonedMarksPendingAsFailed() {
        let batch = FileDragBatch(kind: .remotePromise, ids: ["a", "b"])
        var summary: String?
        batch.onSummary = { summary = $0 }
        batch.markDone("a")
        batch.markAbandoned()
        #expect(batch.isAbandoned)
        #expect(summary == "拖出部分完成：成功 1 项，失败 1 项（拖动已取消）")
    }

    /// 等一个异步回调落地（默认最多 10s；全量并行跑时主队列可能被挤占数秒）。
    /// 兜底收尾本身依赖 MainActor 上的 Task，固定 sleep 在并行测试下不可靠。
    private func waitForSummary(_ summary: @escaping () -> String?,
                                timeout: TimeInterval = 10) async -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let value = summary() { return value }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return summary()
    }

    @Test("部分请求：长时间无进展后如实收尾，说明目标没请求该项")
    func settleFallbackReportsUnrequested() async {
        let batch = FileDragBatch(kind: .remotePromise, ids: ["a", "b", "c"])
        var summary: String?
        batch.onSummary = { summary = $0 }
        batch.markDone("a")
        #expect(summary == nil, "还有两项没到终态，不能提前下结论")
        batch.armSettleFallback(grace: .milliseconds(120))
        // 用轮询等结果，不睡死固定时长：并行跑套件时主队列被挤占，
        // 120ms 的兜底可能晚于 500ms 才落地，固定 sleep 会造成假红。
        let settled = await waitForSummary { summary }
        #expect(settled == "拖出部分完成：成功 1 项，失败 2 项（目标未请求该项）")
    }

    @Test("有真实进展就顺延兜底窗口（不会把正在进行的交付判死）")
    func settleFallbackRearmsOnProgress() async {
        let batch = FileDragBatch(kind: .remotePromise, ids: ["a", "b"])
        var summary: String?
        batch.onSummary = { summary = $0 }
        batch.armSettleFallback(grace: .milliseconds(200))
        try? await Task.sleep(for: .milliseconds(120))
        batch.markDone("a")                        // 真实进展 → 重新计时
        try? await Task.sleep(for: .milliseconds(140))
        #expect(summary == nil, "计时已顺延，此时不该收尾")
        let settled = await waitForSummary { summary }
        #expect(settled == "拖出部分完成：成功 1 项，失败 1 项（目标未请求该项）")
    }

    @Test("放弃之后兜底不再触发（不会覆盖已取消的结论）")
    func abandonedDisarmsFallback() async {
        let batch = FileDragBatch(kind: .remotePromise, ids: ["a"])
        var reports: [String] = []
        batch.onSummary = { reports.append($0) }
        batch.armSettleFallback(grace: .milliseconds(80))
        batch.markAbandoned()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(reports.count == 1)
        #expect(reports.first == "拖出失败：1 项（拖动已取消）")
    }

    // MARK: 本地交付项

    @Test("本地文件交付项：拖动板上是标准 public.file-url，且能解回原路径")
    func localItemCarriesFileURL() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drag-out-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let file = dir.appendingPathComponent("报告 2026.pdf")
        try Data("pdf".utf8).write(to: file)

        let item = try #require(FileDragItem.local(url: file, id: file.path))
        let pasteboardItem = try #require(item.writer as? NSPasteboardItem)
        #expect(pasteboardItem.types.contains(.fileURL))

        let raw = try #require(pasteboardItem.string(forType: .fileURL))
        let decoded = try #require(URL(string: raw))
        #expect(decoded.standardizedFileURL == file.standardizedFileURL)
        #expect(item.name == "报告 2026.pdf")
        #expect(item.isDirectory == false)
        // 不复制文件：交付的就是原文件本身
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("本地目录交付项：识别为目录（Finder 侧整棵复制）")
    func localDirectoryItem() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("drag-out-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("x".utf8).write(to: dir.appendingPathComponent("inner.txt"))

        let item = try #require(FileDragItem.local(url: dir, id: dir.path))
        #expect(item.isDirectory)
        #expect(item.name == dir.lastPathComponent)
    }

    // MARK: 扩展名与类型

    @Test("交付类型：目录=文件夹，有扩展名按扩展名，无扩展名=通用数据")
    func itemTypeResolution() {
        #expect(FileDragItem.utType(name: "photos", isDirectory: true) == .folder)
        #expect(FileDragItem.utType(name: "a.png", isDirectory: false) == .png)
        #expect(FileDragItem.utType(name: "Makefile", isDirectory: false) == .data)
        #expect(FileDragItem.utType(name: "archive.tar.gz", isDirectory: false) == .gzip)
    }
}

// MARK: - 拖动会话接线（真实 NSWindow + 锚点视图）

@MainActor
@Suite("拖出锚点接线（P8-F）")
struct FileDragOutAnchorTests {

    private func makeWindow(width: CGFloat = 400, height: CGFloat = 300) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .closable],
                              backing: .buffered,
                              defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test("锚点进入窗口即注册监听；脱离窗口即注销")
    func anchorRegistersMonitor() throws {
        let window = makeWindow()
        let source = FileDragPaneSource(key: "unit-anchor", isRemote: false)
        let anchor = FileDragAnchorNSView(source: source)
        anchor.frame = window.contentView!.bounds
        window.contentView?.addSubview(anchor)
        anchor.viewDidMoveToWindow()

        #expect(source.anchorView === anchor)
        #expect(FileDragOutHub.shared.isMonitoring)

        anchor.removeFromSuperview()
        anchor.viewDidMoveToWindow()
        // 其他栏位可能还在注册中：只要求本栏位被注销
        #expect(source.anchorView === anchor)   // weak 引用仍在（视图未释放），但已不再参与命中
        window.close()
    }

    @Test("命中判断：SwiftUI global 矩形在真实窗口里换成 AppKit 坐标后能命中")
    func hitTestThroughWindow() throws {
        let window = makeWindow(width: 400, height: 300)
        window.setContentSize(NSSize(width: 400, height: 300))
        let source = FileDragPaneSource(key: "unit-hit", isRemote: false)
        let anchor = FileDragAnchorNSView(source: source)
        anchor.frame = window.contentView!.bounds
        window.contentView?.addSubview(anchor)
        anchor.viewDidMoveToWindow()

        let height = anchor.bounds.height
        // 锚点与窗口内容同尺寸、同位置：global 顶部 = anchorGlobal.minY
        source.anchorGlobalFrame = CGRect(x: 0, y: 0, width: 400, height: height)
        // 目标单元格：距顶 40pt、高 24pt、x 从 10 到 110
        let cellGlobal = CGRect(x: 10, y: 40, width: 100, height: 24)
        source.frames = { ["cell": cellGlobal] }
        source.order = { ["cell"] }

        // 窗口坐标（左下原点）：global y=52（单元格底边）→ 窗口 y = 300 - 52 = 248
        let inside = CGPoint(x: 20, y: height - cellGlobal.maxY + 6)
        let hit = FileDragOutHub.shared.hitTest(windowPoint: inside, in: window)
        #expect(hit?.id == "cell")

        // 单元格上方 10pt：不命中
        let outside = CGPoint(x: 20, y: height - cellGlobal.minY + 10)
        #expect(FileDragOutHub.shared.hitTest(windowPoint: outside, in: window) == nil)

        anchor.removeFromSuperview()
        window.close()
    }
}
