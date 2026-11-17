#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - 动态分辨率（SetDesktopSize）公共 API
//
// 安全约束：
// - 只有收到过 ExtendedDesktopSize(-308) 才允许发送 SetDesktopSize；
// - 多屏布局不主动改写（避免破坏服务端显示器排列）；
// - 请求是否生效以服务端返回的 ExtendedDesktopSize 为准。

public extension VNCConnection {
	/// 服务端能力快照（根据真实协议行为推断）
	var capabilities: VNCCapabilities {
		state.desktopSize.capabilities
	}

	/// 最近一次桌面尺寸变化（含请求结果）
	var lastDesktopSizeUpdate: VNCDesktopSizeUpdate? {
		state.desktopSize.lastUpdate
	}

	/// ServerInit 返回的桌面名
	var serverDesktopName: String? {
		state.desktopName
	}

	/// ServerInit 返回的像素格式（诊断/日志用，不参与渲染决策）
	var serverPixelFormatDescription: String? {
		guard let pixelFormat = state.serverPixelFormat else { return nil }
		return "\(pixelFormat.bitsPerPixel)bpp/depth \(pixelFormat.depth)/"
			+ (pixelFormat.bigEndian ? "big-endian" : "little-endian")
			+ "/trueColor \(pixelFormat.trueColor ? "是" : "否")"
	}

	/// 协商使用的 RFB 协议版本
	var negotiatedProtocolVersion: String? {
		guard let version = state.agreedProtocolVersion else { return nil }
		return version.protocolVersion
	}

	/// 注册尺寸事件回调（网络线程回调；UI 层自行切回主线程）。
	/// 传 nil 取消注册；断开连接时应调用。
	func setDesktopSizeEventHandler(_ handler: ((VNCDesktopSizeUpdate) -> Void)?) {
		state.desktopSize.setEventHandler(handler)
	}

	/// 请求服务端把单屏桌面调整为指定尺寸。
	///
	/// - Returns: 是否已把请求排入发送队列。返回 true 不代表服务端接受，
	///   最终尺寸必须通过 `lastDesktopSizeUpdate` / 事件回调确认。
	@discardableResult
	func requestDesktopSize(width: UInt16, height: UInt16) -> Bool {
		guard width > 0, height > 0 else { return false }
		guard capabilities.supportsExtendedDesktopSize else { return false }
		guard connectionState.status == .connected else { return false }

		// 多屏布局不擅自改写；等 App 侧明确支持后再扩展
		let currentScreens = framebuffer?.screens ?? []
		guard currentScreens.count <= 1 else { return false }

		let screen = VNCProtocol.Screen(id: currentScreens.first?.id ?? 0,
										xPosition: 0,
										yPosition: 0,
										width: width,
										height: height,
										flags: 0)

		logger.logInfo("Requesting desktop size \(width)x\(height)")

		enqueueClientToServerMessage(VNCProtocol.SetDesktopSize(width: width,
																height: height,
																screens: [screen]))

		return true
	}
}
