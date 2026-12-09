import Combine
import Foundation
import AppKit
import SwiftUI

/// RDP 原生会话（Phase 2）：OpenTab.rdp 的载荷。
///
/// 职责：持有引擎 + 连接参数（重连用）+ Tab 元数据；对应 TerminalSession
/// （.terminal）与 SFTPSession（.files）在 openTabs 体系中的角色。
/// reconnect 由 AppState.connect 走证书信任编排（保证连接流程行为不变）。
///
/// v0.28.39 首次自适应：支持**延迟启动**——会话先以 phase=.preparing 建立，待 RDP
/// 宿主视图完成首次有效布局并上报实际尺寸（backing 像素）后再发起连接；
/// 若视图迟迟不可见（窗口最小化/无窗口），1.5s 后按主屏估算值兜底启动，保证连接
/// 不会无限等待。
@MainActor
final class RDPNativeSession: ObservableObject, Identifiable {
    let id: UUID
    let config: SessionConfig
    @Published private(set) var phase: RDPSessionTypes.Phase = .preparing

    /// 引擎（引擎自身状态即 UI 状态源；本类转发 phase 避免双层 ObservableObject 泄漏）
    private(set) var engine: RDPEngine!

    /// 截图 / 录屏（每会话一个，跟随会话生命周期）
    let capture: RDPCaptureService

    // MARK: - 截图 / 录屏 UI 状态

    @Published private(set) var isRecording = false
    @Published private(set) var recordingStartedAt: Date?
    @Published private(set) var recordingElapsed: TimeInterval = 0
    @Published private(set) var recordingFrameCount = 0
    @Published private(set) var lastRecordingURL: URL?
    @Published private(set) var lastScreenshotURL: URL?
    @Published private(set) var captureNotice: String?
    /// 每个会话的连接后自动录制开关（初值来自全局设置，可单独关闭）。
    @Published var autoRecord: Bool
    private var didAutoRecord = false
    private var recordingTimer: Timer?
    private var captureNoticeTask: Task<Void, Never>?

