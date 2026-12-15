#if os(macOS)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import AppKit
import Carbon
import QuartzCore
import IOSurface
import Metal

/// 本地渲染侧的性能快照（TF-VNC-ENGINE-02 · Phase 3）。
///
/// 只统计「收到更新 → 渲染提交」这一段，网络 RTT / 服务端编码耗时不在客户端可测范围。
/// 所有数值来自真实的回调时间戳，无法测量的项由上层明确标记为不可用。
public struct VNCFramebufferMetrics: Sendable {
	/// 近 1 秒内服务端帧更新速率（按更新间隔倒数估算）
	public var updatesPerSecond: Double
	/// 平均更新间隔（毫秒）
	public var averageUpdateIntervalMs: Double
	/// 最近窗口内最差更新间隔（毫秒），用于识别卡顿尖峰
	public var peakUpdateIntervalMs: Double
	/// 平均渲染提交耗时（毫秒，CPU 侧：编码命令 + commit）
	public var averageRenderSubmitMs: Double
	/// 平均「收到更新 → 开始渲染」等待（毫秒）
	public var averageUpdateToRenderMs: Double
	/// 因已有渲染在途而被合并掉的更新次数（未丢数据，只少画一次）
	public var coalescedUpdates: UInt64
	/// 实际提交到屏幕的帧数
	public var renderedFrames: UInt64
	/// 是否有一次渲染正在排队
	public var hasPendingRender: Bool
}

@objc(VNCCAFramebufferView)
public final class VNCCAFramebufferView: NSView, VNCFramebufferView {
    @objc
	public private(set) weak var connection: VNCConnection?
    
    @objc
    public private(set) weak var delegate: VNCConnectionDelegate?

    @objc
	public let settings: VNCConnection.Settings

    @objc
	public var accumulatedScrollDeltaX: CGFloat = 0

    @objc
	public var accumulatedScrollDeltaY: CGFloat = 0

    @objc
	private(set) weak var framebuffer: VNCFramebuffer?

    @objc
	private(set) public var framebufferSize: CGSize

    @objc
	private(set) public var scrollStep: CGFloat = 12

    @objc
	public var currentCursor: NSCursor {
		didSet {
			resetCursorRects()
		}
	}

	/// 显示比例模式（TF-VNC-D1）。由 TermFlow 容器设置。
	/// - fit：适应窗口，等比铺满（可放大）
	/// - sharp：清晰优先，1 远端像素最多 1 物理像素
	/// - actual：1 远端像素 = 1 物理像素，超出部分由外层滚动容器处理
	public var contentScaleMode: VNCContentScaleMode = .fit {
		didSet {
			guard oldValue != contentScaleMode else { return }
			frameSizeDidChange(bounds.size)
			requestRender()
		}
	}

	/// 显示的远端区域（Framebuffer 像素，左上原点）。nil = 整个 Framebuffer。
	///
	/// TF-VNC-D4：多显示器“单屏查看”只渲染某一块远端显示器的矩形；
	/// 缩放与鼠标映射都以该区域为原点计算，而不是把多块屏拼接后忽略间隙。
	public var sourceRegion: CGRect? {
		didSet {
			guard oldValue != sourceRegion else { return }
			frameSizeDidChange(bounds.size)
			requestRender()
		}
	}

	/// 实际显示的远端像素尺寸（单屏查看时为屏幕矩形尺寸）。
	public var displayedSourceSize: CGSize {
		sourceRegion?.size ?? framebufferSize
	}

	/// 显示区域左上角在 Framebuffer 中的像素坐标。
	public var sourceOrigin: CGPoint {
		sourceRegion?.origin ?? .zero
	}

	/// 当前屏幕的 backing scale；视图未进入窗口时按 1 处理。
	private var backingScale: CGFloat {
		window?.backingScaleFactor ?? 1
	}

	/// 每个远端像素占用的本地逻辑点数量（可能大于 1：fit 放大）。
	@objc
	public var scaleRatio: CGFloat {
		VNCFramebufferDisplayMath.displayScale(mode: contentScaleMode,
											   framebufferSize: displayedSourceSize,
											   viewportSize: bounds.size,
											   backingScale: backingScale)
	}

	/// 画面在视图内的显示矩形（逻辑点，居中）。
	@objc
	public var contentRect: CGRect {
		VNCFramebufferDisplayMath.contentRect(mode: contentScaleMode,
											  framebufferSize: displayedSourceSize,
											  viewportSize: bounds.size,
											  backingScale: backingScale)
	}

    @objc
	public var lastModifierFlags: NSEvent.ModifierFlags = [ ]

	/// 强制重绘当前帧缓冲（视图在窗口/宿主之间迁移后，CAMetalLayer 内容可能被清空，
	/// 而静态远端不会再产生新更新，需要主动重放最后一帧）。
	@objc
	public func refreshFramebuffer() {
		frameSizeDidChange(bounds.size)
		requestRender()
	}

	public override var canBecomeKeyView: Bool { true }
	public override var acceptsFirstResponder: Bool { true }

	private var displayLink: DisplayLink?
	private var trackingArea: NSTrackingArea?
	private var previousHotKeyMode: UnsafeMutableRawPointer?
    
    private static let enableMetalRendering = true
    
    private let renderQueue = DispatchQueue(label: "com.royalvnc.framebufferview.metal",
                                            qos: .userInteractive)

    /// 渲染合并：同一时刻最多排队一次渲染，保证最后一次更新不会被丢弃。
    private let renderStateLock = NSLock()
    private var isRenderQueued = false

    // MARK: - 渲染/帧率统计（TF-VNC-ENGINE-02 · Phase 3）

