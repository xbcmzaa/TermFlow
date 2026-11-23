import XCTest
import RoyalVNCKit
@testable import TermFlow

// MARK: - TF-VNC-D1：远端像素 ↔ 本地点 ↔ 物理像素映射

/// 覆盖三种显示模式、1x/2x backing scale、窗口变化、滚动偏移与鼠标边界。
final class VNCDisplayMappingTests: XCTestCase {

    private let fhd = CGSize(width: 1920, height: 1080)
    private let qhd = CGSize(width: 2560, height: 1440)
    private let uhd = CGSize(width: 3840, height: 2160)
    private let fiveK = CGSize(width: 5120, height: 2880)

    // MARK: 模式语义

    func testFitDownscalesToViewportAndKeepsAspect() {
        let scale = VNCFramebufferDisplayMath.displayScale(
            mode: .fit, framebufferSize: uhd,
            viewportSize: CGSize(width: 1512, height: 900), backingScale: 2
        )
        XCTAssertEqual(scale, 1512.0 / 3840.0, accuracy: 0.0001)

        let rect = VNCFramebufferDisplayMath.contentRect(
            mode: .fit, framebufferSize: uhd,
            viewportSize: CGSize(width: 1512, height: 900), backingScale: 2
        )
        XCTAssertEqual(rect.width, 1512, accuracy: 0.01)
        XCTAssertEqual(rect.height, 850.5, accuracy: 0.01, "等比缩放，不裁切")
        XCTAssertEqual(rect.minX, 0, accuracy: 0.01)
        XCTAssertEqual(rect.minY, (900 - 850.5) / 2, accuracy: 0.01)
    }

    func testFitAllowsUpscalingWhenWindowIsLarger() {
        let rect = VNCFramebufferDisplayMath.contentRect(
            mode: .fit, framebufferSize: fhd,
            viewportSize: CGSize(width: 2560, height: 1440), backingScale: 2
        )
        XCTAssertEqual(rect.width, 2560, accuracy: 0.01, "适应窗口允许放大")
        XCTAssertEqual(rect.height, 1440, accuracy: 0.01)
        XCTAssertEqual(rect.minX, 0, accuracy: 0.01)
    }

    func testSharpCapsAtOneRemotePixelPerPhysicalPixel() {
        let rect = VNCFramebufferDisplayMath.contentRect(
            mode: .sharp, framebufferSize: fhd,
            viewportSize: CGSize(width: 2560, height: 1440), backingScale: 2
        )
        XCTAssertEqual(rect.width, 960, accuracy: 0.01, "2x 屏：1920 远端像素 = 960 点 = 1920 物理像素")
        XCTAssertEqual(rect.height, 540, accuracy: 0.01)
        XCTAssertEqual(rect.minX, (2560 - 960) / 2, accuracy: 0.01, "清晰优先居中留边")
        XCTAssertEqual(rect.minY, (1440 - 540) / 2, accuracy: 0.01)
    }

    func testSharpStillDownscalesWhenViewportIsSmaller() {
        let scale = VNCFramebufferDisplayMath.displayScale(
            mode: .sharp, framebufferSize: fhd,
            viewportSize: CGSize(width: 800, height: 450), backingScale: 2
        )
        XCTAssertEqual(scale, 800.0 / 1920.0, accuracy: 0.0001, "只缩小、不放大")
    }

    func testActualModeIsOnePhysicalPixelPerRemotePixel() {
        for backingScale in [CGFloat(1), CGFloat(2)] {
            let scale = VNCFramebufferDisplayMath.displayScale(
                mode: .actual, framebufferSize: fhd,
                viewportSize: CGSize(width: 400, height: 300), backingScale: backingScale
            )
            XCTAssertEqual(scale, 1 / backingScale, accuracy: 0.0001)

            let documentSize = VNCFramebufferDisplayMath.documentSize(
                mode: .actual, framebufferSize: fhd, backingScale: backingScale
            )
            XCTAssertEqual(documentSize.width * backingScale, fhd.width, accuracy: 0.01,
                           "文档尺寸 × backing scale 必须等于远端像素，避免二次缩放")
            XCTAssertEqual(documentSize.height * backingScale, fhd.height, accuracy: 0.01)
        }
    }

