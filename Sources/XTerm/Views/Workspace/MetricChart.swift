import SwiftUI

// MARK: - 指标曲线（60 点滑动窗口，V2.0 §5.12：默认不持久化）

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
            var path = Path()
            var points: [CGPoint] = []
            for (index, value) in values.enumerated() {
                let x = CGFloat(index) * stepX
                let y = size.height * (1 - CGFloat(min(value / peak, 1)))
                points.append(CGPoint(x: x, y: y))
            }
            path.move(to: points[0])
            points.dropFirst().forEach { path.addLine(to: $0) }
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
        var path = Path()
        for (index, value) in values.enumerated() {
            let x = CGFloat(index) * stepX
            let y = size.height * (1 - CGFloat(min(value / peak, 1)))
            if index == 0 { path.move(to: CGPoint(x: x, y: y)) } else { path.addLine(to: CGPoint(x: x, y: y)) }
        }
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
    }
}
