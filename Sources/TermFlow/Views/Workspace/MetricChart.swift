import SwiftUI

// MARK: - 指标曲线（60 点滑动窗口，V2.0 §5.12：默认不持久化）

/// Catmull-Rom → 三次贝塞尔：折线平滑成连续曲线，控制点按相邻点切线推算
private func smoothPath(_ points: [CGPoint]) -> Path {
    var path = Path()
    guard let first = points.first else { return path }
    path.move(to: first)
    guard points.count >= 2 else { return path }
    for index in 0..<(points.count - 1) {
        let p0 = points[max(index - 1, 0)]
        let p1 = points[index]
        let p2 = points[index + 1]
        let p3 = points[min(index + 2, points.count - 1)]
        let control1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6, y: p1.y + (p2.y - p0.y) / 6)
        let control2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6, y: p2.y - (p3.y - p1.y) / 6)
        path.addCurve(to: p2, control1: control1, control2: control2)
    }
    return path
}

struct MetricChart: View {
    let values: [Double]
    let color: Color
    var filled: Bool = true
    var maxValue: Double?

    var body: some View {
        Canvas { context, size in
            guard values.count >= 2 else { return }
            let peak = max(maxValue ?? (values.max() ?? 1), 0.001)
            let stepX = size.width / CGFloat(values.count - 1)
            let points: [CGPoint] = values.enumerated().map { index, value in
                CGPoint(x: CGFloat(index) * stepX,
                        y: size.height * (1 - CGFloat(min(value / peak, 1))))
            }
            let path = smoothPath(points)
            context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))

            if filled {
                var area = path
                area.addLine(to: CGPoint(x: size.width, y: size.height))
                area.addLine(to: CGPoint(x: 0, y: size.height))
                area.closeSubpath()
                context.fill(area, with: .color(color.opacity(0.12)))
            }
        }
    }
}

/// 双曲线（RX/TX 同刻度）
struct DualMetricChart: View {
    let primary: [Double]
    let secondary: [Double]
    let primaryColor: Color
    let secondaryColor: Color

    var body: some View {
        Canvas { context, size in
            let peak = max(primary.max() ?? 1, secondary.max() ?? 1, 0.001)
            drawLine(context: context, size: size, values: primary, peak: peak, color: primaryColor)
            drawLine(context: context, size: size, values: secondary, peak: peak, color: secondaryColor)
        }
    }

    private func drawLine(context: GraphicsContext, size: CGSize, values: [Double], peak: Double, color: Color) {
        guard values.count >= 2 else { return }
        let stepX = size.width / CGFloat(values.count - 1)
        let points: [CGPoint] = values.enumerated().map { index, value in
            CGPoint(x: CGFloat(index) * stepX,
                    y: size.height * (1 - CGFloat(min(value / peak, 1))))
        }
        context.stroke(smoothPath(points), with: .color(color),
                       style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
    }
}
