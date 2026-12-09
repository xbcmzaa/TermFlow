import Foundation
import Combine
import CoreGraphics

/// 统一会话引擎表面：只包装 `RDPIronSessionEngine`。
///
/// 保留原有对 RDPWorkspaceView / RDPMetalView / RDPCaptureService 的方法签名，
/// 内部直接转发；共享状态类型见 `RDPSessionTypes`。
@MainActor
final class RDPEngine: ObservableObject {
    typealias Phase = RDPSessionTypes.Phase
    typealias Stage = RDPSessionTypes.Stage
    typealias AudioState = RDPSessionTypes.AudioState
    typealias DriveState = RDPSessionTypes.DriveState
    typealias DisplayMode = RDPSessionTypes.DisplayMode
    typealias DisplayChannelState = RDPSessionTypes.DisplayChannelState
    typealias DisplayFailureReason = RDPSessionTypes.DisplayFailureReason
    typealias Telemetry = RDPSessionTypes.Telemetry
    typealias Shortcut = RDPSessionTypes.Shortcut
    typealias ConnectLogLine = RDPSessionTypes.ConnectLogLine

    let engine: RDPIronSessionEngine
    private var phaseCancellable: AnyCancellable?
    private var changeCancellable: AnyCancellable?

    @Published private(set) var phase: Phase

