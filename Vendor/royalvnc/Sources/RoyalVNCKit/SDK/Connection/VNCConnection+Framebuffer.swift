#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

// MARK: - Framebuffer Delegate
extension VNCConnection: VNCFramebufferDelegate {
	func framebuffer(_ framebuffer: VNCFramebuffer,
					 didUpdateRegion updatedRegion: VNCRegion) {
		notifyDelegateAboutFramebuffer(framebuffer,
									   updatedRegion: updatedRegion)
	}

	func framebuffer(_ framebuffer: VNCFramebuffer,
					 didUpdateDesktopName newDesktopName: String) {
		state.desktopName = newDesktopName
	}

	func framebuffer(_ framebuffer: VNCFramebuffer,
					 didUpdateCursor cursor: VNCCursor) {
		notifyDelegateAboutUpdatedCursor(cursor)
	}

	func framebuffer(_ framebuffer: VNCFramebuffer,
					 sizeDidChange newSize: VNCSize,
					 screens newScreens: [VNCScreen]) {
		recreateFramebuffer(size: newSize,
							screens: newScreens,
							pixelFormat: framebuffer.sourcePixelFormat)
	}

	func framebuffer(_ framebuffer: VNCFramebuffer,
					 didReceiveDesktopSize newSize: VNCSize) {
		state.desktopSize.noteLegacyDesktopSize(size: newSize,
												screens: framebuffer.screens)
	}

	func framebuffer(_ framebuffer: VNCFramebuffer,
					 didReceiveExtendedDesktopSize update: VNCDesktopSizeUpdate) {
		state.desktopSize.noteExtendedDesktopSize(size: update.size,
												  screens: update.screens,
												  reason: update.reason,
												  result: update.result)
	}
}

extension VNCConnection {
	func recreateFramebuffer(size: VNCSize,
							 screens: [VNCScreen],
							 pixelFormat: VNCProtocol.PixelFormat) {
		state.incrementalUpdatesEnabled = false

		let newFramebuffer: VNCFramebuffer

		do {
            newFramebuffer = try VNCFramebuffer(logger: logger,
                                                size: size,
                                                screens: screens,
                                                pixelFormat: pixelFormat,
                                                allocator: framebufferAllocator)
		} catch {
			handleBreakingError(error)

			return
		}

        self.framebuffer?.delegate = nil

		newFramebuffer.delegate = self
		newFramebuffer.diagnostics = diagnostics

		self.framebuffer = newFramebuffer

		// 分辨率变化后刷新 Continuous Updates 区域（新 framebuffer 尺寸）
		refreshContinuousUpdatesRegionIfNeeded()

		notifyDelegateAboutFramebufferResize(newFramebuffer)
	}
}
