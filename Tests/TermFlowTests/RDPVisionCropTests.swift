import AppKit
import Testing
@testable import TermFlow

@Suite("RDP 截图画框")
struct RDPVisionCropTests {

    @Test("fit 模式：视图坐标映射回截图像素")
    func mapsFitModeToPixels() throws {
        let png = try makePNG(width: 100, height: 100)

        // 100×100 图片放进 200×200 视图：scale=2，居中留白 50pt
        let cropped = RDPVisionCrop.crop(
            png: png,
            selectionRect: CGRect(x: 100, y: 100, width: 50, height: 50),
            viewSize: CGSize(width: 200, height: 200),
            zoomMode: .fit,
            displayScale: 2
        )
        let rep = try #require(cropped.flatMap(NSBitmapImageRep.init(data:)))
        #expect(rep.pixelsWide == 25)
        #expect(rep.pixelsHigh == 25)
    }

    @Test("框选超出画面时裁剪到图像边界")
    func clampsSelectionToImage() throws {
        let png = try makePNG(width: 100, height: 100)
        let cropped = RDPVisionCrop.crop(
            png: png,
            selectionRect: CGRect(x: 150, y: 0, width: 100, height: 100),
            viewSize: CGSize(width: 200, height: 100),
            zoomMode: .original,
            displayScale: 2
        )
        // original：100px 图在 2x 屏上占 50pt；框选从 150pt 开始已经越界
        #expect(cropped == nil)
    }

    private func makePNG(width: Int, height: Int) throws -> Data {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.darkGray.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        NSGraphicsContext.restoreGraphicsState()
        return try #require(rep.representation(using: .png, properties: [:]))
    }
}
