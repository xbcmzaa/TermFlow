#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

#if canImport(CoreGraphics)
import CoreGraphics
#endif

// MARK: - Queue Management
extension VNCConnection {
	func enqueueKeyEvent(key: VNCKeyCode,
						 isDown: Bool) {
		guard settings.inputMode != .none else { return }

		let isARD = state.isAppleRemoteDesktop
		let keyCode = key.rawValue(forAppleRemoteDesktop: isARD)

		let keyEvent = VNCProtocol.KeyEvent(isDown: isDown,
											key: keyCode)

		logger.logDebug("Enqueuing Key \(keyEvent.description)")

		enqueueClientToServerMessage(keyEvent)
	}

    func enqueueMouseEvent(nonNormalizedX: UInt16,
                           nonNormalizedY: UInt16) {
        guard settings.inputMode != .none else { return }

        let normalizedPosition = normalizedMousePosition(x: nonNormalizedX,
                                                         y: nonNormalizedY)

        enqueueMouseEvent(buttons: mouseButtonState,
                          position: normalizedPosition)
    }

    func enqueueMouseEvent(buttons: VNCProtocol.MousePointerButton,
                           nonNormalizedX: UInt16,
                           nonNormalizedY: UInt16) {
        guard settings.inputMode != .none else { return }

        let normalizedPosition = normalizedMousePosition(x: nonNormalizedX,
                                                         y: nonNormalizedY)

        enqueueMouseEvent(buttons: buttons,
                          position: normalizedPosition)
    }

	func enqueueMouseEvent(buttons: VNCProtocol.MousePointerButton,
						   position: VNCProtocol.MousePosition) {
		guard settings.inputMode != .none else { return }

		let pointerEvent = VNCProtocol.PointerEvent(buttons: buttons,
													position: position)

		enqueueClientToServerMessage(pointerEvent)
	}

	func enqueueClientCutTextMessage(_ text: String) {
		let clientCutTextMessage = VNCProtocol.ClientCutText(text: text)

		enqueueClientToServerMessage(clientCutTextMessage)
	}

	func enqueueClientToServerMessage(_ message: VNCSendableMessage) {
		clientToServerMessageQueueLock.lock()
		clientToServerMessageQueue.enqueue(message)
		clientToServerMessageQueueLock.unlock()
	}

	/// 出队一条消息，并合并「连续、同按键状态」的鼠标移动（TF-VNC-PERF-13）。
	///
	/// 高刷新鼠标每秒可产生数百条 PointerEvent，逐条发送会让每条约 6 字节的报文
	/// 各占一次 `write` 与一次 2 ms 轮询节拍。这里只保留最后一条位置。
	///
	/// 安全性：只有 `buttonMask` 完全相同才合并。按下、释放、滚轮都会改变 mask，
	/// 遇到即停止合并，因此点击/拖拽/滚轮的顺序与语义不受影响；键盘与剪贴板
	/// 消息不是 PointerEvent，同样会终止合并。
	func dequeueCoalescingPointerMoves() -> VNCSendableMessage? {
		clientToServerMessageQueueLock.lock()
		defer { clientToServerMessageQueueLock.unlock() }

		guard let first = clientToServerMessageQueue.dequeue() else {
			return nil
		}

		guard var latest = first as? VNCProtocol.PointerEvent else {
			return first
		}

		while let next = clientToServerMessageQueue.peek() as? VNCProtocol.PointerEvent,
			  next.buttonMask == latest.buttonMask {
			_ = clientToServerMessageQueue.dequeue()
			latest = next
		}

		return latest
	}

	func clearClientToServerMessageQueue() {
		clientToServerMessageQueueLock.lock()
		clientToServerMessageQueue.clear()
		clientToServerMessageQueueLock.unlock()
	}

    func normalizedMousePosition(x: UInt16,
                                 y: UInt16) -> VNCProtocol.MousePosition {
        var normalizedX = x
        var normalizedY = y

        let framebufferWidth = framebuffer?.size.width ?? 0
        let framebufferHeight = framebuffer?.size.height ?? 0

        if normalizedY > framebufferHeight {
            normalizedY = framebufferHeight
        }

        if normalizedX > framebufferWidth {
            normalizedX = framebufferWidth
        }

        let normalizedPosition = VNCProtocol.MousePosition(x: normalizedX,
                                                           y: normalizedY)

        return normalizedPosition
    }
}
