import XCTest
import CoreGraphics
import TermFlowIronRDP
import TermFlowIronRDPAdapter

/// Phase 2 数据通道：BGRA 脏区上传 → Metal 纹理 → 离屏 readback。
/// 只验证 GPU 路径像素正确，不依赖窗口服务器或历史诊断帧。
final class IronRDPMetalTests: XCTestCase {
    func testDirtyRectUploadAndReadback() throws {
        guard let presenter = RDPIronMetalPresenter() else {
            throw XCTSkip("no Metal device on this machine")
        }
        let width = 8
        let height = 8
        let stride = width * 4
        var source = [UInt8](repeating: 0, count: stride * height)

        // 目标像素位于 (2,3)，BGRA = (0x64, 0x32, 0x19, 0xFF)。
        let offset = 3 * stride + 2 * 4
        source[offset] = 0x64
        source[offset + 1] = 0x32
        source[offset + 2] = 0x19
        source[offset + 3] = 0xFF

        try source.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else {
                return XCTFail("empty source buffer")
            }
            try presenter.upload(width: width, height: height, stride: stride, base: base,
                                 dirty: [TFIronRect(x: 2, y: 3, w: 1, h: 1)])
        }

        let readback = try presenter.readback()
        XCTAssertEqual(readback.width, width)
        XCTAssertEqual(readback.height, height)
        XCTAssertEqual(readback.bytesPerRow, stride)
        XCTAssertEqual(readback.data.count, stride * height)
        XCTAssertEqual(readback.data[offset], 0x64)
        XCTAssertEqual(readback.data[offset + 1], 0x32)
        XCTAssertEqual(readback.data[offset + 2], 0x19)
        XCTAssertEqual(readback.data[offset + 3], 0xFF)
        XCTAssertEqual(readback.data[0], 0)
    }

    func testPresenterRejectsInvalidDimensions() throws {
        guard let presenter = RDPIronMetalPresenter() else {
            return
        }
        var byte: UInt8 = 0
        try withUnsafePointer(to: &byte) { pointer in
            XCTAssertThrowsError(
                try presenter.upload(width: 0, height: 0, stride: 0, base: pointer, dirty: [])
            )
        }
    }
}
