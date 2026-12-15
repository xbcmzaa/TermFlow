#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import Dispatch

#if canImport(Network)
import Network
#endif

#if canImport(ObjectiveC)
@objc(VNCConnection)
#endif
public final class VNCConnection: NSObjectOrAnyObject {
	// MARK: - Public Properties
#if canImport(ObjectiveC)
	@objc
#endif
	public let settings: Settings

    public let context: UnsafeMutableRawPointer?

#if canImport(ObjectiveC)
	@objc
#endif
	public weak var delegate: VNCConnectionDelegate?

#if canImport(ObjectiveC)
	@objc
#endif
	public var framebuffer: VNCFramebuffer?

#if canImport(ObjectiveC)
	@objc
#endif
	public internal(set) var connectionState = ConnectionState.disconnected

#if canImport(ObjectiveC)
	@objc
#endif
	public let logger: VNCLogger
    
    public let framebufferAllocator: VNCFramebufferAllocator?

	/// 单帧解码耗时（指数滑动平均，秒）。只统计 FramebufferUpdate 消息的读取 + 解码，
	/// 不含等待网络数据的时间（TF-VNC-ENGINE-02 · Phase 3）。
	public var averageFramebufferDecodeDuration: TimeInterval {
		decodeMetricLock.lock()
		defer { decodeMetricLock.unlock() }
		return _averageFramebufferDecodeDuration
	}

	private let decodeMetricLock = NSLock()
	private var _averageFramebufferDecodeDuration: TimeInterval = 0
	private var _peakFramebufferDecodeDuration: TimeInterval = 0
	private var _averageFramebufferDecodeCPUDuration: TimeInterval = 0
	private var _peakFramebufferDecodeCPUDuration: TimeInterval = 0
	private var _averageFramebufferWaitDuration: TimeInterval = 0
	private var _peakFramebufferWaitDuration: TimeInterval = 0

	/// 单帧「读取 + 解码」的最差耗时（秒）；含等待网络数据的时间。
	public var peakFramebufferDecodeDuration: TimeInterval {
		decodeMetricLock.lock()
		defer { decodeMetricLock.unlock() }
		return _peakFramebufferDecodeDuration
	}

	/// 单帧纯本地解码（解压 + 写入 Framebuffer）平均耗时（秒）。
	public var averageFramebufferDecodeCPUDuration: TimeInterval {
		decodeMetricLock.lock()
		defer { decodeMetricLock.unlock() }
		return _averageFramebufferDecodeCPUDuration
	}

	public var peakFramebufferDecodeCPUDuration: TimeInterval {
		decodeMetricLock.lock()
		defer { decodeMetricLock.unlock() }
		return _peakFramebufferDecodeCPUDuration
	}

	/// 单帧等待网络/服务端编码平均耗时（秒）。
	public var averageFramebufferWaitDuration: TimeInterval {
		decodeMetricLock.lock()
		defer { decodeMetricLock.unlock() }
		return _averageFramebufferWaitDuration
	}

	public var peakFramebufferWaitDuration: TimeInterval {
		decodeMetricLock.lock()
		defer { decodeMetricLock.unlock() }
		return _peakFramebufferWaitDuration
	}

	/// 累计接收字节数（带宽遥测）。
	public var receivedByteCount: UInt64 {
		(connection as? BufferedNetworkConnection)?.totalBytesRead ?? 0
	}

	/// 接收/解码链路遥测（TF-VNC-PERF-13 · Phase 1）。
	///
	/// 关键路径只做时间戳取值与定长环形缓冲写入；读取快照时才排序求分位。
	public let diagnostics = VNCPipelineDiagnostics()

	/// 接收/解码链路的实时快照（供性能面板与 5 秒日志使用）。
	public var pipelineDiagnosticsSnapshot: VNCPipelineDiagnosticsSnapshot {
		diagnostics.snapshot()
	}

	func noteFramebufferDecodeDuration(_ duration: TimeInterval,
									   waitDuration: TimeInterval) {
		let cpuDuration = max(0, duration - waitDuration)

		decodeMetricLock.lock()
		_averageFramebufferDecodeDuration = _averageFramebufferDecodeDuration == 0
			? duration
			: _averageFramebufferDecodeDuration * 0.8 + duration * 0.2
		_peakFramebufferDecodeDuration = max(_peakFramebufferDecodeDuration, duration)

		_averageFramebufferDecodeCPUDuration = _averageFramebufferDecodeCPUDuration == 0
			? cpuDuration
			: _averageFramebufferDecodeCPUDuration * 0.8 + cpuDuration * 0.2
		_peakFramebufferDecodeCPUDuration = max(_peakFramebufferDecodeCPUDuration, cpuDuration)

		_averageFramebufferWaitDuration = _averageFramebufferWaitDuration == 0
			? waitDuration
			: _averageFramebufferWaitDuration * 0.8 + waitDuration * 0.2
		_peakFramebufferWaitDuration = max(_peakFramebufferWaitDuration, waitDuration)
		decodeMetricLock.unlock()
	}

