import Foundation
import CoreGraphics
import RoyalVNCKit

// MARK: - 多显示器布局（TF-VNC-D4）
//
// 判定原则：**只认协议数据**。
// - 单个大 Framebuffer 不等于多显示器；必须由服务端在 ExtendedDesktopSize 中
//   返回的屏幕列表（数量 + 每屏矩形）来证明。
// - 屏幕矩形互相重叠、越界或尺寸非法时视为「布局不可信」，退回单 Framebuffer 展示，
//   不展示多显示器控制，也不把拼接后的图像当作真实布局。

/// 一块远端显示器（Framebuffer 像素坐标，左上原点）。
struct VNCScreenDescriptor: Equatable, Identifiable, Sendable {
    let id: UInt32
    /// 屏幕矩形（Framebuffer 像素）
    let frame: CGRect

    var sizeText: String { "\(Int(frame.width)) × \(Int(frame.height))" }
    var positionText: String { "(\(Int(frame.minX)), \(Int(frame.minY)))" }
}

/// 一次桌面布局快照（协议数据 + 可信度）。
struct VNCDesktopLayout: Equatable, Sendable {

    static let empty = VNCDesktopLayout(framebufferSize: .zero,
                                        screens: [],
                                        untrustedReason: nil)

    let framebufferSize: CGSize
    /// 服务端声明的屏幕列表（按协议顺序，不代表主屏）
    let screens: [VNCScreenDescriptor]
    /// 非 nil：布局不可信（重叠/越界/尺寸非法），不得展示多显示器控制
    let untrustedReason: String?

    var isTrustworthy: Bool { untrustedReason == nil && !screens.isEmpty }
    /// 可信且确实有多块屏。单个大 Framebuffer 不会被误判为多显示器。
    var isMultiMonitor: Bool { isTrustworthy && screens.count > 1 }

    /// 屏幕之间存在空隙（布局合法，但整屏缩放时会出现黑区）。
    var hasGaps: Bool {
        guard isTrustworthy, screens.count > 1 else { return false }
        let covered = screens.reduce(CGFloat.zero) { $0 + $1.frame.width * $1.frame.height }
        let total = framebufferSize.width * framebufferSize.height
        return total > 0 && covered < total - 1
    }

    /// 单屏查看区域；nil 表示显示整个 Framebuffer。
    func cropRect(forScreenID id: UInt32?) -> CGRect? {
        guard isMultiMonitor, let id,
              let screen = screens.first(where: { $0.id == id }) else { return nil }
        return screen.frame
    }

    static func make(framebufferSize: CGSize,
                     screens: [VNCScreenDescriptor]) -> VNCDesktopLayout {
        guard !screens.isEmpty else {
            return VNCDesktopLayout(framebufferSize: framebufferSize,
                                    screens: [],
                                    untrustedReason: nil)
        }
        guard framebufferSize.width >= 1, framebufferSize.height >= 1 else {
            return VNCDesktopLayout(framebufferSize: framebufferSize,
                                    screens: screens,
                                    untrustedReason: "Framebuffer 尺寸无效")
        }
        let bounds = CGRect(origin: .zero, size: framebufferSize)
        for screen in screens {
            let frame = screen.frame
            guard frame.width >= 1, frame.height >= 1 else {
                return VNCDesktopLayout(framebufferSize: framebufferSize,
                                        screens: screens,
                                        untrustedReason: "服务端返回的屏幕尺寸无效")
            }
            guard bounds.contains(frame.insetBy(dx: 0.5, dy: 0.5)) else {
                return VNCDesktopLayout(framebufferSize: framebufferSize,
                                        screens: screens,
                                        untrustedReason: "屏幕矩形超出 Framebuffer 范围")
            }
        }
        for (index, screen) in screens.enumerated() {
            for other in screens[(index + 1)...] where screen.frame.intersects(other.frame) {
                return VNCDesktopLayout(framebufferSize: framebufferSize,
                                        screens: screens,
                                        untrustedReason: "屏幕矩形互相重叠")
            }
        }
        // 多屏布局必须能拼出一个不小于 Framebuffer 的包围盒；否则视为信息不足
        if screens.count > 1 {
            let union = screens.dropFirst().reduce(screens[0].frame) { $0.union($1.frame) }
            guard union.width == framebufferSize.width,
                  union.height == framebufferSize.height else {
                return VNCDesktopLayout(framebufferSize: framebufferSize,
                                        screens: screens,
                                        untrustedReason: "屏幕布局与 Framebuffer 尺寸不一致")
            }
        }
        return VNCDesktopLayout(framebufferSize: framebufferSize,
                                screens: screens,
                                untrustedReason: nil)
    }

    /// 从库对象构造（协议真实数据）。`VNCScreen` 只暴露 id 与 frame，
    /// 主屏标记字段在 RFB 中语义未统一，这里不臆测。
    static func make(framebuffer: VNCFramebuffer) -> VNCDesktopLayout {
        make(framebufferSize: framebuffer.cgSize,
             screens: framebuffer.screens.map {
                 VNCScreenDescriptor(id: $0.id, frame: $0.cgFrame)
             })
    }
}

// MARK: - 布局查询（纯函数，可单测）

enum VNCMultiMonitorMath {

    /// 每块屏的显示文案（状态栏/菜单用，只读）。
    static func screenSummaries(_ layout: VNCDesktopLayout) -> [String] {
        layout.screens.enumerated().map { index, screen in
            "屏幕 \(index + 1)：\(screen.sizeText) · 位置 \(screen.positionText)"
        }
    }

    /// 布局是否允许用户主动调整远端分辨率：
    /// 多屏布局下改写单屏尺寸会破坏服务端排列，因此禁用。
    static func allowsResolutionChange(_ layout: VNCDesktopLayout) -> Bool {
        !layout.isMultiMonitor
    }
}
