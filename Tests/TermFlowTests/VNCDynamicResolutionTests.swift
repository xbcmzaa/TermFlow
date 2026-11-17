import XCTest
import RoyalVNCKit
@testable import TermFlow

// MARK: - VNC 动态分辨率：协议编解码

final class VNCDesktopSizeCodecTests: XCTestCase {

    func testSetDesktopSizeEncodingMatchesRFBSpec() {
        let data = VNCDesktopSizeCodec.encodeSetDesktopSize(
            width: 1920,
            height: 1080,
            screens: [.init(id: 1, x: 0, y: 0, width: 1920, height: 1080, flags: 0)]
        )

        XCTAssertEqual(data.count, 24, "SetDesktopSize = 8 字节头 + 1 屏 16 字节")
        XCTAssertEqual(Array(data), [
            251, 0,                    // message-type + padding
            0x07, 0x80,                // width 1920（大端）
            0x04, 0x38,                // height 1080（大端）
            1, 0,                      // number-of-screens + padding
            0x00, 0x00, 0x00, 0x01,    // screen id = 1
            0x00, 0x00, 0x00, 0x00,    // x/y
            0x07, 0x80, 0x04, 0x38,    // width/height
            0x00, 0x00, 0x00, 0x00,    // flags
        ])
    }

    func testSetDesktopSizeWithZeroScreensIsHeaderOnly() {
        let data = VNCDesktopSizeCodec.encodeSetDesktopSize(width: 800, height: 600, screens: [])
        XCTAssertEqual(data.count, 8, "没有屏幕条目时只有 8 字节头")
        XCTAssertEqual(Array(data), [251, 0, 0x03, 0x20, 0x02, 0x58, 0, 0])
    }

    func testDecodeScreensRoundTripsBigEndianLayout() {
        let screens: [VNCDesktopSizeCodec.Screen] = [
            .init(id: 0x01020304, x: 0, y: 0, width: 1920, height: 1080, flags: 0),
            .init(id: 0x0A0B0C0D, x: 1920, y: 0, width: 1280, height: 1024, flags: 1),
        ]
        let data = VNCDesktopSizeCodec.encodeSetDesktopSize(width: 3200, height: 1080, screens: screens)
        // 8 字节消息头之后即屏幕布局数据（每条 16 字节）
        let screenBytes = data.subdata(in: 8..<data.count)

        XCTAssertEqual(VNCDesktopSizeCodec.decodeScreens(screenBytes, count: 2), screens)
    }

    func testDecodeScreensRejectsTruncatedLayout() {
        let data = Data(repeating: 0, count: 15)
        XCTAssertNil(VNCDesktopSizeCodec.decodeScreens(data, count: 1),
                     "不足 16 字节必须拒绝，不能越界读取")
        XCTAssertEqual(VNCDesktopSizeCodec.decodeScreens(Data(), count: 0), [],
                       "0 屏是合法布局")
    }

    func testExtendedDesktopSizeReasonAndResultMapping() {
        XCTAssertEqual(VNCDesktopSizeChangeReason(rawValue: 0), .serverChanged)
        XCTAssertEqual(VNCDesktopSizeChangeReason(rawValue: 1), .clientRequested)
        XCTAssertEqual(VNCDesktopSizeChangeReason(rawValue: 2), .otherClientRequested)
        XCTAssertEqual(VNCDesktopSizeChangeReason(rawValue: 99), .unknown(99))

        XCTAssertEqual(VNCDesktopSizeRequestResult(rawValue: 0), .noError)
        XCTAssertEqual(VNCDesktopSizeRequestResult(rawValue: 1), .administrativelyProhibited)
        XCTAssertEqual(VNCDesktopSizeRequestResult(rawValue: 2), .outOfResources)
        XCTAssertEqual(VNCDesktopSizeRequestResult(rawValue: 3), .invalidScreenLayout)
        XCTAssertEqual(VNCDesktopSizeRequestResult(rawValue: 4), .forwarded)
        XCTAssertEqual(VNCDesktopSizeRequestResult(rawValue: 9), .unknown(9))

        XCTAssertFalse(VNCDesktopSizeRequestResult.noError.isFailure)
        XCTAssertFalse(VNCDesktopSizeRequestResult.forwarded.isFailure,
                       "已转发不算失败，最终结果稍后到达")
        XCTAssertTrue(VNCDesktopSizeRequestResult.outOfResources.isFailure)
    }
}

