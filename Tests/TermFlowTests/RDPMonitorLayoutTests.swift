import XCTest
import CoreGraphics
@testable import TermFlow

final class RDPMonitorLayoutTests: XCTestCase {

    private func screen(_ id: String, x: CGFloat, y: CGFloat,
                        w: CGFloat, h: CGFloat, scale: CGFloat = 1,
                        main: Bool = false) -> RDPScreenDescriptor {
        RDPScreenDescriptor(id: id, name: id, frame: CGRect(x: x, y: y, width: w, height: h),
                            backingScale: scale, isMain: main)
    }

    private func monitor(_ layout: RDPMonitorLayout, _ id: String) -> RDPMonitorLayout.Monitor? {
        layout.monitors.first { $0.id == id }
    }

    // MARK: - 布局计算（像素域 + 协议约束）

    func testSingleScreenUsesPhysicalPixelsAndKeepsScaleInFactor() {
        let layout = RDPMonitorLayoutCalculator.makeLayout(
            screens: [screen("A", x: 0, y: 0, w: 1440, h: 900, scale: 2, main: true)])
        XCTAssertEqual(layout.enabledCount, 1)
        let item = layout.enabledMonitors[0]
        XCTAssertEqual(item.width, 2880, "宽高 = 逻辑点 × backingScale（物理像素）")
        XCTAssertEqual(item.height, 1800)
        XCTAssertEqual(item.desktopScalePercent, 200, "缩放只写 DesktopScaleFactor")
        XCTAssertTrue(item.isPrimary)
        XCTAssertEqual(item.left, 0)
        XCTAssertEqual(item.top, 0)
        XCTAssertEqual(layout.boundingWidth, 2880)
        XCTAssertEqual(layout.boundingHeight, 1800)
    }

    func testDualHorizontalLayoutKeepsPrimaryAtOrigin() {
        let layout = RDPMonitorLayoutCalculator.makeLayout(screens: [
            screen("A", x: 0, y: 0, w: 1440, h: 900, main: true),
            screen("B", x: 1440, y: 0, w: 1920, h: 1080)
        ])
        XCTAssertEqual(layout.enabledCount, 2)
        let a = monitor(layout, "A")
        let b = monitor(layout, "B")
        XCTAssertEqual(a?.left, 0)
        XCTAssertEqual(a?.top, 0)
        XCTAssertEqual(b?.left, 1440)
        XCTAssertEqual(b?.top, -180, "两屏底边对齐：1080 高屏的 top 为负")
        XCTAssertEqual(b?.width, 1920)
        XCTAssertEqual(layout.boundingWidth, 3360)
        XCTAssertEqual(layout.boundingHeight, 1080)
        XCTAssertTrue(a?.isPrimary ?? false)
        XCTAssertFalse(b?.isPrimary ?? true)
    }

    func testMixedDPIFallsBackToConnectedRowLayout() {
        let layout = RDPMonitorLayoutCalculator.makeLayout(screens: [
            screen("Retina", x: 0, y: 0, w: 1440, h: 900, scale: 2, main: true),
            screen("External", x: 1440, y: 0, w: 2560, h: 1440, scale: 1)
        ])
        let retina = monitor(layout, "Retina")
        let external = monitor(layout, "External")
        XCTAssertEqual(retina?.width, 2880)
        XCTAssertEqual(retina?.left, 0)
        XCTAssertEqual(external?.width, 2560)
        XCTAssertEqual(external?.left, 2880, "混合 DPI 各自缩放会重叠，退化为水平一排")
        XCTAssertEqual(external?.top, 0)
        XCTAssertEqual(layout.boundingWidth, 5440)
        XCTAssertEqual(layout.boundingHeight, 1800)
    }

