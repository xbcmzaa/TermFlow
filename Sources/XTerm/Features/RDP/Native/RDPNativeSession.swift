import Combine
import Foundation
import AppKit
import SwiftUI

/// RDP 原生会话（Phase 2）：OpenTab.rdp 的载荷。
///
/// 职责：持有引擎 + 连接参数（重连用）+ Tab 元数据；对应 TerminalSession
/// （.terminal）与 SFTPSession（.files）在 openTabs 体系中的角色。
/// reconnect 由 AppState.connect 走原探针/证书编排（保证连接流程行为不变）。
@MainActor
final class RDPNativeSession: ObservableObject, Identifiable {
    let id: UUID
    let config: SessionConfig
    @Published private(set) var phase: RDPNativeEngine.Phase = .connecting

    /// 引擎（引擎自身状态即 UI 状态源；本类转发 phase 避免双层 ObservableObject 泄漏）
    private(set) var engine: RDPNativeEngine!

    /// 重连回调（AppState.connect 编排：探针/证书流程完整重走）
    var onReconnect: (() -> Void)?

    /// 拖出独立窗口标志（Phase 4）：detachRDPSession 置位——RDPWorkspaceView
    /// 从 Tab 移除（onDisappear）时不关引擎，由独立窗口接管
    var isDetached = false

    private var cancellable: Any?
    /// v0.28.38：引擎状态转发（desktopSize/uiScale → 状态栏刷新）
    private var stateCancellable: Any?

    init(config: SessionConfig, username: String, domain: String?, password: String,
         fingerprint: String?, initialSize: CGSize) {
        self.id = UUID()
        self.config = config
        let engine = RDPNativeEngine(config: config, username: username, domain: domain,
                                      password: password, fingerprint: fingerprint,
                                      initialSize: initialSize)
        self.engine = engine
        self.phase = engine.phase
        // 引擎 phase → 本会话 phase（引擎 destroy 后弱引用断开——安全）
        cancellable = engine.$phase.receive(on: DispatchQueue.main).sink { [weak self] p in
            self?.phase = p
        }
        // v0.28.38：引擎尺寸/缩放状态（desktopSize/uiScale*）→ 会话 objectWillChange
        // → 状态栏分辨率与缩放文案刷新（低频事件：布局变化/缩放确认）
        stateCancellable = engine.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
    }

    func close() {
        engine.close()
    }

    func reconnect() {
        onReconnect?()
    }

    /// 终态（断开/失败）——Tab 保留状态卡直到用户操作（重连/关闭）
    var isTerminalState: Bool {
        switch phase {
        case .disconnected, .failed: return true
        default: return false
        }
    }
}
