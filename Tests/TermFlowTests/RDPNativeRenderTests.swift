import Testing
import AppKit
import SwiftUI
import Metal
@testable import TermFlow

/// Phase 2：RDP 原生渲染管线离屏验证（无需服务器/凭据）
/// Metal 管线编译 → 合成帧纹理 → blit → drawable 内容校验 → 截图存档
///
/// `.serialized`：本套件各用例都要在主线程泵 RunLoop（合成帧 Timer 驱动），
/// 而同步 @MainActor 函数内的 RunLoop 泵会一直占住主执行器——并行跑会互相拖慢，
/// 并把同进程内其他主线程等待型用例（如启动器 5s 期限）拖到超时（v0.28.38 实测）。
@Suite(.serialized)
@MainActor
final class RDPNativeRenderTests {
    /// 直测 RDPMetalView（合成帧通道）：Metal 管线 + 纹理 + letterbox 绘制
    @Test("RDP Metal 渲染管线：合成帧 → 纹理 → drawable（离屏截图验证）")
    func syntheticFrameRenderPipeline() throws {
        setenv("TERMFLOW_RDP_SYNTH", "1", 1)
        defer { unsetenv("TERMFLOW_RDP_SYNTH") }

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = 1
        config.proto = .rdp
        let engine = RDPEngine(engine: RDPIronSessionEngine(
            config: config, username: "u", domain: nil,
            password: "p", fingerprint: nil,
            initialSize: CGSize(width: 640, height: 480)))
        let view = RDPMetalView(engine: engine)

        // 离屏窗口直接承载 RDPMetalView（绕过 RDPWorkspaceView 的 phase 分支——
        // 渲染管线验证与连接状态无关）
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        window.setFrame(NSRect(origin: .zero, size: CGSize(width: 720, height: 480)), display: true)
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(1.2))  // 合成帧 ≥30 帧流入
        window.displayIfNeeded()

        // 校验：纹理已建（1280×800 合成桌面）+ drawable 已采到内容
        let methods = view.renderDiagnostics()
        #expect(methods.textureCreated, "合成帧应已建立 MTLTexture")
        #expect(methods.drawCount > 0, "blit 至少执行一次（当前 \(methods.drawCount)）")

