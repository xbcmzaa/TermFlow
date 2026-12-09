import AppKit
import Metal
import MetalKit
import SwiftUI
import os

/// RDP 远程桌面原生渲染视图（Phase 2）
///
/// 渲染管线：C 引擎暂存帧（BGRA32）→ MTLTexture 增量替换（脏区 replace region）
/// → 全屏四边形直采样（CALayer.contentsScale 无关——金属层 drawableSize 固定
/// 为远端桌面像素尺寸，视图缩放由 layer transform 完成 → 任意窗口尺寸 1:1 像素
/// 无损呈现；Retina 即请求 2x 桌面分辨率后 drawable 同倍）。
///
/// 帧节流：frameReady 主线程回调 ≤ 60fps 上限（CADisplayLink 语义由
/// DispatchQueue.main.async 自然满足）；拖动/大面积刷新由 C 层脏区合并
/// + 本层一次性 replace 完成——无逐块残影。
final class RDPMetalView: NSView, @preconcurrency NSTextInputClient {
    private let engine: RDPEngine

    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }
    private var device: MTLDevice
    private var commandQueue: MTLCommandQueue?
    private var texture: MTLTexture?
    private var initialResolutionSynced = false
    private var pipeline: MTLRenderPipelineState?
    private var lastDesktopSize = CGSize.zero

    /// 渲染消费方标识：视图销毁时只解除自己的回调（避免旧视图清空新视图的通道）
    private let consumerToken = UUID()
    /// 已拆除（视图离开层级且不再需要渲染）：此后不再消费帧/提交 GPU 工作
    private(set) var isTornDown = false

    /// 截图/录屏帧回调：在帧锁内、纹理上传完成后调用，指针仅当次回调有效。
    var onFrameCaptured: ((UnsafePointer<UInt8>, Int, Int, Int) -> Void)?

    /// 性能观测（Phase 2 验收：帧率/更新面积）
    private var frameCount = 0
    private var lastStatsTime = Date()
    private var lastStatsFrames = 0

    init(engine: RDPEngine) {
        self.engine = engine
        self.device = MTLCreateSystemDefaultDevice() ?? RDPMetalView.metalFallbackDevice
        super.init(frame: .zero)
        wantsLayer = true
        commandQueue = device.makeCommandQueue()
        buildPipeline()

        engine.attachRenderConsumer(
            token: consumerToken,
            onFrame: { [weak self] in self?.scheduleConsumeFrame() },
            onResize: { [weak self] _ in
                Task { @MainActor in self?.texture = nil } // 尺寸变更：重建纹理（下帧全量替换）
            })
        engine.onShortcutSent = { [weak self] in
            // 工具栏/组合键抬起修饰键后，恢复用户物理上仍按着的修饰键
            self?.resyncModifiers()
        }

#if DEBUG
        // 合成帧通道（DEBUG 验证渲染管线：TERMFLOW_RDP_SYNTH=1）——无需凭据/服务器
        // 即可验证 Metal 管线/脏区增量/纹理重建/letterbox 缩放与 Retina drawable。
        // 真机验收不受影响（仅 DEBUG 构建生效）
        if ProcessInfo.processInfo.environment["TERMFLOW_RDP_SYNTH"] == "1" {
            startSyntheticFrames()
        }
#endif
    }

#if DEBUG
    /// 合成帧状态
    private var synthTimer: Timer?

    /// 生成合成帧：渐变色 + 移动棋盘格（脏区走真实合并路径）
    private func startSyntheticFrames() {
        let synthTick: (Timer) -> Void = { [weak self] _ in
            guard let self else { return }
            self.pushSyntheticFrame()
        }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true, block: synthTick)
        RunLoop.main.add(timer, forMode: .common)
        synthTimer = timer
    }

    private var synthFrameIndex: Int = 0

    private func pushSyntheticFrame() {
        guard let queue = commandQueue else { return }
        let w = 1280, h = 800
        // 尺寸变更 → 重建纹理（走与真实帧相同的 rebuildTexture 路径）
        if texture == nil || lastDesktopSize != CGSize(width: w, height: h) {
            rebuildTexture(width: w, height: h)
        }
        guard let texture else { return }

        synthFrameIndex += 1
        // 渐变色 + 相位移动条带（模拟脏区更新）
        var buffer = [UInt8](repeating: 0, count: w * h * 4)
        let phase = Double(synthFrameIndex % 60) / 60.0
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                buffer[i] = UInt8((Double(x) / Double(w) * 255))
                buffer[i + 1] = UInt8((Double(y) / Double(h) * 255))
                buffer[i + 2] = UInt8((phase * 255))
                buffer[i + 3] = 255
            }
        }
        // 移动棋盘格（清晰可辨的验证图案）
        let cell = 40
        let bandX = (synthFrameIndex * 8) % w
        for y in 0..<h {
            for x in 0..<w {
                let i = (y * w + x) * 4
                let checker = ((x / cell) + (y / cell)) % 2 == 0
                if checker {
                    let v: UInt8 = 200
                    buffer[i] = v; buffer[i + 1] = v; buffer[i + 2] = v
                }
                // 移动亮条（脏区感知）
                if abs(x - bandX) < 24 {
                    buffer[i] = 255; buffer[i + 1] = 220; buffer[i + 2] = 100
                }
            }
        }
        buffer.withUnsafeBytes { raw in
            texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0,
                            withBytes: raw.baseAddress!, bytesPerRow: w * 4)
        }
        draw()
        recordStats(pixels: w * h)
    }