    private let metricsLock = NSLock()
    private var lastFramebufferUpdateTime: CFAbsoluteTime = 0
    private var averageUpdateInterval: Double = 0
    private var peakUpdateInterval: Double = 0
    private var averageRenderSubmit: Double = 0
    private var averageUpdateToRender: Double = 0
    private var coalescedUpdateCount: UInt64 = 0
    private var renderedFrameCount: UInt64 = 0

    /// 渲染/呈现链路遥测（TF-VNC-PERF-13 · Phase 1）。
    ///
    /// 记录入队/出队、Drawable 等待、提交、GPU 完成与真正上屏的时间戳；
    /// 全部通过非阻塞回调采集，不在渲染队列上等待 GPU。
    public let diagnostics = VNCRenderDiagnostics()

    /// 渲染/呈现链路的实时快照（含 P50/P95/P99 与队列深度）。
    public var renderDiagnosticsSnapshot: VNCRenderDiagnosticsSnapshot {
        diagnostics.snapshot()
    }

    /// 两帧之间最多提交一次的最小间隔（秒）：按 120 Hz 上限做合并，避免无意义的重复提交。
    private static let minimumRenderInterval: CFAbsoluteTime = 1.0 / 120.0

    /// 渲染侧性能快照；供上层性能面板按需读取，不产生额外渲染开销。
    public var performanceMetrics: VNCFramebufferMetrics {
        metricsLock.lock()
        defer { metricsLock.unlock() }

        renderStateLock.lock()
        let pending = isRenderQueued
        renderStateLock.unlock()

        let interval = averageUpdateInterval
        return VNCFramebufferMetrics(
            updatesPerSecond: interval > 0 ? 1.0 / interval : 0,
            averageUpdateIntervalMs: interval * 1000,
            peakUpdateIntervalMs: peakUpdateInterval * 1000,
            averageRenderSubmitMs: averageRenderSubmit * 1000,
            averageUpdateToRenderMs: averageUpdateToRender * 1000,
            coalescedUpdates: coalescedUpdateCount,
            renderedFrames: renderedFrameCount,
            hasPendingRender: pending
        )
    }

    private func recordFramebufferUpdate() {
        let now = CFAbsoluteTimeGetCurrent()

        metricsLock.lock()
        if lastFramebufferUpdateTime > 0 {
            let delta = now - lastFramebufferUpdateTime
            // 指数滑动平均，避免面板数字跳动过大
            averageUpdateInterval = averageUpdateInterval == 0
                ? delta
                : averageUpdateInterval * 0.8 + delta * 0.2
            peakUpdateInterval = max(peakUpdateInterval, delta)
        }
        lastFramebufferUpdateTime = now
        metricsLock.unlock()
    }

    /// 滚动统计窗口：上层每 5 秒调用一次，保证峰值只代表最近窗口。
    public func resetPeaks() {
        metricsLock.lock()
        peakUpdateInterval = 0
        metricsLock.unlock()
    }

    private func recordRenderSubmit(startedAt start: CFAbsoluteTime,
                                    updateTimestamp: CFAbsoluteTime) {
        let now = CFAbsoluteTimeGetCurrent()
        let submit = now - start
        let updateToRender = updateTimestamp > 0 ? max(0, start - updateTimestamp) : 0

        metricsLock.lock()
        averageRenderSubmit = averageRenderSubmit == 0
            ? submit
            : averageRenderSubmit * 0.8 + submit * 0.2

        if updateToRender > 0 {
            averageUpdateToRender = averageUpdateToRender == 0
                ? updateToRender
                : averageUpdateToRender * 0.8 + updateToRender * 0.2
        }
        renderedFrameCount += 1
        metricsLock.unlock()
    }

    /// 实时缩放（拖动窗口边缘）期间暂停整帧拷贝（TF-VNC-PERF-03）：
    /// 5K 画面的 blit 会与 AppKit 的缩放动画抢 GPU，表现为窗口缩放卡顿。
    /// 窗口最小化/恢复、隐藏、关闭期间同样暂停（TF-VNC-PERF-05）：
    /// 动画期间持续 present 新 drawable 会让窗口快照反复失效，表现成“逐层刷新”。
    private let renderSuspendLock = NSLock()
    private var isLiveResizing = false
    private var isWindowAnimating = false
    private var needsRenderAfterSuspension = false

    private var isMetalEnabled = false
    private var isMetalActive = false
    private let pixelFormat = MTLPixelFormat.bgra8Unorm
    
    private var metalDevice: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var metalLayer: CAMetalLayer?

    /// 缩放渲染管线（TF-VNC-PERF-04）：drawable 与窗口等大，用采样着色器缩放，
    /// 避免每帧把整块 5K 画面拷进 5K drawable（窗口动画/合成器都会因此变卡）。
    private var scaledRenderPipeline: MTLRenderPipelineState?
    private var boundsSampler: MTLSamplerState?

    private var ioSurfaceTexture: MTLTexture?
    private var currentIOSurface: IOSurface?
    private var currentIOSurfaceSize: CGSize = .zero

