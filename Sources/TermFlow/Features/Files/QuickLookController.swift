import AppKit
import Quartz
import SwiftUI

// MARK: - 原生 Quick Look 面板控制器（TF-FMTS P8-E）
//
// 复用 macOS QLPreviewPanel（系统原生预览 UI 与交互），不自行解析任何文件格式。
//
// 与面板的分工：
// - 数据源恒为 1 项（当前目标），方向键由 `previewPanel(_:handle:)` 接管——
//   这样可以在切换到远程目标时**先按需下载缓存再刷新面板**，
//   不会像多项目数据源那样在未下载完成时向系统出示一个不存在的文件；
// - Space 关闭 / Esc 关闭（Esc 由面板原生处理，Space 在此接管）；
// - 下载进行中面板保持上一张内容，完成后 reloadData 刷新。
//
// 诚实原则：进度/错误只反映真实下载状态；本地文件零下载直接展示。

/// 面板控制者登记处：App 代理恒在响应链末端（`NSApp.nextResponder == delegate`），
/// 由它接受 QLPreviewPanel 的控制询问后转交给最近一次打开预览的控制器。
/// 用弱引用——窗口关闭后不留残余。
@MainActor
enum QuickLookPanelBridge {
    static weak var controller: QuickLookController?
}

@MainActor
final class QuickLookController: NSObject, ObservableObject {

    enum Phase: Equatable {
        case idle
        /// 正在下载远程缓存：文件名 + 已下载字节 + 总字节（总量未知时 nil，绝不伪造）
        case downloading(name: String, downloaded: UInt64, total: UInt64?)
        case ready
        case failed(String)
    }

    /// 远程下载执行体（可注入测试桩）：把目标取到指定缓存路径
    typealias RemoteFetch = (_ target: QuickLookTarget, _ destination: URL,
                             _ progress: @escaping @Sendable (UInt64, UInt64?) -> Void) async throws -> Void

    /// 缓存根（测试注入临时目录；生产为应用专属临时缓存）
    var cacheRoot: URL = QuickLookCache.root

    @Published private(set) var phase: Phase = .idle
    /// 预览归属（触发栏标识，由窗口注入；用于「同一栏再按 Space = 关闭」）
    @Published private(set) var activeOwner: String?

    private var targets: [QuickLookTarget] = []
    private var index: Int = 0
    private var currentURL: URL?
    /// 远程下载执行体（internal：单测直接注入，绕过 open/面板）
    var fetch: RemoteFetch?
    private var revealTask: Task<Void, Never>?
    /// 本次预览打开时刻：用于吞掉「同一次按键」的重复事件（真机闪现的直接原因）
    private var openedAt: Date?

    /// 打开守卫窗口（秒）：Space 触发预览后，同一个物理按键的后续事件
    ///（keyUp、以及 SwiftUI/面板可能重复分发的 keyDown）会在这段窗口内到达。
    private static let openGuard: TimeInterval = 0.35

    /// 是否仍处于「刚打开」的守卫窗口内（外部据此忽略重复的 Space 触发）
    var isInOpenGuardWindow: Bool {
        Self.isWithinOpenGuard(openedAt: openedAt, now: Date())
    }

    /// 纯函数版守卫判定（可离线单测，不依赖面板与时序）
    static func isWithinOpenGuard(openedAt: Date?, now: Date) -> Bool {
        guard let openedAt else { return false }
        return now.timeIntervalSince(openedAt) < openGuard
    }

    private lazy var qlItem: QuickLookItem = QuickLookItem(url: Self.placeholderURL(), title: "")

