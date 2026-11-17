#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - 服务端能力（根据真实协议行为推断，绝不按服务端名称猜测）

/// 服务端动态分辨率相关能力。
///
/// RFB 没有“能力回执”消息，能力只能通过服务端**实际发送**的伪编码推断：
/// - 收到 DesktopSize(-223) → 支持传统桌面尺寸通知（服务端可改尺寸，客户端不能请求）。
/// - 收到 ExtendedDesktopSize(-308) → 支持扩展桌面尺寸与 SetDesktopSize。
/// 未收到任何证据时一律视为不支持（保守策略）。
public struct VNCCapabilities: Equatable {
	/// 服务端主动发送过 DesktopSize(-223)
	public var supportsDesktopSize: Bool

	/// 服务端主动发送过 ExtendedDesktopSize(-308)
	public var supportsExtendedDesktopSize: Bool

	/// 服务端返回过多屏布局（ExtendedDesktopSize 携带屏幕列表）
	public var supportsScreenLayout: Bool

	public init(supportsDesktopSize: Bool = false,
				supportsExtendedDesktopSize: Bool = false,
				supportsScreenLayout: Bool = false) {
		self.supportsDesktopSize = supportsDesktopSize
		self.supportsExtendedDesktopSize = supportsExtendedDesktopSize
		self.supportsScreenLayout = supportsScreenLayout
	}

	/// 是否可以向服务端发送 SetDesktopSize（协议规定依赖 ExtendedDesktopSize）
	public var canRequestDesktopSize: Bool {
		supportsExtendedDesktopSize
	}
}

// MARK: - 尺寸变化原因 / 请求结果

/// ExtendedDesktopSize 矩形 x-position 字段：尺寸变化原因。
public enum VNCDesktopSizeChangeReason: Equatable {
	/// 服务端通过非 RFB 手段改变尺寸（也用于客户端请求非增量更新时学习当前布局）
	case serverChanged
	/// 本客户端请求了尺寸变更（是否成功看 result）
	case clientRequested
	/// 其他客户端请求的变更被服务端接受
	case otherClientRequested
	case unknown(UInt16)

	public init(rawValue: UInt16) {
		switch rawValue {
			case 0: self = .serverChanged
			case 1: self = .clientRequested
			case 2: self = .otherClientRequested
			default: self = .unknown(rawValue)
		}
	}
}

/// ExtendedDesktopSize 矩形 y-position 字段：客户端请求结果。
public enum VNCDesktopSizeRequestResult: Equatable {
	case noError
	case administrativelyProhibited
	case outOfResources
	case invalidScreenLayout
	/// 服务端已转发请求，可能异步完成
	case forwarded
	case unknown(UInt16)

	public init(rawValue: UInt16) {
		switch rawValue {
			case 0: self = .noError
			case 1: self = .administrativelyProhibited
			case 2: self = .outOfResources
			case 3: self = .invalidScreenLayout
			case 4: self = .forwarded
			default: self = .unknown(rawValue)
		}
	}

	public var isFailure: Bool {
		switch self {
			case .noError, .forwarded: return false
			default: return true
		}
	}
}

/// 一次桌面尺寸变化（服务端通知或客户端请求结果）。
///
/// 不可变快照：可从接收线程安全地投递给 UI actor。
public struct VNCDesktopSizeUpdate: @unchecked Sendable {
	public let size: VNCSize
	public let screens: [VNCScreen]
	public let reason: VNCDesktopSizeChangeReason
	public let result: VNCDesktopSizeRequestResult
	/// 是否来自传统 DesktopSize(-223)（该机制无法携带原因/结果与屏幕布局）
	public let isLegacyDesktopSize: Bool

	public init(size: VNCSize,
				screens: [VNCScreen],
				reason: VNCDesktopSizeChangeReason,
				result: VNCDesktopSizeRequestResult,
				isLegacyDesktopSize: Bool) {
		self.size = size
		self.screens = screens
		self.reason = reason
		self.result = result
		self.isLegacyDesktopSize = isLegacyDesktopSize
	}
}

// MARK: - 线程安全的能力/事件存储

/// 接收循环（网络线程）写入，UI 线程读取，统一加锁。
final class VNCDesktopSizeState {
	private let lock = NSLock()

	private var _capabilities = VNCCapabilities()
	private var _lastUpdate: VNCDesktopSizeUpdate?
	private var _eventHandler: ((VNCDesktopSizeUpdate) -> Void)?

	var capabilities: VNCCapabilities {
		lock.lock(); defer { lock.unlock() }
		return _capabilities
	}

	var lastUpdate: VNCDesktopSizeUpdate? {
		lock.lock(); defer { lock.unlock() }
		return _lastUpdate
	}

	func setEventHandler(_ handler: ((VNCDesktopSizeUpdate) -> Void)?) {
		lock.lock(); defer { lock.unlock() }
		_eventHandler = handler
	}

	func noteLegacyDesktopSize(size: VNCSize, screens: [VNCScreen]) {
		note(update: .init(size: size,
						   screens: screens,
						   reason: .serverChanged,
						   result: .noError,
						   isLegacyDesktopSize: true),
			 capabilities: { $0.supportsDesktopSize = true })
	}

	func noteExtendedDesktopSize(size: VNCSize,
								 screens: [VNCScreen],
								 reason: VNCDesktopSizeChangeReason,
								 result: VNCDesktopSizeRequestResult) {
		note(update: .init(size: size,
						   screens: screens,
						   reason: reason,
						   result: result,
						   isLegacyDesktopSize: false),
			 capabilities: { capabilities in
				 capabilities.supportsDesktopSize = true
				 capabilities.supportsExtendedDesktopSize = true
				 if !screens.isEmpty {
					 capabilities.supportsScreenLayout = true
				 }
			 })
	}

	private func note(update: VNCDesktopSizeUpdate,
					  capabilities mutate: (inout VNCCapabilities) -> Void) {
		lock.lock()
		mutate(&_capabilities)
		_lastUpdate = update
		let handler = _eventHandler
		lock.unlock()

		guard let handler else { return }

		// 回调固定投递到主线程：调用方（UI）可能在主 actor 上定义闭包，
		// 直接在接收循环线程同步调用会触发 Swift 并发执行器断言
		// （Incorrect actor executor assumption → SIGTRAP）。
		if Thread.isMainThread {
			handler(update)
		} else {
			DispatchQueue.main.async {
				handler(update)
			}
		}
	}
}
