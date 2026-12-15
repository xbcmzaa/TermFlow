import XCTest
import SwiftUI
@testable import TermFlow

// MARK: - VNC 工具栏视觉统一（TF-VNC-UI-01）
//
// 覆盖：密度分档、入口可达性（被收起的入口必须能在「更多」中找到）、
// 连接状态文案、文件传输关联状态、模型 → 展示状态的映射。

private extension SessionConfig {
    init(vncHost host: String) {
        self.init()
        self.proto = .vnc
        self.host = host
    }
}

@MainActor
final class VNCToolbarLayoutTests: XCTestCase {

    // MARK: 密度分档（与 RDP 同一套阈值）

    func testDensityThresholdsMatchRDP() {
        XCTAssertEqual(VNCToolbarLayout.density(for: 619), .narrow)
        XCTAssertEqual(VNCToolbarLayout.density(for: 620), .compact)
        XCTAssertEqual(VNCToolbarLayout.density(for: 899), .compact)
        XCTAssertEqual(VNCToolbarLayout.density(for: 900), .wide)
        XCTAssertEqual(VNCToolbarLayout.density(for: 1200), .wide)
    }

    func testWideHasNoOverflowWhileCompactAndNarrowDo() {
        XCTAssertFalse(VNCToolbarLayout.showsOverflowButton(for: .wide),
                       "宽屏全部入口平铺，不显示「更多」")
        XCTAssertTrue(VNCToolbarLayout.showsOverflowButton(for: .compact))
        XCTAssertTrue(VNCToolbarLayout.showsOverflowButton(for: .narrow))
    }

    // MARK: 入口可达性：收起不等于删除

    func testEveryEntryRemainsReachableAtEveryDensity() {
        for density in [RemoteDesktopToolbarDensity.wide, .compact, .narrow] {
            let inline = VNCToolbarLayout.inlineEntries(for: density)
            let overflow = VNCToolbarLayout.overflowEntries(for: density)
            XCTAssertTrue(inline.isDisjoint(with: overflow),
                          "\(density)：同一入口不得既平铺又收起")
            XCTAssertEqual(inline.union(overflow), Set(VNCToolbarEntry.allCases),
                           "\(density)：所有入口必须可达（平铺或「更多」）")
        }
    }

    func testNarrowKeepsOnlyCoreStatusAndFullscreen() {
        XCTAssertEqual(VNCToolbarLayout.inlineEntries(for: .narrow), [.fullscreen],
                       "窄屏只保留全屏，其余全部进「更多」")
        let overflow = VNCToolbarLayout.overflowEntries(for: .narrow)
        XCTAssertTrue(overflow.isSuperset(of: [
            .environment, .systemKeys, .virtualTerminal, .desktopActions,
            .refresh, .screenshot, .fileTransfer, .displaySettings,
            .performance, .detachWindow, .reconnect, .disconnect
        ]))
    }

    func testCompactKeepsIconsButCollapsesTextEntries() {
        let inline = VNCToolbarLayout.inlineEntries(for: .compact)
        XCTAssertTrue(inline.isSuperset(of: [
            .environment, .refresh, .screenshot, .fileTransfer, .displaySettings,
            .performance, .disconnect, .fullscreen
        ]), "紧凑档保留分辨率、连接状态与图标入口")
        XCTAssertFalse(inline.contains(.systemKeys), "系统键是文字型低频入口，收紧凑菜单")
        XCTAssertFalse(inline.contains(.virtualTerminal))
        XCTAssertFalse(inline.contains(.detachWindow))
        XCTAssertFalse(inline.contains(.desktopActions), "桌面动作在紧凑档收进菜单")
    }

    func testWideCoversAllEntriesInline() {
        XCTAssertEqual(VNCToolbarLayout.inlineEntries(for: .wide), Set(VNCToolbarEntry.allCases))
    }

    func testStageTextUsesSharedStageList() {
        XCTAssertEqual(VNCToolbarLayout.connectStages.count, 3)
        XCTAssertEqual(VNCToolbarLayout.stageText(0), "建立 TCP 连接")
        XCTAssertEqual(VNCToolbarLayout.stageText(1), "RFB 握手与认证")
        XCTAssertEqual(VNCToolbarLayout.stageText(3), "首帧画面", "越界阶段回落到最后一阶段")
    }

    // MARK: 会话操作按钮随阶段出现

    func testSessionActionsFollowPhase() {
        XCTAssertTrue(VNCToolbarLayout.showsSessionAction(.disconnect, density: .wide,
                                                          status: .connected))
        XCTAssertTrue(VNCToolbarLayout.showsSessionAction(.disconnect, density: .wide,
                                                          status: .connecting(stage: "建立 TCP 连接")),
                      "连接中显示取消入口")
        XCTAssertFalse(VNCToolbarLayout.showsSessionAction(.disconnect, density: .wide,
                                                           status: .failed("x")),
                       "失败态不显示断开（没有可断开的连接）")
        XCTAssertTrue(VNCToolbarLayout.showsSessionAction(.reconnect, density: .wide,
                                                          status: .failed("x")),
                      "宽屏失败态直接显示重连")
        XCTAssertTrue(VNCToolbarLayout.showsSessionAction(.reconnect, density: .wide,
                                                          status: .disconnected))
        XCTAssertFalse(VNCToolbarLayout.showsSessionAction(.reconnect, density: .wide,
                                                           status: .connected))
        XCTAssertFalse(VNCToolbarLayout.showsSessionAction(.reconnect, density: .narrow,
                                                           status: .failed("x")),
                       "窄屏重连收进「更多」菜单")
        XCTAssertTrue(VNCToolbarLayout.showsSessionAction(.fullscreen, density: .narrow,
                                                          status: .disconnected),
                      "全屏在任何阶段与密度都可用（客户端窗口行为）")
    }

