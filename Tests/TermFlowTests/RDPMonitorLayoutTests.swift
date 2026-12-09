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

    // MARK: - 布局计算

    func testSingleScreenDoesNotDoubleApplyBackingScale() {
        let layout = RDPMonitorLayoutCalculator.makeLayout(
            screens: [screen("A", x: 0, y: 0, w: 1440, h: 900, scale: 2, main: true)])
        XCTAssertEqual(layout.enabledCount, 1)
        let monitor = layout.enabledMonitors[0]
        XCTAssertEqual(monitor.width, 1440, "宽度用逻辑点，不乘 backingScale")
        XCTAssertEqual(monitor.height, 900)
        XCTAssertEqual(monitor.desktopScalePercent, 200, "缩放只写 DesktopScaleFactor")
        XCTAssertTrue(monitor.isPrimary)
        XCTAssertEqual(layout.boundingWidth, 1440)
        XCTAssertEqual(layout.boundingHeight, 900)
    }

    func testDualHorizontalLayout() {
        let layout = RDPMonitorLayoutCalculator.makeLayout(screens: [
            screen("A", x: 0, y: 0, w: 1440, h: 900, scale: 2, main: true),
            screen("B", x: 1440, y: 0, w: 1920, h: 1080)
        ])
        XCTAssertEqual(layout.enabledCount, 2)
        XCTAssertEqual(layout.monitors[0].left, 0)
        XCTAssertEqual(layout.monitors[0].top, 180, "两屏底边对齐，900 高的屏 top=180")
        XCTAssertEqual(layout.monitors[1].left, 1440)
        XCTAssertEqual(layout.monitors[1].top, 0)
        XCTAssertEqual(layout.monitors[1].width, 1920)
        XCTAssertEqual(layout.boundingWidth, 3360)
        XCTAssertEqual(layout.boundingHeight, 1080)
        XCTAssertTrue(layout.monitors[0].isPrimary)
        XCTAssertFalse(layout.monitors[1].isPrimary)
    }

    func testTripleLayoutWithVerticalStackNormalizesTop() {
        let layout = RDPMonitorLayoutCalculator.makeLayout(screens: [
            screen("A", x: 0, y: 0, w: 1440, h: 900, main: true),
            screen("B", x: 1440, y: 0, w: 1440, h: 900),
            // C 在主屏上方（AppKit y 增大）
            screen("C", x: 0, y: 900, w: 1440, h: 900)
        ])
        XCTAssertEqual(layout.enabledCount, 3)
        let c = layout.monitors.first { $0.id == "C" }
        XCTAssertEqual(c?.left, 0)
        XCTAssertEqual(c?.top, 0, "最上方屏幕 top=0")
        let a = layout.monitors.first { $0.id == "A" }
        XCTAssertEqual(a?.top, 900)
        XCTAssertEqual(layout.boundingHeight, 1800)
    }

    func testPrimaryChangeAndPositionChange() {
        let base = [
            screen("A", x: 0, y: 0, w: 1440, h: 900, main: true),
            screen("B", x: 1440, y: 0, w: 1440, h: 900)
        ]
        let primaryB = RDPMonitorLayoutCalculator.makeLayout(
            screens: base, primaryID: "B")
        XCTAssertEqual(primaryB.monitors.first { $0.id == "B" }?.isPrimary, true)
        XCTAssertEqual(primaryB.monitors.first { $0.id == "A" }?.isPrimary, false)

        // B 移到 A 左侧：位置变化但 ID 不变
        let moved = [
            screen("A", x: 1440, y: 0, w: 1440, h: 900, main: true),
            screen("B", x: 0, y: 0, w: 1440, h: 900)
        ]
        let movedLayout = RDPMonitorLayoutCalculator.makeLayout(screens: moved)
        XCTAssertEqual(movedLayout.monitors.first { $0.id == "B" }?.left, 0)
        XCTAssertEqual(movedLayout.monitors.first { $0.id == "A" }?.left, 1440)
    }

    func testAddRemoveAndEnabledState() {
        let screens = [
            screen("A", x: 0, y: 0, w: 1440, h: 900, main: true),
            screen("B", x: 1440, y: 0, w: 1440, h: 900),
            screen("C", x: 2880, y: 0, w: 1440, h: 900)
        ]
        let onlyAB = RDPMonitorLayoutCalculator.makeLayout(
            screens: screens, enabledIDs: ["A", "B"])
        XCTAssertEqual(onlyAB.enabledCount, 2)
        XCTAssertEqual(onlyAB.monitors.first { $0.id == "C" }?.enabled, false)
        XCTAssertEqual(onlyAB.boundingWidth, 2880, "未启用屏不计入包围盒")

        let none = RDPMonitorLayoutCalculator.makeLayout(screens: screens, enabledIDs: [])
        XCTAssertEqual(none.enabledCount, 0)
        XCTAssertEqual(none.boundingWidth, 0)
        XCTAssertFalse(none.hasPrimary)
    }

    func testMixedRetinaKeepsLogicalPixelsAndPerScreenScale() {
        let layout = RDPMonitorLayoutCalculator.makeLayout(screens: [
            screen("Retina", x: 0, y: 0, w: 1440, h: 900, scale: 2, main: true),
            screen("External", x: 1440, y: 0, w: 2560, h: 1440, scale: 1)
        ])
        XCTAssertEqual(layout.enabledMonitors[0].width, 1440)
        XCTAssertEqual(layout.enabledMonitors[0].desktopScalePercent, 200)
        XCTAssertEqual(layout.enabledMonitors[1].width, 2560)
        XCTAssertEqual(layout.enabledMonitors[1].desktopScalePercent, 100)
        XCTAssertEqual(layout.boundingWidth, 4000)
    }

    func testExtremeResolutionsAreClampedAndWidthEvened() {
        let layout = RDPMonitorLayoutCalculator.makeLayout(screens: [
            screen("tiny", x: 0, y: 0, w: 50, h: 50, scale: 0.5, main: true),
            screen("odd", x: 100, y: 0, w: 1441, h: 901),
            screen("huge", x: 2000, y: 0, w: 10000, h: 10000)
        ])
        XCTAssertEqual(layout.monitors[0].width, 200)
        XCTAssertEqual(layout.monitors[0].height, 200)
        XCTAssertEqual(layout.monitors[0].desktopScalePercent, 100)
        XCTAssertEqual(layout.monitors[1].width, 1440, "宽向下取偶")
        XCTAssertEqual(layout.monitors[1].height, 901)
        XCTAssertEqual(layout.monitors[2].width, 8192)
        XCTAssertEqual(layout.monitors[2].height, 8192)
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

    // MARK: - 策略：通道/连接/上限

    func testPlannerRejectsWhenDisconnectedOrChannelUnavailable() {
        let screens = [
            screen("A", x: 0, y: 0, w: 1440, h: 900, main: true),
            screen("B", x: 1440, y: 0, w: 1440, h: 900)
        ]
        let caps = RDPMonitorCapabilities(
            channelAvailable: true, capsReceived: true, maxMonitors: 16,
            maxMonitorAreaFactorA: 0, maxMonitorAreaFactorB: 0)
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
            channelAvailable: true, capsReceived: true, maxMonitors: 16,
            maxMonitorAreaFactorA: 0, maxMonitorAreaFactorB: 0)
        XCTAssertEqual(RDPMonitorLayoutPlanner.plan(
            screens: one, connected: true, capabilities: caps16),
                       .failure(.insufficientScreens(1)))

        let caps2 = RDPMonitorCapabilities(
            channelAvailable: true, capsReceived: true, maxMonitors: 2,
            maxMonitorAreaFactorA: 0, maxMonitorAreaFactorB: 0)
        XCTAssertEqual(RDPMonitorLayoutPlanner.plan(
            screens: three, connected: true, capabilities: caps2),
                       .failure(.exceedsServerLimit(requested: 3, max: 2)))

        let capsUnconfirmed = RDPMonitorCapabilities(
            channelAvailable: true, capsReceived: false, maxMonitors: 0,
            maxMonitorAreaFactorA: 0, maxMonitorAreaFactorB: 0)
        guard case .success(let layout) = RDPMonitorLayoutPlanner.plan(
            screens: three, connected: true, capabilities: capsUnconfirmed) else {
            return XCTFail("能力集未确认时按默认上限 16 尝试")
        }
        XCTAssertEqual(layout.enabledCount, 3)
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