    @objc
	public init(frame frameRect: CGRect,
				framebuffer: VNCFramebuffer,
				connection: VNCConnection,
                connectionDelegate: VNCConnectionDelegate) {
		self.framebufferSize = framebuffer.size.cgSize
		self.framebuffer = framebuffer
		self.connection = connection
        self.settings = connection.settings
        self.currentCursor = VNCCursor.empty.nsCursor
        self.delegate = connectionDelegate
        
        super.init(frame: frameRect)

        connection.delegate = self
        
		wantsLayer = true

		guard let layer else {
			fatalError("Framebuffer view failed to get layer")
		}

        // Set some properties that might(!) boost performance a bit
        // drawsAsynchronously 关闭：内容由 Metal 子层绘制，本层没有 drawRect 内容；
        // 开启后 Core Animation 会异步提交本层，窗口动画期间会出现逐层刷新的观感。
        layer.drawsAsynchronously = false
        layer.isOpaque = true
        layer.masksToBounds = false
        layer.allowsEdgeAntialiasing = false
        layer.backgroundColor = .clear

        if Self.enableMetalRendering,
           let device = MTLCreateSystemDefaultDevice(),
           let commandQueue = device.makeCommandQueue() {
            self.isMetalEnabled = true
            self.metalDevice = device
            self.commandQueue = commandQueue

            let metalLayer = CAMetalLayer()
            metalLayer.device = device
            metalLayer.pixelFormat = pixelFormat
            metalLayer.framebufferOnly = false
            metalLayer.isOpaque = true
            metalLayer.backgroundColor = .clear
            metalLayer.contentsScale = 1
            metalLayer.presentsWithTransaction = false
            metalLayer.allowsNextDrawableTimeout = false

            layer.addSublayer(metalLayer)
            
            self.metalLayer = metalLayer

            configureScaledRenderer(device: device)

            let shouldUseMetal = canUseMetal(for: framebuffer)
            setMetalLayerActive(shouldUseMetal)

            if !shouldUseMetal {
                configureFallbackLayer(layer)
            }
        } else {
            self.isMetalEnabled = false
            self.isMetalActive = false
            self.metalDevice = nil
            self.commandQueue = nil

            configureFallbackLayer(layer)
        }

		frameSizeDidChange(frameRect.size)
	}

	@available(*, unavailable)
	required init?(coder: NSCoder) {
		fatalError("init(coder:) has not been implemented")
	}

	deinit {
		removeDisplayLink()

		NotificationCenter.default.removeObserver(self)

		deregisterHotKeys()
	}

	public override func viewDidMoveToWindow() {
		addDisplayLink()
		observeWindowBackingChanges()
		observeLiveResize()
		observeWindowAnimationState()
		frameSizeDidChange(bounds.size)
	}

	/// TF-VNC-D1：窗口在两个 backing scale 不同的屏幕之间移动时，重新计算渲染尺寸。
	private func observeWindowBackingChanges() {
		NotificationCenter.default.removeObserver(
			self,
			name: NSWindow.didChangeBackingPropertiesNotification,
			object: nil
		)
		NotificationCenter.default.removeObserver(
			self,
			name: NSWindow.didChangeScreenNotification,
			object: nil
		)

		guard let window else { return }

		NotificationCenter.default.addObserver(
			self,
			selector: #selector(handleWindowBackingChange(_:)),
			name: NSWindow.didChangeBackingPropertiesNotification,
			object: window
		)
		NotificationCenter.default.addObserver(
			self,
			selector: #selector(handleWindowBackingChange(_:)),
			name: NSWindow.didChangeScreenNotification,
			object: window
		)
	}

	@objc
	private func handleWindowBackingChange(_ notification: Notification) {
		frameSizeDidChange(bounds.size)
		requestRender()
	}

	/// 跟踪窗口实时缩放：只在此期间跳过整帧拷贝，结束后补一帧。
	private func observeLiveResize() {
		NotificationCenter.default.removeObserver(
			self,
			name: NSWindow.willStartLiveResizeNotification,
			object: nil
		)
		NotificationCenter.default.removeObserver(
			self,
			name: NSWindow.didEndLiveResizeNotification,
			object: nil
		)

		guard let window else { return }

		NotificationCenter.default.addObserver(
			self,
			selector: #selector(handleLiveResizeWillStart(_:)),
			name: NSWindow.willStartLiveResizeNotification,
			object: window
		)
		NotificationCenter.default.addObserver(
			self,
			selector: #selector(handleLiveResizeDidEnd(_:)),
			name: NSWindow.didEndLiveResizeNotification,
			object: window
		)
	}

	@objc
	private func handleLiveResizeWillStart(_ notification: Notification) {
		renderSuspendLock.lock()
		isLiveResizing = true
		renderSuspendLock.unlock()
	}

	@objc
	private func handleLiveResizeDidEnd(_ notification: Notification) {
		renderSuspendLock.lock()
		isLiveResizing = false
		let shouldRender = needsRenderAfterSuspension && !isWindowAnimating
		needsRenderAfterSuspension = false
		renderSuspendLock.unlock()

		guard shouldRender else { return }
		// 缩放期间刻意没改 drawableSize：结束后按新尺寸补齐再重绘一帧。
		frameSizeDidChange(bounds.size)
		requestRender()
	}

	/// 跟踪窗口最小化/恢复、隐藏/显示、关闭与退出：
	/// 这些系统动画期间持续 present 会让窗口快照反复失效（表现为逐层刷新），
	/// 统一暂停渲染，动画结束后补一帧。
	private func observeWindowAnimationState() {
		let center = NotificationCenter.default
		for name in [NSWindow.willMiniaturizeNotification,
					 NSWindow.didDeminiaturizeNotification,
					 NSWindow.willCloseNotification,
					 NSApplication.willHideNotification,
					 NSApplication.didUnhideNotification,
					 NSApplication.willTerminateNotification] {
			center.removeObserver(self, name: name, object: nil)
		}

		guard let window else { return }

		center.addObserver(self,
						   selector: #selector(handleWindowAnimationWillStart(_:)),
						   name: NSWindow.willMiniaturizeNotification,
						   object: window)
		center.addObserver(self,
						   selector: #selector(handleWindowAnimationWillStart(_:)),
						   name: NSWindow.willCloseNotification,
						   object: window)

		center.addObserver(self,
						   selector: #selector(handleWindowAnimationDidEnd(_:)),
						   name: NSWindow.didDeminiaturizeNotification,
						   object: window)

		center.addObserver(self,
						   selector: #selector(handleWindowAnimationWillStart(_:)),
						   name: NSApplication.willHideNotification,
						   object: nil)
		center.addObserver(self,
						   selector: #selector(handleWindowAnimationDidEnd(_:)),
						   name: NSApplication.didUnhideNotification,
						   object: nil)
		center.addObserver(self,
						   selector: #selector(handleWindowAnimationWillStart(_:)),
						   name: NSApplication.willTerminateNotification,
						   object: nil)
	}

