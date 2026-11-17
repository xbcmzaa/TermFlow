#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - SetDesktopSize (RFB 规范：客户端 → 服务端，message-type 251)
//
// 仅在服务端通过 ExtendedDesktopSize（-308）证明自身能力后才会发送。
// 服务端不保证接受请求：最终尺寸以随后收到的 ExtendedDesktopSize 矩形为准。
//
// 线上格式：
//   u8  message-type (251)
//   u8  padding
//   u16 width
//   u16 height
//   u8  number-of-screens
//   u8  padding
//   每个屏幕 16 字节：u32 id / u16 x / u16 y / u16 width / u16 height / u32 flags
extension VNCProtocol {
	struct SetDesktopSize: VNCSendableMessage {
		let messageType: UInt8 = 251

		let width: UInt16
		let height: UInt16
		let screens: [Screen]
	}
}

extension VNCProtocol.SetDesktopSize {
	var data: Data {
		let codecScreens = screens.map({
			VNCDesktopSizeCodec.Screen(id: $0.id,
									   x: $0.xPosition,
									   y: $0.yPosition,
									   width: $0.width,
									   height: $0.height,
									   flags: $0.flags)
		})

		let encoded = VNCDesktopSizeCodec.encodeSetDesktopSize(width: width,
															   height: height,
															   screens: codecScreens)

		let expectedLength = 8 + screens.count * 16
		guard encoded.count == expectedLength else {
			fatalError("VNCProtocol.SetDesktopSize data.count (\(encoded.count)) != \(expectedLength)")
		}

		return encoded
	}

	func send(connection: NetworkConnectionWriting) async throws {
		try await connection.write(data: data)
	}
}
