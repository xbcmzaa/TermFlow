import XCTest
import CoreGraphics
import RoyalVNCKit
@testable import TermFlow

// MARK: - D3：分辨率请求状态与证据驱动选项

final class VNCD3ResolutionRequestStateTests: XCTestCase {

    func testRequestStateTextsDoNotClaimSuccessEarly() {
        XCTAssertNil(VNCDesktopSizeRequestState.idle.statusText)
        XCTAssertTrue(VNCDesktopSizeRequestState.requesting(width: 1920, height: 1080).isPending)
        XCTAssertEqual(VNCDesktopSizeRequestState.requesting(width: 1920, height: 1080).statusText,
                       "正在请求 1920×1080…")
        XCTAssertEqual(VNCDesktopSizeRequestState.failed("服务端禁止").statusText,
                       "调整失败：服务端禁止")
        XCTAssertEqual(VNCDesktopSizeRequestState.timedOut(width: 1280, height: 720).statusText,
                       "1280×720 请求超时，已保留当前画面")
    }

    func testEvidenceBasedOptionsOnlyContainKnownSizes() {
        let options = VNCResolutionOptions.evidenceBased(
            current: CGSize(width: 2560, height: 1440),
            original: CGSize(width: 2560, height: 1440),
            screens: [],
            persisted: nil
        )
        XCTAssertEqual(options.map(\.id), ["2560x1440"])
        XCTAssertEqual(options.first?.sources, [.current, .original])
        // RFB 没有模式列表：不得凭空出现 1920×1080 等预设
        XCTAssertFalse(options.contains(where: { $0.width == 1920 }))
    }

    func testOptionsMergePersistedAndScreenEvidence() {
        let options = VNCResolutionOptions.evidenceBased(
            current: CGSize(width: 1280, height: 720),
            original: CGSize(width: 2560, height: 1440),
            screens: [CGSize(width: 1920, height: 1080)],
            persisted: (1280, 720)
        )
        XCTAssertEqual(options.map(\.id), ["1280x720", "2560x1440", "1920x1080"])
        XCTAssertEqual(options[0].sources, [.current, .persisted])
        XCTAssertEqual(options[1].sources, [.original])
        XCTAssertEqual(options[2].sources, [.screen])
    }

    func testOptionsIgnoreInvalidSizes() {
        let options = VNCResolutionOptions.evidenceBased(
            current: .zero,
            original: CGSize(width: 0, height: 1440),
            screens: [],
            persisted: (0, 0)
        )
        XCTAssertTrue(options.isEmpty)
    }

    func testKeepRemoteNeverProducesTargetSize() {
        XCTAssertNil(VNCResolutionMath.targetSize(policy: .keepRemote))
        XCTAssertEqual(VNCResolutionMath.targetSize(policy: .fixed(width: 1920, height: 1080))?.width, 1920)
    }
}

// MARK: - D4：多显示器布局识别（只认协议数据）

final class VNCD4MultiMonitorTests: XCTestCase {

    private func screen(_ id: UInt32, _ rect: CGRect) -> VNCScreenDescriptor {
        VNCScreenDescriptor(id: id, frame: rect)
    }

    func testSingleLargeFramebufferIsNotMultiMonitor() {
        let layout = VNCDesktopLayout.make(
            framebufferSize: CGSize(width: 5120, height: 2880),
            screens: [screen(1, CGRect(x: 0, y: 0, width: 5120, height: 2880))]
        )
        XCTAssertTrue(layout.isTrustworthy)
        XCTAssertFalse(layout.isMultiMonitor, "单个大屏不等于多显示器")
        XCTAssertNil(layout.cropRect(forScreenID: 1))
        XCTAssertTrue(VNCMultiMonitorMath.allowsResolutionChange(layout))
    }

    func testNoScreensMeansSingleFramebufferWithoutControls() {
        let layout = VNCDesktopLayout.make(framebufferSize: CGSize(width: 1920, height: 1080), screens: [])
        XCTAssertFalse(layout.isTrustworthy)
        XCTAssertFalse(layout.isMultiMonitor)
        XCTAssertNil(layout.untrustedReason, "没有布局信息不是“不可信”，只是未声明")
    }

    func testHorizontalDualMonitorLayout() {
        let layout = VNCDesktopLayout.make(
            framebufferSize: CGSize(width: 3840, height: 1080),
            screens: [screen(1, CGRect(x: 0, y: 0, width: 1920, height: 1080)),
                      screen(2, CGRect(x: 1920, y: 0, width: 1920, height: 1080))]
        )
        XCTAssertTrue(layout.isMultiMonitor)
        XCTAssertFalse(layout.hasGaps)
        XCTAssertEqual(layout.cropRect(forScreenID: 2), CGRect(x: 1920, y: 0, width: 1920, height: 1080))
        XCTAssertFalse(VNCMultiMonitorMath.allowsResolutionChange(layout))
    }