	@objc
	private func handleWindowAnimationWillStart(_ notification: Notification) {
		renderSuspendLock.lock()
		isWindowAnimating = true
		renderSuspendLock.unlock()
	}

	@objc
	private func handleWindowAnimationDidEnd(_ notification: Notification) {
		renderSuspendLock.lock()
		isWindowAnimating = false
		let shouldRender = needsRenderAfterSuspension
		needsRenderAfterSuspension = false
		renderSuspendLock.unlock()

		guard shouldRender else { return }
		frameSizeDidChange(bounds.size)
		requestRender()
	}

	func removeDisplayLink() {
		guard settings.useDisplayLink else { return }
		guard let oldDisplayLink = self.displayLink else { return }

		oldDisplayLink.delegate = nil
		oldDisplayLink.isEnabled = false

		self.displayLink = nil
	}

	func addDisplayLink() {
		guard settings.useDisplayLink else { return }

		removeDisplayLink()

		guard let window,
			  let screen = window.screen ?? NSScreen.main else {
			return
		}

		guard let displayLink = DisplayLink(screen: screen) else {
			return
		}

		displayLink.delegate = self

		self.displayLink = displayLink

		displayLink.isEnabled = true
	}

	public override func updateTrackingAreas() {
		if let trackingArea {
			removeTrackingArea(trackingArea)
		}

		let newTrackingArea = NSTrackingArea(rect: bounds,
											 options: [ .activeInKeyWindow, .inVisibleRect, .mouseMoved ],
											 owner: self,
											 userInfo: nil)

		self.trackingArea = newTrackingArea
		self.addTrackingArea(newTrackingArea)
	}

	@discardableResult
	public override func becomeFirstResponder() -> Bool {
        if window?.isKeyWindow ?? false {
            registerHotKeys()
        }

        return true
    }

	public override func resignFirstResponder() -> Bool {
        deregisterHotKeys()

        return true
    }

	public override func resetCursorRects() {
		discardCursorRects()

		addCursorRect(visibleRect, cursor: currentCursor)
	}

	public override var frame: NSRect {
		get {
			super.frame
		}
		set {
			super.frame = newValue

			frameSizeDidChange(newValue.size)
		}
	}

	public override func mouseMoved(with event: NSEvent) { handleMouseMoved(with: event) }

	public override func mouseDown(with event: NSEvent) { handleMouseDown(with: event) }
	public override func mouseDragged(with event: NSEvent) { handleMouseDragged(with: event) }
	public override func mouseUp(with event: NSEvent) { handleMouseUp(with: event) }

	public override func rightMouseDown(with event: NSEvent) { handleRightMouseDown(with: event) }
	public override func rightMouseDragged(with event: NSEvent) { handleRightMouseDragged(with: event) }
	public override func rightMouseUp(with event: NSEvent) { handleRightMouseUp(with: event) }

	public override func otherMouseDown(with event: NSEvent) { handleOtherMouseDown(with: event) }
	public override func otherMouseUp(with event: NSEvent) { handleOtherMouseUp(with: event) }
	public override func otherMouseDragged(with event: NSEvent) { handleOtherMouseDragged(with: event) }

	public override func scrollWheel(with event: NSEvent) { handleScrollWheel(with: event) }

	public override func keyDown(with event: NSEvent) { handleKeyDown(with: event) }
	public override func keyUp(with event: NSEvent) { handleKeyUp(with: event) }
	public override func flagsChanged(with event: NSEvent) { handleFlagsChanged(with: event) }
	public override func performKeyEquivalent(with event: NSEvent) -> Bool { return handlePerformKeyEquivalent(with: event) }
}

// MARK: - Positions
private extension VNCCAFramebufferView {
    struct UInt16Point {
        let x: UInt16
        let y: UInt16

        init(x: UInt16, y: UInt16) {
            self.x = x
            self.y = y
        }

        init(_ point: CGPoint) {
            self.x = .init(point.x)
            self.y = .init(point.y)
        }
    }

    func scaledContentRelativePosition(of event: NSEvent) -> UInt16Point? {
		let viewRelativePosition = viewRelativePosition(of: event)

		let contentRect = contentRect
		let displayScale = scaleRatio

		// TF-VNC-D1：统一走显示数学，缩放/滚动/Retina 下公式一致；
		// 越界（黑边）返回 nil，不发送远端事件。
		guard let remotePosition = VNCFramebufferDisplayMath.remotePixelPosition(
			viewPoint: viewRelativePosition,
			contentRect: contentRect,
			displayScale: displayScale,
			framebufferSize: framebufferSize,
			sourceOrigin: sourceOrigin,
			sourceSize: displayedSourceSize
		) else {
			return nil
		}

		// 向下取整 + 数学层已 clamp，避免 UInt16 溢出。
		return UInt16Point(x: UInt16(remotePosition.x.rounded(.down)),
						   y: UInt16(remotePosition.y.rounded(.down)))
	}

	func viewRelativePosition(of event: NSEvent) -> CGPoint {
		var position = convert(event.locationInWindow, from: nil)
		position.y = bounds.size.height - position.y

		return position
	}
}