	/// 每 5 秒滚动一次：峰值只代表最近窗口。
	public func resetPeakFramebufferDecodeDuration() {
		decodeMetricLock.lock()
		_peakFramebufferDecodeDuration = 0
		_peakFramebufferDecodeCPUDuration = 0
		_peakFramebufferWaitDuration = 0
		decodeMetricLock.unlock()
	}

	// MARK: - Private Properties
	private let queue = DispatchQueue(label: "com.royalapps.royalvnc.connectionqueue",
									  attributes: .concurrent)

	private let sharedZStream: ZlibStream
    private let sharedZRLEZStream: ZlibStream

	// MARK: - Internal Properties
    let taskPriority = TaskPriority.high

	var receiveTask: Task<(), Error>?
	var sendTask: Task<(), Error>?

	let maxSupportedProtocolVersion = VNCProtocol.ProtocolVersion(majorVersion: 3,
																  minorVersion: 8)

	let state = State()
	let systemSound = VNCSystemSound()

	let clipboard: VNCClipboard
	let clipboardMonitor: VNCClipboardMonitor

	/// 最近一次从服务端收到的剪贴板文本；用于避免把它原样回发（回声）。
	var lastRemoteClipboardText: String?

	var clientToServerMessageQueue = Queue<VNCSendableMessage>()
	/// UI 线程（键鼠/尺寸请求）与发送循环并发访问队列时的互斥保护
	let clientToServerMessageQueueLock = NSLock()

    var mouseButtonState: VNCProtocol.MousePointerButton = [ ]

    lazy var connection: some NetworkConnection = {
        let connectionSettings = NetworkConnectionSettings(connectionTimeout: 15,
                                                           host: settings.hostname,
                                                           port: settings.port)

        // NOTE: To test SocketNetworkConnection on Darwin (macOS, iOS, etc.), comment out the the #if
#if canImport(Network)
        // 读缓冲包装：把「每个协议字段一次 NWConnection.receive 回调」收敛为按块读取，
        // 明显降低大分辨率画面（5K）下接收循环的调度开销（TF-VNC-PERF-02）。
        let connection = BufferedNetworkConnection(settings: connectionSettings)
        connection.diagnostics = diagnostics
#else
		let connection = SocketNetworkConnection(settings: connectionSettings)
#endif

        connection.setStatusUpdateHandler(connectionStatusDidChange)

		return connection
	}()

	lazy var encodings: Encodings = {
		let rawEncoding = VNCProtocol.RawEncoding()
		let hextileEncoding = VNCProtocol.HextileEncoding(rawEncoding: rawEncoding)

		let compressionLevelEncodingType = VNCPseudoEncodingType.compressionLevel6.rawValue
		let compressionLevelEncoding = VNCProtocol.CompressionLevelEncoding(encodingType: compressionLevelEncodingType)

		let jpegQualityLevelEncodingType = VNCPseudoEncodingType.jpegQualityLevel6.rawValue
		let jpegQualityLevelEncoding = VNCProtocol.JPEGQualityLevelEncoding(encodingType: jpegQualityLevelEncodingType)

		let encs: Encodings = [
			// Frame Encodings
			VNCFrameEncodingType.copyRect.rawValue: VNCProtocol.CopyRectEncoding(),
            VNCFrameEncodingType.tight.rawValue: VNCProtocol.TightEncoding(),
            VNCFrameEncodingType.zlib.rawValue: VNCProtocol.ZlibEncoding(zStream: sharedZStream),
			VNCFrameEncodingType.zrle.rawValue: VNCProtocol.ZRLEEncoding(zStream: sharedZRLEZStream),
			VNCFrameEncodingType.hextile.rawValue: hextileEncoding,
			VNCFrameEncodingType.coRRE.rawValue: VNCProtocol.RREEncoding(),
			VNCFrameEncodingType.rre.rawValue: VNCProtocol.RREEncoding(),
			VNCFrameEncodingType.raw.rawValue: rawEncoding,

			// Pseudo Encodings
			VNCPseudoEncodingType.lastRect.rawValue: VNCProtocol.LastRectEncoding(),
			VNCPseudoEncodingType.continuousUpdates.rawValue: VNCProtocol.ContinuousUpdatesEncoding(),
			VNCPseudoEncodingType.extendedDesktopSize.rawValue: VNCProtocol.ExtendedDesktopSizeEncoding(),
			VNCPseudoEncodingType.desktopSize.rawValue: VNCProtocol.DesktopSizeEncoding(),
			VNCPseudoEncodingType.desktopName.rawValue: VNCProtocol.DesktopNameEncoding(),
			VNCPseudoEncodingType.cursor.rawValue: VNCProtocol.CursorEncoding(),
			compressionLevelEncodingType: compressionLevelEncoding,
			jpegQualityLevelEncodingType: jpegQualityLevelEncoding
		]

		// Sanity Check
		do {
			let encodingTypes = encs.values.map({ $0.encodingType })

			try encodingTypes.validate()
		} catch {
            // If the sanity check fails here, it's a programming error
			fatalError(error.debugDescription)
		}

		return encs
	}()

