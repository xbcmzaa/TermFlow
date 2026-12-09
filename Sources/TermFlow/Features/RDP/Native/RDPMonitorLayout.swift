import Foundation
import CoreGraphics
import AppKit

/// 一台 Mac 显示器的输入描述（纯值；测试用 fixture，运行期由 NSScreen 生成）。
struct RDPScreenDescriptor: Identifiable, Equatable {
    /// 稳定 monitorID（CGDirectDisplayID），不是数组索引。
    let id: String
    let name: String
    /// AppKit 全局坐标（points，原点左下）。
    let frame: CGRect
    /// NSScreen.backingScaleFactor（Retina=2）。
    let backingScale: CGFloat
    let isMain: Bool
}

/// 远端显示器布局：坐标/尺寸统一为**逻辑点**。
///
/// 关键约定：backingScale 只写入 DesktopScaleFactor（UI 缩放），**不乘进宽高**；
/// 否则 Retina 会把远端像素放大两次。Windows 端实际物理像素由缩放因子换算。
struct RDPMonitorLayout: Equatable {
    struct Monitor: Identifiable, Equatable {
        let id: String
        let name: String
        let sourceFrame: CGRect
        let backingScale: CGFloat
        let enabled: Bool
        var isPrimary: Bool
        let left: Int32
        let top: Int32
        let width: Int32
        let height: Int32
        let desktopScalePercent: Int
    }

    /// 所有检测到的屏幕（含未启用项；未启用项坐标仍参与相对位置展示）。
    let monitors: [Monitor]
    /// 仅启用项的包围盒（RDP 桌面尺寸）。
    let boundingWidth: Int32
    let boundingHeight: Int32
    /// 因服务端/本地上限被截断的启用屏数量（0 = 未截断）。
    let truncatedCount: Int

    var enabledMonitors: [Monitor] { monitors.filter(\.enabled) }
    var enabledCount: Int { enabledMonitors.count }
    var hasPrimary: Bool { enabledMonitors.contains { $0.isPrimary } }

    /// 预览行（UI/日志用，不含伪造状态）。
    var previewLines: [String] {
        monitors.map { monitor in
            let primary = monitor.isPrimary ? " · 主屏" : ""
            let disabled = monitor.enabled ? "" : " · 未启用"
            return "\(monitor.name)：\(monitor.left),\(monitor.top) "
                + "\(monitor.width)×\(monitor.height) @\(monitor.desktopScalePercent)%"
                + primary + disabled
        }
    }
}

/// 布局计算（纯函数，不触碰 NSScreen，便于单测）。
enum RDPMonitorLayoutCalculator {
    static let maxMonitors = 16
    static let minDimension = 200
    static let maxDimension = 8192

    /// 生成会话布局。
    /// - enabledIDs=nil 表示全部启用；空集合表示全部未启用。
    /// - primaryID 失效时回退到启用项中的主屏/第一项。
    /// - 超过 maxMonitors 的多余启用项标记为未启用并计入 truncatedCount。
    static func makeLayout(screens: [RDPScreenDescriptor],
                           enabledIDs: Set<String>? = nil,
                           primaryID: String? = nil,
                           maxMonitors: Int = RDPMonitorLayoutCalculator.maxMonitors) -> RDPMonitorLayout {
        let limit = max(1, min(maxMonitors, RDPMonitorLayoutCalculator.maxMonitors))
        let sorted = screens.sorted {
            if $0.frame.minX != $1.frame.minX { return $0.frame.minX < $1.frame.minX }
            if $0.frame.minY != $1.frame.minY { return $0.frame.minY < $1.frame.minY }
            return $0.id < $1.id
        }
        guard !sorted.isEmpty else {
            return RDPMonitorLayout(monitors: [], boundingWidth: 0, boundingHeight: 0,
                                    truncatedCount: 0)
        }

        let minX = sorted.map(\.frame.minX).min() ?? 0
        let maxY = sorted.map(\.frame.maxY).max() ?? 0
        let rawTops = sorted.map { maxY - $0.frame.maxY }
        let minTop = rawTops.min() ?? 0
        let requestedEnabled: [Bool] = sorted.map { screen in
            enabledIDs == nil || enabledIDs!.contains(screen.id)
        }
        var enabledFlags = requestedEnabled
        var enabledSeen = 0
        var truncated = 0
        for index in enabledFlags.indices where enabledFlags[index] {
            enabledSeen += 1
            if enabledSeen > limit {
                enabledFlags[index] = false
                truncated += 1
            }
        }

        var monitors: [RDPMonitorLayout.Monitor] = []
        monitors.reserveCapacity(sorted.count)
        for (index, screen) in sorted.enumerated() {
            // AppKit 原点左下、Y 向上；RDP 布局原点左上、Y 向下。
            let left = Int32((screen.frame.minX - minX).rounded())
            let top = Int32((rawTops[index] - minTop).rounded())
            var width = Int32(screen.frame.width.rounded(.down))
            var height = Int32(screen.frame.height.rounded(.down))
            width = clampWidth(width)
            height = clampDimension(height)
            let scale = clampedScale(screen.backingScale)
            monitors.append(RDPMonitorLayout.Monitor(
                id: screen.id,
                name: screen.name,
                sourceFrame: screen.frame,
                backingScale: screen.backingScale,
                enabled: enabledFlags[index],
                isPrimary: false,
                left: left,
                top: top,
                width: width,
                height: height,
                desktopScalePercent: scale
            ))
        }

        // 主屏：用户指定 > 系统主屏 > 第一个启用项；只落在启用项上。
        let enabledIndices = monitors.indices.filter { monitors[$0].enabled }
        var primaryIndex: Int?
        if let primaryID,
           let found = enabledIndices.first(where: { monitors[$0].id == primaryID }) {
            primaryIndex = found
        } else if let found = enabledIndices.first(where: {
            sorted[$0].isMain
        }) {
            primaryIndex = found
        } else {
            primaryIndex = enabledIndices.first
        }
        if let primaryIndex {
            monitors[primaryIndex].isPrimary = true
        }

        let enabled = monitors.filter(\.enabled)
        let boundingWidth = enabled.map { $0.left + $0.width }.max() ?? 0
        let boundingHeight = enabled.map { $0.top + $0.height }.max() ?? 0
        return RDPMonitorLayout(monitors: monitors,
                                boundingWidth: max(0, boundingWidth),
                                boundingHeight: max(0, boundingHeight),
                                truncatedCount: truncated)
    }

