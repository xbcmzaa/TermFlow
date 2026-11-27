import AppKit
import SwiftUI
import RoyalVNCKit

// MARK: - 显示比例模式（TF-VNC-D1）

/// 三种显示模式。持久化仍使用字符串（`displayMode`），旧值 `cover` 归一化为 `fit`。
enum VNCDisplayScaleMode: String, CaseIterable {
    /// 适应窗口：等比铺满，可放大/缩小，不裁切。
    case fit
    /// 清晰优先：1 远端像素最多 1 物理像素，只缩小不放大。
    case sharp
    /// 原始大小：1 远端像素 = 1 物理像素，超出窗口时滚动。
    case actual

    static func normalized(_ raw: String) -> VNCDisplayScaleMode {
        switch raw {
        case "actual": return .actual
        case "sharp": return .sharp
        case "cover": return .fit
        default: return .fit
        }
    }

    var contentScaleMode: VNCContentScaleMode {
        switch self {
        case .fit: return .fit
        case .sharp: return .sharp
        case .actual: return .actual
        }
    }

    var title: String {
        switch self {
        case .fit: return "适应窗口"
        case .sharp: return "清晰优先"
        case .actual: return "原始大小"
        }
    }

    var menuTitle: String {
        switch self {
        case .fit: return "适应窗口（等比铺满，可放大）"
        case .sharp: return "清晰优先（1:1 物理像素，只缩小）"
        case .actual: return "原始大小（1:1 物理像素，可滚动）"
        }
    }
}

// MARK: - 显示容器（Retina 感知；v0.33.0 起承载于主工作区标签）

/// 承载 VNCCAFramebufferView 的容器。
///
/// Retina 说明（TF-VNC-D1 起）：
/// - 远端 Framebuffer 尺寸始终是服务端报告的物理像素，不随窗口或 backing scale 改变。
/// - 显示比例由 `VNCFramebufferDisplayMath` 统一计算：远端像素 → 逻辑点 → 屏幕物理像素。
/// - `fit` 允许放大；`sharp` 最多 1 远端像素 = 1 物理像素；`actual` 固定 1:1 物理像素并启用滚动。
final class VNCDisplayContainer: NSView {
    private(set) var framebufferView: VNCCAFramebufferView?
    private(set) var framebufferSize: CGSize = .zero
    /// 单屏查看区域（Framebuffer 像素）；nil = 显示整个 Framebuffer（TF-VNC-D4）
    private(set) var screenRegion: CGRect?
    /// 当前承载本容器的宿主视图（标签 / 独立窗口 / 全屏窗口间迁移时用于原位归还）
    weak var host: VNCDisplayHostView?
    /// fit / sharp / actual（旧值 cover 归一化为 fit）
    var displayMode: String = "fit" {
        didSet {
            let normalized = VNCDisplayScaleMode.normalized(displayMode).rawValue
            if normalized != displayMode {
                displayMode = normalized
                return
            }
            applyDisplayMode()
        }
    }

    /// 内容区域尺寸变化（逻辑点，已排除标题栏/工具栏/状态栏/动作栏/状态栏）。
    /// 动态分辨率只依据这个尺寸计算，绝不使用整个 NSWindow 尺寸。
    var onContentSizeChange: ((CGSize) -> Void)?
    private var lastReportedContentSize: CGSize = .zero

    /// 原始大小模式的滚动宿主；fit/sharp 不使用。
    private let scrollView = NSScrollView()
    private let centeringClipView = VNCCenteringClipView(frame: .zero)

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor.black.cgColor
        configureScrollView()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window else { return }
        // 窗口最小化/恢复、显示器切换、Retina 缩放变化都重新校准目标尺寸
        for name in [NSWindow.didDeminiaturizeNotification,
                     NSWindow.didChangeScreenNotification,
                     NSWindow.didChangeBackingPropertiesNotification] {
            NotificationCenter.default.addObserver(self,
                                                   selector: #selector(windowGeometryDidChange),
                                                   name: name,
                                                   object: window)
        }
        reportContentSizeIfNeeded(force: true)
        needsLayout = true
    }

    @objc private func windowGeometryDidChange(_ notification: Notification) {
        reportContentSizeIfNeeded(force: true)
        needsLayout = true
        layoutSubtreeIfNeeded()
        // backing scale 变化后，渲染层的 contentsScale/drawable 需要重算
        framebufferView?.refreshFramebuffer()
    }

    /// 上报内容区域尺寸；最小化期间不上报（避免无意义的远端尺寸请求）。
    func reportContentSizeIfNeeded(force: Bool = false) {
        guard let window, !window.isMiniaturized else { return }
        let size = bounds.size
        guard size.width >= 1, size.height >= 1 else { return }
        guard force || size != lastReportedContentSize else { return }
        lastReportedContentSize = size
        onContentSizeChange?(size)
    }

    func install(framebufferView view: VNCCAFramebufferView, size: CGSize) {
        detachFramebufferView()
        framebufferSize = size
        self.framebufferView = view
        view.sourceRegion = screenRegion
        view.contentScaleMode = VNCDisplayScaleMode.normalized(displayMode).contentScaleMode
        attachFramebufferView()
        needsLayout = true
        window?.makeFirstResponder(view)
    }

    func clear() {
        detachFramebufferView()
        framebufferView = nil
        framebufferSize = .zero
        screenRegion = nil
        scrollView.isHidden = true
    }

    /// 标签切回时恢复键盘焦点（首帧安装时窗口可能不在前台，makeFirstResponder 落空）
    func focusFramebufferIfNeeded() {
        guard let framebufferView, framebufferView.window != nil else { return }
        window?.makeFirstResponder(framebufferView)
    }

    func updateFramebufferSize(_ size: CGSize) {
        framebufferSize = size
        needsLayout = true
    }

    /// 切换单屏查看区域；nil 恢复整屏。不改变远端分辨率，也不重连。
    func setScreenRegion(_ rect: CGRect?) {
        guard screenRegion != rect else { return }
        screenRegion = rect
        framebufferView?.sourceRegion = rect
        needsLayout = true
        layoutSubtreeIfNeeded()
        if VNCDisplayScaleMode.normalized(displayMode) == .actual {
            scrollToTopLeft()
        }
        framebufferView?.refreshFramebuffer()
    }

    /// 当前实际要显示的远端像素尺寸（单屏查看时为该屏尺寸）。
    private var displayedSize: CGSize {
        screenRegion?.size ?? framebufferSize
    }

    override func layout() {
        super.layout()
        reportContentSizeIfNeeded()
        guard let view = framebufferView,
              displayedSize.width > 0,
              displayedSize.height > 0 else {
            return
        }

        let mode = VNCDisplayScaleMode.normalized(displayMode)

        switch mode {
        case .actual:
            scrollView.frame = bounds
            let documentSize = VNCFramebufferDisplayMath.documentSize(
                mode: .actual,
                framebufferSize: displayedSize,
                backingScale: currentBackingScale
            )
            view.frame = CGRect(origin: .zero, size: documentSize)
            scrollView.hasVerticalScroller = documentSize.height > bounds.height + 0.5
            scrollView.hasHorizontalScroller = documentSize.width > bounds.width + 0.5
        case .fit, .sharp:
            view.frame = bounds
        }

        view.needsLayout = true
    }

    // MARK: 私有

    private var currentBackingScale: CGFloat {
        window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
    }

    private func configureScrollView() {
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.contentView = centeringClipView
        scrollView.autoresizingMask = [.width, .height]
        scrollView.isHidden = true
    }

    private func attachFramebufferView() {
        guard let view = framebufferView else { return }

        view.removeFromSuperview()
        scrollView.documentView = nil

        if VNCDisplayScaleMode.normalized(displayMode) == .actual {
            scrollView.documentView = view
            if scrollView.superview !== self {
                addSubview(scrollView)
            }
            scrollView.frame = bounds
            scrollView.isHidden = false
        } else {
            scrollView.isHidden = true
            addSubview(view)
            view.frame = bounds
        }
    }

    private func detachFramebufferView() {
        framebufferView?.removeFromSuperview()
        scrollView.documentView = nil
    }

    private func applyDisplayMode() {
        guard let view = framebufferView else {
            needsLayout = true
            return
        }

        view.contentScaleMode = VNCDisplayScaleMode.normalized(displayMode).contentScaleMode
        attachFramebufferView()
        needsLayout = true
        layoutSubtreeIfNeeded()

        if VNCDisplayScaleMode.normalized(displayMode) == .actual {
            scrollToTopLeft()
        }

        window?.makeFirstResponder(view)
        view.refreshFramebuffer()
    }

    /// 原始大小模式切换/安装时回到画面左上角；文档小于视口时由 VNCCenteringClipView 居中。
    private func scrollToTopLeft() {
        scrollView.layoutSubtreeIfNeeded()
        let clipView = scrollView.contentView
        let documentHeight = framebufferView?.frame.height ?? 0
        let maxY = max(0, documentHeight - clipView.bounds.height)
        clipView.scroll(to: NSPoint(x: 0, y: maxY))
        scrollView.reflectScrolledClipView(clipView)
    }
}

// MARK: - 显示宿主（v0.33.1）
//
// 标签 / 独立窗口 / 全屏窗口之间切换时，VNCDisplayContainer 需要可被安全“借用”：
// 借用方 suspend 原宿主并取走容器，归还时 resume 原位接管。

