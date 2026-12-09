import AppKit
import SwiftUI

// MARK: - 框选区域

struct RDPRegionSelectionOverlay: View {
    let onComplete: (CGRect, CGSize) -> Void
    let onCancel: () -> Void

    @State private var startPoint: CGPoint?
    @State private var currentPoint: CGPoint?

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let rect = selectionRect
            ZStack(alignment: .top) {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 4)
                            .onChanged { value in
                                if startPoint == nil { startPoint = value.startLocation }
                                currentPoint = value.location
                            }
                            .onEnded { value in
                                currentPoint = value.location
                                guard let rect = selectionRect,
                                      rect.width >= 8, rect.height >= 8 else {
                                    onCancel()
                                    return
                                }
                                onComplete(rect, size)
                                startPoint = nil
                                currentPoint = nil
                            }
                    )

                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size))
                    if let rect {
                        path.addRect(rect)
                    }
                }
                .fill(Color.black.opacity(0.45),
                      style: FillStyle(eoFill: true, antialiased: true))
                .allowsHitTesting(false)

                if let rect {
                    Rectangle()
                        .strokeBorder(TermFlowPalette.accent, lineWidth: 1.5)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                        .allowsHitTesting(false)
                }

                HStack(spacing: 6) {
                    Image(systemName: "viewfinder")
                        .font(.system(size: 11))
                    Text("拖动框选要问 AI 的区域 · Esc 取消")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.black.opacity(0.62), in: Capsule())
                .padding(.top, 12)
                .allowsHitTesting(false)
            }
        }
        .onExitCommand(perform: onCancel)
    }

    private var selectionRect: CGRect? {
        guard let startPoint, let currentPoint else { return nil }
        return CGRect(x: min(startPoint.x, currentPoint.x),
                      y: min(startPoint.y, currentPoint.y),
                      width: abs(currentPoint.x - startPoint.x),
                      height: abs(currentPoint.y - startPoint.y))
    }
}

// MARK: - 截图裁剪

enum RDPVisionCrop {
    /// 把视图坐标中的框选区域映射回远程桌面截图像素坐标。
    /// 与 RDPMetalView 的 fit / fill / 1:1 呈现规则保持一致。
    static func crop(png: Data,
                     selectionRect: CGRect,
                     viewSize: CGSize,
                     zoomMode: RDPGeometryMath.ZoomMode,
                     displayScale: CGFloat) -> Data? {
        guard viewSize.width > 1, viewSize.height > 1,
              let rep = NSBitmapImageRep(data: png),
              let image = rep.cgImage else { return nil }

        let imageSize = CGSize(width: image.width, height: image.height)
        let scale: CGFloat
        switch zoomMode {
        case .fit:
            scale = min(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        case .fill:
            scale = max(viewSize.width / imageSize.width, viewSize.height / imageSize.height)
        case .original:
            scale = 1 / max(displayScale, 1)
        }
        guard scale > 0 else { return nil }

        let originX = (viewSize.width - imageSize.width * scale) / 2
        let originY = (viewSize.height - imageSize.height * scale) / 2
        var pixelRect = CGRect(
            x: (selectionRect.minX - originX) / scale,
            y: (selectionRect.minY - originY) / scale,
            width: selectionRect.width / scale,
            height: selectionRect.height / scale
        ).integral
        pixelRect = pixelRect.intersection(CGRect(origin: .zero, size: imageSize))
        guard pixelRect.width >= 2, pixelRect.height >= 2,
              let cropped = image.cropping(to: pixelRect) else { return nil }
        return NSBitmapImageRep(cgImage: cropped).representation(using: .png, properties: [:])
    }
}