#endif

    /// 无 Metal 设备时的占位（实际机器均支持；防御性保底）
    private static var metalFallbackDevice: MTLDevice {
        MTLCreateSystemDefaultDevice() ?? (MTLCopyAllDevices().first ?? MTLCreateSystemDefaultDevice()!)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func makeBackingLayer() -> CALayer {
        let l = CAMetalLayer()
        l.device = device
        l.pixelFormat = .bgra8Unorm
        // v0.28.27：framebufferOnly=false——macOS 26+ 液态玻璃（Liquid Glass）需要
        // 采样窗口内容做折射；framebufferOnly=true 的 drawable 不可被 Core Animation
        // 采样 → RDP Tab 下系统玻璃效果渲染失败显示品红占位块（真机实证：纯色块
        // 只在 RDP Tab、覆盖工具栏+右侧玻璃效果区、随面板布局切换变化但不消失、
        // 与渲染修复无关且全代码无此色源）。放开可采样性，代价为 CA 采样优化失效
        // （对 RDP 画面呈现无影响）。
        l.framebufferOnly = false
        l.contentsGravity = .resizeAspect
        l.isOpaque = true
        l.backgroundColor = NSColor.black.cgColor
        // 内存：drawable 与视图等大（如 2180×1494 ≈ 12.4MB/张）。默认三缓冲会常驻
        // 最多 3 张；本视图 draw() 已有「在途 < 2」背压，双缓冲足够且省一张全屏缓冲。
        l.maximumDrawableCount = 2
        return l
    }

    override var wantsUpdateLayer: Bool { true }

    // MARK: - Metal 初始化

    private func buildPipeline() {
        // NSView 内联 shader 源（makeDefaultLibrary 仅主 bundle 可用且需 .metal 编译——
        // 此处运行时编译字符串，避免目标集成限制）
        let vertexSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut { float4 pos [[position]]; float2 uv; };
        vertex VertexOut rdpVertexShader(uint vid [[vertex_id]]) {
            float2 pos[4] = { float2(-1, -1), float2(1, -1), float2(-1, 1), float2(1, 1) };
            float2 uv[4]   = { float2(0, 1),  float2(1, 1),  float2(0, 0),  float2(1, 0) };
            VertexOut o;
            o.pos = float4(pos[vid], 0, 1);
            o.uv = uv[vid];
            return o;
        }
        """
        let fragmentSource = """
        #include <metal_stdlib>
        using namespace metal;
        struct VertexOut { float4 pos [[position]]; float2 uv; };
        fragment float4 rdpFragmentShader(VertexOut in [[stage_in]],
                                           texture2d<float> tex [[texture(0)]],
                                           constant float4& geo [[buffer(0)]],
                                           constant int& mode [[buffer(1)]]) {
            constexpr sampler s(address::clamp_to_edge, filter::linear);
            // v0.28.26：letterbox 移入 shader（用户批复的架构调整）。
            // v0.28.38：画面缩放模式（本地呈现层，不触碰远程分辨率；用户批复二.3）：
            //   mode 0 = Fit 保持比例完整显示（letterbox，默认）
            //   mode 1 = Fill 填满并裁切（cover）
            //   mode 2 = 100% 原始像素 1:1（超出 drawable 居中裁剪）
            // geo = (texW, texH, viewW, viewH) 像素；in.uv：屏幕顶=0、底=1（顶点表）。
            // Metal 层始终覆盖整个视图，drawable 逐像素都有明确绘制者——
            // 内容区外画纯黑（Fill/100% 裁切掉的可见区外同此）。
            float scale;
            if (mode == 1)
                scale = max(geo.z / geo.x, geo.w / geo.y);
            else if (mode == 2)
                scale = 1.0;
            else
                scale = min(geo.z / geo.x, geo.w / geo.y);
            const float contentW = geo.x * scale;
            const float contentH = geo.y * scale;
            const float2 offset = float2(geo.z - contentW, geo.w - contentH) * 0.5;
            const float2 c = in.uv * geo.zw - offset;   // 内容区像素坐标（y 向下）
            if (c.x < 0.0 || c.y < 0.0 || c.x > contentW || c.y > contentH)
                return float4(0.0, 0.0, 0.0, 1.0);
            const float2 texUV = c / float2(contentW, contentH);
            return tex.sample(s, texUV);
        }
        """
        do {
            let vlib = try device.makeLibrary(source: vertexSource, options: nil)
            let flib = try device.makeLibrary(source: fragmentSource, options: nil)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vlib.makeFunction(name: "rdpVertexShader")
            descriptor.fragmentFunction = flib.makeFunction(name: "rdpFragmentShader")
            descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
        } catch {
            rdpRenderLog.error("Metal pipeline 编译失败：\(String(describing: error), privacy: .public)")
        }
    }

    // MARK: - 帧消费（主线程）

    /// 同一轮 RunLoop 内只消费一次：高频通知（服务器分块更新/批量帧）合并到
    /// 下一次主线程空闲时统一取帧，Rust 侧脏区会累积，不丢像素。
    private var consumeScheduled = false

    private func scheduleConsumeFrame() {
        guard !consumeScheduled else { return }
        consumeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.consumeScheduled = false
            self.consumeFrame()
        }
    }

    private func consumeFrame() {
        // TF-NETCATTY-RDP-QUALITY-01：已拆除或已断开 → 不再消费（C 层也已停止出帧）。
        guard !isTornDown, !engine.isClosed, commandQueue != nil else { return }
        // 首帧到达=连接全激活：按真实视图尺寸补发一次（布局事件早于 bounds 就绪时兜底）
        if !initialResolutionSynced {
            initialResolutionSynced = true
            requestDesktopResolution()
        }
        // 撕裂修复：纹理是「渲染源」，GPU 可能仍在采样上一帧。此时若执行
        // texture.replace 就地覆盖，采样到一半的帧会出现上下错位/半新半旧。
        // 因此上传必须等待在途 command buffer 全部完成（计数归零）。
        // 不消费 Rust pending：脏区继续累积，完成回调后再取，像素不丢。
        guard inFlightDraws.value == 0 else {
            needsRedraw = true
            deferredUploadPending = true
            debugDeferredUploads += 1
            engine.diag("swift_take_deferred",
                        "{\"in_flight\":\(inFlightDraws.value),\"frame\":\(diagFrameSeq + 1)}")
            return
        }
        deferredUploadPending = false
        var updatedPixels = 0
        let consumeStart = Date()
        let consumeMono = CACurrentMediaTime()
        diagFrameSeq += 1
        let frameId = diagFrameSeq
        engine.diag("swift_take_begin", "{\"frame\":\(frameId)}")
        var fullUploadThisFrame = false
        var frameDesktopW = 0, frameDesktopH = 0, frameStride = 0, frameRectCount = 0
        var frameRectSummary = ""
        engine.lockFrame { base, w, h, stride, rects in
            guard w > 0, h > 0 else { return }
            // 帧生命周期：Swift 取帧成功（单调时钟起点，提交时结算渲染队列耗时）
            engine.recordFrameTaken()
            let size = CGSize(width: CGFloat(w), height: CGFloat(h))
            frameDesktopW = Int(w); frameDesktopH = Int(h)
            frameStride = Int(stride); frameRectCount = rects.count
            // 诊断：保留前 6 个脏区边界，判断「上下两条」是否真的来自两次独立上传。
            frameRectSummary = rects.prefix(6)
                .map { "\($0.x),\($0.y),\($0.w),\($0.h)" }
                .joined(separator: ";")

            // 桌面尺寸变更 → 重建纹理并全量拷贝
            if texture == nil || lastDesktopSize != size {
                rebuildTexture(width: Int(w), height: Int(h))
                dumpFrameMetaNote = "texture-rebuilt"
                textureFreshlyRebuilt = true
            }
            guard let texture else { return }
            // v0.28.39 验收不变量：纹理尺寸必须与远程桌面帧尺寸一致（重建路径保证；
            // 不一致说明尺寸事件/重建时序出错——记录并计数供测试与诊断）
            if texture.width != Int(w) || texture.height != Int(h) {
                debugTextureSizeMismatch += 1
                rdpRenderLog.error("纹理与远程帧尺寸不一致：texture=\(texture.width)×\(texture.height) frame=\(w)×\(h)")
            }

            if textureFreshlyRebuilt {
                // 修复 1（审计报告 E）：纹理重建后的当帧强制全量上传 staging。
                // makeTexture 分配的内存未定义——若首帧只 replace 部分脏区，
                // 未覆盖区域显示哨兵色（品红，v0.28.22 真机 frame-1 实证仅覆盖
                // 66.5%）。staging 为全量缓冲（realloc 零页 + 已收到的真实画面），
                // 一次整帧 replace 保证纹理无未定义内存；后续帧恢复脏区增量。
                // 生命周期：staging 由引擎持有，本闭包在 frameMutex 锁内执行，
                // desktopResize 的 realloc 同锁互斥——上传期间缓冲稳定。
                // 像素一致性：bgra8Unorm == BGRA32 字节序，bytesPerRow = stride。
                texture.replace(region: MTLRegionMake2D(0, 0, Int(w), Int(h)), mipmapLevel: 0,
                                withBytes: base, bytesPerRow: Int(stride))
                updatedPixels = Int(w) * Int(h)
                textureFreshlyRebuilt = false
                fullUploadThisFrame = true
                debugFullFrameUploads += 1
            } else {
                // 脏区增量 replace（BGRA 直拷，无转码——GDI 输出即 bgra8Unorm 布局）
                for r in rects {
                    let x = max(0, Int(r.x)), y = max(0, Int(r.y))
                    let rw = min(Int(r.w), Int(w) - x), rh = min(Int(r.h), Int(h) - y)
                    guard rw > 0, rh > 0 else { continue }
                    let rowBytes = stride
                    let region = MTLRegionMake3D(x, y, 0, rw, rh, 1)
                    let offset = (y * Int(rowBytes)) + (x * 4)
                    texture.replace(region: region, mipmapLevel: 0,
                                    withBytes: base + offset, bytesPerRow: Int(rowBytes))
                    updatedPixels += rw * rh
                }
                if updatedPixels > 0 { debugPartialUploads += 1 }
            }

            // v0.28.35 诊断升级：前 10 帧（首秒）+ 之后每 10s 一帧（时间轴模式，
            // 封顶 22）——登录静默期后的缓冲内容（黑/登录动画/桌面）入档
            if RDPMetalView.frameDumpEnabled, dumpFrameSeq < 22 {
                let now = Date()
                let early = dumpFrameSeq < 10
                let timed = dumpLastDate.map { now.timeIntervalSince($0) >= 10.0 } ?? true
                if early || timed {
                    dumpLastDate = now
                    dumpFrame(base: base, width: Int(w), height: Int(h), strideBytes: Int(stride),
                              rects: rects, updatedPixels: updatedPixels)
                }
            }

            // 截图/录屏：只读取本帧 staging（已在锁内），不启用外部抓屏。
            if updatedPixels > 0 {
                onFrameCaptured?(base, Int(w), Int(h), Int(stride))
            }
        }

        if RDPMetalView.frameDumpEnabled {
            let ms = Date().timeIntervalSince(consumeStart) * 1000
            logPipelineEvent("consume desktop=\(frameDesktopW)x\(frameDesktopH) "
                             + "stride=\(frameStride) rects=\(frameRectCount) "
                             + "updated=\(updatedPixels) fullUpload=\(fullUploadThisFrame) "
                             + "ms=\(String(format: "%.2f", ms))")
        }
        if updatedPixels > 0 {
            lastConsumeRectCount = frameRectCount
            lastConsumeArea = updatedPixels
            lastConsumeTime = CACurrentMediaTime()
            activeDiagFrame = frameId
            let waitMs = (lastConsumeTime - consumeMono) * 1000
            engine.diag("swift_take",
                        "{\"frame\":\(frameId),\"rects\":\(frameRectCount),"
                        + "\"bounds\":\"\(frameRectSummary)\","
                        + "\"in_flight\":\(inFlightDraws.value),"
                        + "\"area\":\(updatedPixels),\"wait_ms\":\(String(format: "%.3f", waitMs)),"
                        + "\"total_ms\":\(String(format: "%.3f", (CACurrentMediaTime() - consumeMono) * 1000)),"
                        + "\"desktop\":\"\(frameDesktopW)x\(frameDesktopH)\"}")
            repaintLog("take rects=\(frameRectCount) areaPx=\(updatedPixels) "
                       + "desktop=\(frameDesktopW)x\(frameDesktopH)")
            scheduleDraw()
            recordStats(pixels: updatedPixels)
        } else {
            engine.diag("swift_take_empty",
                        "{\"frame\":\(frameId),\"wait_ms\":\(String(format: "%.3f", (CACurrentMediaTime() - consumeMono) * 1000))}")
        }
    }

    // 修复 1 状态：重建后首帧全量上传标志（见 consumeFrame）；测试观测计数
    private var textureFreshlyRebuilt = false
    private(set) var debugFullFrameUploads = 0
    private(set) var debugPartialUploads = 0
    /// 因 GPU 在途而暂缓的上传次数（撕裂修复的观测点；脏区留在 Rust pending，
    /// 完成回调后重取，不是丢帧）。
    private(set) var debugDeferredUploads = 0
    /// 是否有「因在途采样而被推迟」的上传等待补齐（完成回调据此选择 consume 而非纯 draw）。
    private var deferredUploadPending = false
    /// v0.28.37：首帧分辨率同步标志（每视图实例一次）

    /// v0.28.39：纹理尺寸与远程帧尺寸不一致次数（验收不变量观测点）
    private(set) var debugTextureSizeMismatch = 0

    // MARK: - 帧转储诊断（TERMFLOW_RDP_FRAMEDUMP=1；目录 ~/Desktop/termflow-rdp-dump）

    private static var frameDumpEnabled: Bool {
        ProcessInfo.processInfo.environment["TERMFLOW_RDP_FRAMEDUMP"] == "1"
    }
    /// 重绘质量诊断开关（TERMFLOW_RDP_REPAINT_LOG=1）：C 层写文件，本层写统一日志
    private static var repaintLogEnabled: Bool {
        ProcessInfo.processInfo.environment["TERMFLOW_RDP_REPAINT_LOG"] == "1"
    }
    private func repaintLog(_ message: @autoclosure () -> String) {
        guard RDPMetalView.repaintLogEnabled else { return }
        let text = message()
        rdpRenderLog.info("repaint \(text, privacy: .public)")
    }
    /// 最近一次取帧的脏区规模与取帧时刻（诊断：取帧→提交→GPU→呈现）
    private var lastConsumeRectCount = 0
    private var lastConsumeArea = 0
    private var lastConsumeTime: CFTimeInterval = 0
    /// DIAG-02：每次取帧分配本地 frame 序号（用于 Swift/Metal 事件关联；
    /// 不是 RDPGFX frameId——当前 GDI 路径没有协议帧号）
    private var diagFrameSeq: UInt64 = 0
    private var activeDiagFrame: UInt64 = 0
    private var dumpFrameMetaNote = ""
    private var dumpFrameSeq = 0
    /// v0.28.35 时间轴模式：前 10 帧后改为每 10s 一帧（至 22 帧封顶）——
    /// 登录期过后缓冲里到底有什么（桌面/登录动画/纯黑）的直接证据；
    /// 帧内容统计（非黑占比）随帧写入 pipeline-stats 供快速判读
    private var dumpLastDate: Date?

    /// 阶段诊断流水（修复 1 验证面，FRAMEDUMP 模式）：每次 consume/draw 一行追加，
    /// 记录时间戳、尺寸、成功状态与耗时——黑屏问题独立验证的数据源
    /// （协议层更新到达=解码/合成链、纹理更新、Drawable Present 各阶段）。
    private static let pipelineStamp: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private func logPipelineEvent(_ line: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/termflow-rdp-dump", isDirectory: true)
        let ts = RDPMetalView.pipelineStamp.string(from: Date())
        let row = "\(ts) \(line)\n"
        let url = dir.appendingPathComponent("pipeline-stats.txt")
        if let handle = try? FileHandle(forWritingTo: url) {
            _ = try? handle.seekToEnd()
            _ = try? handle.write(contentsOf: Data(row.utf8))
            try? handle.close()
        } else {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? Data(row.utf8).write(to: url)
        }
    }

    private func dumpFrame(base: UnsafePointer<UInt8>, width: Int, height: Int,
                           strideBytes: Int, rects: [TFRDPRect], updatedPixels: Int) {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/termflow-rdp-dump", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            dumpFrameSeq += 1
            let stem = "frame-\(dumpFrameSeq)-\(width)x\(height)"
            // raw BGRA32 全量（w*h*4 字节）
            var data = Data(capacity: width * height * 4)
            for row in 0..<height {
                data.append(base + row * strideBytes, count: width * 4)
            }
            try data.write(to: dir.appendingPathComponent("\(stem).bgra"))
            // v0.28.35：帧内容统计（非黑占比/主色）——时间轴帧快速判读
            //（黑 = R+G+B<24；采样足以判断整体形态）
            var nonBlack = 0, samples = 0
            var topColors: [UInt32: Int] = [:]
            let rowStep = max(1, strideBytes * 8)
            let colStep = max(4, width / 160) * 4
            for rowOffset in Swift.stride(from: 0, to: height * strideBytes, by: rowStep) {
                for col in Swift.stride(from: 0, to: width * 4, by: colStep) {
                    guard rowOffset + col + 3 < data.count else { continue }
                    let i = rowOffset + col
                    let b = Int(data[i]), g = Int(data[i + 1]), r = Int(data[i + 2])
                    if b + g + r >= 24 { nonBlack += 1 }
                    samples += 1
                    let key = UInt32(data[i]) | UInt32(data[i + 1]) << 8 | UInt32(data[i + 2]) << 16
                    topColors[key, default: 0] += 1
                }
            }
            let ratio = samples > 0 ? Double(nonBlack) / Double(samples) : 0
            let top3 = topColors.sorted { $0.value > $1.value }.prefix(3).map { pair -> String in
                // v0.28.36：直接打印 key（= b|g<<8|r<<16 → %06X 即真实 #RRGGBB）。
                // 旧格式化把通道重排成 [g][r][r] 且丢失 B 通道——暗蓝登录屏
                //（BGRA 156,90,0 → 真色 #005A9C）被显示成 #5A0000，误导排查
                return String(format: "#%06X(%d)", pair.key, pair.value)
            }
            logPipelineEvent("dump \(stem) nonBlack=\(String(format: "%.1f%%", ratio * 100)) "
                             + "colors=\(top3.joined(separator: " "))")
            // 元数据：时间戳/尺寸/stride/脏区/渲染状态（读回时直接对照）
            var meta = """
            at: \(RDPMetalView.pipelineStamp.string(from: Date()))
            seq: \(dumpFrameSeq)
            note: \(dumpFrameMetaNote)
            desktop: \(width)x\(height)  stride: \(strideBytes)  expectedBytes: \(width * height * 4)
            rectsThisFrame: \(rects.count)  updatedPixels: \(updatedPixels)  coverRatio: \(Double(updatedPixels) / Double(width * height))
            rectList:
            """
            for r in rects { meta += "  x=\(r.x) y=\(r.y) w=\(r.w) h=\(r.h)\n" }
            meta += """
            viewBounds: \(bounds.size)
            layerDrawableSize: \(metalLayer.drawableSize)
            layerBounds: \(metalLayer.bounds)
            backingScale: \(window?.backingScaleFactor ?? 1)
            """
            try meta.write(to: dir.appendingPathComponent("\(stem).txt"), atomically: true,
                           encoding: .utf8)
            dumpFrameMetaNote = ""
            rdpRenderLog.notice("帧转储已写入 Desktop/termflow-rdp-dump/\(stem, privacy: .public)")
        } catch {
            rdpRenderLog.error("帧转储失败：\(error.localizedDescription, privacy: .public)")
        }
    }

    private func rebuildTexture(width: Int, height: Int) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead]
        texture = device.makeTexture(descriptor: descriptor)
        lastDesktopSize = CGSize(width: width, height: height)
        // v0.28.26：drawable 尺寸不再绑定桌面像素——由 draw() 按视图 backing 尺寸
        // 管理（letterbox 全部在 shader 内完成，Metal 层覆盖整个视图）
        needsDisplay = true
    }

    // MARK: - 帧调度与拆除（TF-NETCATTY-RDP-QUALITY-01）
    //
    // 三层防止「断开后仍在逐步刷新 / 帧队列无限增长」：
    // 1. C 层 EndPaint 通知合并（一次未消费前不再回调，最新帧优先）；
    // 2. 本层脏区合并后最多按 60Hz 提交一次 draw（同一轮 RunLoop 的多帧只画一次）；
    // 3. GPU 在途 ≤ 2 帧——超过则记 needsRedraw，等完成回调后再补一帧，
    //    不把 command buffer 排成无限队列（输入路径不经过此队列，不受影响）。
    // 拆除时（dismantleNSView）解除帧回调并停掉合成帧定时器；已在 GPU 中的
    // command buffer 由 Metal 自行完成（纹理/队列由 ARC 保活），不阻塞、不销毁对象。

    private final class InFlightCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var value: Int { lock.lock(); defer { lock.unlock() }; return count }
        func increment() { lock.lock(); count += 1; lock.unlock() }
        func decrement() -> Int { lock.lock(); defer { lock.unlock() }; count -= 1; return count }
    }

    private let inFlightDraws = InFlightCounter()
    private var lastPresentTime: CFTimeInterval = 0
    private var needsRedraw = false
    /// drawable/编码器瞬时不可用时的有界重试（最多 ~1s，避免隐藏窗口空转）。
    private var drawableRetryScheduled = false
    private var drawableRetryCount = 0
    private let drawableRetryLimit = 60
    /// 窗口不可见（最小化/隐藏/切到其他 Space）：只更新纹理，不提交 GPU 呈现。
    /// 恢复可见时若有 needsRedraw 立即补绘最新一帧。
    private var isOccluded = false

    // TF-RDP-REPAINT-QUALITY-01：批次呈现（不是固定 50/100ms 节流）。
    // 规则：
    // - 持续更新（间隔 < 50ms）视为一个「突发」，突发开始后 60ms 内做批次呈现；
    // - 批次内等 8ms 静默，或最迟距突发起点 24ms 就提交（上限，避免累积延迟）；
    // - 突发窗口过后回到 60Hz 上限的常规呈现，持续动画不会被压到低帧率；
    // - 输入路径完全独立，呈现等待不影响键鼠投递。
    private var pendingPresentation = false
    private var presentationWorkItem: DispatchWorkItem?
    private var burstStartTime: CFTimeInterval = 0
    private var lastFrameUpdateTime: CFTimeInterval = 0
    private let presentationQuietGap: CFTimeInterval = 0.008
    private let presentationBurstWindow: CFTimeInterval = 0.060
    private let presentationBurstCap: CFTimeInterval = 0.024
    private let presentationFrameInterval: CFTimeInterval = 1.0 / 60.0

    /// 合并绘制：批次内静默 8ms 或最迟 24ms 提交一次；突发窗口后按 60Hz。
    private func scheduleDraw() {
        guard !isTornDown, !engine.isClosed else { return }
        if isOccluded {
            needsRedraw = true
            return
        }
        if pendingPresentation {
            engine.recordDrawCoalesced()
            engine.diag("swift_batch_merge",
                        "{\"frame\":\(activeDiagFrame),\"pending\":1}")
        }
        let now = CACurrentMediaTime()
        let gap = now - lastFrameUpdateTime
        if gap > 0.050 || burstStartTime == 0 {
            burstStartTime = now
        }
        lastFrameUpdateTime = now
        pendingPresentation = true

        var target = max(now, lastPresentTime + presentationFrameInterval)
        let burstAge = now - burstStartTime
        if burstAge < presentationBurstWindow {
            let quietTarget = now + presentationQuietGap
            let burstCap = burstStartTime + presentationBurstCap
            target = max(target, min(quietTarget, burstCap))
            if now >= burstCap { target = now }
        }
        schedulePresentation(at: target)
        engine.diag("swift_draw_request",
                    "{\"frame\":\(activeDiagFrame),\"target_delay_ms\":\(String(format: "%.3f", max(0, target - now) * 1000)),"
                    + "\"pending\":1}")
    }

    private func schedulePresentation(at target: CFTimeInterval) {
        presentationWorkItem?.cancel()
        let delay = max(0, target - CACurrentMediaTime())
        if delay <= 0.0005 {
            presentationWorkItem = nil
            pendingPresentation = false
            draw()
            lastPresentTime = CACurrentMediaTime()
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.isTornDown, !self.engine.isClosed else { return }
            self.presentationWorkItem = nil
            self.pendingPresentation = false
            self.draw()
            self.lastPresentTime = CACurrentMediaTime()
            // draw 因在途上限/遮挡跳过时 needsRedraw 已置位，由完成回调或可见事件补绘
        }
        presentationWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// 视图拆除：解除本视图的帧回调、停止合成帧、释放纹理引用。
    /// 不调用 pthread/GPU 等待——在途 command buffer 会自行完成。
    func shutdown() {
        guard !isTornDown else { return }
        isTornDown = true
        engine.diag("swift_shutdown", "{\"frame\":\(activeDiagFrame)}")
        presentationWorkItem?.cancel()
        presentationWorkItem = nil
        pendingPresentation = false
        needsRedraw = false
#if DEBUG
        synthTimer?.invalidate()
        synthTimer = nil
#endif
        engine.detachRenderConsumer(consumerToken)
        texture = nil
        needsRedraw = false
    }

    /// drawable 瞬时不可用时按 60Hz 有界重试；成功后计数归零。
    /// 视图尺寸为 0 / 遮挡 / 已拆除时不重试——等 layout 或可见性事件触发。
    private func scheduleDrawableRetry() {
        guard !drawableRetryScheduled, drawableRetryCount < drawableRetryLimit else { return }
        drawableRetryScheduled = true
        drawableRetryCount += 1
        DispatchQueue.main.asyncAfter(deadline: .now() + presentationFrameInterval) { [weak self] in
            guard let self else { return }
            self.drawableRetryScheduled = false
            guard !self.isTornDown, !self.engine.isClosed, !self.isOccluded,
                  self.window?.isVisible == true,
                  self.bounds.width > 0, self.bounds.height > 0 else { return }
            self.scheduleDraw()
        }
    }

    private func draw() {
        // 已拆除/已断开：不再取 drawable、不再提交（GPU 在途帧自行收尾）
        if isTornDown {
            engine.diag("swift_draw_skip", "{\"reason\":\"torn_down\"}")
            return
        }
        guard !engine.isClosed else { return }
        if isOccluded {
            // 隐藏/最小化降负载：staging 与纹理已是最新，仅跳过 GPU 呈现
            needsRedraw = true
            engine.recordFrameDroppedHidden()
            engine.diag("swift_draw_skip", "{\"reason\":\"occluded\"}")
            return
        }
        // v0.28.37：层几何交还 AppKit 管理（layer-backed 视图标准契约，MTKView 同款）。
        // 此前 draw() 每帧手动改写 layer.position=(w/2,h/2)——该值仅当视图恰在父层
        // 原点 (0,0) 时成立：主窗口 RDP 视图上方有工具栏，真实中心带偏移且涉及
        // 翻转坐标换算，手动改写把层压偏。v0.28.36 渲染打通后表现为「画面未正确
        // 落在窗口内」；并一并解释品红/黑块时代「块覆盖工具栏+右侧、随面板布局
        // 移动」的 footprint（独立窗口视图在原点、无偏移 → 该处块消失）。
        // AppKit 在布局时同步 layer 几何；本层仅继续管理 contentsScale 与
        // drawableSize（视图 backing 像素；letterbox 全部在 shader 内）。
        let backingScale = window?.backingScaleFactor ?? 2
        metalLayer.contentsScale = backingScale
        let boundsSize = bounds.size
        let targetDrawableSize = CGSize(width: boundsSize.width * backingScale,
                                         height: boundsSize.height * backingScale)
        if boundsSize.width > 0, boundsSize.height > 0,
           metalLayer.drawableSize != targetDrawableSize {
            metalLayer.drawableSize = targetDrawableSize
        }

        // 背压：GPU 在途超过 2 帧就等待完成回调，不排队更多 command buffer。
        // needsRedraw 保证「最新画面」在完成后再补一次（不丢最终状态）。
        guard inFlightDraws.value < 2 else {
            needsRedraw = true
            engine.recordFrameDroppedInFlight()
            engine.diag("swift_draw_skip",
                        "{\"reason\":\"in_flight\",\"in_flight\":\(inFlightDraws.value)}")
            return
        }

        guard let queue = commandQueue, let pipeline, let texture else {
            engine.diag("swift_draw_skip", "{\"reason\":\"resources_nil\"}")
            return
        }
        guard let drawable = metalLayer.nextDrawable() else {
            // drawable 临时不可用（窗口切换/全屏/尺寸重建）。必须记录待重绘并重试，
            // 否则这一帧永久丢失，直到下一次远端更新才恢复（表现为画面停住）。
            needsRedraw = true
            engine.diag("swift_draw_skip", "{\"reason\":\"drawable_nil\"}")
            scheduleDrawableRetry()
            return
        }
        drawableRetryCount = 0
        engine.diag("metal_drawable",
                    "{\"frame\":\(activeDiagFrame),\"w\":\(drawable.texture.width),"
                    + "\"h\":\(drawable.texture.height)}")
        let drawStart = Date()

        let desc = MTLRenderPassDescriptor()
        if let color = desc.colorAttachments[0] {
            color.texture = drawable.texture
            color.loadAction = .clear
            color.storeAction = .store
            color.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        }

        guard let buffer = queue.makeCommandBuffer(),
              let encoder = buffer.makeRenderCommandEncoder(descriptor: desc) else {
            if RDPMetalView.frameDumpEnabled { logPipelineEvent("draw failed (commandBuffer/encoder nil)") }
            needsRedraw = true
            scheduleDrawableRetry()
            return
        }
        encoder.setRenderPipelineState(pipeline)
        encoder.setFragmentTexture(texture, index: 0)
        // shader letterbox 几何：桌面像素 + drawable 实际像素
        var geo = SIMD4<Float>(Float(texture.width), Float(texture.height),
                               Float(drawable.texture.width), Float(drawable.texture.height))
        encoder.setFragmentBytes(&geo, length: MemoryLayout<SIMD4<Float>>.stride, index: 0)
        // v0.28.38：画面缩放模式（0=Fit / 1=Fill / 2=100%）——本地呈现几何
        var modeFlag = Int32(zoomMode == .fill ? 1 : zoomMode == .original ? 2 : 0)
        encoder.setFragmentBytes(&modeFlag, length: MemoryLayout<Int32>.size, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        // v0.28.36 根因修复（黑屏定案）：渲染编码与 present/commit 必须在同一
        // command buffer。此前此处存在第二次 `guard let buffer = queue.makeCommandBuffer()`
        // （v0.28.25 db4c33dc 统计物化点重构引入的变量遮蔽）——含全部渲染指令的
        // buffer 从未 commit，present/commit 落在空 buffer 上：drawable 以未渲染
        // 状态直接上屏 → 自 v0.28.25 起 RDP 画面永久黑屏。证据链（v0.28.35 时间轴
        // 帧定案）：GDI/staging/纹理内是完整真实桌面（视觉确认桌面+任务栏+时钟）、
        // pipeline-stats 27 分钟持续 present=ok（空 buffer 轻松完成）、letterbox
        // 几何按帧取实时尺寸全部正确、DIAG2 实验窗口（单 buffer 写法）呈现正常——
        // 唯独渲染从未执行。与 DIAG2 实验写法对齐。
        // completedHandler 在 Metal 默认队列（非主线程）回调——尺寸等状态在闭包外
        // 捕获，避免跨线程读视图可变属性
        let texW = Int(lastDesktopSize.width), texH = Int(lastDesktopSize.height)
        let dwW = drawable.texture.width, dwH = drawable.texture.height
        scheduleDrawableReadback(buffer: buffer, drawable: drawable,
                                 framebufferOnly: metalLayer.framebufferOnly)
        inFlightDraws.increment()
        buffer.addCompletedHandler { [weak self] _ in
            guard let self else { return }
            let remaining = self.inFlightDraws.decrement()
            guard remaining == 0 else { return }
            Task { @MainActor [weak self] in
                guard let self, self.needsRedraw, !self.isTornDown, !self.engine.isClosed else { return }
                self.needsRedraw = false
                if self.deferredUploadPending {
                    // 先补上传被推迟的脏区，再绘制；否则会漏掉最新像素。
                    self.scheduleConsumeFrame()
                } else {
                    self.scheduleDraw()
                }
            }
        }
        buffer.addCompletedHandler { [weak self] _ in
            // drawable 已随 completion 归还；此处仅用于统计物化点
            guard let self, RDPMetalView.frameDumpEnabled else { return }
            let ms = Date().timeIntervalSince(drawStart) * 1000
            self.logPipelineEvent("draw present=ok texture=\(texW)x\(texH) "
                                  + "drawable=\(dwW)x\(dwH) commitMs=\(String(format: "%.2f", ms))")
        }
        let commitAt = CACurrentMediaTime()
        let submitRects = lastConsumeRectCount
        let submitArea = lastConsumeArea
        let submitFrame = activeDiagFrame
        let takeToSubmitMs = lastConsumeTime > 0 ? (commitAt - lastConsumeTime) * 1000 : -1
        buffer.addCompletedHandler { [weak self] buffer in
            guard let self else { return }
            let status = buffer.status
            let gpuObservedNs = DispatchTime.now().uptimeNanoseconds
            let gpuMs: Double? = buffer.gpuEndTime > buffer.gpuStartTime
                ? (buffer.gpuEndTime - buffer.gpuStartTime) * 1000 : nil
            let presented = drawable.presentedTime
            let presentedDelayMs = presented > 0 ? (presented - commitAt) * 1000 : -1
            Task { @MainActor [weak self] in
                guard let self, status == .completed,
                      !self.isTornDown, !self.engine.isClosed else { return }
                self.engine.recordFramePresented(gpuMs: gpuMs)
                self.engine.diag("metal_gpu_done",
                                 "{\"frame\":\(submitFrame),\"observed_ns\":\(gpuObservedNs),"
                                 + "\"gpu_ms\":\(gpuMs.map { String(format: "%.3f", $0) } ?? "null"),"
                                 + "\"status\":\"completed\"}")
                self.engine.diag("metal_present",
                                 "{\"frame\":\(submitFrame),"
                                 + "\"present_delay_ms\":\(presentedDelayMs >= 0 ? String(format: "%.3f", presentedDelayMs) : "null"),"
                                 + "\"presented_ns\":\(presented > 0 ? UInt64(presented * 1_000_000_000) : 0)}")
                self.repaintLog("present rects=\(submitRects) areaPx=\(submitArea) "
                                + "gpuMs=\(gpuMs.map { String(format: "%.2f", $0) } ?? "N/A") "
                                + "presentDelayMs=\(presentedDelayMs >= 0 ? String(format: "%.2f", presentedDelayMs) : "N/A")")
            }
        }
        buffer.present(drawable)
        buffer.commit()
        engine.recordFrameSubmitted()
        engine.diag("metal_submit",
                    "{\"frame\":\(submitFrame),\"rects\":\(submitRects),\"area\":\(submitArea),"
                    + "\"take_to_submit_ms\":\(takeToSubmitMs >= 0 ? String(format: "%.3f", takeToSubmitMs) : "null"),"
                    + "\"in_flight\":\(inFlightDraws.value)}")
        repaintLog("submit rects=\(submitRects) areaPx=\(submitArea) "
                   + "takeToSubmitMs=\(takeToSubmitMs >= 0 ? String(format: "%.2f", takeToSubmitMs) : "N/A") "
                   + "drawable=\(drawable.texture.width)x\(drawable.texture.height)")
    }

    // MARK: - drawable readback（TERMFLOW_RDP_READBACK=1；v0.28.36）

    /// 黑屏根因修复的像素级验证通道：把「已完成渲染的 drawable」blit 到私有 staging
    /// 纹理后读回内容统计，把 present=ok 从时序断言升级为像素断言（v0.28.25-35
    /// 期间「present=ok」空统计+纹理级断言掩盖了渲染从未 commit 的缺陷整整十个
    /// 版本）。blit 与渲染同一 command buffer（staging 为自有纹理——不与 CA 的
    /// drawable 回收池竞态，30/60fps 场景安全）。
    /// 节流：前 3 帧逐次 + 之后每 30s 一次，封顶 12 次；与 FRAMEDUMP 同开时
    /// seq 1/4 额外落盘完整 BGRA（视觉判读，避免单开时污染转储目录）；
    /// framebufferOnly=true 时纹理不可读——跳过并记录原因。
    private static var drawableReadbackEnabled: Bool {
        ProcessInfo.processInfo.environment["TERMFLOW_RDP_READBACK"] == "1"
    }

    struct DrawableReadbackResult {
        let seq: Int
        let width: Int
        let height: Int
        let nonBlackRatio: Double
        let topColors: [String]
    }

    /// 结果交接盒：completedHandler 于 Metal 队列回调，测试/主线程经此轮询
    private final class ReadbackBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: DrawableReadbackResult?
        func set(_ value: DrawableReadbackResult) {
            lock.lock(); stored = value; lock.unlock()
        }
        func get() -> DrawableReadbackResult? {
            lock.lock(); defer { lock.unlock() }; return stored
        }
    }
    private let readbackBox = ReadbackBox()
    private var readbackSeq = 0
    private var readbackLastDate: Date?
    /// v0.28.38：画面模式切换后强制一次读回（模式几何验证/测试判别）
    private var readbackLastZoomMode: RDPGeometryMath.ZoomMode?

    /// 测试观测点：最近一次 drawable readback 结果（nil=通道未触发）
    var lastDrawableReadback: DrawableReadbackResult? { readbackBox.get() }

    private func scheduleDrawableReadback(buffer: MTLCommandBuffer, drawable: CAMetalDrawable,
                                           framebufferOnly: Bool) {
        guard RDPMetalView.drawableReadbackEnabled else { return }
        let now = Date()
        let early = readbackSeq < 3
        let timed = readbackLastDate.map { now.timeIntervalSince($0) >= 30.0 } ?? true
        // v0.28.38：画面缩放模式切换（Fit/Fill/100%）后强制读回一次——
        // 模式几何的像素级验证与单测判别（切换为低频用户操作，不触发节流风暴）
        let modeChanged = readbackLastZoomMode != zoomMode
        guard early || timed || modeChanged, readbackSeq < 12 else { return }
        readbackLastZoomMode = zoomMode
        readbackLastDate = now
        readbackSeq += 1
        let seq = readbackSeq
        guard !framebufferOnly else {
            logPipelineEvent("readback seq=\(seq) skipped (framebufferOnly=true 禁止 getBytes)")
            return
        }
        let w = drawable.texture.width, h = drawable.texture.height
        // 安全读回：drawable 纹理在 present 后由 CAMetalLayer 回收复用——在
        // completedHandler 内直接 getBytes(drawable) 与回收池存在竞态（合成帧
        // 30fps / 真机 60fps 突发下可触发 Metal 违规）。改为在同一 command buffer
        // 内 blit 到私有 staging 纹理（渲染 pass 先写、blit pass 后读，单 buffer
        // 内顺序保证依赖），回调只读自有的 staging——与 CA 回收完全解耦。
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        guard let staging = device.makeTexture(descriptor: descriptor),
              let blit = buffer.makeBlitCommandEncoder() else {
            logPipelineEvent("readback seq=\(seq) skipped (staging/blit 创建失败)")
            return
        }
        blit.copy(from: drawable.texture, sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: w, height: h, depth: 1),
                  to: staging, destinationSlice: 0, destinationLevel: 0,
                  destinationOrigin: MTLOrigin(x: 0, y: 0, z: 0))
        blit.endEncoding()
        buffer.addCompletedHandler { [weak self] _ in
            guard let self else { return }
            var bytes = [UInt8](repeating: 0, count: w * h * 4)
            bytes.withUnsafeMutableBytes { raw in
                staging.getBytes(raw.baseAddress!, bytesPerRow: w * 4,
                                 from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
            }
            // 统计采样密度与 dumpFrame 一致（行 ×1/8、列 ×width/160）
            var nonBlack = 0, samples = 0
            var topColors: [UInt32: Int] = [:]
            let stride = w * 4
            let rowStep = max(1, stride * 8)
            let colStep = max(4, w / 160) * 4
            for rowOffset in Swift.stride(from: 0, to: h * stride, by: rowStep) {
                for col in Swift.stride(from: 0, to: stride, by: colStep) {
                    let i = rowOffset + col
                    guard i + 3 < bytes.count else { continue }
                    let b = Int(bytes[i]), g = Int(bytes[i + 1]), r = Int(bytes[i + 2])
                    if b + g + r >= 24 { nonBlack += 1 }
                    samples += 1
                    let key = UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16
                    topColors[key, default: 0] += 1
                }
            }
            let ratio = samples > 0 ? Double(nonBlack) / Double(samples) : 0
            let top3 = topColors.sorted { $0.value > $1.value }.prefix(3).map { pair -> String in
                // key = b|g<<8|r<<16 → %06X 即真实 #RRGGBB（与 dumpFrame 修正后同规约）
                String(format: "#%06X(%d)", pair.key, pair.value)
            }
            // 全量落盘仅在与 FRAMEDUMP 同开（真机诊断组合）
            if (seq == 1 || seq == 4), RDPMetalView.frameDumpEnabled {
                let dir = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Desktop/termflow-rdp-dump", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let stem = "drawable-\(seq)-\(w)x\(h)"
                try? Data(bytes).write(to: dir.appendingPathComponent("\(stem).bgra"))
                self.logPipelineEvent("readback-dump seq=\(seq) \(stem).bgra 已落盘")
            }
            self.logPipelineEvent("readback seq=\(seq) drawable=\(w)x\(h) "
                                  + "nonBlack=\(String(format: "%.1f%%", ratio * 100)) "
                                  + "colors=\(top3.joined(separator: " "))")
            self.readbackBox.set(DrawableReadbackResult(seq: seq, width: w, height: h,
                                                        nonBlackRatio: ratio, topColors: Array(top3)))
        }
    }

    // MARK: - 性能观测

    /// 渲染诊断（测试观测点：纹理建立/绘制计数——离屏 CAMetalLayer 不可直接
    /// cacheDisplay 采 drawable，以管线内部计数为通过依据）
    struct RenderDiagnostics {
        var textureCreated: Bool
        var drawCount: Int
    }
    func renderDiagnostics() -> RenderDiagnostics {
        RenderDiagnostics(textureCreated: texture != nil, drawCount: frameCount)
    }

    /// 测试钩子（v0.28.21）：读回纹理指定行的原始字节（BGRA 顺序，width×4 字节）
    /// ——渲染管线像素级验证：合成帧写入的 B/G/R 分量必须原样落进纹理
    /// （若 stride/通道顺序/replace 区域有误将立刻暴露）
    func debugTextureRowBytes(y: Int) -> [UInt8]? {
        guard let texture, y >= 0, y < texture.height else { return nil }
        let w = texture.width
        var row = [UInt8](repeating: 0, count: w * 4)
        row.withUnsafeMutableBytes { raw in
            texture.getBytes(raw.baseAddress!, bytesPerRow: w * 4,
                             from: MTLRegionMake2D(0, y, w, 1), mipmapLevel: 0)
        }
        return row
    }

    private func recordStats(pixels: Int) {
        frameCount += 1
        let now = Date()
        if now.timeIntervalSince(lastStatsTime) >= 5.0 {
            let fps = Double(frameCount - lastStatsFrames) / now.timeIntervalSince(lastStatsTime)
            rdpRenderLog.notice("RDP 渲染统计：\(fps, format: .fixed(precision: 1)) fps")
            lastStatsTime = now
            lastStatsFrames = frameCount
        }
    }

    private let rdpRenderLog = os.Logger(subsystem: "com.termflow.mac", category: "rdp-render")

    // MARK: - 输入：鼠标（远程坐标 = 桌面像素坐标；bounds 与 drawable 同位）

    private var lastMouseLocation: NSPoint?

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        // 点击远程画面即取得键盘焦点（否则输入依赖窗口初始响应者链，切标签后可能丢失）
        window?.makeFirstResponder(self)
        // 输入法候选窗口锚点（视图坐标）
        imeAnchorPoint = convert(event.locationInWindow, from: nil)
        sendMouse(event, button: .left, down: true)
    }
    override func mouseUp(with event: NSEvent) { sendMouse(event, button: .left, down: false) }
    override func rightMouseDown(with event: NSEvent) { sendMouse(event, button: .right, down: true) }
    override func rightMouseUp(with event: NSEvent) { sendMouse(event, button: .right, down: false) }
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { sendMouse(event, button: .middle, down: true) }
    }
    override func otherMouseUp(with event: NSEvent) {
        if event.buttonNumber == 2 { sendMouse(event, button: .middle, down: false) }
    }
    override func mouseMoved(with event: NSEvent) { sendMouse(event, button: nil, down: false) }
    override func mouseDragged(with event: NSEvent) { sendMouse(event, button: .left, down: true) }
    override func rightMouseDragged(with event: NSEvent) { sendMouse(event, button: .right, down: true) }
    override func otherMouseDragged(with event: NSEvent) {
        if event.buttonNumber == 2 { sendMouse(event, button: .middle, down: true) }
    }

    private enum MouseButton { case left, right, middle }

    private func sendMouse(_ event: NSEvent, button: MouseButton?, down: Bool) {
        // 远程坐标：视图坐标 → 桌面像素（bounds 原点左下、桌面原点左上——Y 翻转）
        let local = convert(event.locationInWindow, from: nil)
        let size = lastDesktopSize
        guard size.width > 0, size.height > 0, bounds.width > 0, bounds.height > 0 else { return }
        // v0.28.38：呈现逆映射与 shader 同模式（Fit/Fill/100%——点击位置必须
        // 与所见一致；100% 为 1:1 物理像素 → 逻辑点比例 = 1/backingScale）
        let backingScale = window?.backingScaleFactor ?? 2
        let fit: CGFloat
        switch zoomMode {
        case .fill: fit = max(bounds.width / size.width, bounds.height / size.height)
        case .original: fit = 1 / backingScale
        case .fit: fit = min(bounds.width / size.width, bounds.height / size.height)
        }
        let contentW = size.width * fit, contentH = size.height * fit
        let originX = (bounds.width - contentW) / 2, originY = (bounds.height - contentH) / 2
        let contentX = local.x - originX, contentY = local.y - originY
        let dx = contentX / fit, dy = contentY / fit
        guard dx >= 0, dx < size.width, dy >= 0, dy < size.height else { return }
        let remoteX = UInt32(dx), remoteY = UInt32(size.height - 1 - dy)

        var flags: UInt32 = 0
        switch button {
        case .left: flags = down ? (0x8000 | 0x1000) : 0x1000  // DOWN|BUTTON1 / BUTTON1
        case .right: flags = down ? (0x8000 | 0x2000) : 0x2000
        case .middle: flags = down ? (0x8000 | 0x4000) : 0x4000
        case nil: flags = 0x0800  // MOVE
        }
        engine.sendMouse(flags: flags, x: remoteX, y: remoteY)
        lastMouseLocation = local
    }

    // 拖拽出视图仍跟踪（远程悬停语义）
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds, options: [.activeAlways, .mouseMoved, .mouseEnteredAndExited],
            owner: self))
    }

    // MARK: - 输入：滚轮（垂直 + 水平）

    override func scrollWheel(with event: NSEvent) {
        let dy = event.scrollingDeltaY, dx = event.scrollingDeltaX
        guard dy != 0 || dx != 0 else { return }
        // delta → 每格 120 单位（Windows 滚轮刻度）
        func wheelFlags(delta: CGFloat, negativeFlag: UInt32) -> UInt32 {
            var f: UInt32 = 0x0200 | 0x00FF  // WHEEL | 默认刻度
            if delta < 0 { f |= negativeFlag }
            return f
        }
        if dy != 0 {
            engine.sendMouse(flags: wheelFlags(delta: dy, negativeFlag: 0x0100),
                             x: 0, y: 0)
        }
        if dx != 0 {
            // 水平滚轮（HWHEEL 0x0400；负向 = 左）
            var f: UInt32 = 0x0400 | 0x00FF
            if dx < 0 { f |= 0x0100 }
            engine.sendMouse(flags: f, x: 0, y: 0)
        }
    }

    // MARK: - 输入：键盘（Phase 3：scancode 直通 + NSTextInputClient/IME Unicode 路径）
    //
    // 路由（RDPKeymap 表外字符不再丢弃——Phase 3 补齐）：
    // 1. 带修饰组合（⌘/⌃/⌥/Fn）：直接 scancode——修饰键本身由 flagsChanged 差分发送；
    //    ⌘ 的目标键由映射模式决定（Mac 习惯 → Ctrl，Windows 物理位 → Win），⌥→Alt；
    //    IME 不处理这些组合，直发保证 Ctrl+C、Win+R 等远程快捷键可用（Phase 2
    //    已验收行为不变）；表外字符退 characters→Unicode。
    // 2. 无修饰：interpretKeyEvents 交输入法管理器——普通键经 insertText 收字符
    //    （ASCII 单字符与 characters 一致 → scancode 直通，保持服务器侧修饰组合）；
    //    IME 预编辑 setMarkedText 不发送，确认 insertText("汉字") → 逐 UTF-16 码元
    //    发 Unicode 键事件（VK_PACKET 注入）；
    //    功能/编辑键（Enter/Backspace/方向）走 doCommandBySelector → scancode。

    override var acceptsFirstResponder: Bool { true }

    private var markedText: String?
    private var pendingEvent: NSEvent?
    /// keyDown 走了 Unicode 路径的 keyCode（keyUp 抑制集合——防止对未按下的
    /// scancode 发孤立 release）
    private var unicodeDownedKeys: Set<UInt16> = []
    /// IME 候选窗口锚点（视图坐标，最近一次鼠标点击）
    private var imeAnchorPoint: NSPoint?

    /// 修饰键状态机（flagsChanged 差分发送；失焦/断开时 releaseAll）
    private var modifierState = RDPModifierState()

    private var keyboardMode: RDPKeymap.KeyboardMode {
        RDPKeymap.KeyboardMode(rawValue: TerminalSettings.shared.rdpKeyboardMode) ?? .macHabit
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        // IME 组合中：除 ⌘/⌃/⌥ 快捷组合外，所有键交给输入法管理器
        //（数字选词、方向、Esc、Backspace 不得作为 scancode 发往远端）
        if hasMarkedText(),
           mods.intersection([.command, .control, .option]).isEmpty {
            pendingEvent = event
            interpretKeyEvents([event])
            return
        }
        if mods.contains(.command) || mods.contains(.control)
            || mods.contains(.option) || mods.contains(.function) {
            if RDPKeymap.scancode(for: event.keyCode) != nil {
                engine.sendKey(down: true, keyCode: event.keyCode)
            } else if let chars = event.characters, !chars.isEmpty {
                sendUnicodeText(chars)
            }
            return
        }
        pendingEvent = event
        interpretKeyEvents([event])
    }

    override func keyUp(with event: NSEvent) {
        defer { pendingEvent = nil }
        if unicodeDownedKeys.remove(event.keyCode) != nil {
            return  // keyDown 已走 Unicode 路径（down/up 即时配对），不再发 scancode release
        }
        if RDPKeymap.scancode(for: event.keyCode) != nil {
            engine.sendKey(down: false, keyCode: event.keyCode)
        }
    }

    /// 修饰键：macOS 只通过 flagsChanged 通知修饰键变化（不产生 keyDown/keyUp），
    /// 这是 v0.28.45 之前修饰键完全丢失的根因。以当前 flags 推导的集合做差量同步
    /// （左右 Shift 交替不会留下卡住的远端键），目标键由映射模式决定、scancode 去重。
    override func flagsChanged(with event: NSEvent) {
        sendModifierEvents(modifierState.sync(
            pressed: Self.modifiers(from: event.modifierFlags),
            mode: keyboardMode))
    }

    private static func modifiers(from flags: NSEvent.ModifierFlags) -> Set<RDPKeymap.Modifier> {
        var pressed: Set<RDPKeymap.Modifier> = []
        if flags.contains(.shift) { pressed.insert(.shift) }
        if flags.contains(.control) { pressed.insert(.control) }
        if flags.contains(.option) { pressed.insert(.option) }
        if flags.contains(.command) { pressed.insert(.command) }
        return pressed
    }

    private func sendModifierEvents(_ events: [RDPModifierState.Event]) {
        for event in events {
            engine.sendKey(down: event.down, scancode: event.scancode)
        }
    }

    /// 释放全部已发送的修饰键（失焦 / 切标签 / 断开）
    private func releaseAllModifiers() {
        sendModifierEvents(modifierState.releaseAll())
    }

    /// 组合键/工具栏释放按键后恢复物理修饰键状态：只重发仍被记录为按下的键，
    /// 不制造新的按下状态（避免远端 Ctrl 卡住或误抬）。
    private func resyncModifiers() {
        sendModifierEvents(modifierState.reassert())
    }

    override func resignFirstResponder() -> Bool {
        releaseAllModifiers()
        markedText = nil
        pendingEvent = nil
        unicodeDownedKeys.removeAll()
        return super.resignFirstResponder()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil { releaseAllModifiers() }
        super.viewWillMove(toWindow: newWindow)
    }

    /// 逐 UTF-16 码元发 Unicode 键事件（含代理对成员——远程按 VK_PACKET 重组）
    private func sendUnicodeText(_ text: String) {
        for unit in text.utf16 {
            engine.sendUnicodeKey(down: true, codeUnit: unit)
            engine.sendUnicodeKey(down: false, codeUnit: unit)
        }
        if let code = pendingEvent?.keyCode {
            unicodeDownedKeys.insert(code)
        }
    }

    // MARK: NSTextInputClient（IME 支持）

    func insertText(_ insertString: Any, replacementRange: NSRange) {
        let text: String
        if let s = insertString as? String { text = s }
        else if let a = insertString as? NSAttributedString { text = a.string }
        else { return }
        guard !text.isEmpty else { return }
        defer { markedText = nil }

        // 鼠标点选候选词 / 输入法直接提交：没有待处理按键 → 只走 Unicode，
        // 修复旧实现「pendingEvent 为空就丢字」的问题
        guard let event = pendingEvent else {
            sendUnicodeText(text)
            return
        }

        // ASCII 单字符与事件 characters 一致且键位可映射 → scancode 直通
        //（服务器侧保持修饰组合语义——与 Phase 2 行为一致；组合提交不直通）
        if text.utf8.count == 1, text.count == 1,
           !hasMarkedText(),
           let chars = event.characters, chars == text,
           RDPKeymap.scancode(for: event.keyCode) != nil {
            engine.sendKey(down: true, keyCode: event.keyCode)
            return
        }
        // IME 确认文本 / 死键产物 / 表外字符 → Unicode 路径
        sendUnicodeText(text)
    }

    override func doCommand(by selector: Selector) {
        // 组合期间 Esc / Backspace / 方向键由输入法消费，不向远端发送
        //（否则远端会同时收到按键，出现重复删除/误关闭对话框）
        if hasMarkedText() { return }
        // AppKit 命令键（Enter/Backspace/Tab/方向/Delete 等在无 IME 时走此路径）
        guard let event = pendingEvent, RDPKeymap.scancode(for: event.keyCode) != nil else { return }
        engine.sendKey(down: true, keyCode: event.keyCode)
    }

    func hasMarkedText() -> Bool { markedText != nil }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        // IME 预编辑（拼音候选等）：本地显示于输入法窗口，不发送远程——
        // 用户确认后经 insertText 走 Unicode 路径
        if let s = string as? String { markedText = s }
        else if let a = string as? NSAttributedString { markedText = a.string }
        else { markedText = nil }
    }

    func unmarkText() { markedText = nil }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange,
                             actualRange: NSRangePointer?) -> NSAttributedString? { nil }

    func characterIndex(for point: NSPoint) -> Int { 0 }

    func markedRange() -> NSRange {
        guard let markedText else { return NSRange(location: NSNotFound, length: 0) }
        return NSRange(location: 0, length: markedText.utf16.count)
    }

    func selectedRange() -> NSRange { NSRange(location: NSNotFound, length: 0) }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        // 候选窗口锚定最近一次鼠标点击位置（远程光标坐标不可得时最接近真实输入点），
        // 未点击过则落在画面中心；坐标经视图 → 窗口 → 屏幕（含 Retina 与窗口缩放）
        guard let window else { return .zero }
        let anchor = imeAnchorPoint ?? NSPoint(x: bounds.midX, y: bounds.midY)
        let caret = NSRect(x: anchor.x, y: anchor.y, width: 2, height: 16)
        return window.convertToScreen(convert(caret, to: nil))
    }

    // MARK: - 画面缩放模式（v0.28.38：本地呈现层，不触碰远程分辨率）

    private(set) var zoomMode: RDPGeometryMath.ZoomMode = .fit

    /// Representable 在 make/updateNSView 时同步（TerminalSettings.rdpZoomMode 持久化）。
    /// 切换立即重绘（无新帧时也更新呈现几何）。
    func applyZoomMode(_ mode: RDPGeometryMath.ZoomMode) {
        guard mode != zoomMode else { return }
        zoomMode = mode
        redrawExistingTexture()
    }

    // MARK: - 尺寸变化 → 自动同步远端分辨率
    //
    // 产品要求：独立窗口与嵌入工作区都必须跟随窗口尺寸自动调整远端桌面。
    // 抖动抑制由 C 层完成（500ms 去抖 + 尺寸/缩放去重），这里只负责在
    // layout / frame / backingScale / 跨屏变化时上报最新目标。

    override func viewDidEndLiveResize() {
        requestDesktopResolution()
        redrawExistingTexture()
    }

    override func layout() {
        super.layout()
        requestDesktopResolution()
        // 全屏切换/窗口尺寸变化会重建 drawable；远端新尺寸到达前旧纹理仍有效，
        // 必须立即按新几何重绘，否则 drawable 是空的（黑屏/拉伸）直到下次远端更新。
        redrawExistingTexture()
    }

    /// SwiftUI 以 frame 驱动尺寸时 layout() 不保证被调用；frame 变化直接补发。
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        requestDesktopResolution()
        redrawExistingTexture()
    }

    /// 跨屏移动/缩放倍率变化（2x ↔ 1x）：dpi 与像素尺寸都要重算
    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        requestDesktopResolution()
        redrawExistingTexture()
    }

    /// 用现有纹理按当前视图几何重绘（不等待远端新帧）。
    private func redrawExistingTexture() {
        guard texture != nil, !isTornDown, !engine.isClosed else { return }
        needsRedraw = true
        scheduleDraw()
    }

    /// Representable updateNSView 入口：设置（缩放档/画面模式）变更后立即重算
    func refreshRemoteResolution() { requestDesktopResolution() }

    private func requestDesktopResolution() {
        guard bounds.width > 50, bounds.height > 50 else { return }
        let backingScale = window?.backingScaleFactor ?? 2
        let option = RDPGeometryMath.UIScaleOption(rawValue: TerminalSettings.shared.rdpUIScalePercent) ?? .auto
        let target = RDPGeometryMath.remoteTarget(logical: bounds.size,
                                                  backingScale: backingScale,
                                                  option: option,
                                                  maxDimension: TerminalSettings.shared.rdpDynamicMaxDimension)
        // 去重：与服务器当前桌面一致且缩放无未确认请求 → 跳过。
        // 服务器拒绝尺寸时（desktopSize 不更新），后续布局事件会再次上报。
        let currentSize = engine.desktopSize == .zero
            ? (engine.initialRemoteSize ?? .zero) : engine.desktopSize
        if target.size == currentSize,
           target.desktopScaleFactor == engine.uiScaleEffective,
           engine.uiScaleRequestPending == nil { return }
        engine.requestResize(target.size, uiScalePercent: target.desktopScaleFactor)
    }

    // MARK: - 跨显示器适配（v0.28.38：自动档缩放 = 当前屏 backingScale×100）

    /// 观察者令牌仅在主线程注册/移除（deinit 兜底）；NSView 生命周期在主线程——
    /// 按 TunnelSession 同款 nonisolated(unsafe) 惯例供 deinit 访问
    private nonisolated(unsafe) var screenChangeObserver: NSObjectProtocol?
    /// 窗口失焦时释放远程修饰键（避免 ⌘+Tab 等系统组合后远端 Ctrl 卡住）
    private nonisolated(unsafe) var windowKeyObserver: NSObjectProtocol?
    /// 窗口遮挡状态（最小化/隐藏/切 Space）：降负载，不提交 GPU 呈现
    private nonisolated(unsafe) var occlusionObserver: NSObjectProtocol?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer = screenChangeObserver {
            NotificationCenter.default.removeObserver(observer)
            screenChangeObserver = nil
        }
        if let observer = windowKeyObserver {
            NotificationCenter.default.removeObserver(observer)
            windowKeyObserver = nil
        }
        if let observer = occlusionObserver {
            NotificationCenter.default.removeObserver(observer)
            occlusionObserver = nil
        }
        guard let window else {
            // 无窗口（离屏渲染测试/尚未挂载）：不按遮挡处理，否则合成帧无法读回
            isOccluded = false
            return
        }
        // RDP 标签出现即接管键盘焦点（点击路径见 mouseDown）
        if window.firstResponder !== self {
            window.makeFirstResponder(self)
        }
        // 视图（重新）挂载到窗口：先从引擎暂存帧立即重绘一次，再按新窗口校正远端目标
        engine.requestRepaint()
        requestDesktopResolution()
        screenChangeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // 窗口移至其他显示器：backingScale 变化后重算远端尺寸/缩放
                self?.requestDesktopResolution()
            }
        }
        windowKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.releaseAllModifiers()
            }
        }
        // 隐藏/最小化/切 Space：不提交 GPU；恢复可见补绘最新帧。
        // 只有「窗口已在屏幕上但被遮挡/最小化」才算降负载；从未显示的离屏窗口
        // （渲染回归测试）仍允许正常提交。
        isOccluded = computeOccluded()
        occlusionObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateOcclusionState()
            }
        }
    }

    private func computeOccluded() -> Bool {
        guard let window, window.isVisible else { return false }
        return !window.occlusionState.contains(.visible)
    }

    private func updateOcclusionState() {
        let occluded = computeOccluded()
        guard occluded != isOccluded else { return }
        isOccluded = occluded
        if !occluded, needsRedraw {
            needsRedraw = false
            scheduleDraw()
        }
    }

    deinit {
        if let observer = screenChangeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = windowKeyObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = occlusionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        // 兜底：未走 dismantleNSView 也要解除本视图的帧通道（弱引用 + token 校验，
        // 不会误清后挂载的新视图）。
        MainActor.assumeIsolated {
            engine.detachRenderConsumer(consumerToken)
        }
    }
}