// MARK: - 分辨率策略与尺寸换算

final class VNCResolutionPolicyTests: XCTestCase {

    func testMatchWindowUsesContentAreaPoints() {
        let target = VNCResolutionMath.targetSize(policy: .matchWindow,
                                                  contentSize: CGSize(width: 1000, height: 700),
                                                  displaySize: CGSize(width: 2560, height: 1440))
        XCTAssertEqual(target?.width, 1000)
        XCTAssertEqual(target?.height, 700, "matchWindow 只用内容区域，不用整个窗口/显示器")
    }

    func testMatchDisplayPrefersDisplaySize() {
        let target = VNCResolutionMath.targetSize(policy: .matchDisplay,
                                                  contentSize: CGSize(width: 900, height: 600),
                                                  displaySize: CGSize(width: 1920, height: 1080))
        XCTAssertEqual(target?.width, 1920)
        XCTAssertEqual(target?.height, 1080)
    }

    func testKeepRemoteProducesNoRequest() {
        XCTAssertNil(VNCResolutionMath.targetSize(policy: .keepRemote,
                                                  contentSize: CGSize(width: 1000, height: 700),
                                                  displaySize: CGSize(width: 1920, height: 1080)))
    }

    func testFixedResolutionIsClamped() {
        XCTAssertEqual(VNCResolutionMath.targetSize(policy: .fixed(width: 1920, height: 1080),
                                                    contentSize: .zero,
                                                    displaySize: .zero)?.width, 1920)
        XCTAssertEqual(VNCResolutionMath.targetSize(policy: .fixed(width: 99999, height: 100),
                                                    contentSize: .zero,
                                                    displaySize: .zero)?.width, 8192)
    }

    func testMinimumAndMaximumClamping() {
        XCTAssertEqual(VNCResolutionMath.targetSize(for: CGSize(width: 50, height: 40))?.width, 200)
        XCTAssertEqual(VNCResolutionMath.targetSize(for: CGSize(width: 50, height: 40))?.height, 200)
        XCTAssertEqual(VNCResolutionMath.targetSize(for: CGSize(width: 9000, height: 9000))?.width, 8192)
        XCTAssertNil(VNCResolutionMath.targetSize(for: .zero))
    }

    func testRetinaDoesNotDoubleTargetSize() {
        // Retina 上 backingScaleFactor = 2，但布局/远端尺寸都使用逻辑点：
        // 1440×900 点应得到 1440×900 的远端尺寸，而不是 2880×1800。
        let retinaContent = CGSize(width: 1440, height: 900)
        let target = VNCResolutionMath.targetSize(for: retinaContent)
        XCTAssertEqual(target?.width, 1440)
        XCTAssertEqual(target?.height, 900)
        XCTAssertNotEqual(target?.width, 2880, "不允许重复乘 Retina scale")
    }

    func testPolicyPersistenceRoundTrip() {
        XCTAssertEqual(VNCResolutionPolicy.fromPersistedValue("auto"), .matchWindow)
        XCTAssertEqual(VNCResolutionPolicy.fromPersistedValue("original"), .keepRemote)
        XCTAssertEqual(VNCResolutionPolicy.fromPersistedValue("fixed:1920x1080"),
                       .fixed(width: 1920, height: 1080))
        XCTAssertEqual(VNCResolutionPolicy.fromPersistedValue("garbage"), .matchWindow)
        XCTAssertEqual(VNCResolutionPolicy.matchDisplay.persistedValue, "auto")
        XCTAssertEqual(VNCResolutionPolicy.fixed(width: 1280, height: 720).persistedValue,
                       "fixed:1280x720")
    }

