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

/// 远端显示器布局：坐标/尺寸统一为**物理像素**。
///
/// 与单屏路径保持同一约定：宽高 = 逻辑点 × backingScale，backingScale×100
/// 写进 DesktopScaleFactor（Windows UI 缩放）。这样 Retina 屏在两处口径一致，
/// 不会出现「远端像素被放大两次」。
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

        var right: Int32 { left + width }
        var bottom: Int32 { top + height }
        var area: UInt64 { UInt64(max(0, width)) * UInt64(max(0, height)) }
    }

    /// 所有检测到的屏幕（含未启用项；未启用项坐标只用于相对位置展示）。
    let monitors: [Monitor]
    /// 仅启用项的包围盒（= RDP 合并桌面尺寸）。
    let boundingWidth: Int32
    let boundingHeight: Int32
    /// 因服务端/本地上限被截断的启用屏数量（0 = 未截断）。
    let truncatedCount: Int

    var enabledMonitors: [Monitor] { monitors.filter(\.enabled) }
    var enabledCount: Int { enabledMonitors.count }
    var hasPrimary: Bool { enabledMonitors.contains { $0.isPrimary } }
    var enabledArea: UInt64 { enabledMonitors.reduce(0) { $0 + $1.area } }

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
///
/// 协议硬约束（MS-RDPEDISP 2.2.2.2）：
/// - 恰好一个主屏，且主屏必须位于 (0,0)；
/// - 各屏不得重叠；多屏时每屏必须与另一屏相邻（共边或共点）；
/// - 单屏宽 200..8192 且偶数，高 200..8192。
///
/// 因此这里做三件事：像素化 → 主屏归零 → 校验；校验不通过（混合 DPI 会让
/// 各自缩放的相对位置重叠/断开）时退化为「按 x 顺序的水平一排」，保证布局
/// 仍然是合法且连通的，而不是下发一个会被服务端拒绝的布局。
enum RDPMonitorLayoutCalculator {
    static let maxMonitors = 16
    static let minDimension = 200
    static let maxDimension = 8192
    /// 合并桌面（包围盒）单边上限。
    static let maxDesktopDimension = 8192

    /// 生成会话布局。
    /// - enabledIDs=nil 表示全部启用；空集合表示全部未启用。
    /// - primaryID 失效时回退到启用项中的主屏/第一项；只落在启用项上。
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

        var enabledFlags: [Bool] = sorted.map { screen in
            enabledIDs == nil || enabledIDs!.contains(screen.id)
        }
        var enabledSeen = 0
        var truncated = 0
        for index in enabledFlags.indices where enabledFlags[index] {
            enabledSeen += 1
            if enabledSeen > limit {
                enabledFlags[index] = false
                truncated += 1
            }
        }

        let sizes: [(width: Int32, height: Int32)] = sorted.map { screen in
            let scale = max(1, screen.backingScale)
            let width = clampWidth(Int32((screen.frame.width * scale).rounded()))
            let height = clampDimension(Int32((screen.frame.height * scale).rounded()))
            return (width, height)
        }

        let enabledIndices = sorted.indices.filter { enabledFlags[$0] }
        let primaryIndex = resolvePrimaryIndex(sorted: sorted, enabledIndices: enabledIndices,
                                               primaryID: primaryID)

        guard let primaryIndex else {
            // 没有启用屏：保留坐标展示，包围盒为 0。
            var monitors: [RDPMonitorLayout.Monitor] = []
            for (index, screen) in sorted.enumerated() {
                monitors.append(monitor(screen: screen, size: sizes[index], enabled: false,
                                        isPrimary: false, position: (0, 0)))
            }
            return RDPMonitorLayout(monitors: monitors, boundingWidth: 0, boundingHeight: 0,
                                    truncatedCount: truncated)
        }

        // 以主屏为原点、按各自 backingScale 缩放偏移（统一 DPI 时与 AppKit 布置完全一致）。
        let primaryFrame = sorted[primaryIndex].frame
        let rawPositions: [(left: Int32, top: Int32)] = sorted.enumerated().map { index, screen in
            if index == primaryIndex { return (0, 0) }
            let scale = max(1, screen.backingScale)
            let left = Int32(((screen.frame.minX - primaryFrame.minX) * scale).rounded())
            let top = Int32(((primaryFrame.maxY - screen.frame.maxY) * scale).rounded())
            return (left, top)
        }

        let rawBoxes: [Int: CGRect32] = Dictionary(uniqueKeysWithValues: enabledIndices.map { index in
            let size = sizes[index]
            let position = rawPositions[index]
            return (index, CGRect32(left: position.left, top: position.top,
                                    width: size.width, height: size.height))
        })

        let boxes = isProtocolValid(rawBoxes, primaryIndex: primaryIndex) ? rawBoxes : rowLayout(
            sorted: sorted, sizes: sizes, enabledIndices: enabledIndices, primaryIndex: primaryIndex)

        var monitors: [RDPMonitorLayout.Monitor] = []
        monitors.reserveCapacity(sorted.count)
        for (index, screen) in sorted.enumerated() {
            let box = boxes[index] ?? CGRect32(left: rawPositions[index].left,
                                               top: rawPositions[index].top,
                                               width: sizes[index].width, height: sizes[index].height)
            monitors.append(monitor(screen: screen, size: sizes[index],
                                    enabled: enabledFlags[index],
                                    isPrimary: index == primaryIndex,
                                    position: (box.left, box.top)))
        }

