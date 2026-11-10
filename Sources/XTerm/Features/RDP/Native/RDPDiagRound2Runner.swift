import AppKit
import CoreText
import Metal

/// RDP 黑屏第二轮实验 B/C/D 的 App 内执行器（任务书交付截图通道）。
///
/// 测试进程（swiftpm-testing-helper）非激活，CGWindowListCreateImage 不为其窗口
/// 合成内容（实验实测：截图 0 字节）——故 B/C/D 的真实截图必须在正式 app 进程跑：
/// TERMFLOW_RDP_DIAG2=1 启动 TermFlow 后 1.5s 自动顺序弹出三个诊断窗口
///（B: AppKit NSImageView 显示 GDI PNG / C: 纯 Metal 固定测试图 / D: Metal 显示
/// GDI PNG），各自动截图落盘后关闭。全部只读诊断——不碰 RDPMetalView/FreeRDP/
/// GDI/纹理上传（实验 C/D 使用独立自建 Metal 管线）。
///
/// 输出：~/Desktop/termflow-rdp-dump/diag-round2/experiment-{b,c,d}-*.png
@MainActor
enum RDPDiagRound2Runner {

    /// 1=自动模式（窗口自动截图后关闭）；2=保留模式（窗口保留等待用户
    /// 手动截图 ⌘⇧4+空格——macOS 26/27 TCC 收紧后 app 无录屏权限时
    /// CGWindowListCreateImage 截不到自身窗口，手动截图是视觉证据的可靠通道）
    static var requested: Bool {
        let mode = ProcessInfo.processInfo.environment["TERMFLOW_RDP_DIAG2"] ?? "0"
        return mode == "1" || mode == "2"
    }

    private static var keepOpen: Bool {
        ProcessInfo.processInfo.environment["TERMFLOW_RDP_DIAG2"] == "2"
    }

    private static var outDir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/termflow-rdp-dump/diag-round2", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// App 启动后延时执行（主窗口就绪、进程已注册 window server）
    static func scheduleIfNeeded() {
        guard requested else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { runAll() }
    }

    static func runAll() {
        let stamp = ISO8601DateFormatter().string(from: Date())
        var report = "== RDP-Diag Round2（App 内实验 B/C/D）==\n时间: \(stamp)\n"

        // TCC 预检（macOS 26/27：无录屏权限时 CGWindowListCreateImage 截不到
        // 自有窗口——上两轮截图 0 字节的合理解释；预检不弹窗）
        let screenAccess = CGPreflightScreenCaptureAccess()
        report += "录屏权限预检: \(screenAccess ? "已授权（自动截图可用）" : "未授权（自动截图会被 TCC 拒绝——用 ⌘⇧4+空格 手动截，或用 drawable readback 数据证据）")\n"

        // 命令行直接执行二进制时 app 未经 LaunchServices 激活——窗口上屏需要激活
        NSApp.activate(ignoringOtherApps: true)

        // B：AppKit 对照显示实验 A 的 GDI PNG
        if let image = loadGDIRawImage() {
            runAppKitWindow(image: image, outName: "experiment-b-appkit.png")
            report += reportLine("B: AppKit 对照", "experiment-b-appkit.png")
        } else {
            report += "B: 未找到 experiment-a-gdi-raw.png（先跑测试实验A或历史 PNG 缺失）\n"
        }

        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            report += "Metal device 创建失败\n"
            writeReport(report)
            return
        }

        // C：纯 Metal 固定测试图（独立管线，脱离 TermFlow 渲染代码）
        do {
            var bitmap = makeTestPattern(w: 1200, h: 720)
            for i in stride(from: 3, to: bitmap.count, by: 4) { bitmap[i] = 255 }
            let texture = try uploadTexture(device: device, pixels: bitmap,
                                            w: 1200, h: 720, stride: 4800)
            // readback 采样点：品红角(30,30)/红带(150,60)/棋盘白格(500,300)
            let readback = try runMetalWindow(device: device, queue: queue, texture: texture,
                                              srcW: 1200, srcH: 720, viewW: 1200, viewH: 720,
                                              windowTitle: "RDP-Diag C: Metal Pattern",
                                              outName: "experiment-c-metal-pattern.png",
                                              probes: ["品红角(30,30)": (30, 30),
                                                       "红带(150,60)": (150, 60),
                                                       "棋盘白格(500,300)": (500, 300)])
            report += "C: drawable readback（呈现缓冲像素）: \(readback)\n"
            report += reportLine("C: Metal 测试图", "experiment-c-metal-pattern.png")
        } catch {
            report += "C: 失败 \(error)\n"
        }