    /// 重连回调（AppState.connect 编排：证书信任流程完整重走）
    var onReconnect: (() -> Void)?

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
         fileClipboardEnabled: Bool = true, audioEnabled: Bool = true,
         driveShares: [RDPDriveShare] = [],
         driveReadOnly: Bool = false) {
        self.id = UUID()
        self.config = config
        self.fallbackInitialSize = initialSize
        self.startHeld = holdStart
        let ironEngine = RDPIronSessionEngine(
            config: config,
            username: username,
            domain: domain,
            password: password,
            fingerprint: fingerprint,
            initialSize: initialSize,
            audioEnabled: audioEnabled,
            fileClipboardEnabled: fileClipboardEnabled,
            driveShares: driveShares,
            driveReadOnly: driveReadOnly
        )
        let engine = RDPEngine(engine: ironEngine)
        self.engine = engine
        self.capture = RDPCaptureService(engine: engine, config: config)
        self.autoRecord = TerminalSettings.shared.rdpAutoRecord
        self.phase = engine.phase
        if !deferredStart {
            didStartEngine = true
            engine.start(initialSize: initialSize)
        }
        // 引擎 phase → 本会话 phase（引擎 destroy 后弱引用断开——安全）
        // 同为主线程对象：直接订阅（不再 receive(on:) 延迟一拍——连接阶段 UI
        // 需要与引擎事件同帧更新，避免"已连接但状态条仍显示连接中"的一帧错位）
        cancellable = engine.$phase.sink { [weak self] p in
            guard let self else { return }
            self.phase = p
            switch p {
            case .connected:
                self.autoStartRecordingIfNeeded()
            case .disconnected, .failed:
                self.isRecording = false
                self.recordingElapsed = 0
                self.setRecordingActive(false)
                self.capture.stopForSessionEnd()
            case .connecting, .preparing:
                self.didAutoRecord = false
            }
        }
        // v0.28.38：引擎尺寸/缩放状态（desktopSize/uiScale*）→ 会话 objectWillChange
        // → 状态栏分辨率与缩放文案刷新（低频事件：布局变化/缩放确认）
        stateCancellable = engine.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
        if deferredStart && !holdStart { scheduleFallbackStart() }

        // 截图/录屏状态回传（CaptureService 全部在主线程回调）
        capture.onRecordingStateChanged = { [weak self] active, startedAt, savedURL in
            guard let self else { return }
            self.isRecording = active
            self.recordingStartedAt = startedAt
            if let savedURL { self.lastRecordingURL = savedURL }
            self.setRecordingActive(active)
            if !active { self.recordingElapsed = 0; self.recordingFrameCount = 0 }
        }
        capture.onRecordingProgress = { [weak self] frames, elapsed in
            self?.recordingFrameCount = frames
            self?.recordingElapsed = elapsed
        }
        capture.onScreenshotSaved = { [weak self] url in
            self?.lastScreenshotURL = url
        }
        capture.onNotice = { [weak self] text in
            self?.showCaptureNotice(text)
        }
    }

    /// 证书判定完成前的启动闸门：Tab/连接过程窗口先出现，判定通过才真正发起连接
    private var startHeld = false
    /// 启动闸门持有时宿主视图上报的实测远端目标（backing 像素）与缩放。
    private var measuredRemoteSize: CGSize?
    private var measuredScalePercent = 100

    /// 证书判定通过后释放闸门（视图已布局则立即启动；否则由 startIfNeeded 接管）
    func releaseHeldStart() {
        guard startHeld, !engine.closed else { return }
        startHeld = false
        // 闸门持有期间布局可能已经上报真实尺寸/缩放；优先用它启动，避免先以
        // 估算尺寸建会话、首帧后再 Deactivate/Reactivate 到 Retina 尺寸。
        if let measured = measuredRemoteSize {
            startIfNeeded(remoteSize: measured, uiScalePercent: measuredScalePercent)
        } else {
            startIfNeeded(remoteSize: fallbackInitialSize)
        }
    }

    /// 宿主视图首次有效布局后调用：以实际工作区尺寸（backing 像素）启动连接。
    /// 幂等——后续布局变化不会重复启动（动态分辨率走 requestResize）。
    func startIfNeeded(remoteSize: CGSize, uiScalePercent: Int = 100) {
        // 即使连接闸门尚未释放，也记录视图实测尺寸，供 releaseHeldStart 使用。
        if remoteSize.width > 50, remoteSize.height > 50 {
            measuredRemoteSize = remoteSize
            measuredScalePercent = uiScalePercent
        }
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
        capture.stopForSessionEnd()
        setRecordingActive(false)
        engine.close()
    }

    func reconnect() {
        onReconnect?()
    }

    // MARK: - 截图 / 录屏入口

    func copyScreenshot() {
        capture.copyScreenshotToPasteboard()
    }

    func saveScreenshot() {
        capture.saveScreenshotWithPanel()
    }

    func startRecording() {
        guard phase == .connected else {
            showCaptureNotice("连接建立后才能开始录制")
            return
        }
        didAutoRecord = true
        _ = capture.startRecording()
    }

    func toggleRecording() {
        if capture.isRecording {
            capture.stopRecording()
        } else {
            startRecording()
        }
    }

    func revealRecording() {
        capture.revealLastRecording()
    }

    func openRecordingFolder() {
        ConnectionLogStore.shared.openSessionDirectory(kind: .rdp, config: config)
    }

    private func autoStartRecordingIfNeeded() {
        guard autoRecord, !didAutoRecord, phase == .connected else { return }
        didAutoRecord = true
        _ = capture.startRecording()
    }

    private func setRecordingActive(_ active: Bool) {
        recordingTimer?.invalidate()
        recordingTimer = nil
        guard active, let startedAt = recordingStartedAt else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self, self.isRecording else { return }
            self.recordingElapsed = Date().timeIntervalSince(startedAt)
        }
        RunLoop.main.add(timer, forMode: .common)
        recordingTimer = timer
    }

    private func showCaptureNotice(_ text: String) {
        captureNotice = text
        captureNoticeTask?.cancel()
        captureNoticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, self.captureNotice == text else { return }
                self.captureNotice = nil
            }
        }
    }

    /// 终态（断开/失败）——Tab 保留状态卡直到用户操作（重连/关闭）
    var isTerminalState: Bool {
        switch phase {
        case .disconnected, .failed: return true
        default: return false
        }
    }
}