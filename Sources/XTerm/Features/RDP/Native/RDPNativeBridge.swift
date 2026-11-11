import Foundation
import AppKit
import SwiftUI

/// Phase 2：RDP 原生 Tab 集成桥。
///
/// - 开关：TERMFLOW_RDP_NATIVE=0 显式回退旧 sdl-freerdp 子进程路径（默认原生）；
/// - openNativeTab：探针/证书验证通过后由 rdpLaunchRealSession 调用——
///   凭据/指纹/初始尺寸拼装 → RDPNativeSession 插入 openTabs；
/// - 快照：RDP Tab 不持久化（远程会话不自动重连，与工作区恢复语义一致）。
@MainActor
enum RDPNativeBridge {
    /// 原生渲染总开关（默认开；TERMFLOW_RDP_NATIVE=0 回退子进程路径）
    static var isNativeEnabled: Bool {
        if let raw = ProcessInfo.processInfo.environment["TERMFLOW_RDP_NATIVE"],
           raw == "0" || raw.caseInsensitiveCompare("false") == .orderedSame {
            return false
        }
        return true
    }

    /// 主工作区可用尺寸（中央区占比估计——连接期请求初始桌面尺寸，连上后由
    /// v0.28.37 首帧补发按真实视图尺寸精化）。v0.28.38：换算统一走 RDPGeometryMath
    /// （四域唯一事实源，消除散落的 scale/占比重复计算）。
    /// 对照实验开关（审计 E-4）：TERMFLOW_RDP_INITIAL_SIZE=1280x720 覆盖——
    /// 与旧 SDL 路径初始尺寸对照，验证初始尺寸协商/会话新建行为差异；默认关。
    private static var estimatedInitialSize: CGSize {
        if let raw = ProcessInfo.processInfo.environment["TERMFLOW_RDP_INITIAL_SIZE"],
           let parsed = parseInitialSize(raw) {
            return parsed
        }
        let frame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        return RDPGeometryMath.initialRemoteEstimate(visibleFrame: frame, backingScale: scale)
    }

    private static func parseInitialSize(_ raw: String) -> CGSize? {
        let parts = raw.split(separator: "x").compactMap { Int($0) }
        guard parts.count == 2,
              (200...8192).contains(parts[0]), (150...8192).contains(parts[1]) else { return nil }
        return CGSize(width: parts[0], height: parts[1])
    }

    /// 打开（或聚焦）RDP 原生 Tab；返回 nil = 成功，否则为错误描述
    static func openNativeTab(appState: AppState, config: SessionConfig,
                              username: String, domain: String?, password: String,
                              fingerprint: String?) -> String? {
        // 已有同配置 Tab：聚焦即可（引擎已在跑）
        if let existing = appState.openTabs.first(where: { $0.configID == config.id }),
           case .rdp(let s) = existing {
            appState.activeTabID = s.id
            return nil
        }

        let session = RDPNativeSession(config: config, username: username, domain: domain,
                                       password: password, fingerprint: fingerprint,
                                       initialSize: estimatedInitialSize)
        session.onReconnect = { [weak appState] in
            appState?.connect(config)
        }
        appState.openTabs.append(.rdp(session))
        appState.activeTabID = session.id
        return nil
    }
}