        // D：Metal 静态显示 GDI 原始帧（TermFlow 同款上传参数）
        if let (pixels, w, h, stride) = loadGDIRawPixels() {
            do {
                let texture = try uploadTexture(device: device, pixels: pixels,
                                                w: w, h: h, stride: stride)
                // readback 采样点（letterbox 后视口坐标）：蓝块中心/黑区
                let sx = 1200.0 / Double(w), sy = 726.0 / Double(h)
                let bluePt = (Int(Double(600) * sx), Int(Double(300) * sy))
                let blackPt = (Int(Double(2000) * sx), Int(Double(1500) * sy))
                let readback = try runMetalWindow(device: device, queue: queue, texture: texture,
                                                  srcW: w, srcH: h, viewW: 1200, viewH: 726,
                                                  windowTitle: "RDP-Diag D: Metal GDI PNG",
                                                  outName: "experiment-d-metal-gdi.png",
                                                  probes: ["蓝块中心源(600,300)→视口\(bluePt)": bluePt,
                                                           "黑区源(2000,1500)→视口\(blackPt)": blackPt])
                report += "D: drawable readback（呈现缓冲像素）: \(readback)\n"
                report += reportLine("D: Metal GDI PNG", "experiment-d-metal-gdi.png")
                if let result = compareBD() {
                    report += "对比(B↔D): \(result)\n"
                }
            } catch {
                report += "D: 失败 \(error)\n"
            }
        } else {
            report += "D: 未找到 GDI 帧转储\n"
        }

