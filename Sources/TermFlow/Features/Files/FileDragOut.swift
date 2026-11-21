@preconcurrency import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - P8-F Finder 多文件拖出
//
// 为什么需要这一层：
// SwiftUI 的 `.onDrag` 只能交出一个 NSItemProvider，而 Finder 的一个拖动条目
// 对应一个 pasteboard item —— 所以 `.onDrag` 天生只能拖出一条。要让 Finder
// 接收**全部选中项**，必须用 AppKit 的 NSDraggingSession，一次挂 N 个条目。
//
// 分工：
//  - 本文件：拖动会话（谁被拖、怎么开始、怎么结束）、逐项状态计数、落点命中换算；
//  - RemoteDragOutService：远程条目如何物化成本地文件（经传输队列，可取消）；
//  - 两栏视图：把「选中项 / 单元格 frame / 交付项构造」注册进来。
//
// 交互不重写：SwiftUI 的单击/双击/框选全部保持原样。这里只旁听鼠标事件
// （本地事件监听只读不消费），达到拖动阈值后由 AppKit 接管这一次拖动。

// MARK: - 诊断日志

enum FileDragOutDiagnostics {

    static var logURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/TermFlow", isDirectory: true)
            .appendingPathComponent("dragout.log")
    }

    private static let lock = NSLock()

    /// 追加一行；写日志失败一律忽略，绝不影响拖拽主流程
    static func log(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        guard let data = "[\(stamp)] \(message)\n".data(using: .utf8) else { return }
        lock.lock()
        defer { lock.unlock() }
        let url = logURL
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try? fm.createDirectory(at: url.deletingLastPathComponent(),
                                    withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: nil)
        }
        guard let handle = try? FileHandle(forWritingTo: url) else { return }
        defer { try? handle.close() }
        try? handle.seekToEnd()
        try? handle.write(contentsOf: data)
    }
}

extension UTType {
    /// Finder 文件承诺条目上出现的系统类型。
    /// 远程条目以 NSFilePromiseProvider 上拖动板（多条目 + 目录交付的唯一公开通道），
    /// 应用内落点据此识别「这一拖是一次远程拖出」，再从拖拽中枢取来源信息。
    static let filePromiseContentType = UTType(importedAs: "com.apple.pasteboard.promised-file-content-type")
}

// MARK: - 拖出计划（纯逻辑，可单测）

enum FileDragOutPlan {

    /// 触发拖动的最小平移距离（与 Finder 一致：位移不足视为点击）
    static let threshold: CGFloat = 4

    /// Finder 语义：拖动**选中项**里的任意一项 → 整批；
    /// 拖动**未选中项** → 只拖它自己（并且它成为选择）。
    static func dragIDs(clicked: String, selectionOrdered: [String]) -> [String] {
        guard !clicked.isEmpty else { return [] }
        return selectionOrdered.contains(clicked) ? selectionOrdered : [clicked]
    }

    /// 拖动图标/行时按 cursor 处的条目决定「是否从这一栏发起」。
    /// 返回 nil 表示落点在空白处（框选/点击语义，不参与拖出）。
    static func hitTest(point: CGPoint,
                        order: [String],
                        frames: [String: CGRect]) -> String? {
        for id in order {
            guard let frame = frames[id] else { continue }
            if frame.contains(point) { return id }
        }
        return nil
    }

    /// 同一批拖出里的交付顺序：保持列表顺序，结果与界面所见一致
    static func deliveryIDs(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }
}

// MARK: - 坐标系换算

enum FileDragGeometry {

