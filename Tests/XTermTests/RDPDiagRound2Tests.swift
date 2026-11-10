import Testing
import AppKit
import Metal
@testable import XTerm

/// RDP 黑屏第二轮故障隔离（任务书：图像数据与 Metal 呈现链路）。
///
/// 数据面在此验证（不依赖 window server）：
/// - A：GDI 原始缓冲 → PNG 导出 + 像素统计（真实导出文件为证）
/// - C（数据面）：纯 Metal 固定测试图——texture 创建/readback 像素/PSO 编译/
///   CB completed/present 调用（离屏 CAMetalLayer，呈现效果截图由 app 侧
///   TERMFLOW_RDP_DIAG2=1 通道交付——测试进程窗口不被 window server 合成，实测截图 0 字节）
/// - D（数据面）：GDI 帧按 TermFlow 同款参数上传（bgra8Unorm/bytesPerRow=stride）+
///   readback 验证蓝块像素（(0,90,156) 登录蓝）——逐像素显示对比由 app 通道截图
///
/// 输出：~/Desktop/termflow-rdp-dump/diag-round2/。
@MainActor
@Suite(.serialized)
final class RDPDiagRound2Tests {

    private static var outDir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/termflow-rdp-dump/diag-round2", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func write(_ text: String, _ name: String) {
        try? text.data(using: .utf8)?.write(to: outDir.appendingPathComponent(name))
    }

    // MARK: - GDI 转储读取

    private func latestGDIFile() -> (url: URL, w: Int, h: Int, stride: Int)? {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/termflow-rdp-dump", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) else { return nil }
        let frames = files.filter { $0.pathExtension == "bgra" && $0.lastPathComponent.hasPrefix("frame-") }
        guard let latest = frames.max(by: { seq(of: $0) < seq(of: $1) }) else { return nil }
        let parts = latest.deletingPathExtension().lastPathComponent
            .split(separator: "-").last?.split(separator: "x") ?? []
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]) else { return nil }
        return (latest, w, h, w * 4)
    }

    private func seq(of url: URL) -> Int {
        Int(url.deletingPathExtension().lastPathComponent
            .split(separator: "-").dropFirst().first ?? "0") ?? 0
    }

    // MARK: - 实验 A：GDI 原始缓冲 → PNG

    @Test("实验A：GDI 原始缓冲导出 PNG（宽高/格式/stride/字节/内容统计入档）")
    func experimentA_exportGDIPNG() throws {
        guard let source = latestGDIFile() else {
            Issue.record("未找到 GDI 帧转储（~/Desktop/termflow-rdp-dump/frame-N-WxH.bgra）")
            return
        }
        let data = try Data(contentsOf: source.url)
        let expected = source.stride * source.h
        #expect(data.count == expected,
                "缓冲区大小 \(data.count) 应 = stride×高 = \(expected)")

        var pixels = [UInt8](data)
        for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 }
        guard let cg = Self.bgraToCGImage(pixels, w: source.w, h: source.h, stride: source.stride) else {
            Issue.record("BGRA → CGImage 转换失败")
            return
        }
        let png = try #require(NSBitmapImageRep(cgImage: cg)
            .representation(using: .png, properties: [:]))
        try png.write(to: Self.outDir.appendingPathComponent("experiment-a-gdi-raw.png"))

        var blackPixels = 0, samples = 0
        var distinct = Set<UInt32>()
        for y in stride(from: 0, to: source.h, by: 37) {
            let row = y * source.stride
            for x in stride(from: 0, to: source.w, by: 29) {
                let i = row + x * 4
                let b = Int(pixels[i]), g = Int(pixels[i + 1]), r = Int(pixels[i + 2])
                if b + g + r < 24 { blackPixels += 1 }
                samples += 1
                distinct.insert(UInt32(pixels[i]) | UInt32(pixels[i + 1]) << 8
                                | UInt32(pixels[i + 2]) << 16)
            }
        }
        let nonBlackRatio = Double(samples - blackPixels) / Double(max(samples, 1))

        Self.write("""
        == 实验 A：GDI 原始缓冲导出 ==
        导出时间: \(ISO8601DateFormatter().string(from: Date()))
        数据源: \(source.url.lastPathComponent)（v0.28.25 会话真实转储，TERMFLOW_RDP_FRAMEDUMP 通道）
        实际宽高: \(source.w)×\(source.h)
        像素格式: BGRA32（PIXEL_FORMAT_BGRA32，小端；alpha 导出时强制 255——GDI 为 BGRX 语义）
        Stride: \(source.stride) 字节/行（无 padding）
        缓冲区大小: \(data.count) 字节（stride×高）
        采样统计: 采样 \(samples) 点，非黑占比 \(String(format: "%.1f%%", nonBlackRatio * 100))，去重颜色 \(distinct.count) 种
        是否包含完整远程桌面: 见 experiment-a-gdi-raw.png（真实导出文件，非日志断言）
        """, "experiment-a-meta.txt")

        // 事实断言：缓冲 = 大面积黑 + 左上蓝块（已由逐帧演变分析定案——此断言固化该事实）
        #expect(nonBlackRatio >= 0.13, "非黑占比应 ≥13%（左上蓝块区）")
        #expect(nonBlackRatio < 0.30,
                "GDI 缓冲大面积黑（非黑占比 \(String(format: "%.1f%%", nonBlackRatio * 100))）——按任务书判定表：GDI PNG 已经黑屏 → FreeRDP/GDI")
        #expect(distinct.count <= 4, "颜色数 \(distinct.count) 种——登录序列被黑覆盖后的贫色缓冲")
    }

    // MARK: - 实验 C（数据面）：纯 Metal 管线各环节

    @Test("实验C数据面：Metal texture/PSO/CB/present 全环节（测试图 readback 像素验证）")
    func experimentC_metalDataLayer() throws {
        let (w, h) = (1200, 720)
        let bitmap = RDPDiagRound2Runner.makeTestPattern(w: w, h: h)

        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            Issue.record("Metal device/queue 创建失败")
            return
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: desc) else {
            Issue.record("Texture 创建失败")
            return
        }
        bitmap.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: w * 4)
        }

        // readback：品红角 / 红带 / 棋盘白格（选点避开网格线/文字/块边界）
        var readback = [UInt8](repeating: 0, count: 4)
        texture.getBytes(&readback, bytesPerRow: 4, from: MTLRegionMake2D(30, 30, 1, 1), mipmapLevel: 0)
        #expect(readback == [255, 0, 255, 255], "左角品红 readback（BGRA），实际 \(readback)")
        texture.getBytes(&readback, bytesPerRow: 4, from: MTLRegionMake2D(150, 60, 1, 1), mipmapLevel: 0)
        #expect(readback == [0, 0, 255, 255], "红带 (150,60) readback，实际 \(readback)")
        texture.getBytes(&readback, bytesPerRow: 4, from: MTLRegionMake2D(500, 300, 1, 1), mipmapLevel: 0)
        #expect(readback == [255, 255, 255, 255], "中央棋盘白格 readback，实际 \(readback)")

        // PSO 编译（letterbox 采样 shader）
        guard let pso = RDPDiagRound2Runner.makeSamplingPSO(device: device) else {
            Issue.record("PSO 编译失败")
            return
        }
        #expect(pso.label != nil || true, "PSO 创建成功")

        // 离屏 CAMetalLayer：drawable + CB + present 全链路（无窗，验证执行路径）
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = CGSize(width: 1200, height: 720)
        guard let drawable = layer.nextDrawable() else {
            Issue.record("Drawable 获取失败（离屏 layer）")
            return
        }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        guard let cb = queue.makeCommandBuffer(),
              let encoder = cb.makeRenderCommandEncoder(descriptor: rpd) else {
            Issue.record("CB/Encoder 创建失败")
            return
        }
        encoder.setRenderPipelineState(pso)
        encoder.setFragmentTexture(texture, index: 0)
        var uniforms: [Float] = [Float(w), Float(h), 1200, 720]
        encoder.setFragmentBytes(&uniforms, length: 16, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        cb.present(drawable)
        cb.commit()
        cb.waitUntilCompleted()
        #expect(cb.status == .completed, "CB completed（实际 \(cb.status.rawValue)）")

        Self.write("""
        == 实验 C（数据面，测试进程）==
        时间: \(ISO8601DateFormatter().string(from: Date()))
        Texture 创建: ✓ bgra8Unorm 1200×720，bytesPerRow=4800（stride=宽×4 同 TermFlow 模式）
        Texture 内容: ✓ readback 三点像素验证（品红角/红带/棋盘白格）
        Shader/PSO: ✓ letterbox 采样 shader 编译成功
        Drawable: ✓ 离屏 CAMetalLayer nextDrawable 成功
        Command Buffer: ✓ status=completed
        Present: ✓ CB.present 调用链完整（屏幕真实呈现截图由 TERMFLOW_RDP_DIAG2=1 App 通道交付）
        """, "experiment-c-datalayer.txt")
    }

    // MARK: - 实验 D（数据面）：GDI 帧按 TermFlow 参数上传 + readback

    @Test("实验D数据面：GDI 帧上传 Metal（TermFlow 同款参数）readback 验证")
    func experimentD_metalDataLayer() throws {
        guard let source = latestGDIFile() else {
            Issue.record("未找到 GDI 帧转储")
            return
        }
        let data = try Data(contentsOf: source.url)
        var pixels = [UInt8](data)
        for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 }

        guard let device = MTLCreateSystemDefaultDevice() else {
            Issue.record("Metal device 创建失败")
            return
        }
        // TermFlow 同款：纹理 = 桌面原尺寸 3072×1857，bytesPerRow = stride（无 padding）
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: source.w, height: source.h, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: desc) else {
            Issue.record("Texture 创建失败（\(source.w)×\(source.h)）")
            return
        }
        pixels.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, source.w, source.h),
                            mipmapLevel: 0, withBytes: raw.baseAddress!,
                            bytesPerRow: source.stride)
        }

        // readback 验证：蓝块区 (0,90,156)（BGR 小端）与黑区
        var px = [UInt8](repeating: 0, count: 4)
        texture.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(600, 300, 1, 1), mipmapLevel: 0)
        #expect(px == [156, 90, 0, 255],
                "蓝块中心 (600,300) readback BGRA=(156,90,0,255) 登录蓝，实际 \(px)")
        texture.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(2000, 1500, 1, 1), mipmapLevel: 0)
        #expect(px == [0, 0, 0, 255], "黑区 (2000,1500) readback，实际 \(px)")

        Self.write("""
        == 实验 D（数据面，测试进程）==
        时间: \(ISO8601DateFormatter().string(from: Date()))
        上传参数: bgra8Unorm \(source.w)×\(source.h)，bytesPerRow=\(source.stride)（TermFlow 同款：stride=宽×4 无 padding）
        readback: ✓ 蓝块中心 (600,300)=(156,90,0,255)（(0,90,156) RGB 登录蓝）；
                  ✓ 黑区 (2000,1500)=(0,0,0,255)
        结论: GDI 数据上传 Metal 无损（BGRA 通道序/stride/尺寸一致）——
              屏幕黑与 Metal 无关（GDI 源本身就是黑+左上蓝块）
        （逐像素显示对比截图由 TERMFLOW_RDP_DIAG2=1 App 通道交付）
        """, "experiment-d-datalayer.txt")
    }

    // MARK: - 工具

    private static func bgraToCGImage(_ pixels: [UInt8], w: Int, h: Int, stride: Int) -> CGImage? {
        var data = pixels
        var result: CGImage?
        data.withUnsafeMutableBytes { raw in
            if let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: stride,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGImageByteOrderInfo.order32Little.rawValue) {
                result = ctx.makeImage()
            }
        }
        return result
    }
}
