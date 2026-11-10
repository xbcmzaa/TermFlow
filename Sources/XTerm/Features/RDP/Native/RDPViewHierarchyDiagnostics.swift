import AppKit
import SwiftUI

/// RDP 图层冲突专项诊断（任务书第一阶段/第三阶段通道）。
///
/// 两个环境变量开关（默认关、零行为变化）：
/// - TERMFLOW_RDP_LAYERDUMP=1：RDP 连接稳定后自动 dump 整窗 NSView/CALayer 层级
///   （frame/bounds/alpha/isOpaque/clipsToBounds/zPosition/背景 + CAMetalLayer
///   drawableSize/framebufferOnly），并经 dlsym CGWindowListCreateImage 自截全窗 PNG
///   （macOS 15 SDK 起该符号 obsoleted，二进制兼容仍可用——同 XTermApp 截图通道）。
///   落盘：~/Desktop/termflow-rdp-dump/view-hierarchy-<tag>-<时间戳>.txt / window-*.png
/// - TERMFLOW_RDP_HIDEGLASS：0=关闭（默认） 1=隐藏 GlobalToolbar 整行（按钮+容器+背景）
///   2=按钮保留但换非玻璃样式（隔离「玻璃渲染效应」与「按钮/容器遮挡」两种假设）
///
/// 红线（任务书）：不碰 RDPMetalView、FreeRDP、GDI、纹理上传逻辑——本文件只读
/// 层级与截图；开关只作用于 GlobalToolbar 按钮分支与 MainWorkspaceView 的工具栏显隐。
@MainActor
enum RDPViewHierarchyDiagnostics {

    static var layerDumpEnabled: Bool {
        ProcessInfo.processInfo.environment["TERMFLOW_RDP_LAYERDUMP"] == "1"
    }

    /// 0=关闭 1=隐藏工具栏整行 2=玻璃按钮降级为普通样式
    static var hideGlassMode: Int {
        Int(ProcessInfo.processInfo.environment["TERMFLOW_RDP_HIDEGLASS"] ?? "0") ?? 0
    }

    // MARK: - 层级 dump（只读）

    private static var dumpedTags: Set<String> = []