    override init() {
        super.init()
        // 启动清理：崩溃遗留缓存（超 7 天）+ 退出全量清理（幂等）
        _ = QuickLookCache.cleanStale(root: QuickLookCache.root, olderThan: 7 * 86_400)
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            QuickLookCache.cleanAll(root: QuickLookCache.root)
            _ = self
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: 对外入口

    /// 打开预览：本地目标即时呈现；远程目标先下载缓存再呈现。
    /// 目标为空（无文件）时静默不动。
    func open(_ targets: [QuickLookTarget], index: Int, owner: String, fetch: RemoteFetch?) {
        guard !targets.isEmpty else { return }
        self.targets = targets
        self.index = max(0, min(index, targets.count - 1))
        self.fetch = fetch
        self.activeOwner = owner
        QuickLookPanelBridge.controller = self
        openedAt = Date()
        revealTask?.cancel()
        revealTask = Task { await revealCurrent() }
        QuickLookDiagnostics.log(
            "open owner=\(owner) targets=\(targets.count) index=\(self.index) remote=\(targets[self.index].isRemote)")
    }

    /// 方向键导航（回绕）；本地即时切换，远程先下载。
    func navigate(_ delta: Int) {
        guard !targets.isEmpty, phase != .idle else { return }
        index = QuickLookTargetList.neighbor(of: index, delta: delta, count: targets.count)
        revealTask?.cancel()
        revealTask = Task { await revealCurrent() }
    }

    /// 关闭面板并终止进行中的下载（面板由此接管的 Space 与 Esc 都走这里）
    func close() {
        revealTask?.cancel()
        revealTask = nil
        dismissPanel()
        phase = .idle
        activeOwner = nil
        QuickLookDiagnostics.log("close")
    }

    /// 面板单例（SDK 标注为可空；nil 时跳过面板操作，状态仍正确归位）
    private var panel: QLPreviewPanel? { QLPreviewPanel.shared() }

    /// 面板控制接线（由 App 代理的 beginPreviewPanelControl 调用）：
    /// QLPreviewPanel 显示前会沿 responder 链询问 acceptsPreviewPanelControl，
    /// **无人接受时面板立刻自行收起**——这正是「预览闪现一下就消失」的根因。
    /// 这里只允许在真正持有控制权后改动面板状态（Apple 明确禁止非控制者改动）。
    func attachToPanel(_ panel: QLPreviewPanel) {
        QuickLookPanelBridge.controller = self
        panel.dataSource = self
        panel.delegate = self
        panel.reloadData()
        QuickLookDiagnostics.log("panel.attach controller=\(ObjectIdentifier(self))")
    }

    /// 面板控制结束（面板自身关闭时由 endPreviewPanelControl 调用）：解除引用并归位状态
    func detachFromPanel(_ panel: QLPreviewPanel) {
        if (panel.dataSource as AnyObject?) === self { panel.dataSource = nil }
        if (panel.delegate as AnyObject?) === self { panel.delegate = nil }
        QuickLookDiagnostics.log("panel.detach controller=\(ObjectIdentifier(self)) visible=\(panel.isVisible)")
        // 面板被系统收走（用户按 Esc / 点关闭钮 / 其他控制者接管）：预览已结束，
        // 状态必须一起归位，否则下一次 Space 会被判成「关闭预览」而白按一次；
        // 进行中的下载也一并取消——面板都不在了，继续下载没有意义。
        revealTask?.cancel()
        revealTask = nil
        phase = .idle
        activeOwner = nil
        currentURL = nil
    }

    /// 收起面板：只做 orderOut；dataSource/delegate 由系统回调 endPreviewPanelControl 解除，
    /// 非控制者不得改写面板状态（否则触发 "called while the panel has no controller"）
    private func dismissPanel() {
        guard let panel else { return }
        if panel.isVisible { panel.orderOut(nil) }
    }

    /// 出示面板：内容已就绪后才调用。
    /// 顺序很关键——**先让面板成为 key**（此时系统沿响应链挑选控制者并回调
    /// beginPreviewPanelControl），再由控制者挂数据源；反过来会触发未持控改状态的告警，
    /// 面板也可能因找不到控制者而立即收起。
    private func presentPanel() {
        guard let panel else { return }
        QuickLookPanelBridge.controller = self
        if panel.isVisible {
            // 已是受控状态（方向键切换/重新预览）：直接刷新即可
            if (panel.dataSource as AnyObject?) === self {
                panel.reloadData()
            } else {
                panel.updateController()
            }
            return
        }
        panel.makeKeyAndOrderFront(nil)
        if (panel.dataSource as AnyObject?) !== self {
            // 响应链未找到控制者：请面板重新挑选一次，仍失败时兜底接管并记日志
            panel.updateController()
            if (panel.dataSource as AnyObject?) !== self {
                QuickLookDiagnostics.log("panel.noController → fallback attach")
                panel.dataSource = self
                panel.delegate = self
                panel.reloadData()
            }
        }
        QuickLookDiagnostics.log("panel.present visible=\(panel.isVisible) key=\(panel.isKeyWindow)")
    }

    // MARK: 内部流程

    private func revealCurrent() async {
        let target = targets[index]
        do {
            let url = try await ensureLocalURL(target)
            guard !Task.isCancelled else { return }
            currentURL = url
            qlItem = QuickLookItem(url: url, title: target.displayName)
            phase = .ready
            presentPanel()
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            // 面板开着却加载失败：收起面板，把可理解的错误交给触发栏的状态条
            dismissPanel()
            phase = .failed("预览失败：\(error.localizedDescription)")
            activeOwner = nil
            QuickLookDiagnostics.log(
                "reveal.failed name=\(target.displayName) remote=\(target.isRemote) "
                + "error=\(QuickLookDiagnostics.describe(error))")
        }
    }

    /// 目标 → 本地可用 URL。本地直接给真实路径（不复制）；远程走缓存（有则复用，无则下载）。
    /// internal 供单测直接调用（不触碰 QLPreviewPanel）；open/navigate 才操作面板。
    func ensureLocalURL(_ target: QuickLookTarget) async throws -> URL {
        switch target.origin {
        case .local(let url):
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
                throw QuickLookError.localFileUnavailable(url.lastPathComponent)
            }
            return url
        case .remote(let connectionID, let entry):
            let root = cacheRoot
            if let cached = QuickLookCache.reusableFile(root: root,
                                                        connectionID: connectionID, entry: entry) {
                return cached
            }
            let destination = try QuickLookCache.ensureDir(root: root, connectionID: connectionID)
                .appendingPathComponent(
                    QuickLookCache.expectedFile(root: root,
                                                connectionID: connectionID, entry: entry).lastPathComponent)
            guard let fetch else { throw QuickLookError.fetchUnavailable }
            // 目标路径上可能残留上次中断的半截文件（本次必然要重下）：先清掉，
            // 保证落盘内容只来自本次读取
            try? FileManager.default.removeItem(at: destination)
            phase = .downloading(name: entry.name, downloaded: 0, total: entry.size)
            QuickLookDiagnostics.log(
                "download.start path=\(entry.absolutePath) size=\(entry.size.map(String.init) ?? "nil") "
                + "dest=\(destination.lastPathComponent)")
            do {
                try await fetch(target, destination) { [weak self] downloaded, total in
                    // 下载线程 → 主线程的进度回报（真实字节，不做百分比外推）；
                    // 「仍在下载」守卫丢弃迟到更新，防止覆盖已就绪/已关闭的状态
                    Task { @MainActor [weak self] in
                        guard let self, case .downloading = self.phase else { return }
                        self.phase = .downloading(name: entry.name, downloaded: downloaded, total: total)
                    }
                }
            } catch {
                // 失败/取消：不留半截文件（否则下次会被当成有效缓存或让面板去读坏文件）
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
            QuickLookDiagnostics.log(
                "download.done dest=\(destination.lastPathComponent) "
                + "bytes=\((try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)")
            return destination
        }
    }

    /// 数据源查询兜底（正常时dataSource在item就绪后才挂载；不返回虚构内容）
    private static func placeholderURL() -> URL {
        let url = QuickLookCache.root.appendingPathComponent("ql-placeholder.txt")
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: QuickLookCache.root, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: url.path, contents: Data())
        }
        return url
    }
}