final class VNCDisplayHostView: NSView {
    let container: VNCDisplayContainer
    private(set) var isSuspended = false

    init(container: VNCDisplayContainer) {
        self.container = container
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        container.host = self
        addSubview(container)
        container.frame = bounds
        container.autoresizingMask = [.width, .height]
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        adoptIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        adoptIfNeeded()
        // 窗口迁移后 CALayer 内容可能被清空；主动重放最后一帧，避免独立窗口黑屏
        container.framebufferView?.refreshFramebuffer()
    }

    /// 原位接管容器（被全屏窗口归还后调用）
    func adoptIfNeeded() {
        guard !isSuspended else { return }
        let didMove = container.superview !== self
        if didMove {
            container.removeFromSuperview()
            addSubview(container)
        }
        container.frame = bounds
        container.autoresizingMask = [.width, .height]
        container.needsLayout = true
        if didMove {
            container.framebufferView?.refreshFramebuffer()
        }
    }

    /// 借出容器：暂停自动接管，避免与借用方争夺同一视图
    func suspendAndTakeContainer() -> VNCDisplayContainer {
        isSuspended = true
        container.removeFromSuperview()
        return container
    }

    func resume() {
        isSuspended = false
        adoptIfNeeded()
        needsLayout = true
    }
}

// MARK: - SwiftUI 桥

struct VNCDisplayRepresentable: NSViewRepresentable {
    let container: VNCDisplayContainer

    func makeNSView(context: Context) -> VNCDisplayHostView {
        let host = VNCDisplayHostView(container: container)
        container.host = host
        return host
    }

    func updateNSView(_ view: VNCDisplayHostView, context: Context) {
        container.host = view
        view.adoptIfNeeded()
    }
}

// MARK: - 会话模型

@MainActor
final class VNCWindowModel: NSObject, ObservableObject {
    enum Phase: Equatable {
        case connecting
        case connected
        case failed(String)
        case disconnected
    }

    /// 标签身份（v0.33.0：VNC 以工作区标签承载，需稳定 id）
    nonisolated let id = UUID()
    @Published private(set) var phase: Phase = .connecting
    @Published private(set) var resolutionText: String = "—"

    let config: SessionConfig
    let displayContainer = VNCDisplayContainer()
    /// 桌面环境：未识别时由用户在动作栏选择（v0.33.1），选择结果回写会话配置
    @Published private(set) var desktopEnvironment: TargetEnvironment
    /// 本地缩放模式：fit / cover / actual（v0.33.1）
    @Published private(set) var displayScaleMode: String
    /// 连接过程（v0.33.3）
    @Published private(set) var connectStage: Int = 0
    @Published private(set) var connectStartedAt: Date?
    @Published private(set) var connectLog: [ConnectionProgressEntry] = []
    /// RFB ServerInit 返回的桌面名（用于自动推断桌面环境）
    @Published private(set) var detectedDesktopName: String?
    /// 第一帧像素已真正绘制：用于把「握手完成到出画」之间的黑屏留在加载过程中
    @Published private(set) var hasFirstFrame = false
    /// 服务端最终生效的远端分辨率（不是目标尺寸）
    @Published private(set) var remoteSize: CGSize = .zero
    /// 动态分辨率策略（keepRemote / fixed）
    @Published private(set) var resolutionPolicy: VNCResolutionPolicy
    /// 动态分辨率模式（原始 / 兼容 / 固定）
    @Published private(set) var resolutionMode: VNCDynamicResolutionMode = .original
    /// 用户主动分辨率请求的可见状态（请求中/失败/超时）；绝不提前宣称已生效
    @Published private(set) var requestState: VNCDesktopSizeRequestState = .idle
    /// 服务端声明的桌面布局（多显示器只认协议数据）
    @Published private(set) var screenLayout: VNCDesktopLayout = .empty
    /// 单屏查看：选中的服务端屏幕 id；nil = 整屏
    @Published private(set) var selectedScreenID: UInt32?
    /// 可关联的 SSH/SFTP 配置快照（D5：只用于解析用户显式关联）
    @Published private(set) var fallbackSessions: [SessionConfig] = []
    /// 用户显式关联的 SSH/SFTP 配置 id；nil = 未配置（绝不按主机名猜测）
    @Published private(set) var fileFallbackSessionID: UUID?
    private var didLogFramebuffer = false
    private var firstFrameFallback: Task<Void, Never>?
    private var environmentManuallyChosen = false

    /// 动态分辨率：连接初始尺寸（用于「保持原始分辨率」与降级判断）
    private var originalRemoteSize: CGSize = .zero
    /// 请求跟踪（陈旧响应、失败降级）
    private var requestTracker = VNCDesktopSizeRequestTracker()
    /// 防抖：窗口拖动时只发送最后一次目标
    private let resizeDebouncer = VNCResizeDebouncer()
    private var pendingTimeoutTask: Task<Void, Never>?
    private var didLogCapability = false
    /// 服务端能力摘要（状态栏提示用，仅作展示与诊断）
    private(set) var serverCapabilitySummary: String = ""
    /// 尺寸变化后新 framebuffer 尚未出画：先保留旧画面，等首帧到达再切换，避免黑屏
    private var pendingFramebuffer: (framebuffer: VNCFramebuffer, connection: VNCConnection)?
    private var pendingInstallFallback: Task<Void, Never>?

    /// 当前环境是手动选择还是按服务器桌面名自动推断
    var environmentIsManual: Bool { environmentManuallyChosen }

    /// v0.31.0 桌面快捷动作：切换沉浸式全屏（客户端行为不发远端按键）
    var toggleFullScreenHandler: (() -> Void)? = nil
    /// 环境选择回写（nil = 未识别）；由 AppState 注入以持久化
    var onEnvironmentChange: ((String?) -> Void)? = nil
    /// 缩放模式回写；由 AppState 注入以持久化
    var onDisplayScaleChange: ((String) -> Void)? = nil
    /// 分辨率策略回写（original / fixed:WxH）；由 AppState 注入以持久化
    var onResolutionPolicyChange: ((String) -> Void)? = nil
    /// 文件传输备用连接回写（D5）；由 AppState 注入以持久化
    var onFileFallbackChange: ((UUID?) -> Void)? = nil
    /// 最新会话列表来源（D5：只用于解析用户显式关联的 SSH/SFTP，不自动匹配）
    var fallbackSessionsProvider: (() -> [SessionConfig])? = nil

    private var connection: VNCConnection?
    private var currentFramebuffer: VNCFramebuffer?
    private let password: String
    private let logger = VNCPrintLogger()

    init(config: SessionConfig, password: String) {
        self.config = config
        self.password = password
        self.desktopEnvironment = config.protoSettings.commandEnvironment
            .flatMap(TargetEnvironment.init(rawValue:)) ?? .unknownDesktop
        let mode = VNCDisplayScaleMode.normalized(config.protoSettings.displayMode).rawValue
        self.displayScaleMode = mode
        self.resolutionPolicy = VNCResolutionPolicy.fromPersistedValue(config.protoSettings.vncResolutionPolicy)
        self.fileFallbackSessionID = config.protoSettings.fileFallbackSessionID
        self.environmentManuallyChosen = config.protoSettings.commandEnvironment != nil
        displayContainer.displayMode = mode
        super.init()

        // 窗口尺寸变化不触发远端分辨率调整（TF-VNC-D2）；防抖队列只服务于
        // 用户主动选择的固定分辨率请求。
        resizeDebouncer.setHandler { [weak self] width, height in
            self?.sendDesktopSizeRequest(width: width, height: height)
        }
    }

    /// 选择桌面环境（unknown = 清除手动指定）；持久化与动作过滤立即生效
    func setDesktopEnvironment(_ environment: TargetEnvironment) {
        environmentManuallyChosen = true
        desktopEnvironment = environment
        onEnvironmentChange?(environment == .unknownDesktop ? nil : environment.rawValue)
    }

    /// 切换本地显示模式（fit / sharp / actual；旧值 cover 归一化为 fit）
    func setDisplayScaleMode(_ mode: String) {
        guard ["fit", "sharp", "actual", "cover"].contains(mode) else { return }
        let normalized = VNCDisplayScaleMode.normalized(mode).rawValue
        guard normalized != displayScaleMode else { return }
        displayScaleMode = normalized
        displayContainer.displayMode = normalized
        onDisplayScaleChange?(normalized)
        displayContainer.focusFramebufferIfNeeded()
    }

    var qualityLabel: String {
        switch config.protoSettings.quality {
        case "high": return "高质量"
        case "low": return "低带宽"
        default: return "均衡"
        }
    }

    var displayModeLabel: String {
        VNCDisplayScaleMode.normalized(displayScaleMode).title
    }

