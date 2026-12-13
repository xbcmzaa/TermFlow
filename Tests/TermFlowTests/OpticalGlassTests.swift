import Testing
import Foundation
import SwiftUI
@testable import TermFlowOpticalGlass

/// TF-LIQUID-GLASS-02：Liquid Glass 光学组件的参数 / 几何 / 形变测试。
/// 只覆盖可确定性验证的部分（着色器与系统材质需要真机截图，见 SHOWCASE 文档）。

@Suite("Liquid Glass 光学参数")
struct OpticalGlassParametersTests {

    @Test("暗色以通透为先：clear 材质、极低染色、低反射上限")
    func darkPresetIsTransmissive() {
        let dark = OpticalGlassParameters.dark
        #expect(dark.material == .clear)
        #expect(dark.tintOpacity <= 0.05, "染色只能做明暗校正，不能变成灰色遮罩")
        #expect(dark.sheenOpacity <= 0.10, "表面反射必须克制，否则读成塑料高光")
        #expect(dark.refractionEnabled)
        #expect(dark.refractionMagnification > 1, "需要局部放大")
        #expect(dark.refractionBend > 0, "边缘必须有折射位移")
        #expect(dark.rimHighlight > 0 && dark.rimShade > 0)
    }

    @Test("浅色不是暗色取反：染色强度与边缘策略独立")
    func lightPresetIsIndependent() {
        let light = OpticalGlassParameters.light
        let dark = OpticalGlassParameters.dark
        #expect(light.tintOpacity <= 0.05)
        #expect(light.sheenOpacity <= 0.10)
        #expect(light.shadowOpacity < dark.shadowOpacity, "浅色靠边缘与投影分层，不靠加重阴影")
        #expect(light.rimHighlight != dark.rimHighlight)
        #expect(light.refractionMagnification >= 1)
    }

    @Test("操作态派生：更亮边缘、更强折射，但不越界")
    func engagedDerivationIsBounded() {
        for base in [OpticalGlassParameters.dark, OpticalGlassParameters.light] {
            let engaged = base.engaged()
            #expect(engaged.rimHighlight >= base.rimHighlight)
            #expect(engaged.rimHighlight <= 1)
            #expect(engaged.sheenOpacity <= 0.35)
            #expect(engaged.refractionBend >= base.refractionBend)
            // 未声明的字段保持原值
            #expect(engaged.material == base.material)
            #expect(engaged.tintOpacity == base.tintOpacity)
        }
    }

    @Test("状态解析：闲置 → 原值，悬停/操作 → 派生值")
    func resolvedPhase() {
        let base = OpticalGlassParameters.dark
        #expect(base.resolved(for: .resting) == base)
        #expect(base.resolved(for: .hovering) != base)
        #expect(base.resolved(for: .pressed) == base.engaged())
        #expect(base.resolved(for: .dragging) == base.engaged())
        #expect(OpticalGlassPhase.dragging.isEngaged)
        #expect(!OpticalGlassPhase.resting.isEngaged)
    }
}

@Suite("Liquid Glass 几何")
struct OpticalGlassGeometryTests {

    @Test("标准矩形：闭合、连续、落在给定边界内")
    func shapeMatchesRect() {
        let geometry = OpticalGlassGeometry(rect: CGRect(x: 40, y: 2, width: 110, height: 27),
                                            cornerRadius: 12)
        let path = OpticalGlassShape(geometry: geometry)
            .path(in: CGRect(x: 0, y: 0, width: 800, height: 40))
        #expect(!path.isEmpty)
        let box = path.boundingRect
        #expect(abs(box.minX - 40) < 0.01)
        #expect(abs(box.maxX - 150) < 0.01)
        #expect(abs(box.minY - 2) < 0.01)
        #expect(abs(box.maxY - 29) < 0.01)
    }