        let enabledBoxes = boxes.values
        let minLeft = enabledBoxes.map(\.left).min() ?? 0
        let minTop = enabledBoxes.map(\.top).min() ?? 0
        let maxRight = enabledBoxes.map(\.right).max() ?? 0
        let maxBottom = enabledBoxes.map(\.bottom).max() ?? 0
        return RDPMonitorLayout(monitors: monitors,
                                boundingWidth: max(0, maxRight - minLeft),
                                boundingHeight: max(0, maxBottom - minTop),
                                truncatedCount: truncated)
    }

    // MARK: - 内部

    struct CGRect32: Equatable {
        let left: Int32
        let top: Int32
        let width: Int32
        let height: Int32

        var right: Int32 { left + width }
        var bottom: Int32 { top + height }

        func overlaps(_ other: CGRect32) -> Bool {
            left < other.right && other.left < right && top < other.bottom && other.top < bottom
        }

        func touches(_ other: CGRect32) -> Bool {
            left <= other.right && other.left <= right && top <= other.bottom && other.top <= bottom
        }
    }

    private static func resolvePrimaryIndex(sorted: [RDPScreenDescriptor],
                                            enabledIndices: [Int],
                                            primaryID: String?) -> Int? {
        guard !enabledIndices.isEmpty else { return nil }
        if let primaryID,
           let found = enabledIndices.first(where: { sorted[$0].id == primaryID }) {
            return found
        }
        if let found = enabledIndices.first(where: { sorted[$0].isMain }) {
            return found
        }
        return enabledIndices.first
    }

    private static func monitor(screen: RDPScreenDescriptor,
                                size: (width: Int32, height: Int32),
                                enabled: Bool,
                                isPrimary: Bool,
                                position: (left: Int32, top: Int32)) -> RDPMonitorLayout.Monitor {
        RDPMonitorLayout.Monitor(
            id: screen.id,
            name: screen.name,
            sourceFrame: screen.frame,
            backingScale: screen.backingScale,
            enabled: enabled,
            isPrimary: isPrimary,
            left: position.left,
            top: position.top,
            width: size.width,
            height: size.height,
            desktopScalePercent: clampedScale(screen.backingScale)
        )
    }

    /// 协议校验：主屏在 (0,0)、无重叠、每屏至少与另一屏相邻。
    private static func isProtocolValid(_ boxes: [Int: CGRect32], primaryIndex: Int) -> Bool {
        guard let primary = boxes[primaryIndex], primary.left == 0, primary.top == 0 else {
            return false
        }
        let list = Array(boxes.values)
        for (index, box) in list.enumerated() {
            if list[..<index].contains(where: { box.overlaps($0) }) { return false }
        }
        guard list.count > 1 else { return true }
        for (index, box) in list.enumerated() {
            let adjacent = list.enumerated().contains { other in
                other.offset != index && box.touches(other.element)
            }
            if !adjacent { return false }
        }
        return true
    }

    /// 退化布局：按 x 顺序排成一行，主屏固定在 (0,0)，左侧屏取负坐标。
    private static func rowLayout(sorted: [RDPScreenDescriptor],
                                  sizes: [(width: Int32, height: Int32)],
                                  enabledIndices: [Int],
                                  primaryIndex: Int) -> [Int: CGRect32] {
        let ordered = enabledIndices.sorted {
            if sorted[$0].frame.minX != sorted[$1].frame.minX {
                return sorted[$0].frame.minX < sorted[$1].frame.minX
            }
            return sorted[$0].id < sorted[$1].id
        }
        guard let pivot = ordered.firstIndex(of: primaryIndex) else { return [:] }
        var result: [Int: CGRect32] = [:]
        let primarySize = sizes[primaryIndex]
        result[primaryIndex] = CGRect32(left: 0, top: 0,
                                        width: primarySize.width, height: primarySize.height)
        var cursor: Int32 = 0
        for index in ordered[..<pivot].reversed() {
            let size = sizes[index]
            cursor -= size.width
            result[index] = CGRect32(left: cursor, top: 0, width: size.width, height: size.height)
        }
        cursor = primarySize.width
        for index in ordered[(pivot + 1)...] {
            let size = sizes[index]
            result[index] = CGRect32(left: cursor, top: 0, width: size.width, height: size.height)
            cursor += size.width
        }
        return result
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
    /// MaxNumMonitors × MaxMonitorAreaFactorA × MaxMonitorAreaFactorB（平方像素）。
    var maxMonitorArea: UInt64

    static let unavailable = RDPMonitorCapabilities(
        channelAvailable: false, capsReceived: false, maxMonitors: 0, maxMonitorArea: 0)
}

enum RDPMonitorPlanError: Error, Equatable {
    case notConnected
    case channelUnavailable
    case insufficientScreens(Int)
    case exceedsServerLimit(requested: Int, max: Int)
    case exceedsServerArea(requested: UInt64, max: UInt64)
    case exceedsDesktopLimit(width: Int32, height: Int32)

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
        case .exceedsServerArea(let requested, let max):
            return "布局总面积 \(requested) 像素超过服务端上限 \(max)"
        case .exceedsDesktopLimit(let width, let height):
            return "合并桌面 \(width)×\(height) 超过单边上限 "
                + "\(RDPMonitorLayoutCalculator.maxDesktopDimension)"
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
        if capabilities.capsReceived,
           capabilities.maxMonitorArea > 0,
           layout.enabledArea > capabilities.maxMonitorArea {
            return .failure(.exceedsServerArea(requested: layout.enabledArea,
                                               max: capabilities.maxMonitorArea))
        }
        let maxSide = Int32(RDPMonitorLayoutCalculator.maxDesktopDimension)
        if layout.boundingWidth > maxSide || layout.boundingHeight > maxSide {
            return .failure(.exceedsDesktopLimit(width: layout.boundingWidth,
                                                 height: layout.boundingHeight))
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