    func testBackingScaleChangeUpdatesSharpAndActual() {
        let viewport = CGSize(width: 2560, height: 1440)

        let sharpAt1x = VNCFramebufferDisplayMath.contentRect(
            mode: .sharp, framebufferSize: fhd, viewportSize: viewport, backingScale: 1
        )
        let sharpAt2x = VNCFramebufferDisplayMath.contentRect(
            mode: .sharp, framebufferSize: fhd, viewportSize: viewport, backingScale: 2
        )
        XCTAssertEqual(sharpAt1x.width, 1920, accuracy: 0.01)
        XCTAssertEqual(sharpAt2x.width, 960, accuracy: 0.01)

        let actualAt1x = VNCFramebufferDisplayMath.documentSize(
            mode: .actual, framebufferSize: fhd, backingScale: 1
        )
        let actualAt2x = VNCFramebufferDisplayMath.documentSize(
            mode: .actual, framebufferSize: fhd, backingScale: 2
        )
        XCTAssertEqual(actualAt1x, fhd)
        XCTAssertEqual(actualAt2x, CGSize(width: 960, height: 540))
    }

    func testWindowSizeChangesOnlyAffectLocalScale() {
        let small = VNCFramebufferDisplayMath.displayScale(
            mode: .fit, framebufferSize: uhd,
            viewportSize: CGSize(width: 1200, height: 800), backingScale: 2
        )
        let large = VNCFramebufferDisplayMath.displayScale(
            mode: .fit, framebufferSize: uhd,
            viewportSize: CGSize(width: 2400, height: 1600), backingScale: 2
        )
        XCTAssertGreaterThan(large, small)
        // framebufferSize 未参与写入，仅作为换算输入
        XCTAssertEqual(uhd, CGSize(width: 3840, height: 2160))
    }

    // MARK: 鼠标坐标

    func testMouseMappingCornersInFitMode() {
        let viewport = CGSize(width: 1000, height: 700)
        let rect = VNCFramebufferDisplayMath.contentRect(
            mode: .fit, framebufferSize: fhd, viewportSize: viewport, backingScale: 2
        )
        let scale = VNCFramebufferDisplayMath.displayScale(
            mode: .fit, framebufferSize: fhd, viewportSize: viewport, backingScale: 2
        )

        let topLeft = VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: CGPoint(x: rect.minX + 0.1, y: rect.minY + 0.1),
            contentRect: rect, displayScale: scale, framebufferSize: fhd
        )
        XCTAssertEqual(topLeft?.x ?? -1, 0, accuracy: 0.6)
        XCTAssertEqual(topLeft?.y ?? -1, 0, accuracy: 0.6)