    // MARK: 状态与文案

    func testStatusTextForEveryPhase() {
        var presentation = VNCToolbarPresentation()
        presentation.status = .connecting(stage: "RFB 握手与认证")
        XCTAssertEqual(presentation.statusText, "连接中 · RFB 握手与认证")
        XCTAssertTrue(presentation.isConnecting)

        presentation.status = .connected
        XCTAssertEqual(presentation.statusText, "已连接")
        XCTAssertTrue(presentation.isConnected)

        presentation.status = .failed("Authentication failed")
        XCTAssertEqual(presentation.statusText, "连接失败")
        XCTAssertEqual(presentation.failureDetail, "Authentication failed",
                       "失败原因必须可追溯（tooltip），而不是只显示「连接失败」")

        presentation.status = .disconnected
        XCTAssertEqual(presentation.statusText, "已断开")
        XCTAssertNil(presentation.failureDetail)
    }

    func testFileLinkCopyDoesNotPretendNativeTransfer() {
        var presentation = VNCToolbarPresentation()
        presentation.fileLink = .linked(name: "文件服务器", endpoint: "10.0.0.8:22")
        XCTAssertTrue(presentation.hasFileLink)
        XCTAssertEqual(presentation.fileLinkTitle, "文件传输")
        XCTAssertTrue(presentation.fileLinkHelp.contains("没有文件通道"))

        presentation.fileLink = .broken
        XCTAssertFalse(presentation.hasFileLink)
        XCTAssertEqual(presentation.fileLinkTitle, "文件传输（关联失效）")
        XCTAssertTrue(presentation.fileLinkHelp.contains("配置不存在"))

        presentation.fileLink = .none
        XCTAssertEqual(presentation.fileLinkTitle, "文件传输（未关联）")
        XCTAssertTrue(presentation.fileLinkHelp.contains("SSH/SFTP"))
    }

    // MARK: 模型 → 展示状态

    func testPresentationDerivesFromModelWithoutSideEffects() {
        var config = SessionConfig(vncHost: "192.168.1.20")
        config.port = 0
        config.protoSettings.commandEnvironment = "desktop.windows"
        let model = VNCWindowModel(config: config, password: "")

        let presentation = VNCToolbarPresentation(model: model)
        XCTAssertEqual(presentation.endpoint, "192.168.1.20:5900",
                       "端口缺省时按 RFB 5900 显示")
        XCTAssertEqual(presentation.resolutionText, "—", "未出画时不伪造分辨率")
        XCTAssertEqual(presentation.platformSymbol, "pc")
        XCTAssertEqual(presentation.environmentTitle, "Windows 桌面")
        XCTAssertEqual(presentation.status, .connecting(stage: "建立 TCP 连接"))
        XCTAssertFalse(presentation.canTakeScreenshot, "未连接不可截图")
        XCTAssertEqual(presentation.fileLink, .none)
        XCTAssertFalse(presentation.isPerformancePanelVisible)
    }

    func testExpiredFallbackLinkIsReportedAsBroken() {
        var config = SessionConfig(vncHost: "192.168.1.20")
        config.protoSettings.fileFallbackSessionID = UUID()
        let model = VNCWindowModel(config: config, password: "")

        let presentation = VNCToolbarPresentation(model: model)
        XCTAssertEqual(presentation.fileLink, .broken,
                       "配置已被删除时必须显示失效，而不是静默当作未关联")
    }

    func testLinkedFallbackSessionShowsExplicitTarget() {
        var ssh = SessionConfig()
        ssh.proto = .ssh
        ssh.name = "文件服务器"
        ssh.host = "10.0.0.8"
        ssh.port = 22

        var config = SessionConfig(vncHost: "192.168.1.20")
        config.protoSettings.fileFallbackSessionID = ssh.id

        let model = VNCWindowModel(config: config, password: "")
        model.updateFallbackSessions([ssh])

        let presentation = VNCToolbarPresentation(model: model)
        XCTAssertEqual(presentation.fileLink,
                       .linked(name: "文件服务器", endpoint: "10.0.0.8:22"))
        XCTAssertTrue(presentation.hasFileLink)
    }

    // MARK: 桌面动作入口（不因收纳丢失）

    func testDesktopActionsStillFilteredByEnvironment() {
        let linux = Set(VNCDesktopActionLibrary.visible(in: .linuxDesktop).map(\.id))
        XCTAssertTrue(linux.contains("vnc.ctrl-alt-f1"),
                      "Linux 桌面动作过滤不受工具栏改造影响")
        XCTAssertFalse(linux.contains("vnc.ctrl-alt-del"))

        let windows = Set(VNCDesktopActionLibrary.visible(in: .windowsDesktop).map(\.id))
        XCTAssertTrue(windows.contains("vnc.ctrl-alt-del"))
    }
}
