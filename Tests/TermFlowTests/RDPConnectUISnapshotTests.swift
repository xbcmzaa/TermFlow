import Testing
import SwiftUI
import AppKit
@testable import TermFlow

/// v0.28.39：RDP 连接过程界面离屏渲染存档（验收截图素材）。
///
/// 真实 SwiftUI 渲染管线（非示意稿），三种状态各出一张 PNG：
/// - preparing：等待工作区布局（步骤 1 进行中）
/// - syncing：已过安全协商/通道/PostConnect，等待首帧（步骤 1–3 完成、4 进行中）
/// - failed：连接失败（错误原因 + 重试/关闭）
/// 写入项目 `.temp/ui-verify/`（可随时清理）。
@Suite(.serialized)
@MainActor
struct RDPConnectUISnapshotTests {

    private func makeSession(deferred: Bool = true) -> RDPNativeSession {
        var config = SessionConfig()
        config.host = "192.0.2.10"
        config.port = 3389
        config.username = "Administrator"
        config.proto = .rdp
        return RDPNativeSession(config: config, username: "Administrator", domain: nil,
                                password: "p", fingerprint: nil,
                                initialSize: CGSize(width: 2259, height: 1592),
                                deferredStart: deferred)
    }

    private func renderPNG<V: View>(_ view: V, size: CGSize) -> Data? {
        let hosting = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return rep.representation(using: .png, properties: [:])
    }

    private func archiveDir() -> URL? {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let dir = cwd.appendingPathComponent(".temp/ui-verify", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("连接过程界面离屏渲染：准备 / 同步中 / 失败（PNG 存档）")
    func renderConnectStages() throws {
        _ = NSApplication.shared
        let size = CGSize(width: 700, height: 420)

        // ① 准备连接（等待布局）
        let preparing = makeSession()
        let preparingPNG = try #require(
            renderPNG(ZStack {
                TermFlowPalette.windowBackground
                RDPConnectingView(session: preparing,
                                  onCancel: {}, onRetry: {}, onCloseFailure: {})
            }, size: size),
            "准备阶段渲染失败")
        preparing.close()   // 关闭兜底启动任务（不发起真实连接）

        // ② 同步画面（已过通道/PostConnect，等首帧）
        let syncing = makeSession()
        syncing.engine.handleState(0, lastError: 0)
        syncing.engine.handleState(4, lastError: 0)
        syncing.engine.handleResize(2259, 1592)
        syncing.engine.handleState(1, lastError: 0)
        let syncingPNG = try #require(
            renderPNG(ZStack {
                TermFlowPalette.windowBackground
                RDPConnectingView(session: syncing,
                                  onCancel: {}, onRetry: {}, onCloseFailure: {})
            }, size: size),
            "同步阶段渲染失败")
        syncing.close()

        // ③ 失败（登录失败）——纯 UI 快照：直接驱动阶段事件，不发起真实连接
        //（避免测试访问真实内网服务器；阶段/失败文案与运行时同源）
        let failed = makeSession()
        failed.engine.handleState(0, lastError: 0)
        failed.engine.handleState(3, lastError: 0x00020014)
        let failedPNG = try #require(
            renderPNG(ZStack {
                TermFlowPalette.windowBackground
                RDPConnectingView(session: failed,
                                  onCancel: {}, onRetry: {}, onCloseFailure: {})
            }, size: size),
            "失败阶段渲染失败")
        failed.close()

        // 三态内容互异且有实际渲染内容（非空白占位）
        #expect(preparingPNG.count > 8_000, "准备阶段应有实际内容（\(preparingPNG.count) 字节）")
        #expect(syncingPNG.count > 8_000, "同步阶段应有实际内容（\(syncingPNG.count) 字节）")
        #expect(failedPNG.count > 8_000, "失败阶段应有实际内容（\(failedPNG.count) 字节）")
        #expect(preparingPNG != syncingPNG, "不同阶段渲染应可区分")
        #expect(syncingPNG != failedPNG, "失败态渲染应可区分")

        if let dir = archiveDir() {
            try preparingPNG.write(to: dir.appendingPathComponent("rdp-connect-preparing.png"))
            try syncingPNG.write(to: dir.appendingPathComponent("rdp-connect-syncing.png"))
            try failedPNG.write(to: dir.appendingPathComponent("rdp-connect-failed.png"))
        }
    }
}