    /// 单元格的 SwiftUI `.global` 矩形 → 锚点 NSView 的本地坐标（非翻转视图，原点左下）。
    ///
    /// 实测（macOS 15）：SwiftUI `.global` 的原点是**窗口左上角**、y 向下；
    /// 锚点视图与它同尺寸对齐，因此换算只有一次 y 翻转，不含任何缩放。
    static func localRect(cellGlobal: CGRect,
                          anchorGlobal: CGRect,
                          anchorHeight: CGFloat) -> CGRect {
        CGRect(x: cellGlobal.minX - anchorGlobal.minX,
               y: anchorHeight - (cellGlobal.maxY - anchorGlobal.minY),
               width: cellGlobal.width,
               height: cellGlobal.height)
    }
}

// MARK: - 单元格几何持有者

/// 单元格 frame 的持有者。
/// 用**引用类型**而不是 @State：滚动时每帧都会更新它，若写进 @State 会让整栏重渲染，
/// 拖出命中判断也就不需要等下一次渲染同步。
final class FileCellFrameStore {
    var frames: [String: CGRect] = [:]
}

// MARK: - 一次拖拽的逐项状态

/// 诚实计数：只统计**真实发生**的请求/完成/失败，不预测、不补齐。
/// 本地条目交给系统的是文件引用（系统在落点直接复制），没有逐项回调；
/// 远程条目每项一个文件承诺，请求、完成、失败都能逐项感知。
@MainActor
final class FileDragBatch {

    enum ItemState: Equatable {
        case pending            // 尚未被目标请求
        case loading            // 目标已请求，正在准备文件
        case done
        case failed(String)
    }

    enum Kind {
        case localReference
        case remotePromise
    }

    let kind: Kind
    private let ids: [String]
    private var states: [String: ItemState] = [:]
    private var reported = false
    /// 汇总只报一次（全部条目到达终态时）
    var onSummary: ((String) -> Void)?

    init(kind: Kind, ids: [String]) {
        self.kind = kind
        self.ids = FileDragOutPlan.deliveryIDs(ids)
        for id in self.ids { states[id] = .pending }
    }

    var total: Int { ids.count }
    var isEmpty: Bool { ids.isEmpty }

    func markLoading(_ id: String) {
        guard states[id] == .pending else { return }
        states[id] = .loading
        rearmIfNeeded()
    }

    func markDone(_ id: String) {
        states[id] = .done
        finishIfSettled()
        rearmIfNeeded()
    }

    func markFailed(_ id: String, _ message: String) {
        states[id] = .failed(message)
        finishIfSettled()
        rearmIfNeeded()
    }

    /// 本地引用：落点接收（operation 非空）即视为系统已完成复制
    func markAllDeliveredOnDrop() {
        guard kind == .localReference else { return }
        for id in ids where states[id] == .pending || states[id] == .loading {
            states[id] = .done
        }
        finishIfSettled()
    }

    /// 拖动被放弃（Esc / 拖回原处 / 目标拒绝）：未请求的条目明确记为未交付
    func markAbandoned() {
        isAbandoned = true
        settleTask?.cancel()
        settleTask = nil
        for id in ids {
            switch states[id] {
            case .pending, .none:
                states[id] = .failed("拖动已取消")
            default:
                break
            }
        }
        finishIfSettled()
    }

    /// 本次拖动是否已被放弃。承诺写入回调可能在放弃之后才迟到（Finder 已经不再需要它），
    /// 那时必须直接拒绝，而不是继续跑一条后台下载 —— 否则会出现
    /// 「用户按了 Esc，传输中心里却还在下」的幽灵任务。
    private(set) var isAbandoned = false

    // MARK: 部分请求兜底
    //
    // 承诺协议没有「目标是否还会请求我」的回调：Finder 只接受部分条目时（某些目标只收
    // 单文件），其余条目永远停在 pending，`finishIfSettled` 就永远不出汇总，用户拖完
    // 什么提示都没有。这里在拖动结束后挂一个兜底：期间只要还有真实进展就顺延，
    // 长时间完全无进展才如实报「目标未请求该项」—— 这是事实描述，不是编出来的进度。