    /// 建连（标签首次出现时调用；已建连则幂等返回，标签切换不重连）
    func start() {
        guard connection == nil else { return }
        phase = .connecting
        connectStage = 1
        connectStartedAt = Date()
        connectLog = []
        didLogFramebuffer = false
        hasFirstFrame = false
        detectedDesktopName = nil
        firstFrameFallback?.cancel()
        firstFrameFallback = nil
        // 动态分辨率：每次建连都是新会话，清空上一个服务的状态（多会话互不串扰）
        resizeDebouncer.cancel()
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = nil
        requestTracker.reset()
        remoteSize = .zero
        originalRemoteSize = .zero
        didLogCapability = false
        requestState = .idle
        screenLayout = .empty
        selectedScreenID = nil
        displayContainer.setScreenRegion(nil)
        refreshFallbackSessions()
        resolutionMode = .resolve(capabilities: VNCCapabilities(),
                                  policy: resolutionPolicy,
                                  disabledReason: nil)
        connectLog.append(ConnectionProgressEntry("画质策略：\(VNCQualityProfile.summary(for: config.protoSettings.quality))"))
        connectLog.append(ConnectionProgressEntry("开始 TCP 连接 \(config.host):\(config.port == 0 ? 5900 : config.port)"))
        DiagnosticLog.info(.vnc, event: "vnc_connect_started",
                           message: "VNC connection started",
                           correlation: config.id)

        let settings = VNCConnection.Settings(
            isDebugLoggingEnabled: false,
            hostname: config.host,
            port: UInt16(clamping: config.port == 0 ? 5900 : config.port),
            isShared: config.protoSettings.shared,
            isScalingEnabled: displayScaleMode != "actual",
            useDisplayLink: false,
            inputMode: config.protoSettings.viewOnly ? .none : .forwardKeyboardShortcutsIfNotInUseLocally,
            isClipboardRedirectionEnabled: true,
            colorDepth: VNCQualityProfile.colorDepth(for: config.protoSettings.quality),
            frameEncodings: VNCQualityProfile.frameEncodings(for: config.protoSettings.quality)
        )

        let connection = VNCConnection(settings: settings, logger: logger)
        connection.delegate = self
        // 服务端 ExtendedDesktopSize / 请求结果（库保证投递到主线程）
        connection.setDesktopSizeEventHandler(makeDesktopSizeEventHandler())
        // Continuous Updates 生命周期（回调已在主线程）
        connection.setContinuousUpdatesStatusChangeHandler { [weak self] status in
            self?.handleContinuousUpdatesStatus(status)
        }
        self.connection = connection
        connection.connect()
    }

    func stop() {
        firstFrameFallback?.cancel()
        firstFrameFallback = nil
        hasFirstFrame = false
        cancelResolutionWork()
        connection?.setDesktopSizeEventHandler(nil)
        connection?.setContinuousUpdatesStatusChangeHandler(nil)
        connection?.disconnect()
        if connection != nil {
            DiagnosticLog.info(.vnc, event: "vnc_disconnected_by_user",
                               message: "VNC connection stopped",
                               correlation: config.id)
        }
        connection = nil
        remoteSize = .zero
        screenLayout = .empty
        selectedScreenID = nil
        displayContainer.clear()
    }

    func retry() {
        connection?.disconnect()
        connection = nil
        displayContainer.clear()
        start()
    }

    /// 用户取消连接（保留标签，可重试）
    func cancelConnection() {
        stop()
        phase = .disconnected
    }

    // MARK: - 动态分辨率（v0.35.0）

    /// 非隔离闭包：库可能从接收线程触发回调，闭包入口不能假设主 actor，
    /// 否则会触发 Swift 并发执行器断言（SIGTRAP）。内部统一切回主线程。
    private nonisolated func makeDesktopSizeEventHandler() -> (VNCDesktopSizeUpdate) -> Void {
        { [weak self] update in
            Task { @MainActor [weak self] in
                self?.handleDesktopSizeUpdate(update)
            }
        }
    }

    /// 停止所有分辨率相关异步工作（断开/关闭/重连）
    private func cancelResolutionWork() {
        resizeDebouncer.cancel()
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = nil
        pendingInstallFallback?.cancel()
        pendingInstallFallback = nil
        pendingFramebuffer = nil
        requestTracker.reset()
        requestState = .idle
    }

    /// 视图宿主变化（工作区标签 ↔ 独立窗口 ↔ 全屏）后恢复画面：
    /// 若容器里的 framebuffer 视图丢失则重建，否则重放最后一帧。
    func refreshDisplayForHostChange() {
        guard let connection else { return }
        if displayContainer.framebufferView == nil, let framebuffer = currentFramebuffer {
            installFramebuffer(framebuffer, connection: connection, force: true)
        } else {
            displayContainer.framebufferView?.refreshFramebuffer()
        }
        displayContainer.reportContentSizeIfNeeded(force: true)
    }

    /// 服务端是否已通过协议行为证明可以主动调整尺寸。
    /// 多屏布局下改写单屏尺寸会破坏服务端排列，因此视为不可调整（D4）。
    var canAdjustRemoteResolution: Bool {
        guard connection?.capabilities.supportsExtendedDesktopSize == true else { return false }
        return !screenLayout.isMultiMonitor
    }

    /// 状态栏模式文案（与真实能力保持一致，不让用户误以为固定分辨率已生效）
    var resolutionModeLabel: String {
        if case .requesting(let width, let height) = requestState {
            return "请求 \(width)×\(height)…"
        }
        switch resolutionMode {
        case .original:
            if case .failed = requestState { return "沿用原始分辨率" }
            if case .timedOut = requestState { return "沿用当前分辨率" }
            return "原始分辨率"
        case .compatibility:
            return "兼容模式"
        case .fixed(let width, let height):
            return "固定 \(width)×\(height)"
        }
    }

    var resolutionModeHelp: String {
        var parts: [String] = []
        if let detail = resolutionMode.detail {
            parts.append(detail)
        } else {
            parts.append(resolutionModeBaseHelp)
        }
        if let status = requestState.statusText {
            parts.append(status)
        }
        if let reason = screenLayout.untrustedReason {
            parts.append("多屏布局不可信：\(reason)；已按单一 Framebuffer 显示")
        } else if screenLayout.isMultiMonitor {
            parts.append("远端 \(screenLayout.screens.count) 块屏幕；多屏布局下不提供单屏尺寸调整")
        }
        if !serverCapabilitySummary.isEmpty {
            parts.append("服务端：\(serverCapabilitySummary)")
        }
        return parts.joined(separator: "\n")
    }

    private var resolutionModeBaseHelp: String {
        switch resolutionMode {
        case .original:
            return "保持服务端原始分辨率，窗口缩放只做本地等比缩放"
        case .compatibility(let reason):
            return reason
        case .fixed:
            return "已请求固定远端分辨率"
        }
    }

    // MARK: - D3 可选分辨率（只来自协议证据）

    /// 只列出有依据的尺寸：当前 Framebuffer、连接初始尺寸、服务端屏幕尺寸、上次选择。
    /// RFB 没有“模式列表”，因此不凭空生成 720p/1080p 之类预设。
    var availableResolutions: [VNCResolutionOption] {
        let persisted: (width: Int, height: Int)?
        if case .fixed(let width, let height) = resolutionPolicy {
            persisted = (width, height)
        } else {
            persisted = nil
        }
        return VNCResolutionOptions.evidenceBased(
            current: remoteSize,
            original: originalRemoteSize,
            screens: screenLayout.screens.map(\.frame.size),
            persisted: persisted
        )
    }

    /// 请求失败/超时后保留画面的说明（供菜单底部展示）
    var resolutionRequestNotice: String? {
        requestState.statusText
    }

    // MARK: - D4 多显示器

    /// 状态栏多屏摘要：只在服务端提供了可信布局且确实多屏时展示控制。
    var screenMenuTitle: String {
        if let reason = screenLayout.untrustedReason { return "布局不可用（\(reason)）" }
        guard screenLayout.isMultiMonitor else { return "单显示器" }
        let selected = selectedScreenID.flatMap { id in
            screenLayout.screens.firstIndex(where: { $0.id == id }).map { "屏幕 \($0 + 1)" }
        }
        return "\(screenLayout.screens.count) 屏" + (selected.map { " · \($0)" } ?? "")
    }

    /// 单屏查看：只改变本地渲染区域，不触发分辨率请求，也不断开会话。
    func selectScreen(_ id: UInt32?) {
        guard id != selectedScreenID else { return }
        guard id == nil || screenLayout.isMultiMonitor else { return }
        selectedScreenID = id
        displayContainer.setScreenRegion(screenLayout.cropRect(forScreenID: id))
        if let id, let index = screenLayout.screens.firstIndex(where: { $0.id == id }) {
            connectLog.append(ConnectionProgressEntry(
                "单屏查看：屏幕 \(index + 1) \(screenLayout.screens[index].sizeText)"))
        } else {
            connectLog.append(ConnectionProgressEntry("查看整个远端桌面"))
        }
    }

    // MARK: - D5 文件传输关联（VNC 负责桌面，SFTP 负责文件）

    var fileTransferCapability: VNCFileTransferCapability {
        VNCFileTransferProbe.evaluate(.currentClient)
    }

    var fileFallbackResolution: VNCFallbackResolver.Resolution {
        VNCFallbackResolver.resolve(linkedID: fileFallbackSessionID, sessions: fallbackSessions)
    }

    /// 可被关联的 SSH/SFTP 配置（排除自身）
    var linkableFallbackSessions: [SessionConfig] {
        fallbackSessions.filter { $0.proto == .ssh && $0.id != config.id }
    }

    /// 从 AppState 注入的来源刷新快照（标签/独立窗口切换后仍能解析关联）
    func refreshFallbackSessions() {
        if let provider = fallbackSessionsProvider {
            fallbackSessions = provider()
        }
    }