// MARK: - Mouse Input
extension VNCCAFramebufferView {
	func handleMouseMoved(with event: NSEvent) {
		guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseMove(x: position.x, y: position.y)
	}

	func handleMouseDown(with event: NSEvent) {
		window?.makeFirstResponder(self)
		becomeFirstResponder()

        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.left,
                                   x: position.x, y: position.y)
	}

	func handleMouseDragged(with event: NSEvent) {
        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.left,
                                   x: position.x, y: position.y)
	}

	func handleMouseUp(with event: NSEvent) {
        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonUp(.left,
                                 x: position.x, y: position.y)
	}

	func handleRightMouseDown(with event: NSEvent) {
        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.right,
                                   x: position.x, y: position.y)
	}

	func handleRightMouseDragged(with event: NSEvent) {
        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.right,
                                   x: position.x, y: position.y)
	}

	func handleRightMouseUp(with event: NSEvent) {
        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonUp(.right,
                                 x: position.x, y: position.y)
	}

	func handleOtherMouseDown(with event: NSEvent) {
		guard isMiddleButton(event: event) else { return }

        guard let connection,
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.middle,
                                   x: position.x, y: position.y)
	}

	func handleOtherMouseDragged(with event: NSEvent) {
		guard let connection,
              isMiddleButton(event: event),
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonDown(.middle,
                                   x: position.x, y: position.y)
	}

	func handleOtherMouseUp(with event: NSEvent) {
		guard let connection,
              isMiddleButton(event: event),
              let position = scaledContentRelativePosition(of: event) else {
            return
        }

        connection.mouseButtonUp(.middle,
                                 x: position.x, y: position.y)
	}

	func handleScrollWheel(with event: NSEvent) {
		guard let position = scaledContentRelativePosition(of: event) else { return }

		let scrollDelta = CGPoint(x: event.scrollingDeltaX,
								  y: event.scrollingDeltaY)

		handleScrollWheel(scrollDelta: scrollDelta,
						  hasPreciseScrollingDeltas: event.hasPreciseScrollingDeltas,
                          mousePositionX: position.x,
                          mousePositionY: position.y)
	}

	func isMiddleButton(event: NSEvent) -> Bool {
		let isIt = event.buttonNumber == 2

		return isIt
	}
}

// MARK: - Keyboard Input
extension VNCCAFramebufferView {
	/// 远端桌面内常用的编辑快捷键：A(0)、Z(6)、X(7)、C(8)、V(9)。
	/// 这些键与「是否被本机占用」无关，只要画面是第一响应者就应转发给被控端。
	private static let remoteEditingKeyCodes: Set<UInt16> = [0, 6, 7, 8, 9]

	func handleKey(event: NSEvent?) {
		guard let event else { return }

		if event.type == .keyDown {
			handleKeyDown(with: event)
		} else if event.type == .keyUp {
			handleKeyUp(with: event)
		}
	}

	func handleKeyDown(with event: NSEvent?) {
		guard let event,
              let connection else {
			return
		}

		let keyCodes = keyCodesFrom(event: event)

		for keyCode in keyCodes {
			connection.keyDown(keyCode)
		}
	}

	func handleKeyUp(with event: NSEvent?) {
		guard let event,
              let connection else {
			return
		}

		let keyCodes = keyCodesFrom(event: event)

		for keyCode in keyCodes {
			connection.keyUp(keyCode)
		}
	}

	func handleFlagsChanged(with event: NSEvent) {
		let currentFlags = event.modifierFlags
		let lastFlags = lastModifierFlags

		let modifiers = KeyboardModifiers(currentFlags: currentFlags,
										  lastFlags: lastFlags)

		lastModifierFlags = currentFlags

		let events = modifiers.events

		for event in events {
			handleKey(event: event)
		}
	}

	func handlePerformKeyEquivalent(with event: NSEvent) -> Bool {
		guard connection != nil,
			  settings.inputMode != .none,
			  let window,
			  (window.firstResponder == window || window.firstResponder == self) else {
			return false
		}

		let flags = event.modifierFlags

		// 编辑类快捷键（⌘A/⌘Z/⌘X/⌘C/⌘V）始终转发给远端（TF-VNC-CLIP-03）。
		// 本机 Edit 菜单同样占用这些快捷键，如果按 inputMode 判断，
		// 键会被本机菜单吞掉，被控端永远收不到复制/粘贴，表现为「远端剪贴板不可用」。
		if flags.contains(.command),
		   !flags.contains(.control),
		   !flags.contains(.option),
		   Self.remoteEditingKeyCodes.contains(event.keyCode) {
			handleKeyDown(with: event)
			handleKeyUp(with: event)
			return true
		}

        // swiftlint:disable:next control_statement
		guard (settings.inputMode == .forwardKeyboardShortcutsEvenIfInUseLocally || settings.inputMode == .forwardAllKeyboardShortcutsAndHotKeys) else {
			return false
		}

        guard flags.contains(.shift) ||
              flags.contains(.control) ||
              flags.contains(.option) ||
              flags.contains(.command) else {
            return false
        }

		handleKeyDown(with: event)
		handleKeyUp(with: event)

		return true
	}

	func keyCodesFrom(event: NSEvent) -> [VNCKeyCode] {
		let characters = event.charactersIgnoringModifiers
		let keyCode = CGKeyCode(event.keyCode)

		let keys = VNCKeyCode.keyCodesFrom(cgKeyCode: keyCode,
										   characters: characters)

		if keys.isEmpty {
			connection?.logger.logError("Ignoring unconvertable key press (Key Code: \(event.keyCode))")
		}

		return keys
	}
}