    private var settleTask: Task<Void, Never>?
    /// 无进展多久之后判定「目标不会再请求这些条目」。测试可注入更短的窗口。
    static let settleGrace: Duration = .seconds(300)
    private var settleGraceValue: Duration = FileDragBatch.settleGrace

    func armSettleFallback(grace: Duration? = nil) {
        guard kind == .remotePromise, !isAbandoned, !reported else { return }
        if let grace { settleGraceValue = grace }
        settleTask?.cancel()
        let window = settleGraceValue
        settleTask = Task { [weak self] in
            try? await Task.sleep(for: window)
            guard !Task.isCancelled else { return }
            await self?.settleUnrequested()
        }
    }

    private func settleUnrequested() {
        settleTask = nil
        guard !reported, !isAbandoned else { return }
        var changed = false
        for id in ids where states[id] == .pending {
            states[id] = .failed("目标未请求该项")
            changed = true
        }
        if changed { finishIfSettled() }
    }

    /// 有真实进展就顺延兜底窗口（已经收尾或没挂过兜底则什么都不做）
    private func rearmIfNeeded() {
        guard settleTask != nil else { return }
        armSettleFallback()
    }

    /// 汇总文案：数字全部来自真实状态
    var summary: String {
        var done = 0
        var failed: [String] = []
        var pending = 0
        for id in ids {
            switch states[id] {
            case .done: done += 1
            case .failed(let message): failed.append(message)
            case .pending, .loading: pending += 1
            case .none: pending += 1
            }
        }
        if done == 0, failed.isEmpty, pending == total {
            return "拖出：目标未接收文件（\(total) 项）"
        }
        if failed.isEmpty, pending == 0 {
            return "拖出完成：\(done) 项"
        }
        if done == 0, !failed.isEmpty {
            return "拖出失败：\(failed.count) 项（\(failed[0])）"
        }
        var text = "拖出部分完成：成功 \(done) 项，失败 \(failed.count) 项"
        if let first = failed.first { text += "（\(first)）" }
        return text
    }

    private func finishIfSettled() {
        guard !reported else { return }
        for id in ids {
            switch states[id] {
            case .done, .failed: continue
            default: return
            }
        }
        reported = true
        settleTask?.cancel()
        settleTask = nil
        onSummary?(summary)
    }
}

// MARK: - 拖出条目

/// 一个交付条目 = 一个 pasteboard item。Finder 收到几个 item 就落几个文件。
struct FileDragItem {

    let id: String
    let name: String
    let isDirectory: Bool
    /// pasteboard 上的这一个条目：本地文件是 file URL，远程条目是文件承诺
    let writer: NSPasteboardWriting
    /// 远程条目：承诺对象（需保活到写入结束，取消时撤销已提交的下载）
    let promise: RemoteFilePromise?

    /// 本地条目：交出**原始文件 URL**（不复制、不改内容），
    /// Finder 落点自行复制，目录由 Finder 整棵复制
    static func local(url: URL, id: String) -> FileDragItem? {
        let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory ?? false
        let item = NSPasteboardItem()
        // 标准文件 URL 类型：Finder、本应用内的两栏落点都按这一类型识别
        item.setString(url.absoluteString, forType: .fileURL)
        item.setString(url.path, forType: .string)
        return FileDragItem(id: id, name: url.lastPathComponent, isDirectory: isDirectory,
                            writer: item, promise: nil)
    }

    @MainActor
    func cancel() {
        promise?.cancel()
    }

    var icon: NSImage {
        let image = NSWorkspace.shared.icon(for: Self.utType(name: name, isDirectory: isDirectory))
        image.size = NSSize(width: 32, height: 32)
        return image
    }

    static func utType(name: String, isDirectory: Bool) -> UTType {
        if isDirectory { return .folder }
        let ext = (name as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext) { return type }
        return .data
    }
}

// MARK: - 栏位注册

