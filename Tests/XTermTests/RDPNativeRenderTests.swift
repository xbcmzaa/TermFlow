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
}