// MARK: - Hot Keys
private extension VNCCAFramebufferView {
    func registerHotKeys() {
        guard settings.inputMode == .forwardAllKeyboardShortcutsAndHotKeys else {
            return
        }

        deregisterHotKeys()

        // This requires Accessibilty permissions which can be requested using `VNCAccessibilityUtils`
        self.previousHotKeyMode = PushSymbolicHotKeyMode(.init(kHIHotKeyModeAllDisabled))
    }

    func deregisterHotKeys() {
        if let previousHotKeyMode = previousHotKeyMode {
            PopSymbolicHotKeyMode(previousHotKeyMode)
        }

        self.previousHotKeyMode = nil
    }
}

// MARK: - Rendering
private extension VNCCAFramebufferView {
    func configureFallbackLayer(_ layer: CALayer) {
        layer.contentsScale = 1
        layer.contentsGravity = .center
        layer.contentsFormat = .RGBA8Uint
        layer.minificationFilter = .trilinear
        layer.magnificationFilter = .trilinear
    }

    func canUseMetal(for framebuffer: VNCFramebuffer?) -> Bool {
        guard isMetalEnabled,
              let framebuffer,
              let surface = framebuffer.ioSurface else {
            return false
        }

        let isAligned = self.isSurfaceAligned(surface)
        
        return isAligned
    }
    
    func isSurfaceAligned(_ surface: IOSurface) -> Bool {
        let bytesPerRow = surface.bytesPerRow
        let isAligned = bytesPerRow % 16 == 0
        
        return isAligned
    }

    func setMetalLayerActive(_ isActive: Bool) {
        isMetalActive = isActive
        metalLayer?.isHidden = !isActive
    }

    func updateImage(_ image: CGImage?) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                  let layer else {
                return
            }