    func testVerticalLayoutWithDifferentHeights() {
        let layout = VNCDesktopLayout.make(
            framebufferSize: CGSize(width: 1920, height: 2160),
            screens: [screen(1, CGRect(x: 0, y: 0, width: 1920, height: 1080)),
                      screen(2, CGRect(x: 0, y: 1080, width: 1600, height: 1080))]
        )
        XCTAssertTrue(layout.isMultiMonitor)
        XCTAssertEqual(layout.screens[1].sizeText, "1600 × 1080")
        XCTAssertTrue(layout.hasGaps, "宽度不同会在布局里留下空隙")
    }

    func testNegativeCoordinatesArePreserved() {
        let layout = VNCDesktopLayout.make(
            framebufferSize: CGSize(width: 3840, height: 1080),
            screens: [screen(1, CGRect(x: -1920, y: 0, width: 1920, height: 1080)),
                      screen(2, CGRect(x: 0, y: 0, width: 1920, height: 1080))]
        )
        XCTAssertFalse(layout.isTrustworthy, "Framebuffer 不能包含负坐标屏幕")
        XCTAssertNotNil(layout.untrustedReason)
    }

    func testOverlappingScreensAreRejected() {
        let layout = VNCDesktopLayout.make(
            framebufferSize: CGSize(width: 3840, height: 1080),
            screens: [screen(1, CGRect(x: 0, y: 0, width: 2000, height: 1080)),
                      screen(2, CGRect(x: 1920, y: 0, width: 1920, height: 1080))]
        )
        XCTAssertFalse(layout.isTrustworthy)
        XCTAssertEqual(layout.untrustedReason, "屏幕矩形互相重叠")
        XCTAssertFalse(layout.isMultiMonitor)
    }

    func testLayoutMustMatchFramebufferBoundingBox() {
        let layout = VNCDesktopLayout.make(
            framebufferSize: CGSize(width: 5120, height: 1080),
            screens: [screen(1, CGRect(x: 0, y: 0, width: 1920, height: 1080)),
                      screen(2, CGRect(x: 1920, y: 0, width: 1920, height: 1080))]
        )
        XCTAssertFalse(layout.isTrustworthy)
        XCTAssertEqual(layout.untrustedReason, "屏幕布局与 Framebuffer 尺寸不一致")
    }

    func testScreenSummariesAreReadOnlyFacts() {
        let layout = VNCDesktopLayout.make(
            framebufferSize: CGSize(width: 3840, height: 1080),
            screens: [screen(7, CGRect(x: 0, y: 0, width: 1920, height: 1080)),
                      screen(9, CGRect(x: 1920, y: 0, width: 1920, height: 1080))]
        )
        XCTAssertEqual(VNCMultiMonitorMath.screenSummaries(layout),
                       ["屏幕 1：1920 × 1080 · 位置 (0, 0)",
                        "屏幕 2：1920 × 1080 · 位置 (1920, 0)"])
    }

    func testCropRectRequiresMultiMonitor() {
        let single = VNCDesktopLayout.make(
            framebufferSize: CGSize(width: 1920, height: 1080),
            screens: [screen(3, CGRect(x: 0, y: 0, width: 1920, height: 1080))]
        )
        XCTAssertNil(single.cropRect(forScreenID: 3))
        XCTAssertNil(single.cropRect(forScreenID: nil))
    }
}

// MARK: - D4：单屏查看的坐标映射（复用 D1 显示数学）

final class VNCD4ScreenCropMappingTests: XCTestCase {