    /// dump 一 次（同 tag 幂等——重连/Tab 切换不重复刷屏）。延时 3s 等首帧与玻璃效果稳定。
    static func dumpWindowHierarchyOnce(tag: String, after seconds: TimeInterval = 3) {
        guard layerDumpEnabled, !dumpedTags.contains(tag) else { return }
        dumpedTags.insert(tag)
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            dumpAllWindows(tag: tag)
        }
    }

    private static func dumpAllWindows(tag: String) {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/termflow-rdp-dump", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        for (index, window) in NSApp.windows.enumerated() where window.isVisible {
            let label = window === NSApp.keyWindow ? "key" : "win\(index)"
            let base = "view-hierarchy-\(tag)-\(label)-\(stamp)"
            dump(window: window, to: dir, baseName: base)
        }
    }

    /// dump 单窗（internal：测试直调验证；写 view-hierarchy txt + 自截图 png）
    static func dump(window: NSWindow, to dir: URL, baseName: String) {
        let text = describe(window: window)
        let url = dir.appendingPathComponent("\(baseName).txt")
        if let data = text.data(using: .utf8) {
            try? data.write(to: url)
        }
        captureWindowPNG(window, to: dir.appendingPathComponent("\(baseName).png"))
    }

    /// 截图失败原因（诊断报告用）
    static var lastCaptureError: String?

    private static func describe(window: NSWindow) -> String {
        var out = ""
        out += "== NSWindow ==\n"
        let styleMask = String(window.styleMask.rawValue, radix: 16)
        out += "  title=\(window.title) frame=\(rectString(window.frame)) "
        out += "backingScale=\(window.backingScaleFactor) styleMask=0x\(styleMask) "
        out += "titlebarTransparent=\(window.titlebarAppearsTransparent) "
        out += "titleVisibility=\(window.titleVisibility.rawValue) opaque=\(window.isOpaque)\n"
        out += "  contentView: \(String(describing: window.contentView))\n\n"
        if let content = window.contentView {
            out += describe(view: content, depth: 0)
        }
        return out
    }

    private static func describe(view: NSView, depth: Int) -> String {
        let pad = String(repeating: "  ", count: depth + 1)
        var out = ""
        out += "\(pad)[V] \(className(view)) frame=\(rectString(view.frame)) "
        out += "bounds=\(rectString(view.bounds)) "
        out += "alpha=\(String(format: "%.2f", view.alphaValue)) "
        out += "opaque=\(view.isOpaque) clips=\(view.clipsToBounds) "
        out += "wantsLayer=\(view.wantsLayer) hidden=\(view.isHidden) "
        out += "acceptsFirst=\(view.acceptsFirstResponder)\n"

        if let layer = view.layer {
            out += "\(pad)  [L] \(className(layer)) frame=\(rectString(layer.frame)) "
            out += "bounds=\(rectString(layer.bounds)) "
            out += "zPos=\(String(format: "%.1f", layer.zPosition)) "
            out += "opacity=\(String(format: "%.2f", layer.opacity)) "
            out += "hidden=\(layer.isHidden) masksToBounds=\(layer.masksToBounds) "
            out += "contentsOpaque=\(layer.isOpaque) "
            out += "contentsGravity=\(layer.contentsGravity) "
            out += "bg=\(colorString(layer.backgroundColor))\n"
            if let metal = layer as? CAMetalLayer {
                out += "\(pad)      [CAMetalLayer] device=\(metal.device?.name ?? "nil") "
                out += "drawableSize=\(metal.drawableSize.width)x\(metal.drawableSize.height) "
                out += "framebufferOnly=\(metal.framebufferOnly) "
                out += "pixelFormat=\(metal.pixelFormat.rawValue)\n"
            }
        }
        for sub in view.subviews {
            out += describe(view: sub, depth: depth + 1)
        }
        return out
    }

    private static func className(_ anyObject: Any) -> String {
        String(describing: type(of: anyObject))
    }

    private static func rectString(_ rect: NSRect) -> String {
        "(x:\(fmt(rect.minX)), y:\(fmt(rect.minY)), w:\(fmt(rect.width)), h:\(fmt(rect.height)))"
    }

    private static func fmt(_ value: CGFloat) -> String {
        value == value.rounded() ? String(format: "%.0f", value) : String(format: "%.1f", value)
    }

    private static func colorString(_ color: CGColor?) -> String {
        guard let color, let comps = color.components else { return "nil" }
        let rgba = comps.prefix(4).map { String(format: "%.2f", $0) }.joined(separator: ",")
        return "(\(rgba))"
    }

    // MARK: - 自截图（dlsym CGWindowListCreateImage：macOS 15 SDK 符号 obsoleted，
    // 二进制兼容仍在；同 XTermAppDelegate 截图通道，自有窗口无需录屏权限）

    static func captureWindowPNG(_ window: NSWindow, to url: URL) -> Bool {
        lastCaptureError = nil
        guard window.windowNumber >= 0 else {
            lastCaptureError = "windowNumber 无效（\(window.windowNumber)）"
            return false
        }
        guard let handle = dlsym(dlopen(nil, RTLD_LAZY), "CGWindowListCreateImage") else {
            lastCaptureError = "dlsym 未找到 CGWindowListCreateImage"
            return false
        }
        typealias CreateImageFn = @convention(c) (CGRect, CGWindowListOption, CGWindowID,
                                                 CGWindowImageOption) -> CGImage?
        let create = unsafeBitCast(handle, to: CreateImageFn.self)
        // 屏幕全局矩形（左上原点）：窗口在左上原点坐标系的位置
        let screenFrame = NSScreen.screens.first(where: { $0.frame.intersects(window.frame) })?
            .frame ?? window.frame
        let globalTopY = screenFrame.maxY - window.frame.maxY
        let bounds = CGRect(x: window.frame.minX, y: globalTopY,
                            width: window.frame.width, height: window.frame.height)
        guard let image = create(bounds, CGWindowListOption(rawValue: 1 << 3),
                                 UInt32(window.windowNumber),
                                 [.bestResolution]) else {
            lastCaptureError = "window server 未合成窗口内容（app 未激活或窗口未上屏）"
            return false
        }
        let rep = NSBitmapImageRep(cgImage: image)
        guard let data = rep.representation(using: .png, properties: [:]) else {
            lastCaptureError = "PNG 编码失败"
            return false
        }
        guard data.count > 20_000 else {
            lastCaptureError = "编码 PNG 空/过小（\(data.count) 字节）"
            return false
        }
        try? data.write(to: url)
        return true
    }
}