    init(engine: RDPIronSessionEngine) {
        self.engine = engine
        self.phase = engine.phase
        phaseCancellable = engine.$phase.sink { [weak self] value in
            self?.phase = value
        }
        changeCancellable = engine.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    /// 诊断展示用后端名称（现固定为 IronRDP）。
    var backendName: String { "IronRDP" }

    // MARK: - 生命周期

    func start(initialSize: CGSize, uiScalePercent: Int = 100) {
        engine.start(initialSize: initialSize, uiScalePercent: uiScalePercent)
    }

    func close() { engine.close() }

    var closed: Bool {
        get { engine.closed }
        set { engine.closed = newValue }
    }

    var isClosed: Bool { engine.isClosed }
    var started: Bool { engine.started }

    // MARK: - 配置与能力

    var config: SessionConfig { engine.config }
    var audioEnabled: Bool { engine.audioEnabled }
    var driveShareName: String? { engine.driveShareName }
    var drivePath: String? { engine.drivePath }
    var driveShares: [RDPDriveShare] { engine.driveShares }
    var effectiveDriveShares: [RDPDriveShare] { engine.effectiveDriveShares }
    var hasDriveConfiguration: Bool { engine.hasDriveConfiguration }
    var driveShareSummary: String { engine.driveShareSummary }

    var desktopSize: CGSize { engine.desktopSize }
    var stage: Stage { engine.stage }
    var connectLog: [ConnectLogLine] { engine.connectLog }
    var audioState: AudioState { engine.audioState }
    var audioVolumeControlAvailable: Bool { true }
    var audioVolume: Double { engine.audioVolume }
    var audioMuted: Bool { engine.audioMuted }
    func setAudioVolume(_ value: Double) { engine.setAudioVolume(value) }
    func setAudioMuted(_ muted: Bool) { engine.setAudioMuted(muted) }

    var driveState: DriveState { engine.driveState }
    var supportsDriveHotplug: Bool { true }
    var driveDeviceIDs: [UUID: UInt32] { engine.driveDeviceIDs }
    @discardableResult
    func addDriveShare(_ share: RDPDriveShare) -> Bool { engine.addDriveShare(share) }
    @discardableResult
    func removeDriveShare(_ share: RDPDriveShare) -> Bool { engine.removeDriveShare(share) }

    var displayMode: DisplayMode { engine.displayMode }
    var isAutoResolutionEnabled: Bool {
        get { engine.isAutoResolutionEnabled }
        set { engine.isAutoResolutionEnabled = newValue }
    }

    var isInputEnabled: Bool {
        get { engine.isInputEnabled }
        set { engine.isInputEnabled = newValue }
    }

    var isClipboardSyncEnabled: Bool {
        get { engine.isClipboardSyncEnabled }
        set { engine.isClipboardSyncEnabled = newValue }
    }

    var displayState: DisplayChannelState { engine.displayState }
    var displayFailureReason: DisplayFailureReason { engine.displayFailureReason }
    var displayCapabilities: RDPMonitorCapabilities { engine.displayCapabilities }
    var displayMonitorCount: Int { engine.displayMonitorCount }
    var displayRequestedSize: CGSize { engine.displayRequestedSize }
    var displayActualSize: CGSize { engine.displayActualSize }
    var displayTimedOut: Bool { engine.displayTimedOut }
    var activeMonitorLayout: RDPMonitorLayout? { engine.activeMonitorLayout }

    var telemetry: Telemetry? { engine.telemetry }
    var initialRemoteSize: CGSize? { engine.initialRemoteSize }
    var uiScaleEffective: Int { engine.uiScaleEffective }
    var uiScaleRequestPending: Int? { engine.uiScaleRequestPending }

    var onFileClipboardAvailable: ((Int) -> Void)? {
        get { engine.onFileClipboardAvailable }
        set { engine.onFileClipboardAvailable = newValue }
    }

    var onLocalFilesCopied: ((Int, UInt64) -> Void)? {
        get { engine.onLocalFilesCopied }
        set { engine.onLocalFilesCopied = newValue }
    }

    var onRemoteFileBatch: ((Int, Int, UInt64) -> Void)? {
        get { engine.onRemoteFileBatch }
        set { engine.onRemoteFileBatch = newValue }
    }

    var onFileTransferEvent: ((RDPFileTransferEvent) -> Void)? {
        get { engine.onFileTransferEvent }
        set { engine.onFileTransferEvent = newValue }
    }

    func cancelFileTransfer(direction: RDPFileTransferEvent.Direction) {
        engine.cancelFileTransfer(direction: direction)
    }

    var onShortcutSent: (() -> Void)? {
        get { engine.onShortcutSent }
        set { engine.onShortcutSent = newValue }
    }

    var frameConsumerToken: UUID? { engine.frameConsumerToken }
    var diagEnabled: Bool { engine.diagEnabled }
    var debugScancodeKeyEvents: Int { engine.debugScancodeKeyEvents }
    var debugUnicodeKeyEvents: Int { engine.debugUnicodeKeyEvents }
    var debugIsTornDown: Bool { engine.debugIsTornDown }

    #if DEBUG
    /// 状态机/快照测试钩子：只驱动 UI 状态，不伪造像素。
    func handleState(_ state: Int32, lastError: UInt32) {
        engine.handleStateForTesting(state, lastError: lastError)
    }

    func handleResize(_ width: Int32, _ height: Int32) {
        engine.setDesktopSizeForTesting(CGSize(width: Int(width), height: Int(height)))
    }

    func handleFrameReady() {
        engine.notifyFrameForTesting()
    }
    #endif

    // MARK: - 帧通道

    func lockFrame(_ body: (UnsafePointer<UInt8>, Int32, Int32, Int32, [TFRDPRect]) -> Void) {
        engine.lockFrame(body)
    }

    func requestRepaint() { engine.requestRepaint() }

    func attachRenderConsumer(token: UUID,
                              onFrame: @escaping () -> Void,
                              onResize: @escaping (CGSize) -> Void) {
        engine.attachRenderConsumer(token: token, onFrame: onFrame, onResize: onResize)
    }

    func detachRenderConsumer(_ token: UUID) { engine.detachRenderConsumer(token) }

    func diag(_ event: String, _ fields: @autoclosure () -> String = "{}") {
        engine.diag(event, fields())
    }

    func recordFrameTaken() { engine.recordFrameTaken() }
    func recordFrameSubmitted() { engine.recordFrameSubmitted() }
    func recordFramePresented(gpuMs: Double?) { engine.recordFramePresented(gpuMs: gpuMs) }
    func recordFrameDroppedInFlight() { engine.recordFrameDroppedInFlight() }
    func recordFrameDroppedHidden() { engine.recordFrameDroppedHidden() }
    func recordDrawCoalesced() { engine.recordDrawCoalesced() }

    // MARK: - 输入

    func sendMouse(flags: UInt32, x: UInt32, y: UInt32) {
        engine.sendMouse(flags: flags, x: x, y: y)
    }

    func sendKey(down: Bool, keyCode: UInt16) {
        engine.sendKey(down: down, keyCode: keyCode)
    }

    func sendKey(down: Bool, scancode: RDPKeymap.Scancode) {
        engine.sendKey(down: down, scancode: scancode)
    }

    func sendUnicodeKey(down: Bool, codeUnit: UInt16) {
        engine.sendUnicodeKey(down: down, codeUnit: codeUnit)
    }

    func sendCtrlAltDelete() { engine.sendCtrlAltDelete() }

    func sendShortcut(_ shortcut: Shortcut) { engine.sendShortcut(shortcut) }

    func releaseAllRemoteKeys() { engine.releaseAllRemoteKeys() }

    func sendClipboardTextAsKeystrokes() -> Bool {
        engine.sendClipboardTextAsKeystrokes()
    }

    func pushLocalClipboardNow() { engine.pushLocalClipboardNow() }

    func sendLocalFilesToRemote(_ urls: [URL]) -> Int {
        engine.sendLocalFilesToRemote(urls)
    }

    // MARK: - 显示 / 分辨率

    func requestResize(_ size: CGSize, uiScalePercent: Int, force: Bool = false) {
        engine.requestResize(size, uiScalePercent: uiScalePercent, force: force)
    }

    func applyFixedRemoteResolution(_ size: CGSize, uiScalePercent: Int) {
        engine.applyFixedRemoteResolution(size, uiScalePercent: uiScalePercent)
    }

    func refreshDisplayCapabilities() { engine.refreshDisplayCapabilities() }

    func displayFailureText(_ reason: DisplayFailureReason) -> String {
        engine.displayFailureText(reason)
    }

    @discardableResult
    func activateMultiMonitor(enabledIDs: Set<String>? = nil,
                              primaryID: String? = nil)
        -> Result<RDPMonitorLayout, RDPMonitorPlanError> {
        engine.activateMultiMonitor(enabledIDs: enabledIDs, primaryID: primaryID)
    }

    @discardableResult
    func refreshMultiMonitorLayout(primaryID: String? = nil)
        -> Result<RDPMonitorLayout, RDPMonitorPlanError> {
        engine.refreshMultiMonitorLayout(primaryID: primaryID)
    }

    func switchToSingleDisplay() { engine.switchToSingleDisplay() }

    @discardableResult
    func activateDualMonitor(primaryID: String? = nil)
        -> Result<RDPMonitorLayout, RDPMonitorPlanError> {
        engine.activateDualMonitor(primaryID: primaryID)
    }
}
