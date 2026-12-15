#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import Dispatch

#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

final class VNCClipboardMonitor {
	let clipboard: VNCClipboard
	let monitoringInterval: TimeInterval
	let tolerance: TimeInterval

	weak var delegate: VNCClipboardMonitorDelegate?

	private(set) var isMonitoring = false

#if !canImport(FoundationEssentials)
	private var timer: Timer?
#endif

	private var lastChangeCount = 0

	init(clipboard: VNCClipboard,
		 monitoringInterval: TimeInterval,
		 tolerance: TimeInterval) {
		self.clipboard = clipboard
		self.monitoringInterval = monitoringInterval
		self.tolerance = tolerance
	}

	deinit {
		delegate = nil

		stopMonitoring()
	}
}

extension VNCClipboardMonitor {
	func startMonitoring() {
		stopMonitoring()

		// 连接建立时不把本地剪贴板推给远端（TF-VNC-CLIP-01）：
		// 旧实现用 changeCount - 1 让首次轮询立刻把本机剪贴板发过去，
		// 会在连上的瞬间覆盖被控端已有的剪贴板内容。这里只记录当前状态，
		// 等待用户在本机真正复制/剪切后再同步。
		lastChangeCount = clipboard.changeCount

#if !canImport(FoundationEssentials)
		guard timer == nil else { // Already have a timer
			return
		}

		DispatchQueue.main.async { [weak self] in
			guard let self else { return }

            let timer = Timer.scheduledTimer(withTimeInterval: self.monitoringInterval,
                                             repeats: true,
                                             block: timerDidFire(_:))

			timer.tolerance = self.tolerance

            self.timer = timer
            self.isMonitoring = true
		}
#endif
	}

	func stopMonitoring() {
#if !canImport(FoundationEssentials)
		timer?.invalidate()
		timer = nil
#endif

		lastChangeCount = 0
		isMonitoring = false
	}

	/// 本地剪贴板已被「服务端 → 客户端」方向写入（或其它外部原因变更）后调用。
	///
	/// 目的：把 changeCount 同步到当前值，避免下一轮轮询把刚收到的文本又发回服务端。
	/// 否则服务端设置剪贴板后再次通知客户端，会形成「客户端 ↔ 服务端」回声循环，
	/// 表现为被控端剪贴板被反复覆盖，复制/粘贴失效（TF-VNC-CLIP-02）。
	func notePasteboardHandledExternally() {
		lastChangeCount = clipboard.changeCount
	}
}

#if !canImport(FoundationEssentials)
private extension VNCClipboardMonitor {
	func timerDidFire(_ timer: Timer) {
		guard let delegate,
			  timer == self.timer else {
			return
		}

		guard delegate.clipboardMonitorShouldMonitor(self) else { // Should not monitor
			return
		}

		let currentChangeCount = clipboard.changeCount

		guard currentChangeCount != lastChangeCount else { // No changes
			return
		}

		lastChangeCount = currentChangeCount

		guard let text = clipboard.text else { // No text
			return
		}

		delegate.clipboardMonitor(self,
								  didChangeText: text)
	}
}
#endif
