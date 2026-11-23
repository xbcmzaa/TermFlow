#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

/// Frame encoding capability matrix (TF-VNC-D2).
///
/// The RFB client forces its own pixel format before `SetEncodings`. Some decoders
/// are only implemented for a subset of pixel formats, so the requested encoding
/// list must be filtered against the actual negotiated format instead of assuming
/// every server/客户端组合都支持 Tight/ZRLE.
public enum VNCEncodingSupport {
	/// Whether the vendored decoder can handle `encoding` with `colorDepth`.
	///
	/// - Tight / ZRLE: only 32bpp + depth 24 + true color (their tile decoders assume
	///   `bytesPerPixel == 4` and RGB888 channels).
	/// - Everything else (Raw, Hextile, Zlib, CopyRect, RRE/CoRRE): any pixel format.
	public static func isSupported(_ encoding: VNCFrameEncodingType,
								   colorDepth: VNCConnection.Settings.ColorDepth) -> Bool {
		if encoding == .tight || encoding == .zrle {
			return colorDepth == .depth24Bit
		}

		return true
	}

	/// Keeps the encodings whose decoder supports `colorDepth`, preserving order.
	public static func supportedEncodings(_ encodings: [VNCFrameEncodingType],
										  colorDepth: VNCConnection.Settings.ColorDepth) -> [VNCFrameEncodingType] {
		encodings.filter({ isSupported($0, colorDepth: colorDepth) })
	}

	/// Encodings that are declared by the user but silently dropped for `colorDepth`.
	public static func unsupportedEncodings(_ encodings: [VNCFrameEncodingType],
											colorDepth: VNCConnection.Settings.ColorDepth) -> [VNCFrameEncodingType] {
		encodings.filter({ !isSupported($0, colorDepth: colorDepth) })
	}
}
