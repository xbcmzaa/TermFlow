#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension VNCConnection {
	func startMonitoringClipboard() {
		guard settings.isClipboardRedirectionEnabled else { return }

		clipboardMonitor.startMonitoring()
	}

	func stopMonitoringClipboard() {
		guard settings.isClipboardRedirectionEnabled else { return }

		clipboardMonitor.stopMonitoring()
	}
}

// MARK: - VNCClipboardMonitorDelegate
extension VNCConnection: VNCClipboardMonitorDelegate {
	func clipboardMonitorShouldMonitor(_ clipboardMonitor: VNCClipboardMonitor) -> Bool {
		let isConnected = connectionState.status == .connected

		return isConnected
	}

	func clipboardMonitor(_ clipboardMonitor: VNCClipboardMonitor,
						  didChangeText text: String) {
		logger.logDebug("Clipboard Monitor did change text")

		guard settings.isClipboardRedirectionEnabled else { return }

		// 与刚收到的服务端文本相同 → 这不是用户在本地的新复制，不回发（避免回声）。
		guard text != lastRemoteClipboardText else { return }

		enqueueClientCutTextMessage(text)
	}
}