    func testClickInsideSecondScreenMapsToFramebufferCoordinates() {
        // 显示区域 = 第二块屏（1920..3840），1 远端像素 = 1 逻辑点
        let position = VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: CGPoint(x: 100, y: 50),
            contentRect: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            displayScale: 1,
            framebufferSize: CGSize(width: 3840, height: 1080),
            sourceOrigin: CGPoint(x: 1920, y: 0),
            sourceSize: CGSize(width: 1920, height: 1080)
        )
        XCTAssertEqual(position, CGPoint(x: 2020, y: 50))
    }

    func testCropMappingClampsToVisibleScreen() {
        let position = VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: CGPoint(x: 5000, y: 5000),
            contentRect: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            displayScale: 1,
            framebufferSize: CGSize(width: 3840, height: 1080),
            sourceOrigin: CGPoint(x: 1920, y: 0),
            sourceSize: CGSize(width: 1920, height: 1080)
        )
        XCTAssertNil(position, "黑边/越界点击不应发送远端事件")
    }

    func testCropMappingAtRightBottomCorner() {
        let position = VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: CGPoint(x: 1919, y: 1079),
            contentRect: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            displayScale: 1,
            framebufferSize: CGSize(width: 3840, height: 1080),
            sourceOrigin: CGPoint(x: 1920, y: 0),
            sourceSize: CGSize(width: 1920, height: 1080)
        )
        XCTAssertEqual(position, CGPoint(x: 3839, y: 1079))
    }

    func testCropRespectsScale() {
        // 单屏 1920×1080 缩放到 960×540 显示：点击 (480, 270) 应映射到屏幕中心
        let position = VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: CGPoint(x: 480, y: 270),
            contentRect: CGRect(x: 0, y: 0, width: 960, height: 540),
            displayScale: 0.5,
            framebufferSize: CGSize(width: 3840, height: 1080),
            sourceOrigin: CGPoint(x: 0, y: 0),
            sourceSize: CGSize(width: 1920, height: 1080)
        )
        XCTAssertEqual(position, CGPoint(x: 960, y: 540))
    }

    func testFullFramebufferBehaviourUnchanged() {
        // 不传 sourceOrigin/sourceSize 时与 D1 行为完全一致
        let position = VNCFramebufferDisplayMath.remotePixelPosition(
            viewPoint: CGPoint(x: 100, y: 50),
            contentRect: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            displayScale: 1,
            framebufferSize: CGSize(width: 1920, height: 1080)
        )
        XCTAssertEqual(position, CGPoint(x: 100, y: 50))
    }
}

// MARK: - D5：SFTP 关联的生命周期与共享语义

final class VNCD5FallbackLifecycleTests: XCTestCase {

    private func config(_ name: String, proto: SessionProtocol, host: String = "10.0.0.8") -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = host
        config.port = proto == .vnc ? 5900 : 22
        config.proto = proto
        return config
    }

    func testTwoVNCSessionsCanShareOneSFTPConfig() {
        let ssh = config("构建机 SFTP", proto: .ssh)
        var vncA = config("桌面 A", proto: .vnc)
        var vncB = config("桌面 B", proto: .vnc)
        vncA.protoSettings.fileFallbackSessionID = ssh.id
        vncB.protoSettings.fileFallbackSessionID = ssh.id

        let sessions = [ssh, vncA, vncB]
        XCTAssertEqual(VNCFallbackResolver.resolve(for: vncA, sessions: sessions).session?.id, ssh.id)
        XCTAssertEqual(VNCFallbackResolver.resolve(for: vncB, sessions: sessions).session?.id, ssh.id)
    }

    func testRemovingVNCSessionDoesNotDeleteLinkedSSHConfig() {
        let ssh = config("构建机 SFTP", proto: .ssh)
        var vnc = config("桌面 A", proto: .vnc)
        vnc.protoSettings.fileFallbackSessionID = ssh.id

        // VNC 会话被关闭/移除后，SSH 配置仍在；只是关联变成本地无效
        let remaining = [ssh]
        let resolution = VNCFallbackResolver.resolve(linkedID: vnc.protoSettings.fileFallbackSessionID,
                                                     sessions: remaining)
        XCTAssertEqual(resolution.session?.id, ssh.id, "关闭 VNC 不得删除关联的 SSH 配置")
        XCTAssertFalse(resolution.brokenLink)
    }

    func testDeletedLinkIsReportedNotGuessed() {
        var vnc = config("桌面 A", proto: .vnc)
        vnc.protoSettings.fileFallbackSessionID = UUID()
        let resolution = VNCFallbackResolver.resolve(for: vnc, sessions: [vnc])
        XCTAssertNil(resolution.session)
        XCTAssertTrue(resolution.brokenLink)
    }

    func testLinkedIDOverloadMatchesConfigOverload() {
        let ssh = config("构建机 SFTP", proto: .ssh)
        var vnc = config("桌面 A", proto: .vnc)
        vnc.protoSettings.fileFallbackSessionID = ssh.id
        let sessions = [ssh, vnc]
        XCTAssertEqual(VNCFallbackResolver.resolve(for: vnc, sessions: sessions).session?.id,
                       VNCFallbackResolver.resolve(linkedID: ssh.id, sessions: sessions).session?.id)
    }
}