    /// 外部（工作区视图）推送最新会话列表。
    func updateFallbackSessions(_ sessions: [SessionConfig]) {
        fallbackSessions = sessions
    }

    /// 会话设置在别处（会话编辑器）被修改后，同步运行中会话的关联状态；
    /// 只读取已持久化的显式关联，不做任何自动匹配。
    func syncFileFallbackLink(from stored: SessionConfig?) {
        guard let stored else { return }
        let persisted = stored.protoSettings.fileFallbackSessionID
        if persisted != fileFallbackSessionID {
            fileFallbackSessionID = persisted
        }
    }

    /// 用户显式关联/取消关联 SSH/SFTP 配置。
    func linkFileFallbackSession(_ id: UUID?) {
        guard id != fileFallbackSessionID else { return }
        fileFallbackSessionID = id
        onFileFallbackChange?(id)
        if let id, let session = fallbackSessions.first(where: { $0.id == id }) {
            connectLog.append(ConnectionProgressEntry(
                "文件传输（SFTP）已关联：\(session.displayName)"))
        } else {
            connectLog.append(ConnectionProgressEntry("文件传输（SFTP）已取消关联"))
        }
    }

    /// 切换分辨率策略（TF-VNC-D2：只有“保持原始 / 固定分辨率”，窗口尺寸不再驱动远端）。
    func setResolutionPolicy(_ policy: VNCResolutionPolicy) {
        guard policy != resolutionPolicy else { return }
        resolutionPolicy = policy
        onResolutionPolicyChange?(policy.persistedValue)

        let capabilities = connection?.capabilities ?? VNCCapabilities()
        resolutionMode = .resolve(capabilities: capabilities,
                                  policy: policy,
                                  disabledReason: requestTracker.disabledReason)

        switch policy {
        case .keepRemote:
            resizeDebouncer.cancel()
            requestState = .idle

            // 用户主动切回“原始分辨率”：如果此前被固定请求改过，恢复一次初始尺寸。
            let original = originalRemoteSize
            if capabilities.supportsExtendedDesktopSize,
               !screenLayout.isMultiMonitor,
               original.width >= 1, original.height >= 1,
               Int(remoteSize.width) != Int(original.width)
                || Int(remoteSize.height) != Int(original.height) {
                resizeDebouncer.schedule(width: Int(original.width),
                                         height: Int(original.height))
            }

        case .fixed:
            requestState = .idle
            scheduleFixedResolutionRequest()
        }
    }

    /// 用户主动选择固定分辨率后，按防抖排队一次请求（最新请求优先）。
    private func scheduleFixedResolutionRequest() {
        guard phase == .connected, let connection else { return }
        guard connection.capabilities.supportsExtendedDesktopSize else {
            resolutionMode = .resolve(capabilities: connection.capabilities,
                                      policy: resolutionPolicy,
                                      disabledReason: requestTracker.disabledReason)
            // 能力尚未经首帧确认时不提前报失败；确认后再如实说明
            if didLogCapability {
                requestState = .failed("服务端未声明 ExtendedDesktopSize")
            }
            return
        }
        guard !screenLayout.isMultiMonitor else {
            let reason = "远端为多屏布局，暂不支持调整单屏尺寸"
            resolutionMode = .compatibility(reason)
            requestState = .failed(reason)
            return
        }
        guard requestTracker.canRequest else {
            if let reason = requestTracker.disabledReason {
                requestState = .failed(reason)
            }
            return
        }
        guard let target = VNCResolutionMath.targetSize(policy: resolutionPolicy) else { return }
        guard requestTracker.shouldSend(width: target.width, height: target.height) else {
            if let known = requestTracker.lastApplied,
               known.width == target.width, known.height == target.height {
                resolutionMode = .resolve(capabilities: connection.capabilities,
                                          policy: resolutionPolicy,
                                          disabledReason: requestTracker.disabledReason)
            } else if let reason = requestTracker.disabledReason {
                requestState = .failed(reason)
            }
            return
        }
        // 已经是目标尺寸：不产生无意义请求
        if Int(remoteSize.width) == target.width, Int(remoteSize.height) == target.height {
            requestTracker.handleApplied(width: target.width, height: target.height)
            return
        }
        resizeDebouncer.schedule(width: target.width, height: target.height)
    }