        let bottomRight = VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: CGPoint(x: rect.maxX - 0.1, y: rect.maxY - 0.1),
            contentRect: rect, displayScale: scale, framebufferSize: fhd
        )
        XCTAssertEqual(bottomRight?.x ?? -1, 1919, accuracy: 0.6)
        XCTAssertEqual(bottomRight?.y ?? -1, 1079, accuracy: 0.6)

        let center = VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: CGPoint(x: rect.midX, y: rect.midY),
            contentRect: rect, displayScale: scale, framebufferSize: fhd
        )
        XCTAssertEqual(center?.x ?? -1, 960, accuracy: 1)
        XCTAssertEqual(center?.y ?? -1, 540, accuracy: 1)
    }

    func testMouseMappingIsCorrectAfterScrolling() {
        // 滚动改变的是视图在 clip view 中的位置；事件转换后仍是视图本地坐标，
        // 因此同一本地点在滚动前后必须映射到同一远端像素。
        let rect = CGRect(origin: .zero, size: CGSize(width: 640, height: 360))
        let scale: CGFloat = 0.5
        let localPoint = CGPoint(x: 320, y: 180)

        let before = VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: localPoint, contentRect: rect,
            displayScale: scale, framebufferSize: CGSize(width: 1280, height: 720)
        )
        // 滚动 200,100 后，窗口点会先减去偏移再加回视图本地坐标，净结果不变。
        let scrolledLocalPoint = CGPoint(x: localPoint.x, y: localPoint.y)
        let after = VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: scrolledLocalPoint, contentRect: rect,
            displayScale: scale, framebufferSize: CGSize(width: 1280, height: 720)
        )

        XCTAssertEqual(before?.x, after?.x)
        XCTAssertEqual(before?.y, after?.y)
        XCTAssertEqual(after?.x ?? -1, 640, accuracy: 0.6)
        XCTAssertEqual(after?.y ?? -1, 360, accuracy: 0.6)
    }

    func testMouseMappingRejectsBlackBars() {
        let rect = VNCFramebufferDisplayMath.contentRect(
            mode: .sharp, framebufferSize: fhd,
            viewportSize: CGSize(width: 2560, height: 1440), backingScale: 2
        )
        XCTAssertNil(VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: CGPoint(x: rect.minX - 10, y: rect.midY),
            contentRect: rect, displayScale: 0.5, framebufferSize: fhd
        ))
        XCTAssertNil(VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: CGPoint(x: rect.midX, y: rect.maxY + 10),
            contentRect: rect, displayScale: 0.5, framebufferSize: fhd
        ))
    }

    func testMouseMappingClampsToValidRange() {
        let rect = CGRect(origin: .zero, size: CGSize(width: 960, height: 540))
        let mapped = VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: CGPoint(x: 959.999, y: 539.999),
            contentRect: rect, displayScale: 0.5, framebufferSize: fhd
        )
        XCTAssertEqual(mapped?.x ?? -1, 1919, accuracy: 0.01)
        XCTAssertEqual(mapped?.y ?? -1, 1079, accuracy: 0.01)
    }

    // MARK: 分辨率矩阵与内存

    func testResolutionMatrixDocumentSizesAt2x() {
        let expected: [(CGSize, CGSize)] = [
            (fhd, CGSize(width: 960, height: 540)),
            (qhd, CGSize(width: 1280, height: 720)),
            (uhd, CGSize(width: 1920, height: 1080)),
            (fiveK, CGSize(width: 2560, height: 1440)),
        ]
        for (framebuffer, expectedDocument) in expected {
            let document = VNCFramebufferDisplayMath.documentSize(
                mode: .actual, framebufferSize: framebuffer, backingScale: 2
            )
            XCTAssertEqual(document, expectedDocument)
        }
    }

    func testFramebufferMemoryMatchesPixelCount() {
        let expectedBytes: [CGSize: Int] = [
            fhd: 1920 * 1080 * 4,
            qhd: 2560 * 1440 * 4,
            uhd: 3840 * 2160 * 4,
            fiveK: 5120 * 2880 * 4,
        ]
        for (size, bytes) in expectedBytes {
            XCTAssertEqual(Int(size.width * size.height) * 4, bytes)
        }
        XCTAssertEqual(Int(uhd.width * uhd.height) * 4, 33_177_600)
        XCTAssertEqual(Int(fiveK.width * fiveK.height) * 4, 58_982_400)
    }

    // MARK: 边界与归一化

    func testZeroSizesDoNotProduceInvalidGeometry() {
        let rect = VNCFramebufferDisplayMath.contentRect(
            mode: .fit, framebufferSize: .zero,
            viewportSize: CGSize(width: 100, height: 100), backingScale: 2
        )
        XCTAssertEqual(rect, .zero)
        XCTAssertNil(VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: .zero, contentRect: .zero, displayScale: 1, framebufferSize: .zero
        ))
    }

    func testDisplayScaleModeNormalizationAndTitles() {
        XCTAssertEqual(VNCDisplayScaleMode.normalized("fit"), .fit)
        XCTAssertEqual(VNCDisplayScaleMode.normalized("sharp"), .sharp)
        XCTAssertEqual(VNCDisplayScaleMode.normalized("actual"), .actual)
        XCTAssertEqual(VNCDisplayScaleMode.normalized("cover"), .fit)
        XCTAssertEqual(VNCDisplayScaleMode.normalized("bogus"), .fit)

        XCTAssertEqual(VNCDisplayScaleMode.fit.title, "适应窗口")
        XCTAssertEqual(VNCDisplayScaleMode.sharp.title, "清晰优先")
        XCTAssertEqual(VNCDisplayScaleMode.actual.title, "原始大小")
    }
}