// MARK: - QLPreviewPanel 数据源与事件接管
//
// QLPreviewPanel 只在主线程回调 delegate；协议方法 nonisolated + assumeIsolated
// 消除 Swift 6 的跨隔离告警（AppKit 面板回调均在 MainActor 上发生）。

extension QuickLookController: QLPreviewPanelDataSource, QLPreviewPanelDelegate {

    nonisolated func numberOfPreviewItems(in panel: QLPreviewPanel) -> Int {
        MainActor.assumeIsolated { 1 }
    }

    nonisolated func previewPanel(_ panel: QLPreviewPanel, previewItemAt index: Int) -> QLPreviewItem {
        MainActor.assumeIsolated { qlItem }
    }

    /// 面板成为 key 后的键盘接管：Space 关闭、左右方向键导航（其余交还面板）
    ///
    /// 真机踩坑：面板**在 Space 按下这一事件链中途**成为 key 时，会把同一个按键的
    /// keyUp（以及可能的重复 keyDown）也转给我们。若把 keyUp 当 Space 处理，
    /// 面板刚出现就被自己关掉——这正是「本机预览闪现一下」的最后一块拼图。
    /// 因此：只对 keyDown 采取动作；space 的 keyUp 直接吞掉（不交给面板原生处理）；
    /// 打开后 0.35s 内的 space 一律视为同一次按键的重放。
    nonisolated func previewPanel(_ panel: QLPreviewPanel, handle event: NSEvent) -> Bool {
        // 先在非隔离侧提取事件语义（NSEvent 非 Sendable，不跨隔离传递）
        let isKeyDown = event.type == .keyDown
        let isKeyUp = event.type == .keyUp
        let isLeft = event.specialKey == .leftArrow
        let isRight = event.specialKey == .rightArrow
        let isSpace = event.specialKey == nil && (event.charactersIgnoringModifiers ?? "") == " "
        return MainActor.assumeIsolated {
            if isSpace {
                // 抬起：吞掉，交给面板原生处理会立即收起
                if isKeyUp {
                    QuickLookDiagnostics.log("panel.handleSpace up → swallow")
                    return true
                }
                guard isKeyDown else { return false }
                if isInOpenGuardWindow {
                    QuickLookDiagnostics.log("panel.handleSpace down → open-guard swallow")
                    return true
                }
                QuickLookDiagnostics.log("panel.handleSpace down → close")
                close()
                return true
            }
            guard isKeyDown else { return false }
            if isLeft { navigate(-1); return true }
            if isRight { navigate(1); return true }
            return false
        }
    }
}