	func orderedEncodingTypes() throws -> [VNCEncodingType] {
		// Frame Encodings (Required)
		var encs: [VNCEncodingType] = [
			VNCFrameEncodingType.copyRect.rawValue
		]

		// Frame Encodings (Customizable)
		var customizedFrameEncodings = settings.frameEncodings.map({ $0.rawValue })

		// TODO: Remove once we support ZRLE for non-24-bit pixel formats
		if let pixelFormat = state.pixelFormat,
		   customizedFrameEncodings.contains(VNCFrameEncodingType.zrle.rawValue),
		   !VNCProtocol.ZRLEEncoding.supportsPixelFormat(pixelFormat) {
			customizedFrameEncodings.removeAll(where: { $0 == VNCFrameEncodingType.zrle.rawValue })
		}

		if let pixelFormat = state.pixelFormat,
		   customizedFrameEncodings.contains(VNCFrameEncodingType.tight.rawValue),
		   !VNCProtocol.TightEncoding.supportsPixelFormat(pixelFormat) {
			customizedFrameEncodings.removeAll(where: { $0 == VNCFrameEncodingType.tight.rawValue })
		}

		let usesTightEncoding = customizedFrameEncodings.contains(VNCFrameEncodingType.tight.rawValue)

		encs.append(contentsOf: customizedFrameEncodings)

		// Frame Encodings (Required)
		encs.append(VNCFrameEncodingType.raw.rawValue)

		// Tight 画质/压缩等级（TF-VNC-PERF-01）：由调用方按画质档位给出，
		// 未配置时保持库既有默认（质量 6 / 压缩 6）。
		// 伪编码取值：JPEG 质量 0...9 → -32...-23；压缩等级 1...9 → -256...-248。
		let jpegQuality = min(max(settings.jpegQuality ?? 6, 0), 9)
		let compressionLevel = min(max(settings.compressionLevel ?? 6, 1), 9)

		// Pseudo Encodings
		encs.append(contentsOf: [
			VNCPseudoEncodingType.lastRect.rawValue,
			VNCPseudoEncodingType.continuousUpdates.rawValue,
			VNCPseudoEncodingType.extendedDesktopSize.rawValue,
			VNCPseudoEncodingType.desktopSize.rawValue,
			VNCPseudoEncodingType.desktopName.rawValue,
			VNCPseudoEncodingType.cursor.rawValue,
			// TODO: Implement
//			VNCPseudoEncodingType.extendedClipboard.rawValue,

			// Tight 压缩等级：1 → -256，9 → -248
			VNCEncodingType(Int32(-256 + (compressionLevel - 1)))
		])

		if usesTightEncoding {
			// Tight JPEG 质量：0 → -32，9 → -23
			encs.append(VNCEncodingType(Int32(-32 + jpegQuality)))
		}

		let uniqueEncs = encs.uniqued()

		// Sanity Check
        // If the sanity check fails here, it could be a programming error, but it could also be an error by the SDK user if he/she specified encodings with invalid values in settings. So we bubble the error up but don't crash.
		try uniqueEncs.validate()

		return uniqueEncs
	}