            layer.contents = image
        }
    }

    func requestRender() {
        // 系统窗口动画（最小化/恢复/隐藏/关闭）或拖动缩放期间：先记下“欠一帧”，
        // 避免动画过程中新帧不断失效窗口快照，表现成逐层刷新。
        renderSuspendLock.lock()
        if isLiveResizing || isWindowAnimating {
            needsRenderAfterSuspension = true
            renderSuspendLock.unlock()
            return
        }
        renderSuspendLock.unlock()

        guard self.isMetalActive else {
            updateImage(self.framebuffer?.cgImage)

            return
        }

        guard self.commandQueue != nil,
              self.metalLayer != nil else {
            return
        }

        renderStateLock.lock()
        if isRenderQueued {
            // 已有一次渲染在排队；它会在结束时再次检查最新画面，足以覆盖这次更新。
            renderStateLock.unlock()

            metricsLock.lock()
            coalescedUpdateCount += 1
            metricsLock.unlock()

            return
        }
        isRenderQueued = true
        renderStateLock.unlock()

        diagnostics.noteEnqueued()

        self.renderQueue.async { [weak self] in
            guard let self else { return }

            var lastSubmitStart: CFAbsoluteTime = 0

            while true {
                self.renderStateLock.lock()
                self.isRenderQueued = false
                self.renderStateLock.unlock()

                self.diagnostics.noteDequeued()

                // 合并节流：两次提交至少间隔 minimumRenderInterval，
                // 期间到达的更新只会让 isRenderQueued 重新置位，最终渲染的一定是最新画面。
                if lastSubmitStart > 0 {
                    let elapsed = CFAbsoluteTimeGetCurrent() - lastSubmitStart
                    let remaining = Self.minimumRenderInterval - elapsed
                    if remaining > 0 {
                        Thread.sleep(forTimeInterval: remaining)
                    }
                }

                // 每轮都读取最新 framebuffer：期间可能发生了尺寸变化或换帧。
                let updateTimestamp = self.currentUpdateTimestamp
                let submitStart = CFAbsoluteTimeGetCurrent()
                lastSubmitStart = submitStart

                self.renderIOSurface(framebuffer: self.framebuffer,
                                     framebufferSize: self.framebufferSize)

                self.recordRenderSubmit(startedAt: submitStart,
                                        updateTimestamp: updateTimestamp)

                self.renderStateLock.lock()
                let hasPendingRequest = self.isRenderQueued
                self.renderStateLock.unlock()

                if !hasPendingRequest {
                    break
                }
            }
        }
    }

    private var currentUpdateTimestamp: CFAbsoluteTime {
        metricsLock.lock()
        defer { metricsLock.unlock() }
        return lastFramebufferUpdateTime
    }

    func renderIOSurface(framebuffer: VNCFramebuffer?,
                         framebufferSize: CGSize) {
        let renderStart = VNCClock.nowNanos()

        guard let metalLayer,
              let commandQueue,
              let framebuffer else {
            return
        }

        let width = Int(framebufferSize.width)
        let height = Int(framebufferSize.height)

        let sourceRegion = self.sourceRegion
        let visibleOrigin = MTLOrigin(x: Int(max(sourceRegion?.minX ?? 0, 0)),
                                      y: Int(max(sourceRegion?.minY ?? 0, 0)),
                                      z: 0)
        let visibleWidth = Int((sourceRegion?.width ?? framebufferSize.width).rounded())
        let visibleHeight = Int((sourceRegion?.height ?? framebufferSize.height).rounded())

        guard width > 0,
              height > 0,
              visibleWidth > 0,
              visibleHeight > 0 else {
            return
        }

        guard let ioSurfaceTexture = ensureIOSurfaceTexture(surface: framebuffer.ioSurface,
                                                            size: framebufferSize) else {
            DispatchQueue.main.async { [weak self] in
                guard let self else {
                    return
                }
                
                self.setMetalLayerActive(false)
                
                if let layer {
                    self.configureFallbackLayer(layer)
                    self.frameSizeDidChange(self.bounds.size)
                }
                
                self.updateImage(framebuffer.cgImage)
            }
            
            return
        }

        // 单屏查看：只渲染该屏幕矩形（含显示器间隙/负坐标时也不会错位）
        guard visibleOrigin.x + visibleWidth <= width,
              visibleOrigin.y + visibleHeight <= height else {
            return
        }

        // Drawable 获取可能阻塞（allowsNextDrawableTimeout = false），单独计量，
        // 以便区分「GPU/合成器排队」与「提交 CPU 耗时」。
        let drawableWaitStart = VNCClock.nowNanos()
        guard let drawable = metalLayer.nextDrawable(),
              let commandBuffer = commandQueue.makeCommandBuffer() else {
            return
        }
        diagnostics.noteDrawableWait(millis: VNCClock.millis(since: drawableWaitStart))

        if let scaledRenderPipeline,
           let boundsSampler {
            let passDescriptor = MTLRenderPassDescriptor()
            passDescriptor.colorAttachments[0].texture = drawable.texture
            passDescriptor.colorAttachments[0].loadAction = .dontCare
            passDescriptor.colorAttachments[0].storeAction = .store

            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: passDescriptor) else {
                return
            }

            // uvRect = (offsetX, offsetY, scaleX, scaleY)，单位是 Framebuffer 比例
            var uvRect = SIMD4<Float>(Float(visibleOrigin.x) / Float(width),
                                      Float(visibleOrigin.y) / Float(height),
                                      Float(visibleWidth) / Float(width),
                                      Float(visibleHeight) / Float(height))

            encoder.setRenderPipelineState(scaledRenderPipeline)
            encoder.setFragmentTexture(ioSurfaceTexture, index: 0)
            encoder.setFragmentSamplerState(boundsSampler, index: 0)
            encoder.setFragmentBytes(&uvRect,
                                     length: MemoryLayout<SIMD4<Float>>.stride,
                                     index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
        } else {
            // 兜底：1:1 blit（drawable 此时等于远端画面尺寸）
            guard let blitEncoder = commandBuffer.makeBlitCommandEncoder() else {
                return
            }

            blitEncoder.copy(from: ioSurfaceTexture,
                             sourceSlice: 0,
                             sourceLevel: 0,
                             sourceOrigin: visibleOrigin,
                             sourceSize: MTLSize(width: visibleWidth,
                                                 height: visibleHeight,
                                                 depth: 1),
                             to: drawable.texture,
                             destinationSlice: 0,
                             destinationLevel: 0,
                             destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))

            blitEncoder.endEncoding()
        }

        // 非阻塞采集：GPU 完成时间与真正上屏时间都在 Metal/CA 的回调线程上取，
        // 不使用 waitUntilCompleted，避免把渲染队列卡在 GPU 上（TF-VNC-PERF-13）。
        commandBuffer.addCompletedHandler { [weak self] buffer in
            self?.diagnostics.noteGPUComplete(startTime: buffer.gpuStartTime,
                                              endTime: buffer.gpuEndTime)
        }
        let commitHostTime = CACurrentMediaTime()
        drawable.addPresentedHandler { [weak self] presented in
            self?.diagnostics.notePresented(presentedTime: presented.presentedTime,
                                            commitHostTime: commitHostTime)
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()

        diagnostics.noteCommit()
        diagnostics.noteRenderCPU(millis: VNCClock.millis(since: renderStart))
    }

    /// 全屏三角形 + 纹理采样：把远端 Framebuffer 的可见区域缩放到与窗口等大的 drawable。
    func configureScaledRenderer(device: MTLDevice) {
        do {
            let library = try device.makeLibrary(source: Self.scaledShaderSource, options: nil)

            guard let vertexFunction = library.makeFunction(name: "tfFramebufferVertex"),
                  let fragmentFunction = library.makeFunction(name: "tfFramebufferFragment") else {
                return
            }

            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertexFunction
            descriptor.fragmentFunction = fragmentFunction
            descriptor.colorAttachments[0].pixelFormat = pixelFormat

            let samplerDescriptor = MTLSamplerDescriptor()
            samplerDescriptor.minFilter = .linear
            samplerDescriptor.magFilter = .linear
            samplerDescriptor.sAddressMode = .clampToEdge
            samplerDescriptor.tAddressMode = .clampToEdge

            self.scaledRenderPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            self.boundsSampler = device.makeSamplerState(descriptor: samplerDescriptor)
        } catch {
            // 着色器编译失败时退回 1:1 blit（功能不受影响，只是没有缩放优化）
            self.scaledRenderPipeline = nil
            self.boundsSampler = nil
        }
    }

    private static let scaledShaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex VertexOut tfFramebufferVertex(uint vertexID [[vertex_id]]) {
        float2 positions[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
        float2 uvs[3] = { float2(0.0, 1.0), float2(2.0, 1.0), float2(0.0, -1.0) };

        VertexOut out;
        out.position = float4(positions[vertexID], 0.0, 1.0);
        out.uv = uvs[vertexID];
        return out;
    }

    fragment float4 tfFramebufferFragment(VertexOut in [[stage_in]],
                                          texture2d<float> framebuffer [[texture(0)]],
                                          constant float4 &uvRect [[buffer(0)]],
                                          sampler textureSampler [[sampler(0)]]) {
        float2 uv = in.uv * uvRect.zw + uvRect.xy;
        return framebuffer.sample(textureSampler, uv);
    }
    """

    func ensureIOSurfaceTexture(surface: IOSurface?,
                                size: CGSize) -> MTLTexture? {
        guard let surface,
              self.isSurfaceAligned(surface),
              let metalDevice else {
            return nil
        }

        if self.currentIOSurface !== surface ||
            self.currentIOSurfaceSize != size ||
            self.ioSurfaceTexture == nil {
            let width = Int(size.width)
            let height = Int(size.height)

            guard width > 0,
                  height > 0 else {
                return nil
            }

            let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: pixelFormat,
                                                                      width: width,
                                                                      height: height,
                                                                      mipmapped: false)
            
            descriptor.usage = [ .shaderRead ]
            descriptor.storageMode = .shared

            self.ioSurfaceTexture = metalDevice.makeTexture(descriptor: descriptor,
                                                            iosurface: surface,
                                                            plane: 0)
            
            self.currentIOSurface = surface
            self.currentIOSurfaceSize = size
        }

        return self.ioSurfaceTexture
    }

    func frameSizeDidChange(_ size: CGSize) {
        if isMetalActive {
            updateMetalLayerLayout()
        } else {
            updateFallbackLayerLayout()
        }
    }
    
    func updateMetalLayerLayout() {
        guard let metalLayer else {
            return
        }

        // TF-VNC-D1：layer frame 始终使用逻辑点坐标的 contentRect。
        // TF-VNC-PERF-04：drawable 与窗口像素尺寸一致，由采样着色器完成缩放，
        // 不再每帧把整块远端画面（5K = 59 MB）拷进同尺寸 drawable。
        let targetFrame = contentRect
        let scale = backingScale
        let pixelWidth = max(1, Int((targetFrame.width * scale).rounded()))
        let pixelHeight = max(1, Int((targetFrame.height * scale).rounded()))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        
        metalLayer.frame = targetFrame
        metalLayer.contentsScale = scale

        if scaledRenderPipeline != nil {
            // 拖动缩放期间保持旧 drawable：否则每帧重建 3 个 drawable 反而更卡。
            renderSuspendLock.lock()
            let resizing = isLiveResizing
            renderSuspendLock.unlock()

            if !resizing {
                let targetDrawableSize = CGSize(width: pixelWidth, height: pixelHeight)
                if metalLayer.drawableSize != targetDrawableSize {
                    metalLayer.drawableSize = targetDrawableSize
                }
            }
        } else {
            // 没有着色器时只能做 1:1 blit，drawable 必须等于远端画面尺寸。
            metalLayer.drawableSize = displayedSourceSize
        }
        
        CATransaction.commit()
    }

    func updateFallbackLayerLayout() {
        guard let layer else {
            return
        }

        // 非 Metal 回退：保持 fit 语义；sharp/actual 在无法 1:1 时退化为等比。
        layer.contentsScale = backingScale

        // 单屏查看（D4）：CGImage 仍是完整 Framebuffer，用 contentsRect 裁出该屏。
        if let sourceRegion, framebufferSize.width > 0, framebufferSize.height > 0 {
            layer.contentsRect = CGRect(
                x: max(0, sourceRegion.minX) / framebufferSize.width,
                y: max(0, sourceRegion.minY) / framebufferSize.height,
                width: min(sourceRegion.width, framebufferSize.width - max(0, sourceRegion.minX)) / framebufferSize.width,
                height: min(sourceRegion.height, framebufferSize.height - max(0, sourceRegion.minY)) / framebufferSize.height
            )
        } else {
            layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        }

        if contentScaleMode == .fit {
            layer.contentsGravity = .resizeAspect
        } else if bounds.width >= displayedSourceSize.width
                    && bounds.height >= displayedSourceSize.height {
            layer.contentsGravity = .center
        } else {
            layer.contentsGravity = .resizeAspect
        }
    }
}

extension VNCCAFramebufferView: DisplayLinkDelegate {
	func displayLinkDidUpdate(_ displayLink: DisplayLink) {
		requestRender()
	}
}

extension VNCCAFramebufferView: VNCConnectionDelegate {
    // Handle directly
    public func connection(
        _ connection: VNCConnection,
        didUpdateFramebuffer framebuffer: VNCFramebuffer,
        x: UInt16,
        y: UInt16,
        width: UInt16,
        height: UInt16
    ) {
        // NOTE: If we ever take the updatedRegion into consideration, we will likely need to flip the coordinates on macOS

        recordFramebufferUpdate()

        guard !settings.useDisplayLink,
              displayLink == nil else {
            return
        }

        requestRender()
    }

    // Handle directly
    public func connection(
        _ connection: VNCConnection,
        didUpdateCursor cursor: VNCCursor
    ) {
        DispatchQueue.main.async { [weak self] in
            self?.currentCursor = cursor.nsCursor
        }
    }
    
    // Passthrough
    public func connection(
        _ connection: VNCConnection,
        stateDidChange connectionState: VNCConnection.ConnectionState
    ) {
        guard let delegate else {
            return
        }
        
        delegate.connection(
            connection,
            stateDidChange: connectionState
        )
    }
    
    // Passthrough
    public func connection(
        _ connection: VNCConnection,
        credentialFor authenticationType: VNCAuthenticationType,
        completion: @escaping ((any VNCCredential)?) -> Void
    ) {
        guard let delegate else {
            completion(nil)
            
            return
        }
        
        delegate.connection(
            connection,
            credentialFor: authenticationType,
            completion: completion
        )
    }
    
    // Passthrough
    public func connection(
        _ connection: VNCConnection,
        didCreateFramebuffer framebuffer: VNCFramebuffer
    ) {
        guard let delegate else {
            return
        }

        delegate.connection(
            connection,
            didCreateFramebuffer: framebuffer
        )
    }
    
    // Passthrough
    public func connection(
        _ connection: VNCConnection,
        didResizeFramebuffer framebuffer: VNCFramebuffer
    ) {
        guard let delegate else {
            return
        }

        delegate.connection(
            connection,
            didResizeFramebuffer: framebuffer
        )
    }
}
#endif