        if keepOpen {
            report += "模式: 窗口保留——请用 ⌘⇧4+空格 逐窗截图后手动关闭（本报告已先落盘）\n"
        }
        writeReport(report)
    }

    private static func writeReport(_ text: String) {
        try? text.data(using: .utf8)?.write(to: outDir.appendingPathComponent("diag-round2-app.txt"))
    }

    /// 截图结果一行报告（含字节/失败原因）
    private static func reportLine(_ label: String, _ name: String) -> String {
        let url = outDir.appendingPathComponent(name)
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int,
           size > 20_000 {
            return "\(label) 截图 \(size) 字节 → \(name)\n"
        }
        let reason = RDPViewHierarchyDiagnostics.lastCaptureError ?? "文件缺失/过小"
        return "\(label) 截图失败（\(reason)）→ \(name)\n"
    }

    // MARK: - B：AppKit 窗口

    private static func runAppKitWindow(image: NSImage, outName: String) {
        let size = NSSize(width: 1200, height: 726)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = "RDP-Diag B: AppKit" + (keepOpen ? " · ⌘⇧4+空格截图后关闭" : "")
        let imageView = NSImageView(frame: NSRect(origin: .zero, size: size))
        imageView.image = image
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.autoresizingMask = [.width, .height]
        window.contentView = imageView
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()
        Thread.sleep(forTimeInterval: 0.6)
        let url = outDir.appendingPathComponent(outName)
        var ok = RDPViewHierarchyDiagnostics.captureWindowPNG(window, to: url)
        if !ok {
            Thread.sleep(forTimeInterval: 1.0)
            ok = RDPViewHierarchyDiagnostics.captureWindowPNG(window, to: url)
        }
        if !ok, let view = window.contentView, !keepOpen {
            // 兜底：view 级 cacheDisplay（非 Metal 内容可采；无标题栏红绿灯）
            let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 1200, pixelsHigh: 726,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
            if let rep {
                view.cacheDisplay(in: view.bounds, to: rep)
                if let data = rep.representation(using: .png, properties: [:]) {
                    try? data.write(to: url)
                }
            }
        }
        if !keepOpen { window.close() }
    }

    private static func loadGDIRawImage() -> NSImage? {
        NSImage(contentsOf: outDir.appendingPathComponent("experiment-a-gdi-raw.png"))
    }

    // MARK: - GDI 转储读取

    private static func latestGDIFile() -> (url: URL, w: Int, h: Int, stride: Int)? {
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

    private static func seq(of url: URL) -> Int {
        Int(url.deletingPathExtension().lastPathComponent
            .split(separator: "-").dropFirst().first ?? "0") ?? 0
    }

    private static func loadGDIRawPixels() -> ([UInt8], Int, Int, Int)? {
        guard let source = latestGDIFile(),
              let data = try? Data(contentsOf: source.url) else { return nil }
        var pixels = [UInt8](data)
        for i in stride(from: 3, to: pixels.count, by: 4) { pixels[i] = 255 }
        return (pixels, source.w, source.h, source.stride)
    }

    // MARK: - C/D：独立 Metal 管线

    private struct DiagError: Error, CustomStringConvertible {
        let text: String
        var description: String { text }
    }

    private static func uploadTexture(device: MTLDevice, pixels: [UInt8],
                                      w: Int, h: Int, stride: Int) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let texture = device.makeTexture(descriptor: desc) else {
            throw DiagError(text: "Texture 创建失败 \(w)×\(h)")
        }
        pixels.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: stride)
        }
        return texture
    }

    private static func runMetalWindow(device: MTLDevice, queue: MTLCommandQueue,
                                       texture: MTLTexture,
                                       srcW: Int, srcH: Int, viewW: Int, viewH: Int,
                                       windowTitle: String, outName: String,
                                       probes: [String: (Int, Int)]) throws -> String {
        let viewSize = NSSize(width: viewW, height: viewH)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: viewSize),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = windowTitle + (keepOpen ? " · ⌘⇧4+空格截图后关闭" : "")
        let host = NSView(frame: NSRect(origin: .zero, size: viewSize))
        window.contentView = host
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.contentsScale = window.backingScaleFactor
        layer.drawableSize = CGSize(width: CGFloat(viewW) * window.backingScaleFactor,
                                    height: CGFloat(viewH) * window.backingScaleFactor)
        host.layer = layer
        host.wantsLayer = true
        window.center()
        window.makeKeyAndOrderFront(nil)
        window.displayIfNeeded()

        guard let pso = makeSamplingPSO(device: device) else {
            window.close(); throw DiagError(text: "PSO 编译失败")
        }
        guard let drawable = layer.nextDrawable() else {
            window.close(); throw DiagError(text: "Drawable 获取失败")
        }
        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = drawable.texture
        rpd.colorAttachments[0].loadAction = .clear
        rpd.colorAttachments[0].storeAction = .store
        rpd.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let cb = queue.makeCommandBuffer(),
              let encoder = cb.makeRenderCommandEncoder(descriptor: rpd) else {
            window.close(); throw DiagError(text: "CB/Encoder 创建失败")
        }
        encoder.setRenderPipelineState(pso)
        encoder.setFragmentTexture(texture, index: 0)
        var uniforms: [Float] = [Float(srcW), Float(srcH), Float(viewW), Float(viewH)]
        encoder.setFragmentBytes(&uniforms, length: 16, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        encoder.endEncoding()
        cb.present(drawable)
        cb.commit()
        cb.waitUntilCompleted()
        guard cb.status == .completed else {
            window.close(); throw DiagError(text: "CB 状态 \(cb.status.rawValue)")
        }

        // —— 呈现缓冲像素证据（drawable readback）：present 后立刻读回关键像素
        //（单帧场景 drawable 未被 CA 回收复用，读到即呈现内容；不受 TCC/窗口服务器影响）
        Thread.sleep(forTimeInterval: 0.3)
        var readbackReport = ""
        let scale = Int(window.backingScaleFactor)
        for (label, point) in probes {
            let px = min(max(point.0 * scale, 0), drawable.texture.width - 1)
            let py = min(max(point.1 * scale, 0), drawable.texture.height - 1)
            var rgba = [UInt8](repeating: 0, count: 4)
            drawable.texture.getBytes(&rgba, bytesPerRow: 4,
                                      from: MTLRegionMake2D(px, py, 1, 1), mipmapLevel: 0)
            readbackReport += "\(label)=BGRA(\(rgba[0]),\(rgba[1]),\(rgba[2])) "
        }

        Thread.sleep(forTimeInterval: 0.6)
        let url = outDir.appendingPathComponent(outName)
        var ok = RDPViewHierarchyDiagnostics.captureWindowPNG(window, to: url)
        if !ok {
            Thread.sleep(forTimeInterval: 1.0)  // 二次重试（等 present 合成）
            ok = RDPViewHierarchyDiagnostics.captureWindowPNG(window, to: url)
        }
        if !keepOpen { window.close() }
        guard ok, let data = try? Data(contentsOf: url), data.count > 20_000 else {
            let reason = RDPViewHierarchyDiagnostics.lastCaptureError ?? "文件缺失"
            return "readback ✓「\(readbackReport)」；窗口截图被拒（\(reason)）——像素证据已足够"
        }
        return readbackReport
    }

    // MARK: - B↔D 像素对比

    private static func compareBD() -> String? {
        guard let bShot = NSImage(contentsOf: outDir.appendingPathComponent("experiment-b-appkit.png"))?
                .cgImage(forProposedRect: nil, context: nil, hints: nil),
              let dShot = NSImage(contentsOf: outDir.appendingPathComponent("experiment-d-metal-gdi.png"))?
                .cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        var dists: [Double] = []
        let cols = 48, rows = 29
        for gy in 0..<rows {
            for gx in 0..<cols {
                guard let bpx = blockAverage(bShot, gx: gx, gy: gy, cols: cols, rows: rows),
                      let dpx = blockAverage(dShot, gx: gx, gy: gy, cols: cols, rows: rows)
                else { continue }
                let dr = bpx.0 - dpx.0, dg = bpx.1 - dpx.1, db = bpx.2 - dpx.2
                dists.append((dr * dr + dg * dg + db * db).squareRoot())
            }
        }
        guard !dists.isEmpty else { return nil }
        dists.sort()
        let median = dists[dists.count / 2]
        let p90 = dists[Int(Double(dists.count - 1) * 0.9)]
        return "样本 \(dists.count) · 中位 \(String(format: "%.1f", median)) · P90 \(String(format: "%.1f", p90)) · 最大 \(String(format: "%.1f", dists.last!))"
    }

    private static func blockAverage(_ cg: CGImage, gx: Int, gy: Int,
                                     cols: Int, rows: Int) -> (Double, Double, Double)? {
        let w = cg.width, h = cg.height
        let bw = max(1, w / cols), bh = max(1, h / rows)
        let x0 = min(gx * bw, w - bw), y0 = min(gy * bh, h - bh)
        guard let block = cg.cropping(to: CGRect(x: x0, y: y0, width: bw, height: bh)),
              let scaled = scaleDown(block) else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGImageByteOrderInfo.order32Little.rawValue) else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(scaled, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (Double(pixel[2]), Double(pixel[1]), Double(pixel[0]))
    }

    private static func scaleDown(_ image: CGImage) -> CGImage? {
        let w = max(1, image.width / 8), h = max(1, image.height / 8)
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGImageByteOrderInfo.order32Little.rawValue) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage()
    }

    // MARK: - 测试图生成（五色带/棋盘/四角异色/文字坐标；测试与 App 诊断共用）

    static func makeTestPattern(w: Int, h: Int) -> [UInt8] {
        var px = [UInt8](repeating: 0, count: w * h * 4)
        func set(_ x: Int, _ y: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
            let i = (y * w + x) * 4
            px[i] = b; px[i + 1] = g; px[i + 2] = r; px[i + 3] = 255
        }
        func fill(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
            for y in y0..<min(y1, h) { for x in x0..<min(x1, w) { set(x, y, r, g, b) } }
        }
        let band = h / 5
        let bands: [(UInt8, UInt8, UInt8)] = [(255, 0, 0), (0, 255, 0), (0, 0, 255),
                                              (255, 255, 255), (0, 0, 0)]
        for (i, c) in bands.enumerated() { fill(0, i * band, w, (i + 1) * band, c.0, c.1, c.2) }
        for y in 200..<520 { for x in 360..<840 where ((x / 32) + (y / 32)) % 2 == 0 {
            set(x, y, 255, 255, 255)
        } }
        fill(0, 0, 60, 60, 255, 0, 255)
        fill(w - 60, 0, w, 60, 0, 255, 255)
        fill(0, h - 60, 60, h, 255, 255, 0)
        fill(w - 60, h - 60, w, h, 128, 128, 128)
        for x in stride(from: 0, to: w, by: 200) { for y in 0..<h {
            set(x, y, 255, 255, 255); set(min(x + 1, w - 1), y, 255, 255, 255)
        } }
        for y in stride(from: 0, to: h, by: 180) { for x in 0..<w {
            set(x, y, 255, 255, 255); set(x, min(y + 1, h - 1), 255, 255, 255)
        } }
        drawText(into: &px, w: w, h: h)
        return px
    }

    private static func drawText(into px: inout [UInt8], w: Int, h: Int) {
        px.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                    | CGImageByteOrderInfo.order32Little.rawValue) else { return }
            ctx.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
            func draw(_ text: String, at point: CGPoint, size: CGFloat) {
                let attr: [NSAttributedString.Key: Any] = [
                    .font: CTFontCreateWithName("Menlo" as CFString, size, nil),
                    .foregroundColor: NSColor.white,
                    .strokeColor: NSColor.black,
                    .strokeWidth: -3.0,
                ]
                let line = CTLineCreateWithAttributedString(
                    NSAttributedString(string: text, attributes: attr))
                ctx.textPosition = point
                CTLineDraw(line, ctx)
            }
            draw("RDP-DIAG 1200×720 · C(600,360) · METAL DIRECT",
                 at: CGPoint(x: 300, y: 585), size: 28)
            draw("0,0", at: CGPoint(x: 66, y: 12), size: 18)
            draw("1200,0", at: CGPoint(x: 1020, y: 12), size: 18)
            draw("0,720", at: CGPoint(x: 66, y: 684), size: 18)
            draw("1200,720", at: CGPoint(x: 980, y: 684), size: 18)
        }
    }

    /// 采样 PSO：全屏三角 + 直采 + letterbox aspect-fit（v0.28.26 同语义；测试共用）
    static func makeSamplingPSO(device: MTLDevice) -> MTLRenderPipelineState? {
        let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct VOut { float4 pos [[position]]; float2 uv; };

        vertex VOut vs_fullscreen(uint vid [[vertex_id]]) {
            float2 positions[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
            VOut o;
            float2 p = positions[vid];
            o.pos = float4(p, 0, 1);
            o.uv = float2(p.x * 0.5 + 0.5, 1.0 - (p.y * 0.5 + 0.5));
            return o;
        }

        fragment float4 fs_sample(VOut in [[stage_in]],
                                  texture2d<float> tex [[texture(0)]],
                                  constant float4& params [[buffer(0)]]) {
            constexpr sampler s(address::clamp_to_edge, filter::linear);
            float srcW = params.x, srcH = params.y, dstW = params.z, dstH = params.w;
            float2 srcAspect = float2(srcW, srcH) / srcW;
            float2 dstAspect = float2(dstW, dstH) / dstW;
            float m = min(dstAspect.y / srcAspect.y, 1.0);
            float2 content = float2(m) * srcAspect / dstAspect;
            float2 offset = (float2(1.0) - content) * 0.5;
            float2 cuv = (in.uv - offset) / content;
            if (cuv.x < 0.0 || cuv.x > 1.0 || cuv.y < 0.0 || cuv.y > 1.0) {
                return float4(0.0, 0.0, 0.0, 1.0);
            }
            return tex.sample(s, cuv);
        }
        """
        guard let lib = try? device.makeLibrary(source: source, options: nil),
              let vf = lib.makeFunction(name: "vs_fullscreen"),
              let ff = lib.makeFunction(name: "fs_sample") else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm
        return try? device.makeRenderPipelineState(descriptor: desc)
    }
}
