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

    private var isMetalEnabled = false
    private var isMetalActive = false
    private let pixelFormat = MTLPixelFormat.bgra8Unorm
    
    private var metalDevice: MTLDevice?
    private var commandQueue: MTLCommandQueue?
    private var metalLayer: CAMetalLayer?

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
        layer.drawsAsynchronously = true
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
        // swiftlint:disable:next control_statement
		guard (settings.inputMode == .forwardKeyboardShortcutsEvenIfInUseLocally || settings.inputMode == .forwardAllKeyboardShortcutsAndHotKeys),
			  let window,
			  (window.firstResponder == window || window.firstResponder == self) else {
			return false
		}

		let flags = event.modifierFlags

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
            return
        }
        isRenderQueued = true
        renderStateLock.unlock()

        self.renderQueue.async { [weak self] in
            guard let self else { return }

            while true {
                self.renderStateLock.lock()
                self.isRenderQueued = false
                self.renderStateLock.unlock()

                // 每轮都读取最新 framebuffer：期间可能发生了尺寸变化或换帧。
                self.renderIOSurface(framebuffer: self.framebuffer,
                                     framebufferSize: self.framebufferSize)

                self.renderStateLock.lock()
                let hasPendingRequest = self.isRenderQueued
                self.renderStateLock.unlock()

                if !hasPendingRequest {
                    break
                }
            }
        }
    }

    func renderIOSurface(framebuffer: VNCFramebuffer?,
                         framebufferSize: CGSize) {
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

        guard let drawable = metalLayer.nextDrawable() else {
            return
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer(),
              let blitEncoder = commandBuffer.makeBlitCommandEncoder() else {
            return
        }
        
        let zeroOrigin = MTLOrigin(x: 0,
                                   y: 0,
                                   z: 0)
        
        let sourceSize = MTLSize(width: visibleWidth,
                                 height: visibleHeight,
                                 depth: 1)

        // 单屏查看：只拷贝该屏幕矩形（含显示器间隙/负坐标时也不会错位）
        guard visibleOrigin.x + visibleWidth <= width,
              visibleOrigin.y + visibleHeight <= height else {
            return
        }

        blitEncoder.copy(from: ioSurfaceTexture,
                         sourceSlice: 0,
                         sourceLevel: 0,
                         sourceOrigin: visibleOrigin,
                         sourceSize: sourceSize,
                         to: drawable.texture,
                         destinationSlice: 0,
                         destinationLevel: 0,
                         destinationOrigin: zeroOrigin)

        blitEncoder.endEncoding()
        
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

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

        // TF-VNC-D1：layer frame 始终使用逻辑点坐标的 contentRect；
        // drawable 保持远端像素尺寸，由 CAMetalLayer 在设备像素空间做缩放。
        // contentsScale 与屏幕一致时，actual/sharp 在 1:1 情况下不发生重采样。
        let targetFrame = contentRect

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        
        metalLayer.frame = targetFrame
        metalLayer.contentsScale = backingScale
        metalLayer.drawableSize = displayedSourceSize
        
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