/// 一栏参与拖出的全部状态。视图每次渲染把最新的选择/几何推上来；
/// 拖动开始的一刻再求值交付条目 —— 于是「拖到一半切目录/换连接」不会改变来源（D2）。
@MainActor
final class FileDragPaneSource {

    let key: String
    /// 远程栏：交付走「文件承诺 + 下载」；本地栏：直接交文件引用
    let isRemote: Bool
    weak var anchorView: NSView?
    /// 锚点视图的 SwiftUI `.global` frame（与单元格 frame 同一坐标空间）
    var anchorGlobalFrame: CGRect = .zero
    /// 单元格 frame（SwiftUI `.global`）。用闭包而不是快照：滚动/刷新后无需等下一次渲染，
    /// 命中判断拿到的永远是当前几何
    var frames: () -> [String: CGRect] = { [:] }
    /// 当前列表顺序 / 当前选择（同理由视图实时读取）
    var order: () -> [String] = { [] }
    var selected: () -> Set<String> = { [] }
    /// 拖动开始瞬间求值：给定 id 列表 → 交付条目（连接身份、路径、元数据在此刻冻结）
    var buildItems: (([String], FileDragBatch) -> [FileDragItem])?
    /// 拖动未选中项时：把它设为唯一选择（Finder 语义）
    var selectOnly: ((String) -> Void)?
    var onStatus: ((String) -> Void)?

    init(key: String, isRemote: Bool) {
        self.key = key
        self.isRemote = isRemote
    }
}

/// NSEvent 不是 Sendable：用 @unchecked Sendable 的盒子在「本地事件监听回调」与主线程逻辑之间传递。
/// 读写都发生在主线程（addLocalMonitorForEvents 的回调同步在主线程执行），不存在跨线程访问。
final class MouseEventBox: @unchecked Sendable {
    let event: NSEvent
    init(_ event: NSEvent) { self.event = event }
}

// MARK: - 拖动会话中枢
//
// 一个进程一个中枢：监听左键事件（**只读不消费**，SwiftUI 的单击/双击/框选行为不变），
// 命中单元格且位移超过阈值时，用 AppKit 起一次多条目拖动会话。

@MainActor
final class FileDragOutHub: NSObject, NSDraggingSource {

    static let shared = FileDragOutHub()

    private var sources: [String: FileDragPaneSource] = [:]
    private var monitor: Any?
    private var pendingDown: MouseEventBox?
    private var pendingDownPoint: CGPoint = .zero
    private var pendingWindowNumber: Int = 0
    private var pendingHit: (source: FileDragPaneSource, id: String)?
    private var activeSession: NSDraggingSession?
    private var activeItems: [FileDragItem] = []
    private var activeBatch: FileDragBatch?
    private var activeSource: FileDragPaneSource?
    /// 当前这一次拖拽的远程来源（应用内落点用它解析交付内容；拖动结束即清空）
    private(set) var activeRemoteEntries: [RemoteEntry] = []

    /// 事件监听是否已装上（诊断/测试用）
    var isMonitoring: Bool { monitor != nil }

    // MARK: 注册

    func register(_ source: FileDragPaneSource) {
        sources[source.key] = source
        installMonitorIfNeeded()
    }

    func unregister(key: String) {
        sources[key] = nil
        if sources.isEmpty { removeMonitor() }
    }

    // MARK: 事件旁听

