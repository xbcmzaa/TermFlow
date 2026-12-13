import Testing
import SwiftUI
import AppKit
@testable import TermFlow

/// 设置页连续滑轨（TermFlowSlider）离屏渲染核对。
/// 只产出视觉证据，不改动任何设置语义。
@Suite(.serialized)
@MainActor
struct TermFlowSliderSnapshotTests {

    private static var windowKeepAlive: [NSWindow] = []

    @Test("终端设置 · 排版分组滑轨 深浅两版渲染")
    func renderTerminalTypography() throws {
        let size = CGSize(width: 900, height: 900)
        #if DEBUG
        SettingsView.debugInitialSection = .terminal
        SettingsView.debugInitialTerminalTab = .typography
        #endif
        defer {
            #if DEBUG
            SettingsView.debugInitialSection = nil
            SettingsView.debugInitialTerminalTab = nil
            #endif
        }

        let light = try #require(renderPNG(SettingsView(), size: size, scheme: .light), "浅色渲染失败")
        let dark = try #require(renderPNG(SettingsView(), size: size, scheme: .dark), "深色渲染失败")
        #expect(light.count > 8_000)
        #expect(dark.count > 8_000)

        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".temp/ui-verify", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? light.write(to: root.appendingPathComponent("settings-slider-light.png"))
        try? dark.write(to: root.appendingPathComponent("settings-slider-dark.png"))

        for window in Self.windowKeepAlive { window.contentView = nil }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }

    private func renderPNG<V: View>(_ view: V, size: CGSize, scheme: ColorScheme) -> Data? {
        _ = NSApplication.shared
        #if DEBUG
        // 设置页 prefers 跟随 settings.colorScheme，必须走进程内外观覆盖点
        let savedOverride = TerminalSettings.debugAppearanceOverride
        TerminalSettings.debugAppearanceOverride = scheme == .dark ? "dark" : "light"
        defer { TerminalSettings.debugAppearanceOverride = savedOverride }
        #endif
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.contentView = hosting
        window.setFrame(NSRect(origin: .zero, size: size), display: true)
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        Self.windowKeepAlive.append(window)
        return rep.representation(using: .png, properties: [:])
    }
}