    @Test("退化输入不产生非法 Path")
    func degenerateShape() {
        // 亚像素矩形直接返回空 Path（不渲染），不会产生 NaN 轮廓
        for rect in [CGRect(x: 10, y: 0, width: 0, height: 0),
                     CGRect(x: 10, y: 0, width: 0.2, height: 0.2)] {
            let path = OpticalGlassShape(rect: rect, cornerRadius: 30)
                .path(in: CGRect(x: 0, y: 0, width: 100, height: 100))
            #expect(path.isEmpty)
        }
        // 极窄但可渲染：轮廓有限
        let narrow = OpticalGlassShape(rect: CGRect(x: 10, y: 0, width: 5, height: 40),
                                       cornerRadius: 30)
            .path(in: CGRect(x: 0, y: 0, width: 100, height: 100))
        #expect(!narrow.isEmpty)
        #expect(narrow.boundingRect.minX.isFinite)
        #expect(narrow.boundingRect.width.isFinite)
    }

    @Test("外扩 / 内缩不改变圆角，且中心保持")
    func expandedKeepsCenter() {
        let geometry = OpticalGlassGeometry(rect: CGRect(x: 100, y: 10, width: 80, height: 30),
                                            cornerRadius: 14)
        let expanded = geometry.expandedBy(dx: 6.5, dy: 6.5)
        #expect(abs(expanded.rect.midX - geometry.rect.midX) < 0.001)
        #expect(abs(expanded.rect.midY - geometry.rect.midY) < 0.001)
        #expect(expanded.cornerRadius == geometry.cornerRadius)
    }
}

@Suite("分段控件选中透镜")
struct OpticalSegmentedLensTests {

    private let item = CGRect(x: 100, y: 0, width: 72, height: 30)

    @Test("内容比基准窄：保持原来的内缩")
    func narrowContentKeepsInset() {
        let content = CGRect(x: 115, y: 6, width: 42, height: 18)
        let bounds = OpticalSegmentedLens.horizontalBounds(itemRect: item,
                                                          contentRect: content,
                                                          inset: 2.5)
        #expect(abs(bounds.left - 102.5) < 0.001)
        #expect(abs(bounds.right - 169.5) < 0.001)
    }

    @Test("长文案溢出基准：透镜必须包住内容（修复回归）")
    func wideContentExpandsLens() {
        // 复现「SSH 密钥」：内容 73pt + 内边距，比 72-5 的基准宽
        let content = CGRect(x: 99.5, y: 6, width: 73, height: 18)
        let bounds = OpticalSegmentedLens.horizontalBounds(itemRect: item,
                                                          contentRect: content,
                                                          inset: 2.5)
        #expect(bounds.left <= content.minX + 0.001)
        #expect(bounds.right >= content.maxX - 0.001)
        // 左右各留出 contentMargin
        #expect(abs(bounds.left - (content.minX - OpticalSegmentedLens.contentMargin)) < 0.001
                || bounds.left == item.minX - OpticalSegmentedLens.maximumOverhang)
    }

    @Test("越界约束：最多到相邻分段间隙，不压到邻居")
    func overhangIsClamped() {
        let content = CGRect(x: 60, y: 6, width: 160, height: 18)
        let bounds = OpticalSegmentedLens.horizontalBounds(itemRect: item,
                                                          contentRect: content,
                                                          inset: 2.5)
        #expect(bounds.left >= item.minX - OpticalSegmentedLens.maximumOverhang - 0.001)
        #expect(bounds.right <= item.maxX + OpticalSegmentedLens.maximumOverhang + 0.001)
        #expect(bounds.right > bounds.left)
    }

    @Test("没有内容测量：退回内缩基准")
    func missingContentFallsBack() {
        let bounds = OpticalSegmentedLens.horizontalBounds(itemRect: item,
                                                          contentRect: nil,
                                                          inset: 2.5)
        #expect(abs(bounds.left - 102.5) < 0.001)
        #expect(abs(bounds.right - 169.5) < 0.001)
    }

    @Test("退化几何：宽度不会塌成 0")
    func degenerateKeepsMinimumWidth() {
        let tiny = CGRect(x: 10, y: 0, width: 3, height: 30)
        let bounds = OpticalSegmentedLens.horizontalBounds(itemRect: tiny,
                                                          contentRect: nil,
                                                          inset: 2.5)
        #expect(bounds.right - bounds.left >= 4)
    }
}

@Suite("Liquid Glass 形变")
struct OpticalGlassDeformerTests {

    private func parameters() -> OpticalGlassParameters {
        var value = OpticalGlassParameters.dark
        value.stretchPerVelocity = 0.01      // 放大增益，方便在少量帧内观察
        value.maxStretch = 4
        return value
    }