    private func sendDesktopSizeRequest(width: Int, height: Int) {
        guard phase == .connected,
              let connection,
              requestTracker.canRequest,
              connection.capabilities.supportsExtendedDesktopSize else { return }
        guard !screenLayout.isMultiMonitor else {
            let reason = "远端为多屏布局，暂不支持调整单屏尺寸"
            requestTracker.disable(reason: reason)
            resolutionMode = .compatibility(reason)
            requestState = .failed(reason)
            return
        }
        guard requestTracker.shouldSend(width: width, height: height) else { return }
        guard width > 0, height > 0, width <= 8192, height <= 8192 else { return }

        guard connection.requestDesktopSize(width: UInt16(width), height: UInt16(height)) else {
            // 典型原因：远端为多屏布局（不擅自改写屏幕排列）
            if (connection.framebuffer?.screens.count ?? 0) > 1 {
                let reason = "远端为多屏布局，暂不自动调整"
                requestTracker.disable(reason: reason)
                resolutionMode = .compatibility(reason)
                requestState = .failed(reason)
                connectLog.append(ConnectionProgressEntry(reason))
            } else {
                requestState = .failed("服务端未接受尺寸请求")
            }
            return
        }
        requestTracker.markRequested(width: width, height: height)
        requestState = .requesting(width: width, height: height)
        resolutionMode = .resolve(capabilities: connection.capabilities,
                                  policy: resolutionPolicy,
                                  disabledReason: requestTracker.disabledReason)
        if case .fixed(let targetWidth, let targetHeight) = resolutionPolicy {
            resolutionMode = .fixed(width: targetWidth, height: targetHeight)
        }
        connectLog.append(ConnectionProgressEntry("请求远端分辨率 \(width)×\(height)"))

        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard let pending = self.requestTracker.pending,
                  pending.width == width, pending.height == height else { return }
            self.requestTracker.markTimedOut()
            self.requestState = .timedOut(width: width, height: height)
            if let reason = self.requestTracker.disabledReason {
                self.resolutionMode = .compatibility(reason)
                self.connectLog.append(ConnectionProgressEntry(
                    "\(reason)；已停止自动调整，保留当前 \(Int(self.remoteSize.width))×\(Int(self.remoteSize.height))"))
            } else {
                self.connectLog.append(ConnectionProgressEntry(
                    "服务端未在 5 秒内确认分辨率调整，保留当前 \(Int(self.remoteSize.width))×\(Int(self.remoteSize.height))"))
            }
        }
    }

    /// 服务端尺寸事件（EDS 或传统 DesktopSize）
    private func handleDesktopSizeUpdate(_ update: VNCDesktopSizeUpdate) {
        guard phase == .connected else { return }
        pendingTimeoutTask?.cancel()
        pendingTimeoutTask = nil

        if update.result.isFailure {
            requestTracker.handleFailure(result: update.result,
                                         width: Int(update.size.width),
                                         height: Int(update.size.height))
            let reason = requestTracker.disabledReason
                ?? "服务端拒绝该尺寸（\(update.result)）"
            requestState = .failed(reason)
            if let disabled = requestTracker.disabledReason {
                resolutionMode = .compatibility(disabled)
                connectLog.append(ConnectionProgressEntry(
                    "服务端拒绝调整分辨率：\(disabled)；已降级为原始分辨率 + 本地缩放"))
            } else {
                connectLog.append(ConnectionProgressEntry(
                    "服务端未接受目标尺寸（\(update.result)），已跳过该尺寸"))
            }
            return
        }

        guard !update.isLegacyDesktopSize else {
            // 传统 DesktopSize 只能跟随服务端，不能主动请求
            requestState = .idle
            resolutionMode = .resolve(capabilities: connection?.capabilities ?? VNCCapabilities(),
                                      policy: resolutionPolicy,
                                      disabledReason: requestTracker.disabledReason)
            return
        }

        let matched = requestTracker.handleApplied(width: Int(update.size.width),
                                                   height: Int(update.size.height))
        if matched {
            requestState = .idle
        }
        resolutionMode = .resolve(capabilities: connection?.capabilities ?? VNCCapabilities(),
                                  policy: resolutionPolicy,
                                  disabledReason: requestTracker.disabledReason)

        // 其他客户端的布局变更不抢回；窗口尺寸变化不会触发任何新请求。
        if !didLogCapability {
            evaluateCapabilitiesIfNeeded()
        }
        if !matched,
           case .clientRequested = update.reason,
           let pending = requestTracker.pending {
            // 陈旧响应：不要用旧结果覆盖新目标，新请求仍在等待
            connectLog.append(ConnectionProgressEntry(
                "收到非当前目标的尺寸响应 \(Int(update.size.width))×\(Int(update.size.height))，继续等待 \(pending.width)×\(pending.height)"))
        }
    }

    /// 首帧/后续更新时评估能力（只记一次日志；能力以协议行为为准）
    private func evaluateCapabilitiesIfNeeded() {
        guard !didLogCapability, let connection else { return }
        didLogCapability = true

        let capabilities = connection.capabilities
        let name = connection.serverDesktopName ?? "未知"
        let pixelFormat = connection.serverPixelFormatDescription ?? "未知"
        let version = connection.negotiatedProtocolVersion ?? "-"
        let capabilityText: String
        if capabilities.supportsExtendedDesktopSize {
            capabilityText = "ExtendedDesktopSize"
        } else if capabilities.supportsDesktopSize {
            capabilityText = "DesktopSize（仅通知）"
        } else {
            capabilityText = "未声明动态分辨率"
        }
        serverCapabilitySummary = "RFB \(version) · \(name) · \(pixelFormat) · \(capabilityText)"
        connectLog.append(ConnectionProgressEntry(
            "服务端信息：\(name)；像素格式 \(pixelFormat)；能力 \(capabilityText)"))

        resolutionMode = .resolve(capabilities: capabilities,
                                  policy: resolutionPolicy,
                                  disabledReason: requestTracker.disabledReason)

        if capabilities.supportsExtendedDesktopSize {
            connectLog.append(ConnectionProgressEntry(
                "服务端支持 ExtendedDesktopSize，可由用户主动选择固定分辨率", level: .success))
        } else if capabilities.supportsDesktopSize {
            connectLog.append(ConnectionProgressEntry(
                "服务端仅支持 DesktopSize（可通知尺寸变化，但客户端不能请求调整）"))
        } else {
            connectLog.append(ConnectionProgressEntry(
                "服务端未声明动态分辨率扩展，保持原始分辨率 + 本地缩放"))
        }

        // D4：多屏布局只认协议数据；布局不可信时退回单 Framebuffer 展示
        if let reason = screenLayout.untrustedReason {
            connectLog.append(ConnectionProgressEntry(
                "服务端屏幕布局不可信（\(reason)），按单一 Framebuffer 显示"))
        } else if screenLayout.isMultiMonitor {
            let sizes = screenLayout.screens.map(\.sizeText).joined(separator: " + ")
            connectLog.append(ConnectionProgressEntry(
                "服务端多显示器布局：\(screenLayout.screens.count) 屏（\(sizes)）；不提供单屏尺寸调整",
                level: .success))
        }

        updateContinuousUpdatesSummary()

        // 持久化的用户固定分辨率：能力确认后按用户选择应用一次（非窗口驱动）。
        if case .fixed = resolutionPolicy, canAdjustRemoteResolution {
            scheduleFixedResolutionRequest()
        }
    }

    // MARK: - Continuous Updates 诊断

    /// 状态变化回调（库保证主线程投递）
    private func handleContinuousUpdatesStatus(_ status: VNCContinuousUpdatesStatus) {
        guard phase == .connected else { return }

        switch status {
        case .awaitingEnable:
            connectLog.append(ConnectionProgressEntry("服务端支持 Continuous Updates，正在启用"))
        case .enabled:
            connectLog.append(ConnectionProgressEntry(
                "Continuous Updates 已启用（持续画面更新）", level: .success))
        case .fellBack:
            connectLog.append(ConnectionProgressEntry(
                "Continuous Updates 被服务端终止，已回退传统更新请求"))
        case .unavailable, .stopped:
            break
        @unknown default:
            break
        }

        updateContinuousUpdatesSummary()
    }

    /// 把当前 CU 状态并入能力摘要（只追加一次，避免重复文本）。
    private func updateContinuousUpdatesSummary() {
        guard let connection, connection.isContinuousUpdatesActive else { return }
        guard !serverCapabilitySummary.isEmpty else { return }
        guard !serverCapabilitySummary.contains("Continuous Updates 已启用") else { return }
        serverCapabilitySummary += " · Continuous Updates 已启用"
    }

    fileprivate func installFramebuffer(_ framebuffer: VNCFramebuffer,
                                        connection: VNCConnection,
                                        force: Bool = false) {
        let size = framebuffer.cgSize
        // 远端真实尺寸（服务端最终生效值），同时用于兑现/清理 pending 请求
        remoteSize = size
        if originalRemoteSize == .zero, size.width > 0, size.height > 0 {
            originalRemoteSize = size
        }
        if requestTracker.handleApplied(width: Int(size.width), height: Int(size.height)) {
            requestState = .idle
        }
        resolutionText = "\(Int(size.width)) × \(Int(size.height))"

        // D4：屏幕布局只认服务端协议数据；布局变化后校正单屏查看
        let layout = VNCDesktopLayout.make(framebuffer: framebuffer)
        if layout != screenLayout {
            screenLayout = layout
            if let id = selectedScreenID {
                if let rect = layout.cropRect(forScreenID: id) {
                    displayContainer.setScreenRegion(rect)
                } else {
                    selectedScreenID = nil
                    displayContainer.setScreenRegion(nil)
                }
            }
        }

        if let existing = currentFramebuffer, existing === framebuffer,
           displayContainer.framebufferView != nil {
            displayContainer.updateFramebufferSize(size)
            return
        }

        // 已有画面（尺寸变化）：等新 framebuffer 的第一帧到达再切换视图。
        // 旧视图继续显示旧内容，避免“重建 framebuffer → 全量刷新”之间的黑屏。
        if !force, displayContainer.framebufferView != nil, currentFramebuffer != nil {
            pendingFramebuffer = (framebuffer, connection)
            schedulePendingInstallFallback()
            return
        }

        pendingFramebuffer = nil
        pendingInstallFallback?.cancel()
        pendingInstallFallback = nil
        currentFramebuffer = framebuffer
        let view = VNCCAFramebufferView(frame: .zero,
                                        framebuffer: framebuffer,
                                        connection: connection,
                                        connectionDelegate: self)
        displayContainer.displayMode = displayScaleMode
        displayContainer.install(framebufferView: view, size: size)
        if !didLogFramebuffer {
            didLogFramebuffer = true
            connectLog.append(ConnectionProgressEntry(
                "远端画面尺寸 \(Int(size.width))×\(Int(size.height))，等待首帧绘制"))
        }
    }

    /// 新 framebuffer 的首帧已到达：切换到新画面
    private func installPendingFramebufferIfNeeded(_ framebuffer: VNCFramebuffer) {
        guard let pending = pendingFramebuffer, pending.framebuffer === framebuffer else { return }
        installFramebuffer(pending.framebuffer, connection: pending.connection, force: true)
    }

    /// 兜底：新 framebuffer 迟迟没有像素更新（极少数服务器）时强制切换，避免停在旧画面
    private func schedulePendingInstallFallback() {
        pendingInstallFallback?.cancel()
        pendingInstallFallback = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self,
                  let pending = self.pendingFramebuffer else { return }
            self.installFramebuffer(pending.framebuffer,
                                    connection: pending.connection,
                                    force: true)
        }
    }

    /// 兜底：极少数服务器首屏无变更时不发更新，3 秒后自动进入画面，避免永久停在加载层
    private func startFirstFrameFallback() {
        firstFrameFallback?.cancel()
        firstFrameFallback = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard let self, !Task.isCancelled, self.phase == .connected, !self.hasFirstFrame else { return }
            self.hasFirstFrame = true
            self.evaluateCapabilitiesIfNeeded()
            self.connectLog.append(ConnectionProgressEntry(
                "首帧等待超时，先展示画面（后续更新仍会正常刷新）"))
        }
    }

    /// 首帧像素回调（只有真正有画面更新才收起加载层）
    private func markFirstFrameIfNeeded() {
        guard !hasFirstFrame else { return }
        hasFirstFrame = true
        firstFrameFallback?.cancel()
        firstFrameFallback = nil
        connectLog.append(ConnectionProgressEntry("首帧画面已绘制", level: .success))
        evaluateCapabilitiesIfNeeded()
    }

    // MARK: 桌面环境自动推断（v0.33.3）

    /// RFB ServerInit 的桌面名在 RoyalVNCKit 中是 internal，这里用镜像读取，
    /// 仅用于「未手动选择时」的保守推断；读不到不影响连接。
    private static func desktopName(from connection: VNCConnection) -> String? {
        let connectionMirror = Mirror(reflecting: connection)
        guard let state = connectionMirror.children.first(where: { $0.label == "state" })?.value else {
            return nil
        }
        let stateMirror = Mirror(reflecting: state)
        guard let raw = stateMirror.children.first(where: { $0.label == "desktopName" })?.value else {
            return nil
        }
        if let name = raw as? String { return name }
        let optional = Mirror(reflecting: raw)
        if optional.displayStyle == .optional {
            return optional.children.first?.value as? String
        }
        return nil
    }

    /// 从服务器桌面名推断环境：只认明确关键词，宁可 unknown 也不猜错
    static func inferEnvironment(fromDesktopName name: String) -> TargetEnvironment? {
        let text = name.lowercased()
        let windows = ["windows", "win32", "microsoft", "win10", "win11"]
        let macos = ["macos", "mac os", "os x", "osx", "darwin", "apple"]
        let linux = ["linux", "ubuntu", "debian", "centos", "fedora", "red hat", "rhel",
                     "suse", "arch", "gentoo", "alpine", "raspbian", "xfce", "gnome",
                     "kde", "plasma", "mate", "cinnamon", "lxde", "lxqt", "x11", "wayland"]
        if windows.contains(where: { text.contains($0) }) { return .windowsDesktop }
        if macos.contains(where: { text.contains($0) }) { return .macosDesktop }
        if linux.contains(where: { text.contains($0) }) { return .linuxDesktop }
        return nil
    }

    private func updateDetectedEnvironment(from connection: VNCConnection) {
        guard !environmentManuallyChosen else { return }
        guard let name = Self.desktopName(from: connection), !name.isEmpty else { return }
        if detectedDesktopName != name {
            detectedDesktopName = name
            connectLog.append(ConnectionProgressEntry("服务器桌面名：\(name)"))
        }
        if let inferred = Self.inferEnvironment(fromDesktopName: name) {
            desktopEnvironment = inferred
        }
    }

    fileprivate static func localizedError(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("authentication") || lower.contains("auth") {
            return "VNC 认证失败，请检查密码"
        }
        if lower.contains("connect") || lower.contains("refused") {
            return "无法连接到 VNC 服务器：\(raw)"
        }
        return raw
    }
}

