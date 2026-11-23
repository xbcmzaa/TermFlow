#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

#if canImport(CoreGraphics)
import CoreGraphics
#endif

// MARK: - 显示比例模式
//
// TF-VNC-D1：远端像素 → 本地点 → 屏幕物理像素的统一换算。
// 所有尺寸/坐标计算集中在此，渲染视图与输入映射共用，避免两处公式漂移。

/// 远端画面在本地视图中的缩放模式。
public enum VNCContentScaleMode: Int, Sendable {
    /// 适应窗口：等比缩放铺满可用区域（允许放大/缩小），不裁切。
    case fit = 0
    /// 清晰优先：1 远端像素最多对应 1 物理像素，只缩小不放大。
    case sharp = 1
    /// 原始大小：1 远端像素 = 1 物理像素，超出窗口时由外部滚动容器处理。
    case actual = 2
}

/// 纯函数换算（可脱离视图单测）。
///
/// 坐标系约定：
/// - `viewportSize`：视图 bounds（macOS 逻辑点）。
/// - `contentRect`：画面在视图内的显示矩形（逻辑点）。
/// - `viewPoint`：以视图左上角为原点、向下为 y 正（与 `VNCCAFramebufferView.viewRelativePosition` 一致）。
public enum VNCFramebufferDisplayMath {

    /// 每个远端像素占用的本地逻辑点数量。
    public static func displayScale(mode: VNCContentScaleMode,
                                    framebufferSize: CGSize,
                                    viewportSize: CGSize,
                                    backingScale: CGFloat) -> CGFloat {
        guard framebufferSize.width > 0,
              framebufferSize.height > 0,
              viewportSize.width > 0,
              viewportSize.height > 0 else {
            return 1
        }

        let scale = max(backingScale, 0.1)

        switch mode {
        case .actual:
            // 1 远端像素 = 1 物理像素
            return 1 / scale
        case .sharp:
            let fit = min(viewportSize.width / framebufferSize.width,
                          viewportSize.height / framebufferSize.height)
            // 只允许缩小，不允许超过 1 物理像素的比例
            return min(fit, 1 / scale)
        case .fit:
            // 等比铺满，允许放大
            return min(viewportSize.width / framebufferSize.width,
                       viewportSize.height / framebufferSize.height)
        }
    }

    /// 画面在视图内的显示矩形（逻辑点，居中）。
    public static func contentRect(mode: VNCContentScaleMode,
                                   framebufferSize: CGSize,
                                   viewportSize: CGSize,
                                   backingScale: CGFloat) -> CGRect {
        guard framebufferSize.width > 0,
              framebufferSize.height > 0,
              viewportSize.width > 0,
              viewportSize.height > 0 else {
            return .zero
        }

        let scale = displayScale(mode: mode,
                                 framebufferSize: framebufferSize,
                                 viewportSize: viewportSize,
                                 backingScale: backingScale)
        let size = CGSize(width: framebufferSize.width * scale,
                          height: framebufferSize.height * scale)

        return CGRect(x: max(0, (viewportSize.width - size.width) / 2),
                      y: max(0, (viewportSize.height - size.height) / 2),
                      width: size.width,
                      height: size.height)
    }

    /// 原始大小模式下 framebuffer 视图应占的文档尺寸（逻辑点）。
    /// 其他模式由容器自行决定（fit/sharp 视图铺满窗口）。
    public static func documentSize(mode: VNCContentScaleMode,
                                    framebufferSize: CGSize,
                                    backingScale: CGFloat) -> CGSize {
        guard framebufferSize.width > 0, framebufferSize.height > 0 else { return .zero }
        guard mode == .actual else { return framebufferSize }

        let scale = max(backingScale, 0.1)
        return CGSize(width: framebufferSize.width / scale,
                      height: framebufferSize.height / scale)
    }

    /// 本地视图坐标 → 远端 Framebuffer 像素坐标（左上原点，已 clamp 到有效范围）。
    /// 返回 nil 表示点击落在画面黑边/可视区域之外，不应发送远端事件。
    ///
    /// TF-VNC-D4：显示区域可能只是整个 Framebuffer 的一块（单屏查看），
    /// 此时 `sourceOrigin` 是该区域左上角在 Framebuffer 中的像素坐标，
    /// `sourceSize` 是显示区域的像素尺寸；缺省表示整个 Framebuffer。
    public static func remotePixelPosition(viewPoint: CGPoint,
                                           contentRect: CGRect,
                                           displayScale: CGFloat,
                                           framebufferSize: CGSize,
                                           sourceOrigin: CGPoint = .zero,
                                           sourceSize: CGSize? = nil) -> CGPoint? {
        let visibleSize = sourceSize ?? framebufferSize
        guard displayScale > 0,
              framebufferSize.width > 0,
              framebufferSize.height > 0,
              visibleSize.width > 0,
              visibleSize.height > 0,
              contentRect.width > 0,
              contentRect.height > 0 else {
            return nil
        }

        guard contentRect.contains(viewPoint) else { return nil }

        let x = sourceOrigin.x + (viewPoint.x - contentRect.minX) / displayScale
        let y = sourceOrigin.y + (viewPoint.y - contentRect.minY) / displayScale

        let lowerX = max(sourceOrigin.x, 0)
        let lowerY = max(sourceOrigin.y, 0)
        let upperX = min(sourceOrigin.x + visibleSize.width, framebufferSize.width) - 1
        let upperY = min(sourceOrigin.y + visibleSize.height, framebufferSize.height) - 1
        guard upperX >= lowerX, upperY >= lowerY else { return nil }

        return CGPoint(x: min(max(x, lowerX), upperX),
                       y: min(max(y, lowerY), upperY))
    }
}