    func testCapabilityResolutionDowngradesWithoutExtendedDesktopSize() {
        let none = VNCCapabilities()
        XCTAssertEqual(VNCDynamicResolutionMode.resolve(capabilities: none,
                                                        policy: .matchWindow,
                                                        disabledReason: nil),
                       .original, "未确认 EDS 时必须降级（Apple VNC Server 场景）")

        let legacyOnly = VNCCapabilities(supportsDesktopSize: true)
        XCTAssertEqual(VNCDynamicResolutionMode.resolve(capabilities: legacyOnly,
                                                        policy: .matchWindow,
                                                        disabledReason: nil),
                       .original, "仅 DesktopSize 只能跟随服务端，不能主动请求")

        let extended = VNCCapabilities(supportsDesktopSize: true,
                                       supportsExtendedDesktopSize: true,
                                       supportsScreenLayout: true)
        XCTAssertEqual(VNCDynamicResolutionMode.resolve(capabilities: extended,
                                                        policy: .matchWindow,
                                                        disabledReason: nil),
                       .dynamic)
        XCTAssertEqual(VNCDynamicResolutionMode.resolve(capabilities: extended,
                                                        policy: .keepRemote,
                                                        disabledReason: nil),
                       .original)
        XCTAssertEqual(VNCDynamicResolutionMode.resolve(capabilities: extended,
                                                        policy: .fixed(width: 1280, height: 720),
                                                        disabledReason: nil),
                       .fixed(width: 1280, height: 720))
        XCTAssertEqual(VNCDynamicResolutionMode.resolve(capabilities: extended,
                                                        policy: .matchWindow,
                                                        disabledReason: "服务端禁止调整桌面尺寸"),
                       .compatibility("服务端禁止调整桌面尺寸"))
    }

    func testModeLabelsDoNotOverpromise() {
        XCTAssertEqual(VNCDynamicResolutionMode.original.label, "原始分辨率")
        XCTAssertEqual(VNCDynamicResolutionMode.compatibility("服务端禁止调整").label, "兼容模式")
        XCTAssertEqual(VNCDynamicResolutionMode.dynamic.label, "动态分辨率")
        XCTAssertEqual(VNCDynamicResolutionMode.fixed(width: 1920, height: 1080).label,
                       "固定 1920×1080")
    }
}

// MARK: - 请求跟踪：成功 / 陈旧响应 / 失败降级

final class VNCDesktopSizeRequestTrackerTests: XCTestCase {

    func testSuccessfulRequestClearsPendingAndStopsDuplicateRequest() {
        var tracker = VNCDesktopSizeRequestTracker()
        tracker.markRequested(width: 1600, height: 900)
        XCTAssertTrue(tracker.handleApplied(width: 1600, height: 900))
        XCTAssertNil(tracker.pending)
        XCTAssertFalse(tracker.shouldSend(width: 1600, height: 900),
                       "已生效的尺寸不重复发送")
        XCTAssertTrue(tracker.shouldSend(width: 1920, height: 1080))
    }

    func testStaleResponseDoesNotClearNewerPendingTarget() {
        var tracker = VNCDesktopSizeRequestTracker()
        tracker.markRequested(width: 1920, height: 1080)
        // 旧请求的响应（尺寸不同）先到
        XCTAssertFalse(tracker.handleApplied(width: 800, height: 600))
        XCTAssertEqual(tracker.pending?.width, 1920,
                       "旧响应不得覆盖新目标")
        XCTAssertEqual(tracker.lastApplied?.width, 800,
                       "仍然记录服务端实际尺寸")
        XCTAssertTrue(tracker.shouldSend(width: 1920, height: 1080),
                      "新目标仍在等待，可继续按最新请求推进")
        XCTAssertTrue(tracker.canRequest)
    }