    func testVerticalStackKeepsAdjacency() {
        let layout = RDPMonitorLayoutCalculator.makeLayout(screens: [
            screen("A", x: 0, y: 0, w: 1440, h: 900, main: true),
            // C 在主屏上方（AppKit y 增大）
            screen("C", x: 0, y: 900, w: 1440, h: 900)
        ])
        let a = monitor(layout, "A")
        let c = monitor(layout, "C")
        XCTAssertEqual(a?.left, 0)
        XCTAssertEqual(a?.top, 0)
        XCTAssertEqual(c?.left, 0)
        XCTAssertEqual(c?.top, -900, "主屏上方屏在 RDP 坐标系为负 top")
        XCTAssertEqual(layout.boundingHeight, 1800)
        XCTAssertEqual(layout.boundingWidth, 1440)
    }

    func testPrimaryChangeAndPositionChange() {
        let base = [
            screen("A", x: 0, y: 0, w: 1440, h: 900, main: true),
            screen("B", x: 1440, y: 0, w: 1440, h: 900)
        ]
        let primaryB = RDPMonitorLayoutCalculator.makeLayout(
            screens: base, primaryID: "B")
        XCTAssertEqual(monitor(primaryB, "B")?.isPrimary, true)
        XCTAssertEqual(monitor(primaryB, "B")?.left, 0, "主屏必须归零")
        XCTAssertEqual(monitor(primaryB, "A")?.isPrimary, false)
        XCTAssertEqual(monitor(primaryB, "A")?.left, -1440)

        // B 移到 A 左侧：位置变化但 ID 不变
        let moved = [
            screen("A", x: 1440, y: 0, w: 1440, h: 900, main: true),
            screen("B", x: 0, y: 0, w: 1440, h: 900)
        ]
        let movedLayout = RDPMonitorLayoutCalculator.makeLayout(screens: moved)
        XCTAssertEqual(monitor(movedLayout, "B")?.left, -1440)
        XCTAssertEqual(monitor(movedLayout, "A")?.left, 0)
        XCTAssertEqual(movedLayout.boundingWidth, 2880)
    }

    func testDisabledScreensAreExcludedFromBoundingBox() {
        let screens = [
            screen("A", x: 0, y: 0, w: 1440, h: 900, main: true),
            screen("B", x: 1440, y: 0, w: 1440, h: 900),
            screen("C", x: 2880, y: 0, w: 1440, h: 900)
        ]
        let onlyAB = RDPMonitorLayoutCalculator.makeLayout(
            screens: screens, enabledIDs: ["A", "B"])
        XCTAssertEqual(onlyAB.enabledCount, 2)
        XCTAssertEqual(monitor(onlyAB, "C")?.enabled, false)
        XCTAssertEqual(onlyAB.boundingWidth, 2880, "未启用屏不计入包围盒")

        let none = RDPMonitorLayoutCalculator.makeLayout(screens: screens, enabledIDs: [])
        XCTAssertEqual(none.enabledCount, 0)
        XCTAssertEqual(none.boundingWidth, 0)
        XCTAssertEqual(none.boundingHeight, 0)
        XCTAssertFalse(none.hasPrimary)
    }

    func testDisabledScreenLeftOfPrimaryDoesNotShiftOrigin() {
        let layout = RDPMonitorLayoutCalculator.makeLayout(
            screens: [
                screen("A", x: 0, y: 0, w: 1440, h: 900, main: true),
                screen("B", x: 1440, y: 0, w: 1440, h: 900)
            ],
            enabledIDs: ["A"])
        XCTAssertEqual(layout.enabledCount, 1)
        XCTAssertEqual(layout.enabledMonitors[0].left, 0)
        XCTAssertEqual(layout.boundingWidth, 1440)
    }

    func testExtremeResolutionsAreClampedAndWidthEvened() {
        let layout = RDPMonitorLayoutCalculator.makeLayout(screens: [
            screen("tiny", x: 0, y: 0, w: 50, h: 50, scale: 0.5, main: true),
            screen("odd", x: 100, y: 0, w: 1441, h: 901),
            screen("huge", x: 2000, y: 0, w: 10000, h: 10000)
        ])
        XCTAssertEqual(monitor(layout, "tiny")?.width, 200)
        XCTAssertEqual(monitor(layout, "tiny")?.height, 200)
        XCTAssertEqual(monitor(layout, "tiny")?.desktopScalePercent, 100)
        XCTAssertEqual(monitor(layout, "odd")?.width, 1440, "宽向下取偶")
        XCTAssertEqual(monitor(layout, "odd")?.height, 901)
        XCTAssertEqual(monitor(layout, "huge")?.width, 8192)
        XCTAssertEqual(monitor(layout, "huge")?.height, 8192)
    }

