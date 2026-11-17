import Combine
import Foundation
import AppKit
import SwiftUI

/// RDP 原生会话（Phase 2）：OpenTab.rdp 的载荷。
///
/// 职责：持有引擎 + 连接参数（重连用）+ Tab 元数据；对应 TerminalSession
/// （.terminal）与 SFTPSession（.files）在 openTabs 体系中的角色。
/// reconnect 由 AppState.connect 走原探针/证书编排（保证连接流程行为不变）。
///
/// v0.28.39 首次自适应：支持**延迟启动**——会话先以 phase=.preparing 建立，待 RDP
/// 宿主视图完成首次有效布局并上报实际尺寸（backing 像素）后再发起 FreeRDP 连接；
/// 若视图迟迟不可见（窗口最小化/无窗口），1.5s 后按主屏估算值兜底启动，保证连接
/// 不会无限等待。
@MainActor
final class RDPNativeSession: ObservableObject, Identifiable {
    let id: UUID
    let config: SessionConfig
    @Published private(set) var phase: RDPNativeEngine.Phase = .preparing

    /// 引擎（引擎自身状态即 UI 状态源；本类转发 phase 避免双层 ObservableObject 泄漏）
    private(set) var engine: RDPNativeEngine!

    /// 重连回调（AppState.connect 编排：探针/证书流程完整重走）
    var onReconnect: (() -> Void)?

    /// 拖出独立窗口标志（Phase 4）：detachRDPSession 置位——RDPWorkspaceView
    /// 从 Tab 移除（onDisappear）时不关引擎，由独立窗口接管
    var isDetached = false

    /// 拖出前在原工作区的标签位置（v0.28.39：返回工作区时按原位置插入）
    var detachedTabIndex: Int?

    /// 相位变化向 AppState 的转发桥（由 AppState 装配；会话释放自动取消）。
    /// 会话列表在线状态只观察 AppState，需靠它感知 RDP 连接建立/断开
    var phaseForwarding: AnyCancellable?

    private var cancellable: Any?
    /// v0.28.38：引擎状态转发（desktopSize/uiScale → 状态栏刷新）
    private var stateCancellable: Any?
    /// v0.28.39：延迟启动兜底（宿主视图未上报尺寸时按估算值连接）
    private var fallbackStartTask: Task<Void, Never>?
    private var didStartEngine = false
    /// 延迟启动兜底尺寸（主屏估算；由 openNativeTab 传入）
    private let fallbackInitialSize: CGSize

    /// - Parameters:
    ///   - initialSize: 延迟启动兜底尺寸 / 立即启动时的初始尺寸
    ///   - deferredStart: true = 等待宿主视图测量后再连接（v0.28.39 首次自适应）
    init(config: SessionConfig, username: String, domain: String?, password: String,
         fingerprint: String?, initialSize: CGSize, deferredStart: Bool = false,
         holdStart: Bool = false,
         fileClipboardEnabled: Bool = true) {
        self.id = UUID()
        self.config = config
        self.fallbackInitialSize = initialSize
        self.startHeld = holdStart
        let engine = RDPNativeEngine(config: config, username: username, domain: domain,
                                      password: password, fingerprint: fingerprint,
                                      initialSize: initialSize,
                                      startImmediately: !deferredStart,
                                      fileClipboardEnabled: fileClipboardEnabled)
        self.engine = engine
        self.phase = engine.phase
        if !deferredStart { didStartEngine = true }
        // 引擎 phase → 本会话 phase（引擎 destroy 后弱引用断开——安全）
        // 同为主线程对象：直接订阅（不再 receive(on:) 延迟一拍——连接阶段 UI
        // 需要与引擎事件同帧更新，避免"已连接但状态条仍显示连接中"的一帧错位）
        cancellable = engine.$phase.sink { [weak self] p in
            self?.phase = p
        }
        // v0.28.38：引擎尺寸/缩放状态（desktopSize/uiScale*）→ 会话 objectWillChange
        // → 状态栏分辨率与缩放文案刷新（低频事件：布局变化/缩放确认）
        stateCancellable = engine.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
        if deferredStart && !holdStart { scheduleFallbackStart() }
    }

    /// 凭据探针完成前的启动闸门：Tab/连接过程窗口先出现，验证通过才真正发起连接
    private var startHeld = false

    /// 探针通过后释放闸门（视图已布局则立即启动；否则由 startIfNeeded 接管）
    func releaseHeldStart() {
        guard startHeld, !engine.closed else { return }
        startHeld = false
        startIfNeeded(remoteSize: fallbackInitialSize)
    }

    /// 宿主视图首次有效布局后调用：以实际工作区尺寸（backing 像素）启动连接。
    /// 幂等——后续布局变化不会重复启动（动态分辨率走 requestResize）。
    func startIfNeeded(remoteSize: CGSize, uiScalePercent: Int = 100) {
        guard !startHeld else { return }
        guard !didStartEngine, !engine.closed else { return }
        guard remoteSize.width > 50, remoteSize.height > 50 else { return }
        didStartEngine = true
        fallbackStartTask?.cancel()
        fallbackStartTask = nil
        engine.start(initialSize: remoteSize, uiScalePercent: uiScalePercent)
    }

    /// 纯查询：是否已发起连接（连接界面判断用）
    var hasStartedEngine: Bool { didStartEngine }

    /// 视图一直不可见时的兜底：按主屏估算尺寸连接（不伪造"已适配"，只是不让连接悬空）。
    private func scheduleFallbackStart() {
        fallbackStartTask?.cancel()
        fallbackStartTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, let self else { return }
            guard !self.didStartEngine, !self.engine.closed else { return }
            self.didStartEngine = true
            self.engine.start(initialSize: self.fallbackInitialSize, uiScalePercent: 100)
        }
    }

    func close() {
        fallbackStartTask?.cancel()
        fallbackStartTask = nil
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