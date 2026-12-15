#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import Dispatch

// MARK: - Server to Client Messages
extension VNCConnection {
	func startReceiveLoop() {
        logger.logDebug("Starting receive loop")

        receiveTask = Task(priority: taskPriority) {
			while !state.disconnectRequested,
                  connection.isReady {
				do {
					try await receive()
				} catch {
					handleBreakingError(error)
				}
			}
		}
	}
}

private extension VNCConnection {
	func receive() async throws {
		guard !state.disconnectRequested else {
			// Just ignore, since disconnect has already been requested
			return
		}

        guard connection.isReady else {
			throw VNCError.connection(.notReady)
		}

		let serverToClientMessage = try await VNCProtocol.ServerToClientMessage.receive(connection: connection)

		try await didReceive(messageType: serverToClientMessage.messageType)
	}

	func didReceive(messageType: UInt8) async throws {
		switch messageType {
			case VNCProtocol.FramebufferUpdate.messageType:
				// TF-VNC-PERF-12：在开始读取/解码本帧之前，先把下一帧请求发出去。
				// 服务端此时已经发完当前帧，收到请求后会立即开始编码下一帧；
				// 于是「服务端编码 + 传输」与「本地解压解码」重叠，不再串行叠加。
				// 持续推送模式下由服务端主动发送，不需要也不能叠加请求。
				if !state.areContinuousUpdatesEnabled {
					try await sendFramebufferUpdateRequest()
				}

				try await handleFramebufferUpdateMessage()

			case VNCProtocol.SetColourMapEntries.messageType:
				try await handleSetColourMapEntriesMessage()

			case VNCProtocol.ServerCutText.messageType:
				try await handleServerCutTextMessage()

			case VNCProtocol.Bell.messageType:
				try await handleBellMessage()

			case VNCProtocol.EndOfContinuousUpdates.messageType:
				try await handleEndOfContinuousUpdatesMessage()

			default:
				throw VNCError.protocol(.unsupportedServerToClientMessage(messageType: messageType))
		}
	}

	func handleFramebufferUpdateMessage() async throws {
		guard let framebuffer = framebuffer else {
			throw VNCError.protocol(.framebufferUpdateReceivedWithoutFramebuffer)
		}

		logger.logDebug("Receiving Framebuffer Update")

		let decodeStart = CFAbsoluteTimeGetCurrent()

		// 这 100~130ms 里既有「等网络/等服务端编码」，也有「本地解压解码」。
		// 分开计量才能判断优化方向（TF-VNC-PERF-11）。
		let waitBefore = (connection as? BufferedNetworkConnection)?.totalReadWaitDuration ?? 0

		let framebufferUpdate = try await VNCProtocol.FramebufferUpdate.receive(connection: connection,
																				framebuffer: framebuffer,
																				encodings: encodings,
																				logger: logger,
																				diagnostics: diagnostics)

		let totalDuration = CFAbsoluteTimeGetCurrent() - decodeStart
		let waitAfter = (connection as? BufferedNetworkConnection)?.totalReadWaitDuration ?? 0
		let waitDuration = max(0, waitAfter - waitBefore)

		noteFramebufferDecodeDuration(totalDuration,
									  waitDuration: min(waitDuration, totalDuration))

		logger.logDebug("Received Framebuffer Update: \(framebufferUpdate)")

		/*
		// Write out the framebuffer for testing purposes
		try framebuffer.writeSurface()
		*/

		// 注意：下一帧请求已在 didReceive(messageType:) 中提前发出（TF-VNC-PERF-12），
		// 这里不再重复请求，避免堆积多个未完成的 FramebufferUpdateRequest。
	}

	func handleSetColourMapEntriesMessage() async throws {
		guard let framebuffer = framebuffer else {
			throw VNCError.protocol(.setColourMapEntriesReceivedWithoutFramebuffer)
		}

		logger.logDebug("Receiving Colour Map Entries")

		let colourMapEntries = try await VNCProtocol.SetColourMapEntries.receive(connection: connection,
																				 logger: logger)

		logger.logDebug("Received Colour Map Entries")

		framebuffer.updateColorMap(colourMapEntries)
	}

	func handleServerCutTextMessage() async throws {
		logger.logDebug("Receiving Clipboard Text from Server")

		let serverCutText = try await VNCProtocol.ServerCutText.receive(connection: connection,
																		logger: logger)

		let text = serverCutText.text

		logger.logDebug("Received Clipboard Text from Server")

		guard settings.isClipboardRedirectionEnabled else { return }

		lastRemoteClipboardText = text

		// NSPasteboard 的读写放在主线程，避免后台接收线程与监控器定时器竞争。
		DispatchQueue.main.async { [weak self] in
			guard let self else { return }

			// 内容相同就不要重写本地剪贴板：NSPasteboard 每次 clearContents 都会让
			// changeCount 自增，从而触发监控器把同一段文本再发回服务端（回声循环）。
			if self.clipboard.text != text {
				self.clipboard.text = text
			}

			// 无论是否重写，都把变化标记为「已处理」，
			// 否则监控器下一轮轮询会把它当作本地复制再发回服务端（TF-VNC-CLIP-02）。
			self.clipboardMonitor.notePasteboardHandledExternally()
		}
	}

	func handleBellMessage() async throws {
		logger.logDebug("Receiving Bell Message from Server")

		_ = try await VNCProtocol.Bell.receive(connection: connection,
											   logger: logger)

		logger.logDebug("Received Bell Message from Server")

		systemSound.play()
	}

	func handleEndOfContinuousUpdatesMessage() async throws {
		let first = !state.areContinuousUpdatesSupported

		// EndOfContinuousUpdates 是服务端对 -313 的唯一“能力声明/停止通知”。
		// 只有收到过它才允许发送 EnableContinuousUpdates，避免向不支持扩展的服务端
		// 发送未知消息类型。
		state.areContinuousUpdatesSupported = true
		state.areContinuousUpdatesEnabled = false

		if first {
			logger.logDebug("Continuous Updates supported (server sent EndOfContinuousUpdates)")
		} else {
			logger.logDebug("Server ended Continuous Updates")
		}

		let shouldEnable = state.continuousUpdates.noteServerSupportsContinuousUpdates()

		// TF-VNC-PERF-01：允许调用方关闭持续推送，回退为客户端逐帧拉取
		// （与服务端逐帧往返，避免持续推送造成的带宽突刺）。
		if shouldEnable,
		   framebuffer != nil,
		   settings.isContinuousUpdatesEnabled {
			state.continuousUpdates.noteEnableRequested()

			do {
				try await sendEnableContinuousUpdates()
			} catch {
				state.continuousUpdates.noteEnableFailed()
				throw error
			}

			logger.logDebug("Continuous Updates enabled (region = full framebuffer)")
		} else {
			if state.continuousUpdates.status == .fellBack {
				logger.logInfo("Continuous Updates fell back to classic FramebufferUpdateRequest")
			}

			// 传统模式：每帧后请求下一帧（既有行为）。
			try await sendFramebufferUpdateRequest()
		}
	}
}
