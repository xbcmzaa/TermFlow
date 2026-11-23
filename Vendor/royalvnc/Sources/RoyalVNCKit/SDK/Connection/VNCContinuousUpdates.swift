#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import Dispatch

// MARK: - Continuous Updates lifetime

/// Continuous Updates (pseudo-encoding -313) lifecycle for one connection.
public enum VNCContinuousUpdatesStatus: String, Sendable, Equatable {
	/// The server has not advertised the extension (no `EndOfContinuousUpdates` yet).
	case unavailable
	/// The server advertised the extension; an `EnableContinuousUpdates` was allowed.
	case awaitingEnable
	/// Continuous updates are enabled; the server streams updates without per-frame requests.
	case enabled
	/// The server kept terminating continuous updates; fell back to classic requests.
	case fellBack
	/// The connection was torn down.
	case stopped

	public var isActive: Bool {
		self == .enabled
	}

	public var localizedDescription: String {
		switch self {
		case .unavailable: return "Continuous Updates 未声明（传统更新请求）"
		case .awaitingEnable: return "Continuous Updates 待启用"
		case .enabled: return "Continuous Updates 已启用"
		case .fellBack: return "Continuous Updates 已回退（传统更新请求）"
		case .stopped: return "Continuous Updates 已停止"
		}
	}
}

/// Thread-safe state machine for the Continuous Updates handshake.
///
/// Design notes:
/// - The RFB extension has no positive capability flag in `ServerInit`. A server that
///   implements it announces itself with `EndOfContinuousUpdates` while updates are
///   disabled. We only enable after that announcement, so servers that do not support
///   the extension never receive an unknown client message.
/// - Auto-enable is bounded (`maxAutoEnableAttempts`) and stops immediately if the
///   server ends continuous updates twice in a row within `immediateDisableWindow`.
///   This prevents an enable/disable ping-pong loop.
public final class VNCContinuousUpdatesState {
	public static let maxAutoEnableAttempts = 3
	public static let immediateDisableWindow: TimeInterval = 1.0

	private let lock = NSLock()

	private var _status: VNCContinuousUpdatesStatus = .unavailable
	private var _enableAttempts = 0
	private var lastEnableAt: Date?
	private var consecutiveImmediateDisables = 0
	private var statusChangeHandler: ((VNCContinuousUpdatesStatus) -> Void)?

	public init() { }

	public var status: VNCContinuousUpdatesStatus {
		lock.lock()
		defer { lock.unlock() }

		return _status
	}

	public var enableAttempts: Int {
		lock.lock()
		defer { lock.unlock() }

		return _enableAttempts
	}

	public var isActive: Bool {
		status == .enabled
	}

	/// Handler is invoked on the main queue after a status transition.
	public func setStatusChangeHandler(_ handler: ((VNCContinuousUpdatesStatus) -> Void)?) {
		lock.lock()
		statusChangeHandler = handler
		lock.unlock()
	}

	/// Server announced support via `EndOfContinuousUpdates` (or ended an active session).
	///
	/// - Returns: `true` when the caller should send `EnableContinuousUpdates` now.
	@discardableResult
	public func noteServerSupportsContinuousUpdates(now: Date = Date()) -> Bool {
		lock.lock()

		let shouldEnable: Bool
		switch _status {
		case .fellBack, .stopped:
			shouldEnable = false

		case .enabled:
			if let lastEnableAt,
			   now.timeIntervalSince(lastEnableAt) < Self.immediateDisableWindow {
				consecutiveImmediateDisables += 1
			} else {
				consecutiveImmediateDisables = 0
			}

			if consecutiveImmediateDisables >= 2 || _enableAttempts >= Self.maxAutoEnableAttempts {
				setStatusLocked(.fellBack)
				shouldEnable = false
			} else {
				setStatusLocked(.awaitingEnable)
				shouldEnable = true
			}

		case .unavailable, .awaitingEnable:
			if _enableAttempts >= Self.maxAutoEnableAttempts {
				setStatusLocked(.fellBack)
				shouldEnable = false
			} else {
				setStatusLocked(.awaitingEnable)
				shouldEnable = true
			}
		}

		lock.unlock()

		return shouldEnable
	}

	/// Records that `EnableContinuousUpdates(enable: true)` was sent.
	public func noteEnableRequested(now: Date = Date()) {
		lock.lock()
		_enableAttempts += 1
		lastEnableAt = now
		setStatusLocked(.enabled)
		lock.unlock()
	}

	/// The enable message could not be sent (connection already broken).
	public func noteEnableFailed() {
		lock.lock()
		setStatusLocked(.awaitingEnable)
		lock.unlock()
	}

	/// Connection torn down.
	public func noteStopped() {
		lock.lock()
		setStatusLocked(.stopped)
		lock.unlock()
	}

	// MARK: 私有

	/// Must be called with `lock` held; dispatches the handler asynchronously so the
	/// handler can safely read `status` without deadlocking.
	private func setStatusLocked(_ newStatus: VNCContinuousUpdatesStatus) {
		guard _status != newStatus else { return }

		_status = newStatus

		if let statusChangeHandler {
			DispatchQueue.main.async {
				statusChangeHandler(newStatus)
			}
		}
	}
}

// MARK: - Connection integration

public extension VNCConnection {
	/// Snapshot of the Continuous Updates lifecycle (safe to read from any thread).
	var continuousUpdatesStatus: VNCContinuousUpdatesStatus {
		state.continuousUpdates.status
	}

	/// `true` while the server streams updates without per-frame requests.
	var isContinuousUpdatesActive: Bool {
		state.continuousUpdates.isActive
	}

	/// Register a status observer; `nil` removes it. Handler runs on the main queue.
	func setContinuousUpdatesStatusChangeHandler(_ handler: ((VNCContinuousUpdatesStatus) -> Void)?) {
		state.continuousUpdates.setStatusChangeHandler(handler)
	}
}

extension VNCConnection {
	/// Re-send the enabled region after the framebuffer was recreated (desktop resize).
	/// Both TigerVNC and RealVNC keep continuous updates enabled across a resize but the
	/// clipped region must follow the new framebuffer size.
	func refreshContinuousUpdatesRegionIfNeeded() {
		guard state.areContinuousUpdatesEnabled,
			  let framebuffer else {
			return
		}

		let region = VNCRegion(location: .zero, size: framebuffer.size)

		enqueueClientToServerMessage(VNCProtocol.EnableContinuousUpdates(enable: true,
																		 xPosition: region.x,
																		 yPosition: region.y,
																		 width: region.width,
																		 height: region.height))
	}
}