	// MARK: - Public Initializers
    public init(settings: Settings,
                logger: VNCLogger,
                framebufferAllocator: VNCFramebufferAllocator?,
                context: UnsafeMutableRawPointer?) {
        self.settings = settings

        logger.isDebugLoggingEnabled = settings.isDebugLoggingEnabled

        self.logger = logger
        self.context = context
        
        self.sharedZStream = .init()
        self.sharedZRLEZStream = .init()

        let clipboard = VNCClipboard()

        let clipboardMonitor = VNCClipboardMonitor(clipboard: clipboard,
                                                   monitoringInterval: 0.5,
                                                   tolerance: 0.15)

        self.clipboard = clipboard
        self.clipboardMonitor = clipboardMonitor
        self.framebufferAllocator = framebufferAllocator

        super.init()

        self.clipboardMonitor.delegate = self
    }

#if canImport(ObjectiveC)
	@objc
#endif
    public convenience init(settings: Settings,
                            logger: VNCLogger) {
        self.init(settings: settings,
                  logger: logger,
                  framebufferAllocator: nil,
                  context: nil)
	}

#if canImport(ObjectiveC)
	@objc
#endif
	public convenience init(settings: Settings) {
        self.init(settings: settings,
                  context: nil)
	}
    
    public convenience init(settings: Settings,
                            framebufferAllocator: VNCFramebufferAllocator?) {
        self.init(settings: settings,
                  framebufferAllocator: framebufferAllocator,
                  context: nil)
    }

    public convenience init(settings: Settings,
                            framebufferAllocator: VNCFramebufferAllocator?,
                            context: UnsafeMutableRawPointer?) {
#if canImport(OSLog)
        let logger = VNCOSLogLogger()
#else
        let logger = VNCPrintLogger()
#endif

        self.init(settings: settings,
                  logger: logger,
                  framebufferAllocator: framebufferAllocator,
                  context: context)
    }
    
    public convenience init(settings: Settings,
                            context: UnsafeMutableRawPointer?) {
        self.init(settings: settings,
                  framebufferAllocator: nil,
                  context: context)
    }

	deinit {
		let _self = self

		_self.clipboardMonitor.delegate = nil

		stopMonitoringClipboard()
	}
}

// MARK: - Internal Connection State API
extension VNCConnection {
	func beginConnecting() {
		updateConnectionState(.connecting)

		connection.start(queue: queue)
	}

	func beginDisconnecting(error: Error? = nil) {
		guard !state.disconnectRequested else { return }

		state.disconnectRequested = true
		state.areContinuousUpdatesEnabled = false
		state.continuousUpdates.noteStopped()
		updateConnectionState(.disconnecting)

		connection.setStatusUpdateHandler(nil)
		connection.cancel()

		if let error = error {
			updateConnectionState(.disconnected(error: error))
		} else {
			updateConnectionState(.disconnected)
		}
	}

	func handleBreakingError(_ error: Error) {
		beginDisconnecting(error: error)
	}

	func updateConnectionState(_ newConnectionState: ConnectionState) {
		self.connectionState = newConnectionState

		switch newConnectionState.status {
			case .connecting:
				break

			case .connected:
				startMonitoringClipboard()

			case .disconnecting:
				stopMonitoringClipboard()

			case .disconnected:
				stopMonitoringClipboard()
		}

		notifyDelegateAboutConnectionStateChange(newConnectionState)
	}
}

// MARK: - Connection State Change Handling
private extension VNCConnection {
	func connectionStatusDidChange(_ newState: NetworkConnectionStatus) {
		switch newState {
			case .setup:
				logger.logDebug("Connection State - Setup")

			case .preparing:
				logger.logDebug("Connection State - Preparing")

			case .ready:
				logger.logDebug("Connection State - Ready")

				connectionDidBecomeReady()

			case .waiting(let error):
				logger.logDebug("Connection State - Waiting with error: \(error)")

				connectionDidFail(error: .connection(.failed(error)))

			case .failed(let error):
				logger.logDebug("Connection State - Failed with error: \(error)")

				connectionDidFail(error: .connection(.failed(error)))

			case .cancelled:
				logger.logDebug("Connection State - Cancelled")

				connectionDidFail(error: .connection(.cancelled))

            case .unknown(let underlyingState):
				logger.logDebug("Connection State - Unknown (\(underlyingState))")
		}
	}

	func connectionDidBecomeReady() {
		Task {
			do {
				try await handshake()
				try await sendFramebufferUpdateRequest()
			} catch {
				handleBreakingError(error)

                return
			}

			updateConnectionState(.connected)

			startReceiveLoop()
			startSendLoop()
		}
	}

	func connectionDidFail(error: VNCError) {
		handleBreakingError(error)
	}
}
