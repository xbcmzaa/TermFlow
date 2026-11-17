#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

extension VNCProtocol {
	struct DesktopSizeEncoding: VNCReceivablePseudoEncoding {
		let encodingType = VNCPseudoEncodingType.desktopSize.rawValue
	}
}

extension VNCProtocol.DesktopSizeEncoding {
	func receive(_ rectangle: VNCProtocol.Rectangle,
				 framebuffer: VNCFramebuffer,
				 connection: NetworkConnectionReading,
				 logger: VNCLogger) async throws {
		let newSize = rectangle.region.size

		// 先上报能力/事件，再触发重建（resize 会替换 framebuffer 并清空旧 delegate）
		framebuffer.didReceiveDesktopSize(newSize)

		framebuffer.resize(to: newSize)
	}
}