// MARK: - 面板控制桥接视图（SwiftUI → responder 链）
//
// 放进双栏窗口视图树（background），让 QLPreviewPanel 能在 responder 链上
// 找到接受面板控制的对象；接受后把 dataSource/delegate 转交给控制器。

struct QuickLookPanelResponder: NSViewRepresentable {
    let controller: QuickLookController

    func makeNSView(context: Context) -> QuickLookControlView {
        QuickLookControlView(controller: controller)
    }

    func updateNSView(_ view: QuickLookControlView, context: Context) {
        view.controller = controller
    }
}

final class QuickLookControlView: NSView {
    var controller: QuickLookController?

    init(controller: QuickLookController) {
        self.controller = controller
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        self.controller = nil
        super.init(coder: coder)
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel) {
        controller?.attachToPanel(panel)
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel) {
        controller?.detachFromPanel(panel)
    }
}

// MARK: - QLPreviewItem

/// 系统预览项：NSURL 本身满足 QLPreviewItem，这里包一层以携带标题
final class QuickLookItem: NSObject, QLPreviewItem, @unchecked Sendable {
    let url: URL
    let title: String

    init(url: URL, title: String) {
        self.url = url
        self.title = title
    }

    var previewItemURL: URL? { url }
    var previewItemTitle: String? { title }
}

// MARK: - 错误

enum QuickLookError: LocalizedError {
    case localFileUnavailable(String)
    case fetchUnavailable

    var errorDescription: String? {
        switch self {
        case .localFileUnavailable(let name):
            return "本地文件不存在或无法访问（\(name)）"
        case .fetchUnavailable:
            return "远程连接不可用，无法下载预览"
        }
    }
}