    func testMaxMonitorLimitMarksOverflowDisabled() {
        let screens = (0..<18).map { index in
            screen("S\(index)", x: CGFloat(index * 100), y: 0, w: 800, h: 600,
                   main: index == 0)
        }
        let layout = RDPMonitorLayoutCalculator.makeLayout(screens: screens, maxMonitors: 16)
        XCTAssertEqual(layout.enabledCount, 16)
        XCTAssertEqual(layout.truncatedCount, 2)
        XCTAssertEqual(layout.monitors.filter { !$0.enabled }.count, 2)
    }

    /// 任意布置都必须满足协议：主屏在 (0,0)、互不重叠、多屏时彼此连通。
    func testEveryLayoutSatisfiesProtocolConstraints() {
        let fixtures: [[RDPScreenDescriptor]] = [
            [screen("A", x: 0, y: 0, w: 1440, h: 900, scale: 2, main: true),
             screen("B", x: 1440, y: 0, w: 1920, h: 1080)],
            [screen("A", x: 0, y: 0, w: 1440, h: 900, scale: 1.5, main: true),
             screen("B", x: 1440, y: 300, w: 1080, h: 1920)],
            [screen("A", x: 0, y: 0, w: 1000, h: 800, main: true),
             screen("B", x: 5000, y: 2000, w: 1000, h: 800)]
        ]
        for screens in fixtures {
            let layout = RDPMonitorLayoutCalculator.makeLayout(screens: screens)
            let enabled = layout.enabledMonitors
            XCTAssertEqual(enabled.filter(\.isPrimary).count, 1)
            let primary = enabled.first { $0.isPrimary }
            XCTAssertEqual(primary?.left, 0)
            XCTAssertEqual(primary?.top, 0)
            for (index, item) in enabled.enumerated() {
                for other in enabled[..<index] {
                    let overlaps = item.left < other.right && other.left < item.right
                        && item.top < other.bottom && other.top < item.bottom
                    XCTAssertFalse(overlaps, "\(item.name) 与 \(other.name) 重叠")
                }
            }
            guard enabled.count > 1 else { continue }
            for item in enabled {
                let adjacent = enabled.contains { other in
                    other.id != item.id
                        && item.left <= other.right && other.left <= item.right
                        && item.top <= other.bottom && other.top <= item.bottom
                }
                XCTAssertTrue(adjacent, "\(item.name) 与其他屏不连通")
            }
        }
    }

    // MARK: - 策略：通道/连接/上限

    func testPlannerRejectsWhenDisconnectedOrChannelUnavailable() {
        let screens = [
            screen("A", x: 0, y: 0, w: 1440, h: 900, main: true),
            screen("B", x: 1440, y: 0, w: 1440, h: 900)
        ]
        let caps = RDPMonitorCapabilities(
            channelAvailable: true, capsReceived: true, maxMonitors: 16, maxMonitorArea: 0)
        XCTAssertEqual(RDPMonitorLayoutPlanner.plan(
            screens: screens, connected: false, capabilities: caps),
                       .failure(.notConnected))
        XCTAssertEqual(RDPMonitorLayoutPlanner.plan(
            screens: screens, connected: true, capabilities: .unavailable),
                       .failure(.channelUnavailable))
    }

