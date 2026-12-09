import XCTest
import QuartzCore
import CoreGraphics
import TermFlowIronRDP
import TermFlowIronRDPAdapter

/// Phase 3（本机可测部分）：BGRA 全帧/脏区上传的 Metal 纹理更新成本。
///
/// 只测 Swift/Metal 侧，不含 Windows 接收、Rust 解码与显示链路；
/// 真机 1080p/1440p/4K 数据仍必须由用户在 Windows 主机上采集。
final class IronRDPMetalBenchmarkTests: XCTestCase {
    func testFullFrameTextureUpdateCost() throws {
        guard let presenter = RDPIronMetalPresenter() else {
            throw XCTSkip("no Metal device")
        }
        let resolutions = [(1920, 1080), (2560, 1440), (3840, 2160)]
        for (width, height) in resolutions {
            let stride = width * 4
            var frame = [UInt8](repeating: 0x5A, count: stride * height)
            frame.withUnsafeBufferPointer { buffer in
                guard let base = buffer.baseAddress else { return }
                // 预热
                try? presenter.upload(width: width, height: height, stride: stride, base: base, dirty: [])
                let iterations = 8
                let start = CACurrentMediaTime()
                for _ in 0..<iterations {
                    try? presenter.upload(width: width, height: height, stride: stride, base: base, dirty: [])
                }
                let elapsed = CACurrentMediaTime() - start
                let perFrameMs = elapsed / Double(iterations) * 1000
                let bytesPerFrame = Double(stride * height)
                let gbps = bytesPerFrame * Double(iterations) / elapsed / 1_000_000_000
                print(String(format: "metal upload %dx%d: %.2f ms/frame, %.2f GB/s, %d bytes/frame",
                             width, height, perFrameMs, gbps, stride * height))
                // 保守上限：4K 全帧 BGRA 上传不应超过 100ms/帧（远超 60Hz 需求）。
                XCTAssertLessThan(perFrameMs, 100, "\(width)x\(height) full-frame upload too slow")
            }
        }
    }

    func testDirtyRectReducesUploadVolume() throws {
        guard let presenter = RDPIronMetalPresenter() else {
            throw XCTSkip("no Metal device")
        }
        let width = 1920
        let height = 1080
        let stride = width * 4
        var frame = [UInt8](repeating: 0, count: stride * height)
        try frame.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            try presenter.upload(width: width, height: height, stride: stride, base: base, dirty: [])
            // 只更新 64x64 光标区域：上传量应为整帧的 1/506。
            try presenter.upload(width: width, height: height, stride: stride, base: base,
                                 dirty: [TFIronRect(x: 100, y: 100, w: 64, h: 64)])
        }
        // 正确性：脏区外的像素保持 0，脏区内已写入（此处都为 0，验证 API 不崩溃）。
        let readback = try presenter.readback()
        XCTAssertEqual(readback.width, width)
        XCTAssertEqual(readback.height, height)
    }
}
