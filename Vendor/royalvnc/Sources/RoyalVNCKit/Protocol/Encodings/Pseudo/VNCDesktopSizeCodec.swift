#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - 桌面尺寸协议编解码（SetDesktopSize / ExtendedDesktopSize 共用）
//
// 独立成纯函数，便于单元测试覆盖线上字节布局；生产路径与测试使用同一实现。

public enum VNCDesktopSizeCodec {
	/// 屏幕布局条目（线上 16 字节）
	public struct Screen: Equatable {
		public let id: UInt32
		public let x: UInt16
		public let y: UInt16
		public let width: UInt16
		public let height: UInt16
		public let flags: UInt32

		public init(id: UInt32,
					x: UInt16,
					y: UInt16,
					width: UInt16,
					height: UInt16,
					flags: UInt32) {
			self.id = id
			self.x = x
			self.y = y
			self.width = width
			self.height = height
			self.flags = flags
		}
	}

	public static let setDesktopSizeMessageType: UInt8 = 251

	/// 编码 SetDesktopSize（客户端 → 服务端）。
	public static func encodeSetDesktopSize(width: UInt16,
											height: UInt16,
											screens: [Screen]) -> Data {
		var data = Data(capacity: 8 + screens.count * 16)

		data.append(setDesktopSizeMessageType)
		data.append(0) // padding
		data.append(width, bigEndian: true)
		data.append(height, bigEndian: true)
		data.append(UInt8(clamping: screens.count))
		data.append(0) // padding

		for screen in screens {
			data.append(screen.id, bigEndian: true)
			data.append(screen.x, bigEndian: true)
			data.append(screen.y, bigEndian: true)
			data.append(screen.width, bigEndian: true)
			data.append(screen.height, bigEndian: true)
			data.append(screen.flags, bigEndian: true)
		}

		return data
	}

	/// 解析 ExtendedDesktopSize 伪矩形中紧随“屏幕数量 + 3 字节 padding”之后的屏幕布局数据。
	/// - Parameters:
	///   - data: 屏幕条目原始字节（每条 16 字节，大端）
	///   - count: 协议中的 number-of-screens
	public static func decodeScreens(_ data: Data, count: Int) -> [Screen]? {
		guard count >= 0, data.count >= count * 16 else { return nil }

		var screens = [Screen]()
		screens.reserveCapacity(count)

		for index in 0..<count {
			let base = index * 16
			let id = readUInt32(data, offset: base)
			let x = readUInt16(data, offset: base + 4)
			let y = readUInt16(data, offset: base + 6)
			let width = readUInt16(data, offset: base + 8)
			let height = readUInt16(data, offset: base + 10)
			let flags = readUInt32(data, offset: base + 12)

			screens.append(.init(id: id, x: x, y: y,
								 width: width, height: height, flags: flags))
		}

		return screens
	}

	private static func readUInt16(_ data: Data, offset: Int) -> UInt16 {
		let base = data.startIndex + offset
		return UInt16(data[base]) << 8 | UInt16(data[base + 1])
	}

	private static func readUInt32(_ data: Data, offset: Int) -> UInt32 {
		let base = data.startIndex + offset
		return UInt32(data[base]) << 24
			| UInt32(data[base + 1]) << 16
			| UInt32(data[base + 2]) << 8
			| UInt32(data[base + 3])
	}
}
