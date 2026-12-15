import RoyalVNCKit

// MARK: - VNC 画质策略（TF-VNC-D2）

/// 画质档位 → 像素格式 + 编码列表。
///
/// 关键约束：
/// - RoyalVNCKit 的 Tight / ZRLE 解码器只支持 32bpp + depth 24 + true color；
///   16bpp 会被 `orderedEncodingTypes()` 静默移除，并让 framebuffer 进入逐像素转换慢路径。
/// - 因此 Balanced / High 统一使用 `.depth24Bit`（RFB 32bpp RGB888，无 Alpha 通道）。
/// - Low Bandwidth 保留 8bpp 以降低带宽，但只声明该色深下确实可用的编码。
enum VNCQualityProfile {
    /// 归一化画质值；未知值一律按 Balanced 处理。
    static func normalized(_ quality: String) -> String {
        switch quality {
        case "high", "low": return quality
        default: return "balanced"
        }
    }

    static func colorDepth(for quality: String) -> VNCConnection.Settings.ColorDepth {
        switch normalized(quality) {
        case "high":
            return .depth24Bit
        case "low":
            return .depth8Bit
        default:
            return .depth24Bit
        }
    }

    static func frameEncodings(for quality: String) -> [VNCFrameEncodingType] {
        switch normalized(quality) {
        case "low":
            // 8bpp 下 Tight / ZRLE 不可用，显式使用 Zlib + Hextile（Raw 由库自动兜底）
            return [.zlib, .hextile]
        default:
            // 无损压缩优先；库会在 32bpp 下保留 Tight / ZRLE
            return [.tight, .zrle, .zlib, .hextile]
        }
    }

    /// Tight JPEG 质量（0...9，对齐 Netcatty 的画质预设）：
    /// 高质量 9 / 均衡 6 / 低带宽 3。只有服务端支持 Tight 且声明了 JPEG 质量伪编码时生效。
    static func jpegQuality(for quality: String) -> Int {
        switch normalized(quality) {
        case "high": return 9
        case "low": return 3
        default: return 6
        }
    }

    /// Tight 压缩等级（1...9）：高质量低压缩（2）、均衡 5、低带宽高压缩（7）。
    static func compressionLevel(for quality: String) -> Int {
        switch normalized(quality) {
        case "high": return 2
        case "low": return 7
        default: return 5
        }
    }

    /// 建连日志/诊断文案：像素格式 + 实际编码优先级 + Tight 画质参数。
    static func summary(for quality: String) -> String {
        let depth = colorDepth(for: quality)
        let encodings = frameEncodings(for: quality)
            .map({ $0.debugName })
            .joined(separator: ",")

        let tight: String
        if frameEncodings(for: quality).contains(.tight) {
            tight = " · Tight JPEG q\(jpegQuality(for: quality))/压缩 \(compressionLevel(for: quality))"
        } else {
            tight = ""
        }

        return "\(depth.bitsPerPixel)bpp/depth \(depth.rawValue) · \(encodings)\(tight) · Raw 兜底"
    }
}

private extension VNCFrameEncodingType {
    var debugName: String {
        switch self {
        case .tight: return "Tight"
        case .zrle: return "ZRLE"
        case .zlib: return "Zlib"
        case .hextile: return "Hextile"
        case .raw: return "Raw"
        case .copyRect: return "CopyRect"
        case .coRRE: return "CoRRE"
        case .rre: return "RRE"
        @unknown default: return "Encoding-\(rawValue.rawValue)"
        }
    }
}