// MARK: - VNCConnectionDelegate

extension VNCWindowModel: VNCConnectionDelegate {
    nonisolated func connection(_ connection: VNCConnection,
                               stateDidChange connectionState: VNCConnection.ConnectionState) {
        let status = connectionState.status
        let errorText = connectionState.error?.localizedDescription
        nonisolated(unsafe) let unsafeError = errorText
        nonisolated(unsafe) let unsafeConnection = connection
        Task { @MainActor [weak self] in
            guard let self else { return }
            switch status {
            case .connecting:
                self.phase = .connecting
                self.connectStage = 2
                self.updateDetectedEnvironment(from: unsafeConnection)
                if !self.connectLog.contains(where: { $0.text.hasPrefix("TCP 已建立") }) {
                    self.connectLog.append(ConnectionProgressEntry("TCP 已建立，开始 RFB 握手与认证", level: .success))
                }
            case .connected:
                self.phase = .connected
                self.connectStage = 3
                self.updateDetectedEnvironment(from: unsafeConnection)
                if !self.connectLog.contains(where: { $0.text.hasPrefix("RFB 认证完成") }) {
                    self.connectLog.append(ConnectionProgressEntry("RFB 认证完成，等待首帧画面", level: .success))
                }
                self.startFirstFrameFallback()
                DiagnosticLog.info(.vnc, event: "vnc_connected",
                                   message: "VNC authentication completed",
                                   correlation: self.config.id)
            case .disconnecting:
                break
            case .disconnected:
                // 连接断开：取消所有待执行的尺寸请求与待切换视图
                self.cancelResolutionWork()
                if let text = unsafeError, !text.isEmpty {
                    let message = Self.localizedError(text)
                    self.connectStage = 2
                    self.connectLog.append(ConnectionProgressEntry("连接失败：\(message)", level: .failure))
                    self.phase = .failed(message)
                    DiagnosticLog.error(.vnc, event: "vnc_connection_failed",
                                        message: "VNC connection failed",
                                        errorCode: "connection_failed",
                                        correlation: self.config.id)
                } else {
                    self.phase = .disconnected
                    DiagnosticLog.notice(.vnc, event: "vnc_disconnected",
                                         message: "VNC connection disconnected",
                                         correlation: self.config.id)
                }
            }
        }
    }

    nonisolated func connection(_ connection: VNCConnection,
                               credentialFor authenticationType: VNCAuthenticationType,
                               completion: @escaping (VNCCredential?) -> Void) {
        nonisolated(unsafe) let password = password
        completion(VNCPasswordCredential(password: password))
    }

    nonisolated func connection(_ connection: VNCConnection,
                               didCreateFramebuffer framebuffer: VNCFramebuffer) {
        nonisolated(unsafe) let fb = framebuffer
        nonisolated(unsafe) let conn = connection
        Task { @MainActor [weak self] in
            self?.installFramebuffer(fb, connection: conn)
        }
    }

    nonisolated func connection(_ connection: VNCConnection,
                               didResizeFramebuffer framebuffer: VNCFramebuffer) {
        nonisolated(unsafe) let fb = framebuffer
        nonisolated(unsafe) let conn = connection
        Task { @MainActor [weak self] in
            self?.installFramebuffer(fb, connection: conn)
        }
    }

    nonisolated func connection(_ connection: VNCConnection,
                               didUpdateFramebuffer framebuffer: VNCFramebuffer,
                               x: UInt16, y: UInt16, width: UInt16, height: UInt16) {
        // 视图自身负责重绘（useDisplayLink = false 时在内部 requestRender）；
        // 首个更新到达才算真正出画，收起加载层
        nonisolated(unsafe) let fb = framebuffer
        Task { @MainActor [weak self] in
            guard let self, width > 0, height > 0 else { return }
            // 尺寸变化后的新 framebuffer 已出画：切换到新视图（无黑屏）
            self.installPendingFramebufferIfNeeded(fb)
            self.markFirstFrameIfNeeded()
        }
    }

    nonisolated func connection(_ connection: VNCConnection, didUpdateCursor cursor: VNCCursor) {
        // 视图自身处理光标
    }
}

// MARK: - VNC 桌面快捷动作按键发送（v0.31.0）

/// VNCKeySender 生产实现：VNCActionKey → RoyalVNCKit VNCKeyCode 映射，
/// 成对调用 VNCConnection.keyDown / keyUp（执行器保证顺序与释放，不粘连修饰键）。
extension VNCWindowModel: VNCKeySender {

    nonisolated func keyDown(_ key: VNCActionKey) {
        sendKey(key, isDown: true)
    }

    nonisolated func keyUp(_ key: VNCActionKey) {
        sendKey(key, isDown: false)
    }

    nonisolated private func sendKey(_ key: VNCActionKey, isDown: Bool) {
        let code = Self.vncKeyCode(for: key)
        Task { @MainActor [weak self] in
            guard let self, self.phase == .connected, let connection = self.connection else { return }
            if isDown {
                connection.keyDown(code)
            } else {
                connection.keyUp(code)
            }
        }
    }

    nonisolated static func vncKeyCode(for key: VNCActionKey) -> VNCKeyCode {
        switch key {
        case .control: return .control
        case .option: return .option
        case .command: return .command
        case .delete: return .forwardDelete
        case .tab: return .tab
        case .escape: return .escape
        case .f1: return .f1
        case .f2: return .f2
        }
    }
}

// MARK: - 工作区标签内容（v0.33.0：与 RDP 同构，不再使用独立窗口）

/// 独立窗口隐藏标题栏后，内容需要延伸到标题栏区域（与 RDP 独立窗口一致）；
/// 主工作区里不能忽略安全区，否则会压到工作区顶栏。
private struct DetachedSafeAreaModifier: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content.ignoresSafeArea()
        } else {
            content
        }
    }
}

struct VNCWorkspaceView: View {
    @ObservedObject var model: VNCWindowModel
    var isDetached: Bool = false
    var onToggleDetached: (() -> Void)? = nil
    /// 全部会话配置：只用于解析用户**显式指定**的 SSH/SFTP 备用连接（不自动匹配主机）
    var fallbackSessions: [SessionConfig] = []
    /// 打开备用连接的文件工作区
    var onOpenFallback: ((UUID) -> Void)? = nil
    @ObservedObject private var settings = TerminalSettings.shared