        // 离屏截图存档（CAMetalLayer 离屏 cacheDisplay 不采 drawable——用
        // 渲染统计与纹理校验作为通过依据；截图仅 UI 状态参考）
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 720, pixelsHigh: 480,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        if let rep {
            rep.size = CGSize(width: 720, height: 480)
            view.cacheDisplay(in: view.bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                let dir = URL(fileURLWithPath: ".temp/ui-verify", isDirectory: true)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try png.write(to: dir.appendingPathComponent("rdp-native-synth-frame.png"))
            }
        }
        engine.close()
    }

    /// v0.28.21：像素级通道验证——合成帧按 BGRA 写入（B=x 梯度、G=y 梯度、R=相位），
    /// 读回纹理字节必须原样呈现。堵上 Phase 2 渲染测试只数计数器、不验颜色的盲区：
    /// 通道顺序错乱（红蓝互换）会让"蓝色远程内容渲染成品红"且原测试无感知。
    @Test("RDP 渲染管线像素级通道验证：合成帧 B/G/R 布局（BGRA 直拷无重排）")
    func syntheticFrameChannelLayout() throws {
        setenv("TERMFLOW_RDP_SYNTH", "1", 1)
        defer { unsetenv("TERMFLOW_RDP_SYNTH") }

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = 1
        config.proto = .rdp
        let engine = RDPEngine(engine: RDPIronSessionEngine(
            config: config, username: "u", domain: nil,
            password: "p", fingerprint: nil,
            initialSize: CGSize(width: 640, height: 480)))
        let view = RDPMetalView(engine: engine)
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))  // 合成帧持续流入

        guard let row = view.debugTextureRowBytes(y: 80) else {
            Issue.record("纹理未建立——合成帧应已驱动 rebuildTexture")
            engine.close()
            return
        }

        // 采样非棋盘格点（(x/40 + y/40) 为奇数；y=80 → y/40=2），
        // 剔除移动亮条像素（合成帧亮条恒为 B=255,G=220,R=100 可判别）
        var checked = 0
        for x in stride(from: 20, to: 1280, by: 100) {
            guard (x / 40 + 2) % 2 == 1 else { continue }  // 棋盘格跳过
            let i = x * 4
            let b = row[i], g = row[i + 1], r = row[i + 2], a = row[i + 3]
            if b == 255 && g == 220 && r == 100 { continue }  // 亮条覆盖
            let expectB = Double(x) / 1280.0 * 255.0
            let expectG = 80.0 / 800.0 * 255.0
            #expect(abs(Int(b) - Int(expectB)) <= 2,
                    "x=\(x) B 通道值 \(b) 应为 x 梯度 \(Int(expectB))（红蓝互换/通道错乱）")
            #expect(abs(Int(g) - Int(expectG)) <= 2,
                    "x=\(x) G 通道值 \(g) 应为 y 梯度 \(Int(expectG))（行错位/stride 错误）")
            #expect(a == 255, "x=\(x) Alpha \(a) 应为 255")
            checked += 1
        }
        #expect(checked >= 4, "有效采样点不足（\(checked)）——亮条覆盖过多或棋盘判定失效")
        engine.close()
    }

    /// v0.28.36 回归锁：黑屏根因——draw() 中渲染编码与 present/commit 曾分属
    /// 两个 command buffer（v0.28.25 db4c33dc 变量遮蔽引入），含渲染指令的缓冲
    /// 从未 commit，drawable 以未渲染零页上屏。此前测试只验纹理内容与 drawCount
    ///（渲染从未执行的盲区），本测试读回已完成渲染的 drawable，断言呈现缓冲内
    /// 确有绘制内容——渲染指令必须真正提交并执行。若回归重现，nonBlackRatio≈0。
    @Test("RDP 渲染回归锁：drawable 读回必须包含渲染内容（渲染指令必须 commit）")
    func drawableReceivesRenderedContent() throws {
        setenv("TERMFLOW_RDP_SYNTH", "1", 1)
        defer { unsetenv("TERMFLOW_RDP_SYNTH") }
        setenv("TERMFLOW_RDP_READBACK", "1", 1)
        defer { unsetenv("TERMFLOW_RDP_READBACK") }

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = 1
        config.proto = .rdp
        let engine = RDPEngine(engine: RDPIronSessionEngine(
            config: config, username: "u", domain: nil,
            password: "p", fingerprint: nil,
            initialSize: CGSize(width: 640, height: 480)))
        let view = RDPMetalView(engine: engine)
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        window.setFrame(NSRect(origin: .zero, size: CGSize(width: 720, height: 480)), display: true)
        window.display()

        // 合成帧 30fps；readback 前 3 帧逐次——4s 内应有像素结果回流
        var result: RDPMetalView.DrawableReadbackResult?
        let deadline = Date().addingTimeInterval(4.0)
        while Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            if let r = view.lastDrawableReadback { result = r; break }
        }
        engine.close()

        guard let result else {
            Issue.record("drawable readback 未产生——合成帧未驱动 draw() 或离屏 nextDrawable 不可用（readback 通道未触发）")
            return
        }
        // 合成帧渐变+棋盘格近乎全非黑（1280×800 → 720×480 letterbox 后内容区占比
        // 仍 >90%）；未渲染的零页 drawable 非黑占比 ≈ 0——两态差异显著
        #expect(result.nonBlackRatio > 0.5,
                "drawable 应含渲染内容（渐变+棋盘格非黑占比应 >50%），实测 \(String(format: "%.1f%%", result.nonBlackRatio * 100))——渲染指令未提交或未绘制")
    }

    /// v0.28.38 画面缩放模式像素级验证：Fit/Fill/100% 三模式经 drawable readback
    /// 实测非黑覆盖率，与几何期望值逐模式对照（模式切换强制读回——见
    /// scheduleDrawableReadback 的 modeChanged 分支）。合成帧 1280×800，
    /// drawable 尺寸由 readback 结果自带（不依赖测试环境的 backingScale）。
    @Test("RDP 画面缩放模式：Fit/Fill/100% 呈现几何与期望覆盖率一致")
    func zoomModePresentationGeometry() throws {
        setenv("TERMFLOW_RDP_SYNTH", "1", 1)
        defer { unsetenv("TERMFLOW_RDP_SYNTH") }
        setenv("TERMFLOW_RDP_READBACK", "1", 1)
        defer { unsetenv("TERMFLOW_RDP_READBACK") }

        var config = SessionConfig()
        config.host = "127.0.0.1"
        config.port = 1
        config.proto = .rdp
        let engine = RDPEngine(engine: RDPIronSessionEngine(
            config: config, username: "u", domain: nil,
            password: "p", fingerprint: nil,
            initialSize: CGSize(width: 640, height: 480)))
        let view = RDPMetalView(engine: engine)
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.frame = NSRect(x: 0, y: 0, width: 720, height: 480)
        window.setFrame(NSRect(origin: .zero, size: CGSize(width: 720, height: 480)), display: true)
        window.display()

        // 期望非黑覆盖率：可见内容区 ∩ drawable / drawable 面积（模式几何同款公式）
        func expectedCoverage(mode: RDPGeometryMath.ZoomMode, w: Int, h: Int) -> Double {
            let texW = 1280.0, texH = 800.0
            let scale: Double
            switch mode {
            case .fit: scale = min(Double(w) / texW, Double(h) / texH)
            case .fill: scale = max(Double(w) / texW, Double(h) / texH)
            case .original: scale = 1.0
            }
            let cw = texW * scale, ch = texH * scale
            return min(Double(w), cw) * min(Double(h), ch) / (Double(w) * Double(h))
        }

        // 合成帧由主 RunLoop 的 Timer（30fps）驱动：短切片泵一次推进渲染，
        // 每切片后 await yield 交还 MainActor——本套件与其他 @MainActor 用例并行，
        // 长时间独占主线会让对方的秒级超时用例被饿死（v0.28.38 首轮实测：0.2s×长
        // 等待导致启动器/监控超时用例失败），故切 50ms 并让出执行权
        func pollReadback(afterSeq: Int, timeout: TimeInterval) -> RDPMetalView.DrawableReadbackResult? {
            let deadline = Date().addingTimeInterval(timeout)
            var latest: RDPMetalView.DrawableReadbackResult?
            var latestDate = Date()
            while Date() < deadline {
                if let r = view.lastDrawableReadback, r.seq > afterSeq, r.seq != latest?.seq {
                    // 模式切换与合成帧 Timer 可能同时产出读回：等序列安静下来再取，
                    // 避免把切换前的上一模式帧误判为当前模式（v0.28.38 实测竞态）。
                    latest = r
                    latestDate = Date()
                } else if latest != nil,
                          Date().timeIntervalSince(latestDate) >= 0.25 {
                    return latest
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            if let r = view.lastDrawableReadback, r.seq > afterSeq,
               r.seq >= (latest?.seq ?? r.seq) {
                return r
            }
            return latest
        }

        // ① 默认 Fit
        guard let fit = pollReadback(afterSeq: 0, timeout: 2) else {
            Issue.record("Fit 模式 readback 未产生")
            engine.close()
            return
        }
        // ② Fill：切换后立即重绘 + 强制读回
        view.applyZoomMode(.fill)
        guard let fill = pollReadback(afterSeq: fit.seq, timeout: 1.5) else {
            Issue.record("Fill 模式 readback 未产生（模式切换未触发强制读回）")
            engine.close()
            return
        }
        // ③ 100%：原始像素
        view.applyZoomMode(.original)
        guard let original = pollReadback(afterSeq: fill.seq, timeout: 1.5) else {
            Issue.record("100% 模式 readback 未产生（模式切换未触发强制读回）")
            engine.close()
            return
        }
        engine.close()

        let cases: [(String, RDPGeometryMath.ZoomMode, RDPMetalView.DrawableReadbackResult)] = [
            ("Fit", .fit, fit), ("Fill", .fill, fill), ("100%", .original, original),
        ]
        for (name, mode, result) in cases {
            let expected = expectedCoverage(mode: mode, w: result.width, h: result.height)
            #expect(abs(result.nonBlackRatio - expected) < 0.08,
                    "\(name) seq=\(result.seq) drawable=\(result.width)x\(result.height) 实测覆盖率 \(String(format: "%.1f%%", result.nonBlackRatio * 100)) 应与几何期望 \(String(format: "%.1f%%", expected * 100)) 一致（±8%）")
        }
        // 结构性判别（与覆盖率断言互补）：Fit 须有黑边（<100%）、Fill 须满铺（≈100%）
        #expect(fit.nonBlackRatio < 0.999, "Fit 保持比例必有 letterbox 黑边")
        #expect(fill.nonBlackRatio > 0.98, "Fill 填满视图覆盖率应 ≈100%")
    }
}
