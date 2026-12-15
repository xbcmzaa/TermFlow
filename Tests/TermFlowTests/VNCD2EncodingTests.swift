import XCTest
import RoyalVNCKit
@testable import TermFlow

// MARK: - 画质 → 像素格式 / 编码（TF-VNC-D2）

final class VNCQualityProfileTests: XCTestCase {

    func testBalancedDefaultsTo32BitPixelFormat() {
        let depth = VNCQualityProfile.colorDepth(for: "balanced")

        XCTAssertEqual(depth, .depth24Bit)
        XCTAssertEqual(depth.bitsPerPixel, 32, "Balanced 必须是 32bpp")
        XCTAssertEqual(depth.bytesPerPixel, 4)
        XCTAssertTrue(depth.isTrueColor)
    }

    func testHighUses32BitPixelFormat() {
        let depth = VNCQualityProfile.colorDepth(for: "high")

        XCTAssertEqual(depth, .depth24Bit)
        XCTAssertEqual(depth.bitsPerPixel, 32)
        XCTAssertTrue(depth.isTrueColor)
    }

    func testLowBandwidthKeepsLowerColorDepth() {
        let depth = VNCQualityProfile.colorDepth(for: "low")

        XCTAssertEqual(depth, .depth8Bit)
        XCTAssertEqual(depth.bitsPerPixel, 8)
        XCTAssertFalse(depth.isTrueColor, "8bpp 使用颜色映射，不是 true color")
    }

    func testUnknownQualityFallsBackToBalanced() {
        XCTAssertEqual(VNCQualityProfile.colorDepth(for: "weird"), .depth24Bit)
        XCTAssertEqual(VNCQualityProfile.frameEncodings(for: "weird"),
                       VNCQualityProfile.frameEncodings(for: "balanced"))
    }

    func testBalancedKeepsTightAndZRLE() {
        let encodings = VNCQualityProfile.frameEncodings(for: "balanced")

        XCTAssertTrue(encodings.contains(.tight), "32bpp 下 Tight 不应被裁剪")
        XCTAssertTrue(encodings.contains(.zrle), "32bpp 下 ZRLE 不应被裁剪")
        XCTAssertTrue(encodings.contains(.zlib))
        XCTAssertTrue(encodings.contains(.hextile))

        for encoding in encodings {
            XCTAssertTrue(VNCEncodingSupport.isSupported(encoding, colorDepth: .depth24Bit))
        }
        XCTAssertTrue(VNCEncodingSupport.unsupportedEncodings(encodings, colorDepth: .depth24Bit).isEmpty)
    }

    func testHighKeepsAllEfficientEncodings() {
        let encodings = VNCQualityProfile.frameEncodings(for: "high")

        XCTAssertEqual(encodings, [.tight, .zrle, .zlib, .hextile])
        XCTAssertTrue(VNCEncodingSupport.unsupportedEncodings(encodings, colorDepth: .depth24Bit).isEmpty)
    }

    func testLowBandwidthOnlyDeclaresSupportedEncodings() {
        let encodings = VNCQualityProfile.frameEncodings(for: "low")

        XCTAssertFalse(encodings.contains(.tight), "8bpp 下 Tight 不可用，不应声明")
        XCTAssertFalse(encodings.contains(.zrle), "8bpp 下 ZRLE 不可用，不应声明")

        for encoding in encodings {
            XCTAssertTrue(VNCEncodingSupport.isSupported(encoding, colorDepth: .depth8Bit))
        }
    }

    // TF-VNC-PERF-01：Tight JPEG 质量 / 压缩等级按画质档位映射（对齐 Netcatty 预设）
    func testTightQualityKnobsFollowQualityPresets() {
        XCTAssertEqual(VNCQualityProfile.jpegQuality(for: "high"), 9)
        XCTAssertEqual(VNCQualityProfile.jpegQuality(for: "balanced"), 6)
        XCTAssertEqual(VNCQualityProfile.jpegQuality(for: "low"), 3)
        XCTAssertEqual(VNCQualityProfile.jpegQuality(for: "weird"), 6, "未知档位按均衡处理")

        XCTAssertEqual(VNCQualityProfile.compressionLevel(for: "high"), 2)
        XCTAssertEqual(VNCQualityProfile.compressionLevel(for: "balanced"), 5)
        XCTAssertEqual(VNCQualityProfile.compressionLevel(for: "low"), 7)

        // 非法输入不再影响其它档位
        XCTAssertEqual(VNCQualityProfile.compressionLevel(for: ""), 5)
    }

    func testQualitySummaryMentionsTightParametersOnlyWhenTightUsed() {
        XCTAssertTrue(VNCQualityProfile.summary(for: "balanced").contains("Tight JPEG q6"))
        XCTAssertFalse(VNCQualityProfile.summary(for: "low").contains("Tight JPEG"),
                       "8bpp 档不声明 Tight，摘要不应出现 JPEG 质量")
    }