    var body: some View {
        VStack(spacing: 0) {
            if isDetached {
                detachedHeader
            }
            ZStack {
                Color.black
                VNCDisplayRepresentable(container: model.displayContainer)
                    .opacity(model.phase == .connected ? 1 : 0)

                // 认证完成 ≠ 已出画：保留加载层直到第一帧像素真正绘制
                if !(model.phase == .connected && model.hasFirstFrame) {
                    statusOverlay
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // P8-G：VNC 没有可用文件通道时，明确告知并给出 SSH/SFTP 备用方案
            fileTransferBar

            // v0.31.0：桌面快捷动作栏（按环境过滤；全屏/按键成对发送）
            VNCQuickActionsBar(model: model,
                               isDetached: isDetached,
                               onToggleDetached: onToggleDetached,
                               onToggleFullScreen: {
                                   toggleFullScreen()
                               })

            statusBar
        }
        .background(Color.black)
        .modifier(DetachedSafeAreaModifier(enabled: isDetached))
        .preferredColorScheme(settings.colorScheme)
        .onAppear {
            // 独立窗口 / 收回工作区后，容器可能刚迁移宿主：重建或重放最后一帧
            model.toggleFullScreenHandler = { [weak model] in
                guard let model else { return }
                if isDetached {
                    model.displayContainer.window?.toggleFullScreen(nil)
                } else {
                    VNCFullScreenController.shared.toggle(model: model)
                }
            }
            model.start()
            model.updateFallbackSessions(fallbackSessions)
            model.syncFileFallbackLink(from: fallbackSessions.first { $0.id == model.config.id })
            DispatchQueue.main.async {
                model.refreshDisplayForHostChange()
                model.displayContainer.focusFramebufferIfNeeded()
            }
        }
        .onChange(of: fallbackSessions.map(\.id)) { _ in
            model.updateFallbackSessions(fallbackSessions)
            model.syncFileFallbackLink(from: fallbackSessions.first { $0.id == model.config.id })
        }
        .onChange(of: fallbackSessions) { newValue in
            // 会话编辑器修改关联字段时 id 列表不变，需按内容同步一次
            model.updateFallbackSessions(newValue)
            model.syncFileFallbackLink(from: newValue.first { $0.id == model.config.id })
        }
        // 标签切换不停止连接——关闭标签由 AppState.close 统一 model.stop()
    }

    // MARK: 文件传输（D5：VNC 负责桌面，SFTP 负责文件）

    /// 能力检测输入：当前客户端未实现任何 VNC 文件通道（如实声明，不假装支持）
    private var capability: VNCFileTransferCapability {
        model.fileTransferCapability
    }

    private var fallback: VNCFallbackResolver.Resolution {
        model.fileFallbackResolution
    }

    /// 只在连接成功时出现；入口明确标注 SFTP，不出现 VNC 原生传输或虚假进度
    @ViewBuilder
    private var fileTransferBar: some View {
        if model.phase == .connected, capability.needsFallback {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.gearshape")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                Text("文件传输（SFTP）")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)

                if let session = fallback.session {
                    Text("经关联的 SSH/SFTP：\(session.displayName)")
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Button("打开文件传输（SFTP）") {
                        onOpenFallback?(session.id)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.accent)
                    .clickableCursor()
                    fallbackLinkMenu(title: "更改关联")
                } else {
                    Text(fallback.brokenLink
                         ? "已关联的 SSH/SFTP 配置不存在（可能已被删除），请重新选择"
                         : "VNC（RFB）没有标准文件传输通道；选择一台已有 SSH/SFTP 配置即可传输文件")
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(2)
                    Spacer(minLength: 6)
                    fallbackLinkMenu(title: "选择关联的 SSH/SFTP…")
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(TermFlowPalette.statusWarn.opacity(0.10))
            .overlay(alignment: .top) {
                Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            }
        }
    }

    /// 显式关联/取消关联：只列出用户已有 SSH 配置，绝按主机名自动匹配
    @ViewBuilder
    private func fallbackLinkMenu(title: String) -> some View {
        Menu(title) {
            if model.linkableFallbackSessions.isEmpty {
                Text("没有可用的 SSH/SFTP 配置")
            } else {
                ForEach(model.linkableFallbackSessions) { session in
                    Button {
                        model.linkFileFallbackSession(session.id)
                    } label: {
                        if session.id == model.fileFallbackSessionID {
                            Label("\(session.displayName)（\(session.host)）", systemImage: "checkmark")
                        } else {
                            Text("\(session.displayName)（\(session.host):\(String(session.port))）")
                        }
                    }
                }
            }
            Divider()
            Button("取消关联") {
                model.linkFileFallbackSession(nil)
            }
            .disabled(model.fileFallbackSessionID == nil)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .font(.system(size: 10))
        .fixedSize()
    }

    /// 独立窗口使用与 RDP 一致的隐藏标题栏样式：38pt 顶部条 + 左侧会话胶囊
    private var detachedHeader: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "rectangle.on.rectangle")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
                Text(model.config.displayName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(
                Capsule(style: .continuous)
                    .fill(TermFlowPalette.panelBackground.opacity(0.92))
            )
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(TermFlowPalette.divider)
            )
            .padding(.leading, 84) // 让开红绿灯

            Spacer(minLength: 8)
        }
        .frame(height: 38)
        .background(TermFlowPalette.panelBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
    }

    /// 独立窗口的“全屏”使用系统原生全屏（与 RDP 独立窗口一致），
    /// 工作区内仍使用沉浸式全屏。
    private func toggleFullScreen() {
        if isDetached {
            model.displayContainer.window?.toggleFullScreen(nil)
        } else {
            VNCFullScreenController.shared.toggle(model: model)
        }
    }

    private static let connectStages = ["建立 TCP 连接", "RFB 握手与认证", "首帧画面"]

    @ViewBuilder
    private var statusOverlay: some View {
        switch model.phase {
        case .connecting:
            ConnectionProgressOverlay(
                icon: "rectangle.on.rectangle",
                title: "正在连接 VNC",
                target: "\(model.config.host):\(model.config.port == 0 ? 5900 : model.config.port)",
                stages: Self.connectStages,
                activeStage: model.connectStage,
                startedAt: model.connectStartedAt,
                logs: model.connectLog,
                failure: nil,
                onCancel: { model.cancelConnection() }
            )
        case .failed(let message):
            ConnectionProgressOverlay(
                icon: "rectangle.on.rectangle",
                title: "正在连接 VNC",
                target: "\(model.config.host):\(model.config.port == 0 ? 5900 : model.config.port)",
                stages: Self.connectStages,
                activeStage: model.connectStage,
                startedAt: model.connectStartedAt,
                logs: model.connectLog,
                failure: message,
                onRetry: { model.retry() }
            )
        case .disconnected:
            VStack(spacing: 12) {
                Image(systemName: "bolt.horizontal.circle")
                    .font(.system(size: 26))
                    .foregroundStyle(.white.opacity(0.6))
                Text("连接已断开")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.8))
                Button("重新连接") { model.retry() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.regular)
                    .clickableCursor()
            }
            .padding(24)
        case .connected:
            // 已认证、首帧未到：把出画等待也归入连接过程
            ConnectionProgressOverlay(
                icon: "rectangle.on.rectangle",
                title: "正在准备 VNC 画面",
                target: "\(model.config.host):\(model.config.port == 0 ? 5900 : model.config.port)",
                stages: Self.connectStages,
                activeStage: 3,
                startedAt: model.connectStartedAt,
                logs: model.connectLog,
                failure: nil,
                onCancel: { model.cancelConnection() }
            )
        }
    }

