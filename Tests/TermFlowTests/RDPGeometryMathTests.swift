import Testing
import CoreGraphics
@testable import TermFlow

/// v0.28.38 四域尺寸换算层（RDPGeometryMath）——用户批复方案的回归锁。
/// 覆盖：L→B→R 域转换、缩放档→DesktopScaleFactor、钳制、初始估算
///（含本机历史 3072×1857 精确复现）、画面模式枚举。
/// 纯函数无隔离需求：不标 @MainActor，避免与其他主线程渲染用例争用执行器
///（主线程被长等待占住时，秒级超时用例会互相拖累）。
final class RDPGeometryMathTests {
    // MARK: 域转换

    @Test("L→B：逻辑点 × backingScaleFactor")
    func logicalToBacking() {
        let b = RDPGeometryMath.backingSize(logical: CGSize(width: 100, height: 50),
                                            backingScale: 2)
        #expect(b == CGSize(width: 200, height: 100))
        #expect(RDPGeometryMath.remoteSize(backing: b) == b, "方案核心：R = B（像素完美）")
    }

    @Test("R 钳制：宽 200..8192 / 高 150..8192（与 C 侧 settings 同款）")
    func remoteClamp() {
        #expect(RDPGeometryMath.clampRemote(size: CGSize(width: 10, height: 10))
                == CGSize(width: 200, height: 150))
        #expect(RDPGeometryMath.clampRemote(size: CGSize(width: 99999, height: 99999))
                == CGSize(width: 8192, height: 8192))
        // 取整=截断（C 侧 uint32 赋值语义；1857.8 → 1857 与 11/11 实测一致）
        #expect(RDPGeometryMath.clampRemote(size: CGSize(width: 2259.2, height: 1591.5))
                == CGSize(width: 2259, height: 1591))
    }

    // MARK: 缩放档 → DesktopScaleFactor

    @Test("自动档 = 当前显示器 backingScale × 100（2x→200%；1x→100%；越界钳 100..500）")
    func autoScaleFollowsDisplay() {
        #expect(RDPGeometryMath.desktopScaleFactor(option: .auto, backingScale: 2.0) == 200)
        #expect(RDPGeometryMath.desktopScaleFactor(option: .auto, backingScale: 1.0) == 100)
        #expect(RDPGeometryMath.desktopScaleFactor(option: .auto, backingScale: 2.6) == 260)
        #expect(RDPGeometryMath.desktopScaleFactor(option: .auto, backingScale: 7.0) == 500,
                "超范围钳到 500")
    }

    @Test("显式档位不随显示器变化；DeviceScaleFactor 恒 100（与 UI 缩放不得混用）")
    func explicitScaleIndependent() {
        let t150 = RDPGeometryMath.remoteTarget(logical: CGSize(width: 800, height: 600),
                                                backingScale: 2.0, option: .s150)
        #expect(t150.desktopScaleFactor == 150)
        #expect(t150.deviceScaleFactor == 100)
        let t175on1x = RDPGeometryMath.remoteTarget(logical: CGSize(width: 800, height: 600),
                                                     backingScale: 1.0, option: .s175)
        #expect(t175on1x.desktopScaleFactor == 175, "显式档与显示器无关")
    }

    @Test("remoteTarget：尺寸 = backing 像素（经钳制）；自动档 2x 缩放 200")
    func remoteTargetAutoOnRetina() {
        let target = RDPGeometryMath.remoteTarget(logical: CGSize(width: 1129.5, height: 796),
                                                   backingScale: 2, option: .auto)
        #expect(target.size == CGSize(width: 2259, height: 1592))
        #expect(target.desktopScaleFactor == 200)
        #expect(target.deviceScaleFactor == 100)
    }

    @Test("清晰度上限：maxDimension 按长边等比收敛，保持宽高比")
    func dynamicQualityCapKeepsAspect() {
        let capped = RDPGeometryMath.remoteTarget(logical: CGSize(width: 1280, height: 800),
                                                  backingScale: 2,
                                                  option: .auto,
                                                  maxDimension: 1920)
        #expect(capped.size == CGSize(width: 1920, height: 1200))
        // 竖屏：长边为高，同样收敛到上限
        let portrait = RDPGeometryMath.remoteTarget(logical: CGSize(width: 600, height: 1000),
                                                     backingScale: 2,
                                                     option: .auto,
                                                     maxDimension: 1280)
        #expect(portrait.size == CGSize(width: 768, height: 1280))
        // 0 = 原生清晰，不缩放
        let native = RDPGeometryMath.remoteTarget(logical: CGSize(width: 1280, height: 800),
                                                   backingScale: 2,
                                                   option: .auto,
                                                   maxDimension: 0)
        #expect(native.size == CGSize(width: 2560, height: 1600))
    }

    // MARK: 初始连接估算（历史 3072×1857 精确复现）

    @Test("初始估算：visibleFrame 2560×1327 × 2x → 3072×1857（与 11/11 实测初始桌面一致）")
    func initialEstimateMatchesHistoricalObservation() {
        let estimate = RDPGeometryMath.initialRemoteEstimate(
            visibleFrame: CGRect(x: 0, y: 0, width: 2560, height: 1327), backingScale: 2)
        #expect(estimate == CGSize(width: 3072, height: 1857),
                "中央区占比 0.6/0.7 × backing——历史实证值")
    }

    @Test("初始估算钳制：小屏不越下限")
    func initialEstimateClamp() {
        let estimate = RDPGeometryMath.initialRemoteEstimate(
            visibleFrame: CGRect(x: 0, y: 0, width: 300, height: 200), backingScale: 1)
        #expect(estimate.width >= 200 && estimate.height >= 150)
    }

    // MARK: 枚举完整性（设置持久化 rawValue 契约）

    @Test("缩放档 rawValue 契约：0=自动/125/150/175/200（TerminalSettings 持久化键）")
    func uiScaleOptionRawValues() {
        #expect(RDPGeometryMath.UIScaleOption.allCases.map(\.rawValue) == [0, 125, 150, 175, 200])
        #expect(RDPGeometryMath.UIScaleOption(rawValue: 0) == .auto)
        #expect(RDPGeometryMath.UIScaleOption(rawValue: 150) == .s150)
        #expect(RDPGeometryMath.UIScaleOption(rawValue: 999) == nil, "未知持久化值回退自动")
    }

    @Test("画面模式 rawValue 契约：fit/fill/original（默认 fit）")
    func zoomModeRoundTrip() {
        #expect(RDPGeometryMath.ZoomMode.allCases.count == 3)
        #expect(RDPGeometryMath.ZoomMode(rawValue: "fit") == .fit)
        #expect(RDPGeometryMath.ZoomMode(rawValue: "fill") == .fill)
        #expect(RDPGeometryMath.ZoomMode(rawValue: "original") == .original)
        #expect(RDPGeometryMath.ZoomMode(rawValue: "corrupt") == nil)
        #expect((RDPGeometryMath.ZoomMode(rawValue: "corrupt") ?? .fit) == .fit,
                "未知持久化值回退默认 Fit")
    }
}