    func testTightAndZRLEAreUnsupportedOn16Bit() {
        // 回归：16bpp（D0 的 Balanced 默认值）会让库移除 Tight/ZRLE。
        XCTAssertFalse(VNCEncodingSupport.isSupported(.tight, colorDepth: .depth16Bit))
        XCTAssertFalse(VNCEncodingSupport.isSupported(.zrle, colorDepth: .depth16Bit))
        XCTAssertTrue(VNCEncodingSupport.isSupported(.zlib, colorDepth: .depth16Bit))
        XCTAssertTrue(VNCEncodingSupport.isSupported(.hextile, colorDepth: .depth16Bit))
        XCTAssertEqual(VNCEncodingSupport.unsupportedEncodings([.tight, .zrle, .zlib, .hextile],
                                                               colorDepth: .depth16Bit),
                       [.tight, .zrle])
    }
}

// MARK: - Continuous Updates 状态机

final class VNCContinuousUpdatesStateTests: XCTestCase {

    func testInitialStateIsUnavailableAndInactive() {
        let state = VNCContinuousUpdatesState()

        XCTAssertEqual(state.status, .unavailable)
        XCTAssertFalse(state.isActive)
        XCTAssertEqual(state.enableAttempts, 0)
    }

    func testFirstAdvertisementAllowsOneEnable() {
        let state = VNCContinuousUpdatesState()
        let now = Date()

        XCTAssertTrue(state.noteServerSupportsContinuousUpdates(now: now))
        XCTAssertEqual(state.status, .awaitingEnable)

        state.noteEnableRequested(now: now)
        XCTAssertEqual(state.status, .enabled)
        XCTAssertTrue(state.isActive)
        XCTAssertEqual(state.enableAttempts, 1)
    }

    func testRepeatedImmediateDisablesFallBack() {
        let state = VNCContinuousUpdatesState()
        let now = Date()

        XCTAssertTrue(state.noteServerSupportsContinuousUpdates(now: now))
        state.noteEnableRequested(now: now)

        // 服务端在启用后立即结束（模拟拒绝/反复终止）
        XCTAssertTrue(state.noteServerSupportsContinuousUpdates(now: now.addingTimeInterval(0.2)))
        state.noteEnableRequested(now: now.addingTimeInterval(0.2))

        XCTAssertFalse(state.noteServerSupportsContinuousUpdates(now: now.addingTimeInterval(0.4)),
                       "连续两次立即终止必须停止自动启用")
        XCTAssertEqual(state.status, .fellBack)
        XCTAssertFalse(state.isActive)
    }

    func testAutoEnableIsBounded() {
        let state = VNCContinuousUpdatesState()
        var now = Date()

        for index in 0..<VNCContinuousUpdatesState.maxAutoEnableAttempts {
            XCTAssertTrue(state.noteServerSupportsContinuousUpdates(now: now),
                          "第 \(index + 1) 次声明应允许启用")
            state.noteEnableRequested(now: now)
            now = now.addingTimeInterval(5)
        }

        XCTAssertFalse(state.noteServerSupportsContinuousUpdates(now: now),
                       "超过上限后不得继续发送启用请求")
        XCTAssertEqual(state.status, .fellBack)
        XCTAssertEqual(state.enableAttempts, VNCContinuousUpdatesState.maxAutoEnableAttempts)
    }

    func testDisconnectStopsFurtherEnables() {
        let state = VNCContinuousUpdatesState()

        state.noteEnableRequested()
        XCTAssertTrue(state.isActive)

        state.noteStopped()

        XCTAssertEqual(state.status, .stopped)
        XCTAssertFalse(state.isActive)
        XCTAssertFalse(state.noteServerSupportsContinuousUpdates(),
                       "断开后即使收到声明也不得重新启用")
    }

    func testEnableFailedReturnsToAwaiting() {
        let state = VNCContinuousUpdatesState()

        XCTAssertTrue(state.noteServerSupportsContinuousUpdates())
        state.noteEnableRequested()
        state.noteEnableFailed()

        XCTAssertEqual(state.status, .awaitingEnable)
        XCTAssertFalse(state.isActive)
    }

    func testStatusDescriptionsAreStable() {
        XCTAssertTrue(VNCContinuousUpdatesStatus.enabled.localizedDescription.contains("已启用"))
        XCTAssertTrue(VNCContinuousUpdatesStatus.fellBack.localizedDescription.contains("回退"))
        XCTAssertTrue(VNCContinuousUpdatesStatus.unavailable.localizedDescription.contains("未声明"))
    }
}