    private func installMonitorIfNeeded() {
        guard monitor == nil else { return }
        FileDragOutDiagnostics.log("hub.monitor.install panes=\(sources.count)")
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            // NSEvent 不是 Sendable：只把「判断用的原始值」带进主线程，
            // 事件对象本身装进 @unchecked Sendable 盒子（主线程内读写）
            let type = event.type
            let windowNumber = event.windowNumber
            let point = event.locationInWindow
            let box = MouseEventBox(event)
            MainActor.assumeIsolated {
                self.observe(type: type, windowNumber: windowNumber, point: point, box: box)
            }
            // 只旁听：事件原样返回，SwiftUI 的单击/双击/框选不受影响
            return event
        }
    }

    private func removeMonitor() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        FileDragOutDiagnostics.log("hub.monitor.remove")
        FileDragOutDiagnostics.log("hub.monitor.remove")
        monitor = nil
        pendingDown = nil
        pendingHit = nil
    }

    private func observe(type: NSEvent.EventType,
                         windowNumber: Int,
                         point: CGPoint,
                         box: MouseEventBox) {
        // 拖动进行中：事件归 AppKit 拖动会话所有，这里不再插手
        guard activeSession == nil else { return }
        guard let window = NSApp.window(withWindowNumber: windowNumber) else { return }

        switch type {
        case .leftMouseDown:
            pendingDown = box
            pendingDownPoint = point
            pendingWindowNumber = windowNumber
            pendingHit = hitTest(windowPoint: point, in: window)

        case .leftMouseDragged:
            guard let down = pendingDown, let hit = pendingHit, pendingWindowNumber == windowNumber else { return }
            let distance = hypot(point.x - pendingDownPoint.x, point.y - pendingDownPoint.y)
            guard distance >= FileDragOutPlan.threshold else { return }
            let event = down.event
            pendingDown = nil
            pendingHit = nil
            beginDrag(source: hit.source, clicked: hit.id, downEvent: event)

        case .leftMouseUp:
            pendingDown = nil
            pendingHit = nil

        default:
            break
        }
    }

    /// 谁的一格被按下了：按栏位顺序找第一个命中的单元格。
    /// 空白处返回 nil —— 那里的拖动是框选（图标视图）或什么都不做。
    func hitTest(windowPoint: CGPoint,
                 in window: NSWindow) -> (source: FileDragPaneSource, id: String)? {
        for source in sources.values {
            guard let view = source.anchorView, view.window === window else { continue }
            let order = source.order()
            let frames = source.frames()
            guard !order.isEmpty, !frames.isEmpty else { continue }
            let local = view.convert(windowPoint, from: nil)
            var hits: [String: CGRect] = [:]
            hits.reserveCapacity(frames.count)
            for (id, rect) in frames {
                hits[id] = FileDragGeometry.localRect(cellGlobal: rect,
                                                      anchorGlobal: source.anchorGlobalFrame,
                                                      anchorHeight: view.bounds.height)
            }
            if let id = FileDragOutPlan.hitTest(point: local, order: order, frames: hits) {
                return (source, id)
            }
        }
        return nil
    }

    // MARK: 起拖

    private func beginDrag(source: FileDragPaneSource, clicked: String, downEvent: NSEvent) {
        guard let view = source.anchorView else { return }
        let selected = source.selected()
        let selectionOrdered = source.order().filter { selected.contains($0) }
        let ids = FileDragOutPlan.dragIDs(clicked: clicked, selectionOrdered: selectionOrdered)
        guard !ids.isEmpty else { return }
        // 拖未选中项：先让它成为唯一选择（Finder 语义；SwiftUI 的点击在抬起时才生效，
        // 所以这里必须自己落实，否则会拖走「上一次的旧选择」）
        if !selected.contains(clicked) {
            source.selectOnly?(clicked)
        }
        let batch = FileDragBatch(kind: source.isRemote ? .remotePromise : .localReference, ids: ids)
        guard let items = source.buildItems?(ids, batch), !items.isEmpty else {
            FileDragOutDiagnostics.log("drag.skip key=\(source.key) ids=\(ids.count) 无可交付项")
            return
        }

        activeBatch = batch
        activeItems = items
        activeSource = source
        activeRemoteEntries = items.compactMap { $0.promise?.entry }
        batch.onSummary = { [weak source] text in source?.onStatus?(text) }

        // 拖动预览：每个条目一张系统图标，按对角线错开叠放（多条目时的系统习惯）
        let origin = view.convert(downEvent.locationInWindow, from: nil)
        let draggingItems: [NSDraggingItem] = items.enumerated().map { index, item in
            let dragging = NSDraggingItem(pasteboardWriter: item.writer)
            let frame = CGRect(x: origin.x - 16 + CGFloat(index) * 2,
                               y: origin.y - 16 - CGFloat(index) * 2,
                               width: 32, height: 32)
            dragging.setDraggingFrame(frame, contents: item.icon)
            return dragging
        }
        let session = view.beginDraggingSession(with: draggingItems, event: downEvent, source: self)
        activeSession = session
        FileDragOutDiagnostics.log(
            "drag.start key=\(source.key) count=\(items.count) "
            + "names=\(items.prefix(3).map(\.name).joined(separator: ","))"
            + " frames=\(source.frames().count)")
    }

    // MARK: NSDraggingSource

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        // 应用内落点（另一栏 / 本地面板）与 Finder 都是「复制」语义：源数据不被移除
        .copy
    }

    func draggingSession(_ session: NSDraggingSession,
                         endedAt screenPoint: NSPoint,
                         operation: NSDragOperation) {
        finish(operation: operation)
    }

    private func finish(operation: NSDragOperation) {
        let batch = activeBatch
        let items = activeItems
        let source = activeSource
        activeSession = nil
        activeItems = []
        activeBatch = nil
        activeSource = nil
        activeRemoteEntries = []
        pendingDown = nil
        pendingHit = nil

        let cancelled = operation.isEmpty
        FileDragOutDiagnostics.log("drag.end op=\(operation.rawValue) cancelled=\(cancelled) count=\(items.count)")

        if cancelled {
            // 目标未接收：撤销已提交的下载任务并清理暂存，不留后台闷头下载
            for item in items { item.cancel() }
            batch?.markAbandoned()
            source?.onStatus?("拖出已取消（\(items.count) 项未交付）")
            return
        }
        FileDragOutDiagnostics.log("drag.drop items=\(items.count)")
        // 本地引用由系统在落点直接复制；远程条目由各自的文件承诺回填真实完成/失败
        batch?.markAllDeliveredOnDrop()
        // 承诺没有「目标还会不会请求我」的回调：挂一个兜底，避免部分请求时永远没有结论
        batch?.armSettleFallback()
    }
}