    @Test("静止：不产生形变")
    func staticAnchorHasNoStretch() {
        var deformer = OpticalGlassDeformer()
        let parameters = parameters()
        var time: TimeInterval = 1000
        var stretch = OpticalGlassStretch.neutral
        for _ in 0..<30 {
            time += 1.0 / 120
            stretch = deformer.update(anchor: 200, at: time, parameters: parameters)
        }
        #expect(abs(stretch.amount) < 0.01)
        #expect(deformer.isSettled)
    }

    @Test("快速移动：先拉伸，停下后回落并收敛")
    func fastMoveStretchesThenSettles() {
        var deformer = OpticalGlassDeformer()
        let parameters = parameters()
        var time: TimeInterval = 2000
        var anchor: CGFloat = 0
        var peak: CGFloat = 0
        // 0.25s 内快速横移 300pt
        for _ in 0..<30 {
            time += 1.0 / 120
            anchor += 10
            let stretch = deformer.update(anchor: anchor, at: time, parameters: parameters)
            peak = max(peak, abs(stretch.amount))
        }
        #expect(peak > 0.5, "高速移动必须拉长")
        // 阻尼弹簧会有一次克制过冲（回弹），允许小幅超过目标上限
        #expect(peak <= parameters.maxStretch * 1.25, "拉伸必须被上限约束")

        // 停住 0.8s：应回落到 0
        for _ in 0..<96 {
            time += 1.0 / 120
            _ = deformer.update(anchor: anchor, at: time, parameters: parameters)
        }
        #expect(abs(deformer.stretch.amount) < 0.05, "停下后必须收回，不能停在拉长状态")
        #expect(deformer.isSettled)
    }

    @Test("大幅度跳变：弹簧不回弹失控")
    func springIsStable() {
        var deformer = OpticalGlassDeformer()
        var value = parameters()
        value.stretchDamping = 0.62
        var time: TimeInterval = 3000
        let samples: [CGFloat] = [0, 600, -200, 900, 100]
        for sample in samples {
            for _ in 0..<10 {
                time += 1.0 / 120
                let stretch = deformer.update(anchor: sample, at: time, parameters: value)
                #expect(stretch.amount.isFinite)
                #expect(abs(stretch.amount) <= value.maxStretch * 1.6)
            }
        }
        for _ in 0..<240 {
            time += 1.0 / 120
            _ = deformer.update(anchor: 100, at: time, parameters: value)
        }
        #expect(deformer.isSettled)
    }

    @Test("关闭（Reduce Motion）：立即回到无形变")
    func disabledResetsStretch() {
        var deformer = OpticalGlassDeformer()
        let parameters = parameters()
        var time: TimeInterval = 4000
        var anchor: CGFloat = 0
        for _ in 0..<20 {
            time += 1.0 / 120
            anchor += 20
            _ = deformer.update(anchor: anchor, at: time, parameters: parameters)
        }
        let disabled = deformer.update(anchor: anchor, at: time + 1.0 / 120,
                                       parameters: parameters, isEnabled: false)
        #expect(disabled == .neutral)
    }

    @Test("reset：清空速度与残余形变")
    func resetClearsState() {
        var deformer = OpticalGlassDeformer()
        let parameters = parameters()
        var time: TimeInterval = 5000
        var anchor: CGFloat = 0
        for _ in 0..<20 {
            time += 1.0 / 120
            anchor += 30
            _ = deformer.update(anchor: anchor, at: time, parameters: parameters)
        }
        deformer.reset(anchor: anchor, at: time)
        #expect(deformer.stretch == .neutral)
        #expect(deformer.isSettled)
    }

    @Test("形变落到矩形：中心不动、宽度增加、高度回缩")
    func appliedToRect() {
        let rect = CGRect(x: 100, y: 10, width: 80, height: 30)
        let stretch = OpticalGlassStretch(amount: 4, sheenShift: 0.5, squashRatio: 0.4)
        let result = stretch.applied(to: rect)
        #expect(abs(result.midX - rect.midX) < 0.001)
        #expect(abs(result.midY - rect.midY) < 0.001)
        #expect(abs(result.width - (rect.width + 4)) < 0.001)
        #expect(abs(result.height - (rect.height - 1.6)) < 0.001)
        #expect(OpticalGlassStretch.neutral.applied(to: rect) == rect)
    }
}