    func testAdministrativelyProhibitedDisablesFurtherRequests() {
        var tracker = VNCDesktopSizeRequestTracker()
        tracker.markRequested(width: 1920, height: 1080)
        tracker.handleFailure(result: .administrativelyProhibited, width: 1920, height: 1080)

        XCTAssertNil(tracker.pending)
        XCTAssertNotNil(tracker.disabledReason)
        XCTAssertFalse(tracker.canRequest)
        XCTAssertFalse(tracker.shouldSend(width: 1280, height: 720),
                       "服务端禁止后不得无限重试")
    }

    func testOutOfResourcesOnlySkipsThatSize() {
        var tracker = VNCDesktopSizeRequestTracker()
        tracker.markRequested(width: 3840, height: 2160)
        tracker.handleFailure(result: .outOfResources, width: 3840, height: 2160)

        XCTAssertTrue(tracker.canRequest, "资源不足只拒绝该尺寸，不整体禁用")
        XCTAssertFalse(tracker.shouldSend(width: 3840, height: 2160))
        XCTAssertTrue(tracker.shouldSend(width: 1920, height: 1080))
    }

    func testInvalidLayoutDisablesSession() {
        var tracker = VNCDesktopSizeRequestTracker()
        tracker.markRequested(width: 1000, height: 1000)
        tracker.handleFailure(result: .invalidScreenLayout, width: 1000, height: 1000)
        XCTAssertFalse(tracker.canRequest)
    }

    func testTimeoutClearsPendingButAllowsOneRetry() {
        var tracker = VNCDesktopSizeRequestTracker()
        tracker.markRequested(width: 1280, height: 720)
        tracker.markTimedOut()
        XCTAssertNil(tracker.pending)
        XCTAssertTrue(tracker.shouldSend(width: 1280, height: 720),
                      "首次超时不等于服务端拒绝，允许再试一次")
        XCTAssertNil(tracker.disabledReason)
    }

    func testRepeatedTimeoutsDisableSession() {
        var tracker = VNCDesktopSizeRequestTracker()
        tracker.markRequested(width: 1280, height: 720)
        tracker.markTimedOut()
        tracker.markRequested(width: 1280, height: 720)
        tracker.markTimedOut()

        XCTAssertNotNil(tracker.disabledReason,
                        "连续两次无响应视为静默忽略，停止重试")
        XCTAssertFalse(tracker.canRequest)
    }

    func testSuccessfulUpdateResetsTimeoutCount() {
        var tracker = VNCDesktopSizeRequestTracker()
        tracker.markRequested(width: 1024, height: 768)
        tracker.markTimedOut()
        tracker.handleApplied(width: 1024, height: 768)
        XCTAssertEqual(tracker.timeoutCount, 0)
    }
}

// MARK: - 防抖：最新请求优先

@MainActor
final class VNCResizeDebouncerTests: XCTestCase {

    func testRapidResizeOnlyFiresLatestTarget() async throws {
        let debouncer = VNCResizeDebouncer(interval: 0.06)
        let expectation = expectation(description: "debounced")
        var received: [(Int, Int)] = []

        debouncer.setHandler { width, height in
            received.append((width, height))
            expectation.fulfill()
        }

        debouncer.schedule(width: 1000, height: 700)
        debouncer.schedule(width: 1200, height: 800)
        debouncer.schedule(width: 1400, height: 900)

        await fulfillment(of: [expectation], timeout: 1.0)
        // 给潜在的第二次回调留出时间，确认没有多余请求
        try await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(received.count, 1, "快速拖动只发送最后一次目标")
        XCTAssertEqual(received.first?.0, 1400)
        XCTAssertEqual(received.first?.1, 900)
    }

    func testCancelPreventsPendingRequest() async throws {
        let debouncer = VNCResizeDebouncer(interval: 0.05)
        var fired = false
        debouncer.setHandler { _, _ in fired = true }

        debouncer.schedule(width: 800, height: 600)
        debouncer.cancel()

        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(fired, "断开连接后不得继续发送尺寸请求")
    }
}
