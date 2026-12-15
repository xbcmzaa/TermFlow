#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension VNCProtocol {
	struct FramebufferUpdate: VNCReceivableMessage {
		static let messageType: UInt8 = 0

		/// 帧序号（TF-VNC-PERF-13 关联键）：同一条连接内单调递增。
		let updateID: UInt64
		let messageType: UInt8
		let rectangles: [VNCProtocol.Rectangle]
	}
}

extension VNCProtocol.FramebufferUpdate {
	static func receive(connection: NetworkConnectionReading,
						framebuffer: VNCFramebuffer,
						encodings: Encodings,
						logger: VNCLogger,
						diagnostics: VNCPipelineDiagnostics? = nil) async throws -> Self {
		let updateID = diagnostics?.makeUpdateID() ?? 0
		let frameStart = VNCClock.nowNanos()

		let headerStart = frameStart
		try await connection.readPadding()
		let numberOfRectangles = try await connection.readUInt16()
		diagnostics?.noteParse(millis: VNCClock.millis(since: headerStart))

		logger.logDebug("Got \(numberOfRectangles) rectangles to read from framebuffer update")

#if DEBUG
		if numberOfRectangles == 65535 {
			logger.logDebug("Likely encountered a framebuffer update with LastRect")
		}
#endif

		var rectangles = [VNCProtocol.Rectangle]()
        
        framebuffer.beginBatchUpdates()
        
        defer {
            framebuffer.endBatchUpdates()
        }

		for idx in 0..<numberOfRectangles {
			logger.logDebug("Reading rectangle header \(idx + 1)/\(numberOfRectangles)")

			let rectangleHeaderStart = VNCClock.nowNanos()
			let rectangle = try await VNCProtocol.Rectangle.receive(connection: connection)
			diagnostics?.noteRectangleHeader(millis: VNCClock.millis(since: rectangleHeaderStart))

			logger.logDebug("Got rectangle header \(idx + 1)/\(numberOfRectangles): \(rectangle)")

			let encodingType = rectangle.encodingType

			guard let encoding = encodings[.init(encodingType)] else {
				throw VNCError.protocol(.unsupportedEncoding(encodingType: .init(encodingType)))
			}

			if let frameEncoding = encoding as? VNCFrameEncoding {
				logger.logDebug("Decoding frame rectangle \(idx + 1)/\(numberOfRectangles)")

				framebuffer.noteFrameEncoding(encodingType)

				let decodeStart = VNCClock.nowNanos()
				try await frameEncoding.decodeRectangle(rectangle,
														framebuffer: framebuffer,
														connection: connection,
														logger: logger)
				diagnostics?.noteRectangleDecoded(millis: VNCClock.millis(since: decodeStart))

				logger.logDebug("Finished decoding frame rectangle \(idx + 1)/\(numberOfRectangles)")

				rectangles.append(rectangle)
			} else if let pseudoEncoding = encoding as? VNCPseudoEncoding {
				if pseudoEncoding as? VNCProtocol.LastRectEncoding != nil {
					break
				} else if let receivablePseudoEncoding = pseudoEncoding as? VNCReceivablePseudoEncoding {
					logger.logDebug("Decoding pseudo rectangle \(idx + 1)/\(numberOfRectangles)")

					try await receivablePseudoEncoding.receive(rectangle,
															   framebuffer: framebuffer,
															   connection: connection,
															   logger: logger)

					logger.logDebug("Finished decoding pseudo rectangle \(idx + 1)/\(numberOfRectangles)")
				} else {
					throw VNCError.protocol(.notImplemented(feature: "Pseudo Encoding: \(pseudoEncoding.encodingType)"))
				}
			}
		}

		// 统计范围：整帧解析 + 解码（不含 endBatchUpdates 触发的 delegate 通知，
		// 那部分由 VNCConnection 的整帧耗时覆盖）。
		diagnostics?.noteFrameDecoded(millis: VNCClock.millis(since: frameStart),
									  rectangleCount: rectangles.count)

		return .init(updateID: updateID,
					 messageType: Self.messageType,
					 rectangles: rectangles)
	}
}