    /// 与 disp 插件一致：先向下取偶，再钳 200..8192。
    private static func clampWidth(_ raw: Int32) -> Int32 {
        var value = raw
        value -= value % 2
        if value < Int32(minDimension) { value = Int32(minDimension) }
        if value > Int32(maxDimension) { value = Int32(maxDimension) }
        return value
    }

    private static func clampDimension(_ raw: Int32) -> Int32 {
        min(Int32(maxDimension), max(Int32(minDimension), raw))
    }

    private static func clampedScale(_ backingScale: CGFloat) -> Int {
        let percent = Int((backingScale * 100).rounded())
        return min(500, max(100, percent))
    }
}

/// DisplayControl 能力（从 C 层查询的纯值副本）。
struct RDPMonitorCapabilities: Equatable {
    var channelAvailable: Bool
    var capsReceived: Bool
    var maxMonitors: Int
    var maxMonitorAreaFactorA: Int
    var maxMonitorAreaFactorB: Int

    static let unavailable = RDPMonitorCapabilities(
        channelAvailable: false, capsReceived: false, maxMonitors: 0,
        maxMonitorAreaFactorA: 0, maxMonitorAreaFactorB: 0)
}

enum RDPMonitorPlanError: Error, Equatable {
    case notConnected
    case channelUnavailable
    case insufficientScreens(Int)
    case exceedsServerLimit(requested: Int, max: Int)

    var message: String {
        switch self {
        case .notConnected:
            return "会话未连接"
        case .channelUnavailable:
            return "DisplayControl 通道不可用"
        case .insufficientScreens(let count):
            return "仅检测到 \(count) 台 Mac 显示器"
        case .exceedsServerLimit(let requested, let max):
            return "检测到 \(requested) 屏，服务端最多 \(max) 屏"
        }
    }
}

/// 是否允许发送多屏布局的策略（纯函数；UI 与 Engine 共用，测试可直接覆盖）。
enum RDPMonitorLayoutPlanner {
    static func plan(screens: [RDPScreenDescriptor],
                     enabledIDs: Set<String>? = nil,
                     primaryID: String? = nil,
                     connected: Bool,
                     capabilities: RDPMonitorCapabilities) -> Result<RDPMonitorLayout, RDPMonitorPlanError> {
        guard connected else { return .failure(.notConnected) }
        guard capabilities.channelAvailable else { return .failure(.channelUnavailable) }
        let limit = capabilities.capsReceived
            ? max(1, min(capabilities.maxMonitors, RDPMonitorLayoutCalculator.maxMonitors))
            : RDPMonitorLayoutCalculator.maxMonitors
        let layout = RDPMonitorLayoutCalculator.makeLayout(
            screens: screens, enabledIDs: enabledIDs, primaryID: primaryID, maxMonitors: limit)
        guard layout.enabledCount >= 2 else {
            return .failure(.insufficientScreens(layout.enabledCount))
        }
        if layout.truncatedCount > 0 || layout.enabledCount > limit {
            let requested = layout.enabledCount + layout.truncatedCount
            return .failure(.exceedsServerLimit(requested: requested, max: limit))
        }
        return .success(layout)
    }
}

/// NSScreen → 纯值描述（主线程；运行期唯一依赖 AppKit 的位置）。
@MainActor
enum RDPScreenCatalog {
    static func snapshot() -> [RDPScreenDescriptor] {
        let mainScreen = NSScreen.main
        return NSScreen.screens.map { screen in
            RDPScreenDescriptor(
                id: identifier(for: screen),
                name: screen.localizedName,
                frame: screen.frame,
                backingScale: screen.backingScaleFactor,
                isMain: screen === mainScreen
            )
        }
    }

    static func screenCount() -> Int { NSScreen.screens.count }

    /// 稳定 ID：CGDirectDisplayID（不是数组索引；显示器重排不改变）。
    static func identifier(for screen: NSScreen) -> String {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        if let number = screen.deviceDescription[key] as? NSNumber {
            return "display-\(number.uint32Value)"
        }
        return "screen-\(screen.localizedName)"
    }
}