// MARK: - 锚点视图（提供真实的 NSView 作为拖动会话发起者）

@MainActor
final class FileDragAnchorNSView: NSView {

    let source: FileDragPaneSource

    init(source: FileDragPaneSource) {
        self.source = source
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("unused") }

    override var isOpaque: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        source.anchorView = self
        if window != nil {
            FileDragOutHub.shared.register(source)
        } else {
            FileDragOutHub.shared.unregister(key: source.key)
        }
    }
}

/// 挂在每一栏背后的锚点：把该栏的选择、单元格几何、交付项构造推给中枢。
struct FileDragAnchor: NSViewRepresentable {

    let key: String
    let isRemote: Bool
    let globalFrame: CGRect
    let frames: () -> [String: CGRect]
    let order: () -> [String]
    let selected: () -> Set<String>
    let buildItems: ([String], FileDragBatch) -> [FileDragItem]
    let selectOnly: (String) -> Void
    let onStatus: (String) -> Void

    func makeNSView(context: Context) -> FileDragAnchorNSView {
        FileDragAnchorNSView(source: FileDragPaneSource(key: key, isRemote: isRemote))
    }

    func updateNSView(_ nsView: FileDragAnchorNSView, context: Context) {
        let source = nsView.source
        source.anchorGlobalFrame = globalFrame
        source.frames = frames
        source.order = order
        source.selected = selected
        source.buildItems = buildItems
        source.selectOnly = selectOnly
        source.onStatus = onStatus
        if nsView.window != nil {
            FileDragOutHub.shared.register(source)
        }
    }
}