    func testPlannerRequiresTwoScreensAndHonorsServerLimit() {
        let one = [screen("A", x: 0, y: 0, w: 1440, h: 900, main: true)]
        let three = (0..<3).map { index in
            screen("S\(index)", x: CGFloat(index * 1000), y: 0, w: 800, h: 600,
                   main: index == 0)
        }
        let caps16 = RDPMonitorCapabilities(
            channelAvailable: true, capsReceived: true, maxMonitors: 16, maxMonitorArea: 0)
        XCTAssertEqual(RDPMonitorLayoutPlanner.plan(
            screens: one, connected: true, capabilities: caps16),
                       .failure(.insufficientScreens(1)))

        let caps2 = RDPMonitorCapabilities(
            channelAvailable: true, capsReceived: true, maxMonitors: 2, maxMonitorArea: 0)
        XCTAssertEqual(RDPMonitorLayoutPlanner.plan(
            screens: three, connected: true, capabilities: caps2),
                       .failure(.exceedsServerLimit(requested: 3, max: 2)))

        let capsUnconfirmed = RDPMonitorCapabilities(
            channelAvailable: true, capsReceived: false, maxMonitors: 0, maxMonitorArea: 0)
        guard case .success(let layout) = RDPMonitorLayoutPlanner.plan(
            screens: three, connected: true, capabilities: capsUnconfirmed) else {
            return XCTFail("能力集未确认时按默认上限 16 尝试")
        }
        XCTAssertEqual(layout.enabledCount, 3)
    }

    func testPlannerRejectsLayoutLargerThanServerArea() {
        let screens = [
            screen("A", x: 0, y: 0, w: 1440, h: 900, main: true),
            screen("B", x: 1440, y: 0, w: 1440, h: 900)
        ]
        // 两屏 1440×900 = 2,592,000 像素；服务端上限压到 2,000,000。
        let caps = RDPMonitorCapabilities(
            channelAvailable: true, capsReceived: true, maxMonitors: 16,
            maxMonitorArea: 2_000_000)
        XCTAssertEqual(RDPMonitorLayoutPlanner.plan(
            screens: screens, connected: true, capabilities: caps),
                       .failure(.exceedsServerArea(requested: 2_592_000, max: 2_000_000)))
    }

    func testPlannerRejectsDesktopWiderThanLimit() {
        let screens = (0..<3).map { index in
            screen("S\(index)", x: CGFloat(index * 4000), y: 0, w: 4000, h: 1000,
                   main: index == 0)
        }
        let caps = RDPMonitorCapabilities(
            channelAvailable: true, capsReceived: true, maxMonitors: 16, maxMonitorArea: 0)
        XCTAssertEqual(RDPMonitorLayoutPlanner.plan(
            screens: screens, connected: true, capabilities: caps),
                       .failure(.exceedsDesktopLimit(width: 12000, height: 1000)))
    }

    func testTwoSessionsDoNotShareLayoutState() {
        let a = RDPMonitorLayoutCalculator.makeLayout(screens: [
            screen("A1", x: 0, y: 0, w: 1000, h: 700, main: true),
            screen("A2", x: 1000, y: 0, w: 1000, h: 700)
        ])
        let b = RDPMonitorLayoutCalculator.makeLayout(screens: [
            screen("B1", x: 0, y: 0, w: 1920, h: 1080, main: true)
        ])
        XCTAssertEqual(a.enabledCount, 2)
        XCTAssertEqual(b.enabledCount, 1)
        XCTAssertEqual(a.boundingWidth, 2000)
        XCTAssertEqual(b.boundingWidth, 1920)
    }

    // MARK: - 引擎初始状态

    @MainActor
    func testEngineStartsInSingleDisplayAndUnavailable() {
        var config = SessionConfig()
        config.proto = .rdp
        config.host = "127.0.0.1"
        config.port = 3389
        let engine = RDPEngine(engine: RDPIronSessionEngine(
            config: config, username: "u", domain: nil, password: "p", fingerprint: nil,
            initialSize: CGSize(width: 800, height: 600)))
        XCTAssertEqual(engine.displayMode, .single)
        XCTAssertEqual(engine.displayState, .unavailable)
        XCTAssertEqual(engine.displayCapabilities, .unavailable)
        XCTAssertNil(engine.activeMonitorLayout)
        XCTAssertFalse(engine.displayTimedOut)

        engine.close()
        XCTAssertEqual(engine.displayMode, .single)
        XCTAssertEqual(engine.displayState, .unavailable)
        XCTAssertNil(engine.activeMonitorLayout)
    }
}
