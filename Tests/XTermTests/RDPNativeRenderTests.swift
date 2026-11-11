import Testing
import AppKit
import SwiftUI
import Metal
@testable import XTerm
import XTermFreeRDP

/// Phase 2：RDP 原生渲染管线离屏验证（无需服务器/凭据）
/// Metal 管线编译 → 合成帧纹理 → blit → drawable 内容校验 → 截图存档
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
        let engine = RDPNativeEngine(config: config, username: "u", domain: nil,
                                     password: "p", fingerprint: nil,
                                     initialSize: CGSize(width: 640, height: 480))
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
        let engine = RDPNativeEngine(config: config, username: "u", domain: nil,
                                     password: "p", fingerprint: nil,
                                     initialSize: CGSize(width: 640, height: 480))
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
        let engine = RDPNativeEngine(config: config, username: "u", domain: nil,
                                     password: "p", fingerprint: nil,
                                     initialSize: CGSize(width: 640, height: 480))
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
}