    private var statusBar: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(statusColor)
                .frame(width: 6, height: 6)
            Text(statusText)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Spacer()
            Text("\(model.config.host):\(String(model.config.port))")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text("· \(model.resolutionText)")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Menu {
                resolutionMenu
            } label: {
                Text("· \(model.resolutionModeLabel)")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(model.resolutionModeHelp)
            Menu {
                screenMenuContent
            } label: {
                Text("· \(model.screenMenuTitle)")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("远端显示器布局：只读取服务端协议数据；单屏查看不改变远端分辨率")
            Menu {
                ForEach(Self.displayModes, id: \.id) { option in
                    Button {
                        model.setDisplayScaleMode(option.id)
                    } label: {
                        if option.id == model.displayScaleMode {
                            Label(option.title, systemImage: "checkmark")
                        } else {
                            Text(option.title)
                        }
                    }
                }
            } label: {
                Text("· \(model.displayModeLabel)")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("本地缩放：VNC 远端分辨率不变，仅调整画面在窗口中的适配方式")
            Text("· \(model.qualityLabel)")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(TermFlowPalette.bottomBarBackground)
        .overlay(alignment: .top) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
    }

    /// 分辨率策略菜单（TF-VNC-D3：窗口尺寸不驱动远端；只有用户主动选择）
    ///
    /// 选项只来自协议证据（当前/初始 Framebuffer、服务端屏幕尺寸、上次选择），
    /// RFB 没有模式列表，因此不展示凭空编造的预设分辨率。
    @ViewBuilder
    private var resolutionMenu: some View {
        Button {
            model.setResolutionPolicy(.keepRemote)
        } label: {
            if model.resolutionPolicy == .keepRemote {
                Label("保持远端原始分辨率", systemImage: "checkmark")
            } else {
                Text("保持远端原始分辨率")
            }
        }
        .help("窗口缩放只调整本地显示比例，不改变远端分辨率")

        Divider()

        if model.availableResolutions.isEmpty {
            Text("尚无服务端尺寸信息")
        } else {
            ForEach(model.availableResolutions) { option in
                Button {
                    model.setResolutionPolicy(.fixed(width: option.width, height: option.height))
                } label: {
                    if model.resolutionPolicy == .fixed(width: option.width, height: option.height) {
                        Label(option.title, systemImage: "checkmark")
                    } else {
                        Text(option.detail.map { "\(option.title)（\($0)）" } ?? option.title)
                    }
                }
            }
            .disabled(!model.canAdjustRemoteResolution)
        }

        if !model.canAdjustRemoteResolution {
            Divider()
            Text(model.screenLayout.isMultiMonitor
                 ? "多屏布局下不提供单屏尺寸调整"
                 : "当前服务端不支持主动调整分辨率")
        }

        if let notice = model.resolutionRequestNotice {
            Divider()
            Text(notice)
        }
    }

    /// 多显示器（D4）：展示服务端真实布局，支持整屏/单屏查看
    @ViewBuilder
    private var screenMenuContent: some View {
        Button {
            model.selectScreen(nil)
        } label: {
            if model.selectedScreenID == nil {
                Label("整个桌面", systemImage: "checkmark")
            } else {
                Text("整个桌面")
            }
        }

        if let reason = model.screenLayout.untrustedReason {
            Divider()
            Text("布局不可信：\(reason)")
            Text("已按单一 Framebuffer 显示")
        } else if model.screenLayout.isMultiMonitor {
            Divider()
            ForEach(Array(model.screenLayout.screens.enumerated()), id: \.element.id) { index, screen in
                Button {
                    model.selectScreen(screen.id)
                } label: {
                    if model.selectedScreenID == screen.id {
                        Label("屏幕 \(index + 1)：\(screen.sizeText) · \(screen.positionText)",
                              systemImage: "checkmark")
                    } else {
                        Text("屏幕 \(index + 1)：\(screen.sizeText) · \(screen.positionText)")
                    }
                }
            }
            Divider()
            Text("单屏查看只改变本地显示区域")
            if model.screenLayout.hasGaps {
                Text("服务端屏幕之间存在间隙")
            }
            Text("服务端未提供主屏标记")
        } else {
            Divider()
            Text("服务端未声明多显示器布局")
        }
    }

    private static let displayModes: [(id: String, title: String)] = [
        ("fit", VNCDisplayScaleMode.fit.menuTitle),
        ("sharp", VNCDisplayScaleMode.sharp.menuTitle),
        ("actual", VNCDisplayScaleMode.actual.menuTitle),
    ]

    private var statusText: String {
        switch model.phase {
        case .connecting: return "连接中…"
        case .connected: return "已连接"
        case .failed: return "连接失败"
        case .disconnected: return "已断开"
        }
    }

    private var statusColor: SwiftUI.Color {
        switch model.phase {
        case .connected: return TermFlowPalette.statusOK
        case .connecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .disconnected: return TermFlowPalette.textTertiary
        }
    }
}

// MARK: - 沉浸式全屏（v0.33.1）
//
// 不是把主窗口送进 macOS 全屏 Space，而是新建无边框窗口覆盖当前屏幕：
// 隐藏菜单栏与 Dock、只保留远端画面，⌃⌘F 或右上角按钮退出。
// Esc 仍原样发送给远端（vim 等场景需要），因此不劫持 Esc。

@MainActor
private final class VNCImmersiveWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
private final class VNCFullScreenOverlay: NSView {
    private let onExit: () -> Void
    private var button: NSButton?

    init(onExit: @escaping () -> Void) {
        self.onExit = onExit
        super.init(frame: .zero)
        let button = NSButton(title: "退出全屏  ⌃⌘F", target: self, action: #selector(exitTapped))
        button.bezelStyle = .inline
        button.isBordered = false
        button.font = .systemFont(ofSize: 11, weight: .medium)
        button.contentTintColor = .white
        button.wantsLayer = true
        button.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
        button.layer?.cornerRadius = 7
        addSubview(button)
        self.button = button
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 空白区域透传给下层 framebuffer，仅按钮接收点击
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override func layout() {
        super.layout()
        button?.sizeToFit()
        guard let button else { return }
        button.frame = NSRect(x: bounds.width - button.frame.width - 24,
                              y: 18,
                              width: button.frame.width + 16,
                              height: 26)
        button.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.55).cgColor
    }

    @objc private func exitTapped() { onExit() }
}

@MainActor
final class VNCFullScreenController {

    static let shared = VNCFullScreenController()

    private var window: NSWindow?
    private var fullScreenHost: VNCDisplayHostView?
    /// 强持有：全屏期间 SwiftUI 可能重建宿主，退出时必须能原位归还
    private var originHost: VNCDisplayHostView?
    private weak var activeModel: VNCWindowModel?
    private var previousPresentationOptions: NSApplication.PresentationOptions?
    private var keyMonitor: Any?

    private init() {}

    func isActive(_ model: VNCWindowModel) -> Bool {
        activeModel === model && window != nil
    }

    func toggle(model: VNCWindowModel) {
        if isActive(model) {
            exit()
        } else {
            exit()
            enter(model: model)
        }
    }

    func exitIfActive(model: VNCWindowModel) {
        if activeModel === model { exit() }
    }

    private func enter(model: VNCWindowModel) {
        // 以当前实际承载容器为准（独立窗口 / 主工作区 / 悬浮窗口切换时
        // host 字段可能短暂指向旧宿主，superview 才是权威）
        let origin = (model.displayContainer.superview as? VNCDisplayHostView)
            ?? model.displayContainer.host
        guard let origin,
              let screen = origin.window?.screen ?? NSScreen.main else { return }
        originHost = origin
        activeModel = model

        let win = VNCImmersiveWindow(contentRect: screen.frame,
                                    styleMask: [.borderless],
                                    backing: .buffered,
                                    defer: false)
        win.isReleasedWhenClosed = false
        win.backgroundColor = .black
        win.hasShadow = false
        // 高于菜单栏，保证真正覆盖整屏；仅当前 Space，不跨桌面悬浮
        win.level = .statusBar
        win.collectionBehavior = [.fullScreenAuxiliary]
        win.acceptsMouseMovedEvents = true

        let host = VNCDisplayHostView(container: origin.suspendAndTakeContainer())
        host.frame = NSRect(origin: .zero, size: screen.frame.size)
        host.autoresizingMask = [.width, .height]
        win.contentView = host
        fullScreenHost = host

        let overlay = VNCFullScreenOverlay { [weak self] in self?.exit() }
        overlay.frame = host.bounds
        overlay.autoresizingMask = [.width, .height]
        host.addSubview(overlay)

        previousPresentationOptions = NSApp.presentationOptions
        NSApp.presentationOptions = [.hideDock, .hideMenuBar]

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, let window = self.window, event.window === window else { return event }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            // kVK_ANSI_F = 3；Control 组合下 charactersIgnoringModifiers 不可靠
            if flags.contains([.control, .command]), event.keyCode == 3 {
                self.exit()
                return nil
            }
            // 全屏中 ⌘W 直接退出全屏，避免关掉无边框窗口后画面无处归还
            if flags.contains(.command), event.keyCode == 13 {
                self.exit()
                return nil
            }
            return event
        }

        window = win
        win.makeKeyAndOrderFront(nil)
        win.makeFirstResponder(model.displayContainer.framebufferView)
        // 全屏只改变本地显示区域，不触发远端分辨率调整（TF-VNC-D2）
        model.displayContainer.reportContentSizeIfNeeded(force: true)
    }

    func exit() {
        guard let win = window else { return }
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        if let previousPresentationOptions {
            NSApp.presentationOptions = previousPresentationOptions
        }
        previousPresentationOptions = nil

        let container = fullScreenHost?.suspendAndTakeContainer()
        win.orderOut(nil)
        win.contentView = nil

        let origin = originHost
        origin?.resume()
        container?.host = origin
        // 退出全屏后按恢复后的窗口内容区域重新校准（最新请求优先）
        container?.reportContentSizeIfNeeded(force: true)
        if let originWindow = origin?.window {
            originWindow.makeKeyAndOrderFront(nil)
            DispatchQueue.main.async {
                if let view = container?.framebufferView, view.window != nil {
                    originWindow.makeFirstResponder(view)
                }
            }
        }

        window = nil
        fullScreenHost = nil
        originHost = nil
        activeModel = nil
    }
}

// MARK: - 独立窗口（v0.33.1，可选承载；默认仍在主工作区标签）

/// 独立窗口内的文件传输入口无法直接使用 SwiftUI `openWindow`；
/// 通过通知交给主工作区打开 SFTP 浏览器（与标准入口一致）。
extension Notification.Name {
    static let termFlowOpenSFTPBrowserFromVNC = Notification.Name("termFlowOpenSFTPBrowserFromVNC")
}

@MainActor
final class VNCDetachedWindowController: NSWindowController, NSWindowDelegate {

    let model: VNCWindowModel
    var configID: UUID { model.config.id }
    private let onUserClose: () -> Void
    private var suppressCloseCallback = false

    init(model: VNCWindowModel,
         onReattach: @escaping () -> Void,
         onUserClose: @escaping () -> Void,
         fallbackSessions: [SessionConfig] = [],
         onOpenFallback: ((UUID) -> Void)? = nil) {
        self.model = model
        self.onUserClose = onUserClose

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1100, height: 720),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "VNC · \(model.config.displayName)"
        // 与 RDP 独立窗口一致的隐藏标题栏 + 透明标题栏（顶部 38pt 自定义条）
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .windowBackgroundColor
        window.styleMask.insert(.fullSizeContentView)
        // 独立窗口的绿色全屏按钮需要显式声明 primary full screen
        window.collectionBehavior.insert(.fullScreenPrimary)
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 640, height: 420)
        window.contentView = NSHostingView(rootView: VNCWorkspaceView(
            model: model,
            isDetached: true,
            onToggleDetached: onReattach,
            fallbackSessions: fallbackSessions,
            onOpenFallback: onOpenFallback
        ))
        window.center()
        super.init(window: window)
        window.delegate = self
        window.setFrameAutosaveName("termflow.vnc.detached.\(model.config.id.uuidString)")
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// 收回标签：关窗但不停止连接，由 AppState 重新挂回 openTabs
    func closeForReattach() {
        suppressCloseCallback = true
        close()
    }

    /// 外部删除服务器等场景：关窗且不触发用户关闭回调（调用方负责 stop）
    func shutdown() {
        suppressCloseCallback = true
        close()
    }

    func windowWillClose(_ notification: Notification) {
        VNCFullScreenController.shared.exitIfActive(model: model)
        guard !suppressCloseCallback else { return }
        onUserClose()
    }
}

// MARK: - 凭据输入

/// 非 SSH 协议（VNC / RDP）的密码输入框；取消返回 nil
enum SessionPasswordPrompt {
    @MainActor
    static func ask(title: String, message: String, confirmTitle: String) -> String? {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: confirmTitle)
        alert.addButton(withTitle: "取消")

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        field.placeholderString = "密码"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }
}