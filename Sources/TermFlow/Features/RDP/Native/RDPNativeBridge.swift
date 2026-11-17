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

    /// 主工作区可用尺寸（中央区占比估计）——v0.28.39 起仅作**兜底**：
    /// 正常路径由 RDP 宿主视图首次有效布局后上报实际尺寸再连接；该估算值只在
    /// 视图迟迟不可见（窗口最小化/无窗口）1.5s 后用于启动，避免连接悬空。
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
                              fingerprint: String?,
                              holdStart: Bool = false,
                              onSession: ((RDPNativeSession) -> Void)? = nil) -> String? {
        // 同配置的独立窗口会话：未结束 → 归还工作区并聚焦（同一会话，不重连）；
        // 已结束 → 清理登记（避免遗留孤儿连接）
        if let detached = appState.rdpDetachedSessions.values.first(where: { $0.config.id == config.id }) {
            if !detached.isTerminalState {
                appState.attachRDPSessionToWorkspace(detached)
                return nil
            }
            appState.closeDetachedRDPSession(detached)
        }

        // 已有同配置 Tab：
        // · 连接中/已连接 → 聚焦即可；
        // · 失败/已断开 → 原位替换为重新编排的新会话（v0.28.39：修复"失败后重试无反应"）
        var replacementIndex: Int?
        if let idx = appState.openTabs.firstIndex(where: { $0.configID == config.id }) {
            if case .rdp(let existing) = appState.openTabs[idx] {
                if !existing.isTerminalState {
                    appState.activeTabID = existing.id
                    return nil
                }
                existing.close()
                appState.openTabs.remove(at: idx)
                replacementIndex = idx
            }
        }

        let session = RDPNativeSession(config: config, username: username, domain: domain,
                                       password: password, fingerprint: fingerprint,
                                       initialSize: estimatedInitialSize,
                                       deferredStart: true,
                                       holdStart: holdStart,
                                       fileClipboardEnabled: TerminalSettings.shared.rdpFileClipboardEnabled)
        session.onReconnect = { [weak appState] in
            appState?.connect(config)
        }
        appState.forwardRDPPhaseChanges(of: session)
        if let replacementIndex {
            appState.openTabs.insert(.rdp(session), at: min(replacementIndex, appState.openTabs.count))
        } else {
            appState.openTabs.append(.rdp(session))
        }
        appState.activeTabID = session.id
        onSession?(session)
        // 「最近使用」：RDP 不经过 SSH 标签安装路径，需在此记录本次连接时刻
        appState.store.touch(config.id)
        return nil
    }
}