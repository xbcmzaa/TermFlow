import Foundation
import CoreGraphics
import TermFlowIronRDP

/// IronRDP 协议核心的 Swift 适配层（Phase 1）。
///
/// 边界：
/// - 只暴露协议/帧/输入/遥测；Metal 呈现与 VideoToolbox 在 Phase 2 接入；
/// - 公开语义（Phase/尺寸/帧通道/输入）与会话界面一致。

public struct RDPIronConfig: Sendable {
    public var host: String
    public var port: UInt16
    public var username: String
    public var domain: String?
    public var password: String
    public var fingerprint: String?
    public var width: UInt32
    public var height: UInt32
    public var desktopScalePercent: UInt32
    public var useCredSSP: Bool
    public var useTLS: Bool
    /// 仅限本机测试：跳过证书指纹校验。
    public var allowUnverifiedCertificate: Bool
    /// RDPSND 音频输出。
    public var enableAudio: Bool
    /// CLIPRDR 文本剪贴板。
    public var enableClipboard: Bool
    /// CLIPRDR 文件剪贴板（小文件直传）。
    public var enableFileClipboard: Bool
    public var clipboardTempDir: String?
    /// RDPDR 映射盘（单个目录）。
    public var drivePath: String?
    public var driveName: String?
    public var driveReadOnly: Bool

    public init(host: String, port: UInt16 = 3389, username: String, domain: String? = nil,
                password: String, fingerprint: String?, width: UInt32, height: UInt32,
                desktopScalePercent: UInt32 = 100, useCredSSP: Bool = true, useTLS: Bool = true,
                allowUnverifiedCertificate: Bool = false,
                enableAudio: Bool = false, enableClipboard: Bool = false,
                enableFileClipboard: Bool = false, clipboardTempDir: String? = nil,
                drivePath: String? = nil, driveName: String? = nil,
                driveReadOnly: Bool = false) {
        self.host = host
        self.port = port
        self.username = username
        self.domain = domain
        self.password = password
        self.fingerprint = fingerprint
        self.width = width
        self.height = height
        self.desktopScalePercent = desktopScalePercent
        self.useCredSSP = useCredSSP
        self.useTLS = useTLS
        self.allowUnverifiedCertificate = allowUnverifiedCertificate
        self.enableAudio = enableAudio
        self.enableClipboard = enableClipboard
        self.enableFileClipboard = enableFileClipboard
        self.clipboardTempDir = clipboardTempDir
        self.drivePath = drivePath
        self.driveName = driveName
        self.driveReadOnly = driveReadOnly
    }
}

/// 远端剪贴板文件元数据（Swift 侧）。
public struct RDPIronRemoteFile: Sendable, Equatable {
    public var name: String
    public var size: UInt64
    public var isDirectory: Bool
}

/// 单台远端显示器（像素坐标；主屏必须位于 (0,0)）。
public struct RDPIronMonitor: Sendable, Equatable {
    public var left: Int32
    public var top: Int32
    public var width: UInt32
    public var height: UInt32
    public var isPrimary: Bool
    /// Windows UI 缩放（100..500）。
    public var desktopScalePercent: UInt32

    public init(left: Int32, top: Int32, width: UInt32, height: UInt32,
                isPrimary: Bool, desktopScalePercent: UInt32) {
        self.left = left
        self.top = top
        self.width = width
        self.height = height
        self.isPrimary = isPrimary
        self.desktopScalePercent = desktopScalePercent
    }
}

/// DisplayControl 能力快照。
public struct RDPIronDisplayCaps: Sendable, Equatable {
    public var channelAvailable: Bool
    public var capsReceived: Bool
    public var maxMonitors: Int
    public var maxMonitorArea: UInt64

    public init(channelAvailable: Bool, capsReceived: Bool,
                maxMonitors: Int, maxMonitorArea: UInt64) {
        self.channelAvailable = channelAvailable
        self.capsReceived = capsReceived
        self.maxMonitors = maxMonitors
        self.maxMonitorArea = maxMonitorArea
    }
}

private final class IronCallbackBox: @unchecked Sendable {
    weak var owner: RDPIronEngine?

    /// 音频 PCM 回调（会话线程直接调用；AudioOutput 内部串行化）。
    private let sinkLock = NSLock()
    private var audioSink: ((Data, Int, Int) -> Void)?

    func setAudioSink(_ sink: ((Data, Int, Int) -> Void)?) {
        sinkLock.lock()
        audioSink = sink
        sinkLock.unlock()
    }

    func emitAudio(_ data: Data, sampleRate: Int, channels: Int) {
        sinkLock.lock()
        let sink = audioSink
        sinkLock.unlock()
        sink?(data, sampleRate, channels)
    }

    /// 帧通知合并：同一时刻最多一个主线程 Task 在途，避免高帧率下主队列被
    /// 每帧一个 Task 淹没（Rust 侧脏区会累积，合并消费不丢像素）。
    private let frameLock = NSLock()
    private var framePending = false

    func beginFrameDispatch() -> Bool {
        frameLock.lock()
        defer { frameLock.unlock() }
        if framePending { return false }
        framePending = true
        return true
    }

    func endFrameDispatch() {
        frameLock.lock()
        framePending = false
        frameLock.unlock()
    }
}

private let ironStateCallback: @convention(c) (UnsafeMutableRawPointer?, Int32, UInt32) -> Void = {
    user, state, code in
    guard let user else { return }
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    RDPIronTimeline.append("rust-state", "state=\(state) code=\(code)")
    Task { @MainActor in
        box.owner?.handleState(state, code: code)
    }
}

private let ironFrameCallback: @convention(c) (UnsafeMutableRawPointer?, UInt32) -> Void = {
    user, frameID in
    guard let user else { return }
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    guard box.beginFrameDispatch() else { return }
    Task { @MainActor in
        box.endFrameDispatch()
        box.owner?.handleFrameReady(frameID)
    }
}

private let ironResizeCallback: @convention(c) (UnsafeMutableRawPointer?, Int32, Int32) -> Void = {
    user, width, height in
    guard let user else { return }
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    Task { @MainActor in
        box.owner?.handleResize(width: width, height: height)
    }
}

private let ironLogCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?) -> Void = {
    user, message in
    guard let user, let message else { return }
    let text = String(cString: message)
    RDPIronTimeline.append("rust", text)
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    Task { @MainActor in
        box.owner?.handleLog(text)
    }
}

private let ironErrorCallback: @convention(c) (UnsafeMutableRawPointer?, Int32, UnsafePointer<CChar>?) -> Void = {
    user, code, message in
    guard let user else { return }
    let text = message.map { String(cString: $0) } ?? ""
    RDPIronTimeline.append("rust-error", "code=\(code) \(text)")
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    Task { @MainActor in
        box.owner?.handleError(code: code, message: text)
    }
}

private let ironAudioPcmCallback: @convention(c) (UnsafeMutableRawPointer?, Int32, Int32,
                                                   UnsafePointer<UInt8>?, Int32) -> Void = {
    user, sampleRate, channels, data, len in
    guard let user, let data, len > 0 else { return }
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    // 立即复制：Rust 侧缓冲区在回调返回后失效。
    let payload = Data(bytes: data, count: Int(len))
    box.emitAudio(payload, sampleRate: Int(sampleRate), channels: Int(channels))
}

private let ironAudioVolumeCallback: @convention(c) (UnsafeMutableRawPointer?, Int32, Int32) -> Void = {
    user, left, right in
    guard let user else { return }
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    Task { @MainActor in
        box.owner?.handleAudioVolume(left: left, right: right)
    }
}

private let ironClipboardTextCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?,
                                                       Int32) -> Void = {
    user, bytes, len in
    guard let user, let bytes, len > 0 else { return }
    let data = Data(bytes: bytes, count: Int(len))
    let text = String(decoding: data, as: UTF8.self)
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    Task { @MainActor in
        box.owner?.handleRemoteClipboardText(text)
    }
}

private let ironRemoteFilesCallback: @convention(c) (UnsafeMutableRawPointer?,
                                                     UnsafePointer<TFIronFileInfo>?,
                                                     Int32, Int32) -> Void = {
    user, files, count, transferID in
    guard let user, count >= 0 else { return }
    var parsed: [RDPIronRemoteFile] = []
    if let files, count > 0 {
        parsed.reserveCapacity(Int(count))
        for index in 0..<Int(count) {
            let info = files[index]
            let name = info.name.map { String(cString: $0) } ?? ""
            parsed.append(RDPIronRemoteFile(name: name, size: info.size,
                                           isDirectory: info.is_dir != 0))
        }
    }
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    Task { @MainActor in
        box.owner?.handleRemoteFiles(parsed, transferID: transferID)
    }
}

private let ironFileProgressCallback: @convention(c) (UnsafeMutableRawPointer?, Int32, Int32,
                                                      UInt64, UInt64) -> Void = {
    user, transferID, index, transferred, total in
    guard let user else { return }
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    Task { @MainActor in
        box.owner?.handleFileProgress(transferID: transferID, index: index,
                                      transferred: transferred, total: total)
    }
}

private let ironFileCompleteCallback: @convention(c) (UnsafeMutableRawPointer?, Int32,
                                                      UnsafePointer<CChar>?, Int32) -> Void = {
    user, transferID, dir, ok in
    guard let user else { return }
    let path = dir.map { String(cString: $0) } ?? ""
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    Task { @MainActor in
        box.owner?.handleFileComplete(transferID: transferID, directory: path, ok: ok != 0)
    }
}

private let ironClipboardErrorCallback: @convention(c) (UnsafeMutableRawPointer?, Int32,
                                                        UnsafePointer<CChar>?) -> Void = {
    user, code, message in
    guard let user else { return }
    let text = message.map { String(cString: $0) } ?? ""
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    Task { @MainActor in
        box.owner?.handleClipboardError(code: code, message: text)
    }
}

private let ironDriveStateCallback: @convention(c) (UnsafeMutableRawPointer?, Int32) -> Void = {
    user, state in
    guard let user else { return }
    let box = Unmanaged<IronCallbackBox>.fromOpaque(user).takeUnretainedValue()
    Task { @MainActor in
        box.owner?.handleDriveState(state)
    }
}

@MainActor
public final class RDPIronEngine: ObservableObject {
    public enum Phase: Equatable {
        case preparing
        case connecting
        case channelsReady
        case connected
        case disconnected
        case failed(String)
    }

    public struct Telemetry: Equatable {
        /// 内核 TCP 平滑 RTT（毫秒）。nil = 还没有真实样本（UI 显示 N/A，不估算）。
        public var rttMs: Double?
        public var rxBytes: UInt64
        public var txBytes: UInt64
        public var framesDecoded: UInt64
        public var framesNotified: UInt64
        public var framesCoalesced: UInt64
        public var desktopWidth: UInt32
        public var desktopHeight: UInt32
        public var updatedAt: Date
    }

    /// 连接阶段与流水线耗时（来自 Rust 侧采样；0 = 尚未发生）。
    public struct Timing: Equatable, Sendable {
        public var channelsReadyMs: UInt64
        public var firstPDUMs: UInt64
        public var firstGraphicsMs: UInt64
        public var firstNotifyMs: UInt64
        public var notifyCount: UInt64
        public var copyBytes: UInt64
        public var copyRects: UInt64
        public var inputCount: UInt32
        public var inputP50US: UInt32
        public var inputP90US: UInt32
        public var inputP99US: UInt32
        public var inputMaxUS: UInt32
        public var copyCount: UInt32
        public var copyP50US: UInt32
        public var copyP90US: UInt32
        public var copyP99US: UInt32
        public var copyMaxUS: UInt32
        public var processCount: UInt32
        public var processP50US: UInt32
        public var processP90US: UInt32
        public var processP99US: UInt32
        public var processMaxUS: UInt32
        public var notifyIntervalCount: UInt32
        public var notifyIntervalP50Ms: UInt32
        public var notifyIntervalP90Ms: UInt32
        public var notifyIntervalP99Ms: UInt32
        public var notifyIntervalMaxMs: UInt32
        /// EGFX Graphics DVC 能力协商完成（毫秒，0 = 未发生）。
        public var graphicsReadyMs: UInt64
        /// 第一条 EGFX 输出完成解码/合成（毫秒，0 = 未发生）。
        public var firstDecodeMs: UInt64
        /// EGFX 输出更新计数（矩形级）。
        public var egfxUpdates: UInt64
    }

    @Published public private(set) var phase: Phase = .preparing
    @Published public private(set) var desktopSize: CGSize = .zero
    @Published public private(set) var secureTransport: String?
    /// 面向用户的失败说明（不含引擎名与内部错误码）。
    @Published public private(set) var lastError: String?
    /// 内部错误细节（仅诊断时间线使用，不展示到 UI）。
    public private(set) var errorDetail: String?
    @Published public private(set) var logLines: [String] = []
    @Published public private(set) var telemetry: Telemetry?

    public var onFrameReady: (() -> Void)?
    public var onDesktopResize: ((CGSize) -> Void)?
    /// 音频 PCM（会话线程回调；必须在返回前复制 data）。
    public var audioSink: ((Data, Int, Int) -> Void)?
    public var onAudioVolume: ((Int, Int) -> Void)?
    public var onRemoteClipboardText: ((String) -> Void)?
    public var onRemoteFiles: (([RDPIronRemoteFile], Int) -> Void)?
    public var onFileProgress: ((Int, Int, UInt64, UInt64) -> Void)?
    public var onFileComplete: ((Int, String, Bool) -> Void)?
    public var onClipboardError: ((Int, String) -> Void)?
    public var onDriveState: ((Int) -> Void)?

    public let config: RDPIronConfig
    private let box = IronCallbackBox()
    private var started = false
    nonisolated(unsafe) private var session: OpaquePointer?

    public init(config: RDPIronConfig) {
        self.config = config
        box.owner = self
    }

    deinit {
        if let session {
            tfiron_session_request_disconnect(session)
            tfiron_session_destroy(session)
        }
    }

    /// 创建并启动会话；参数非法时进入 `.failed`（不静默）。
    public func start() {
        guard !started else { return }
        started = true
        phase = .connecting
        RDPIronTimeline.append(
            "swift",
            "engine_start host=\(config.host):\(config.port) desktop=\(config.width)x\(config.height) "
                + "scale=\(config.desktopScalePercent)% file=\(RDPIronTimeline.filePath ?? "n/a")"
        )

        var host = Self.cString(config.host)
        var user = Self.cString(config.username)
        var domain = config.domain.flatMap(Self.cString)
        var password = Self.cString(config.password)
        var fingerprint = config.fingerprint.flatMap(Self.cString)
        var clipboardTempDir = config.clipboardTempDir.flatMap(Self.cString)
        var drivePath = config.drivePath.flatMap(Self.cString)
        var driveName = config.driveName.flatMap(Self.cString)
        defer {
            Self.wipe(&host)
            Self.wipe(&user)
            Self.wipe(&domain)
            Self.wipe(&password)
            Self.wipe(&fingerprint)
            Self.wipe(&clipboardTempDir)
            Self.wipe(&drivePath)
            Self.wipe(&driveName)
        }

        let securityFlags: UInt32 =
            (config.useCredSSP ? TFIRON_SEC_CREDSSP : 0)
            | (config.useTLS ? TFIRON_SEC_TLS : 0)

        let base = TFIronConfig(
            host: host,
            port: config.port,
            username: user,
            domain: domain,
            password: password,
            fingerprint: fingerprint,
            width: config.width,
            height: config.height,
            desktop_scale_percent: config.desktopScalePercent,
            security_flags: securityFlags,
            allow_unverified_cert: config.allowUnverifiedCertificate
        )
        var raw = TFIronConfigV2(
            base: base,
            enable_audio: config.enableAudio ? 1 : 0,
            enable_clipboard: config.enableClipboard ? 1 : 0,
            enable_file_clipboard: config.enableFileClipboard ? 1 : 0,
            clipboard_temp_dir: clipboardTempDir,
            drive_path: drivePath,
            drive_name: driveName,
            drive_read_only: config.driveReadOnly ? 1 : 0
        )
        var callbacks = TFIronCallbacksV2(
            on_audio_pcm: ironAudioPcmCallback,
            on_audio_volume: ironAudioVolumeCallback,
            on_clipboard_text: ironClipboardTextCallback,
            on_remote_files: ironRemoteFilesCallback,
            on_file_progress: ironFileProgressCallback,
            on_file_complete: ironFileCompleteCallback,
            on_clipboard_error: ironClipboardErrorCallback,
            on_drive_state: ironDriveStateCallback
        )
        box.setAudioSink(audioSink)

        let userPointer = Unmanaged.passUnretained(box).toOpaque()
        let created = withUnsafePointer(to: &raw) { pointer in
            withUnsafePointer(to: &callbacks) { callbackPointer in
                tfiron_session_create_v2(pointer, userPointer,
                                         ironStateCallback, ironFrameCallback,
                                         ironResizeCallback, ironLogCallback, ironErrorCallback,
                                         callbackPointer)
            }
        }
        guard let created else {
            phase = .failed("远程桌面会话参数无效")
            return
        }
        session = created
        if !tfiron_session_start(created) {
            phase = .failed("IronRDP 会话启动失败")
            tfiron_session_destroy(created)
            session = nil
        }
    }

    /// 幂等关闭；回调不再触发。
    public func close() {
        guard let session else { return }
        tfiron_session_request_disconnect(session)
        tfiron_session_destroy(session)
        self.session = nil
    }

    // MARK: - 剪贴板 / 映射盘（主线程调用）

    /// 推送本地剪贴板文本；空字符串忽略。
    public func setClipboardText(_ text: String) {
        guard let session, !text.isEmpty else { return }
        text.withCString { pointer in
            tfiron_session_set_clipboard_text(session, pointer, -1)
        }
    }

    /// 推送本地剪贴板文件绝对路径。
    public func setClipboardFiles(_ paths: [String]) {
        guard let session, !paths.isEmpty else { return }
        let allocated = paths.map { $0.withCString { strdup($0) } }
        defer { allocated.forEach { pointer in if let pointer { free(pointer) } } }
        let pointers: [UnsafePointer<CChar>?] = allocated.map { $0.map { UnsafePointer($0) } }
        pointers.withUnsafeBufferPointer { buffer in
            tfiron_session_set_clipboard_files(session, buffer.baseAddress, Int32(paths.count))
        }
    }

    public func cancelTransfer(_ transferID: Int) {
        guard let session, transferID > 0 else { return }
        tfiron_session_cancel_transfer(session, Int32(transferID))
    }

    /// 取消本机 → 远端的文件发送（下一次内容请求回错误并发出终态）。
    public func cancelUpload() {
        guard let session else { return }
        tfiron_session_cancel_upload(session)
    }

    /// 会话运行中挂载共享目录；返回 false = 参数无效或会话已关闭。
    @discardableResult
    public func addDrive(deviceID: UInt32, path: String, name: String,
                         readOnly: Bool) -> Bool {
        guard let session else { return false }
        let status: Int32 = path.withCString { pathPointer in
            name.withCString { namePointer in
                tfiron_session_add_drive(session, deviceID, pathPointer, namePointer,
                                         readOnly ? 1 : 0)
            }
        }
        return status == 0
    }

    /// 会话运行中卸载共享目录；返回 false = 参数无效或会话已关闭。
    @discardableResult
    public func removeDrive(deviceID: UInt32) -> Bool {
        guard let session else { return false }
        return tfiron_session_remove_drive(session, deviceID) == 0
    }

    // MARK: - v2 回调进入主线程后的分发

    func handleAudioVolume(left: Int32, right: Int32) {
        onAudioVolume?(Int(left), Int(right))
    }

    func handleRemoteClipboardText(_ text: String) {
        onRemoteClipboardText?(text)
    }

    func handleRemoteFiles(_ files: [RDPIronRemoteFile], transferID: Int32) {
        onRemoteFiles?(files, Int(transferID))
    }

    func handleFileProgress(transferID: Int32, index: Int32, transferred: UInt64, total: UInt64) {
        onFileProgress?(Int(transferID), Int(index), transferred, total)
    }

    func handleFileComplete(transferID: Int32, directory: String, ok: Bool) {
        onFileComplete?(Int(transferID), directory, ok)
    }

    func handleClipboardError(code: Int32, message: String) {
        onClipboardError?(Int(code), message)
    }

    func handleDriveState(_ state: Int32) {
        onDriveState?(Int(state))
    }

    public func refreshTelemetry() {
        guard let session else { return }
        var stats = TFIronStats()
        tfiron_session_stats(session, &stats)
        let now = Date()
        telemetry = Telemetry(rttMs: stats.rtt_valid ? stats.rtt_ms : nil,
                              rxBytes: stats.rx_bytes, txBytes: stats.tx_bytes,
                              framesDecoded: stats.frames_decoded,
                              framesNotified: stats.frames_notified,
                              framesCoalesced: stats.frames_coalesced,
                              desktopWidth: stats.desktop_width,
                              desktopHeight: stats.desktop_height,
                              updatedAt: now)
        if stats.has_socket_stats {
            var buffer = [CChar](repeating: 0, count: 64)
            if tfiron_session_security_info(session, &buffer, buffer.count) {
                let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                secureTransport = String(decoding: bytes, as: UTF8.self)
            }
        }
    }

    /// 读取 Rust 侧阶段时间线与耗时分布；会话未创建时返回 nil。
    public func timingSnapshot() -> Timing? {
        guard let session else { return nil }
        var raw = TFIronTiming()
        guard tfiron_session_timing(session, &raw) else { return nil }
        return Timing(
            channelsReadyMs: raw.channels_ready_ms,
            firstPDUMs: raw.first_pdu_ms,
            firstGraphicsMs: raw.first_graphics_ms,
            firstNotifyMs: raw.first_notify_ms,
            notifyCount: raw.notify_count,
            copyBytes: raw.copy_bytes,
            copyRects: raw.copy_rects,
            inputCount: raw.input_count,
            inputP50US: raw.input_p50_us,
            inputP90US: raw.input_p90_us,
            inputP99US: raw.input_p99_us,
            inputMaxUS: raw.input_max_us,
            copyCount: raw.copy_count,
            copyP50US: raw.copy_p50_us,
            copyP90US: raw.copy_p90_us,
            copyP99US: raw.copy_p99_us,
            copyMaxUS: raw.copy_max_us,
            processCount: raw.process_count,
            processP50US: raw.process_p50_us,
            processP90US: raw.process_p90_us,
            processP99US: raw.process_p99_us,
            processMaxUS: raw.process_max_us,
            notifyIntervalCount: raw.notify_interval_count,
            notifyIntervalP50Ms: raw.notify_interval_p50_ms,
            notifyIntervalP90Ms: raw.notify_interval_p90_ms,
            notifyIntervalP99Ms: raw.notify_interval_p99_ms,
            notifyIntervalMaxMs: raw.notify_interval_max_ms,
            graphicsReadyMs: raw.graphics_ready_ms,
            firstDecodeMs: raw.first_decode_ms,
            egfxUpdates: raw.egfx_updates
        )
    }

    /// 消费一帧：`body` 收到 BGRA32 指针、宽高、行字节数与合并后的脏区。
    @discardableResult
    public func withLockedFrame(
        _ body: (UnsafePointer<UInt8>, Int, Int, Int, [TFIronRect]) -> Void
    ) -> Bool {
        guard let session else { return false }
        var width: Int32 = 0
        var height: Int32 = 0
        var stride: Int32 = 0
        var count: Int32 = 0
        var frameID: UInt32 = 0
        var rects = [TFIronRect](repeating: TFIronRect(x: 0, y: 0, w: 0, h: 0), count: 16)
        let pointer = tfiron_session_lock_frame(session, &width, &height, &stride,
                                                &rects, Int32(rects.count), &count, &frameID)
        guard let pointer else { return false }
        defer { tfiron_session_unlock_frame(session) }
        let dirty = Array(rects.prefix(Int(max(0, count))))
        body(pointer, Int(width), Int(height), Int(stride), dirty)
        return true
    }

    public func sendMouse(flags: UInt32, x: UInt32, y: UInt32) {
        guard let session else { return }
        tfiron_session_send_mouse(session, flags, x, y)
    }

    public func sendKey(down: Bool, scancode: UInt8, extended: Bool) {
        guard let session else { return }
        tfiron_session_send_key(session, down, scancode, extended)
    }

    public func sendUnicodeKey(down: Bool, codeUnit: UInt16) {
        guard let session else { return }
        tfiron_session_send_unicode_key(session, down, codeUnit)
    }

    /// 动态分辨率（DisplayControl）：登记目标尺寸，由 Rust 会话线程按 500ms 静默
    /// 去抖后下发。返回 false 仅表示参数非法/会话不存在，不代表服务端已接受。
    @discardableResult
    public func requestResize(width: Int32, height: Int32, desktopScalePercent: UInt32,
                              force: Bool = false) -> Bool {
        guard let session else { return false }
        return tfiron_session_request_resize_ex(session, width, height, desktopScalePercent, force)
    }

    /// 多显示器布局（DisplayControl）：登记完整布局，由 Rust 会话线程在能力集到达后
    /// 去抖下发。返回 false 仅表示参数非法/会话不存在；服务端接受结果由
    /// `onDesktopResize` 的合并桌面尺寸体现。
    @discardableResult
    public func setMonitorLayout(_ monitors: [RDPIronMonitor]) -> Bool {
        guard let session, !monitors.isEmpty else { return false }
        let raw: [TFIronMonitor] = monitors.map { monitor in
            TFIronMonitor(left: monitor.left, top: monitor.top,
                          width: monitor.width, height: monitor.height,
                          primary: monitor.isPrimary ? 1 : 0,
                          desktop_scale_percent: monitor.desktopScalePercent)
        }
        return raw.withUnsafeBufferPointer { buffer in
            tfiron_session_set_monitor_layout(session, buffer.baseAddress,
                                              Int32(buffer.count)) == 0
        }
    }

    /// DisplayControl 能力快照；会话未创建时返回 nil。
    public func displayCaps() -> RDPIronDisplayCaps? {
        guard let session else { return nil }
        var raw = TFIronDisplayCaps()
        guard tfiron_session_display_caps(session, &raw) else { return nil }
        return RDPIronDisplayCaps(channelAvailable: raw.channel_available,
                                  capsReceived: raw.caps_received,
                                  maxMonitors: Int(raw.max_num_monitors),
                                  maxMonitorArea: raw.max_monitor_area)
    }

    // MARK: - 回调（主线程）

    fileprivate func handleState(_ state: Int32, code: UInt32) {
        switch state {
        case 0: phase = .connecting
        case 1:
            phase = .connected
            refreshTelemetry()
        case 2: phase = .disconnected
        case 3:
            // 状态回调自带错误码，直接映射用户文案，避免与 error 回调的 Task
            // 调度顺序竞争；内部细节留在 errorDetail / 诊断时间线。
            let text = Self.userFacingMessage(for: Int32(bitPattern: code))
            lastError = text
            phase = .failed(text)
        case 4: phase = .channelsReady
        default: break
        }
    }

    /// 首帧回调只落一次时间线（后续帧不刷盘）。
    private var didLogFirstFrame = false

    fileprivate func handleFrameReady(_ frameID: UInt32) {
        if !didLogFirstFrame {
            didLogFirstFrame = true
            RDPIronTimeline.append("swift", "first_frame_callback id=\(frameID)")
        }
        onFrameReady?()
    }

    fileprivate func handleResize(width: Int32, height: Int32) {
        let size = CGSize(width: CGFloat(max(0, width)), height: CGFloat(max(0, height)))
        desktopSize = size
        onDesktopResize?(size)
    }

    fileprivate func handleLog(_ message: String) {
        logLines.append(message)
        if logLines.count > 200 {
            logLines.removeFirst(logLines.count - 200)
        }
    }

    /// 内部错误细节只用于诊断（时间线已由回调写入），界面只显示面向用户的中文说明。
    /// 错误码定义与 Rust `error.rs` 保持一致。
    fileprivate func handleError(code: Int32, message: String) {
        errorDetail = "[\(code)] \(message)"
        lastError = Self.userFacingMessage(for: code)
    }

    private static func userFacingMessage(for code: Int32) -> String {
        switch code {
        case 2:
            return "无法解析服务器地址，请检查主机名或网络连接"
        case 3:
            return "无法连接到服务器，请检查地址、端口与网络"
        case 4:
            return "服务器在安全握手阶段断开连接，可能是协议或安全协商不被接受，请检查服务器安全设置"
        case 5:
            return "服务器证书与已信任的指纹不一致，请重新确认证书"
        case 6:
            return "登录验证失败，请检查用户名、密码或域"
        case 7:
            return "远程桌面协议协商失败：请检查服务器安全设置（NLA/TLS）与端口后重试"
        case 8:
            return "连接已取消"
        case 10:
            return "远端图形数据无法解析：请更新远端 Windows 显卡驱动后重连；"
                + "若反复出现，请导出连接日志反馈"
        default:
            return "连接失败，请查看诊断日志"
        }
    }

    private static func cString(_ value: String) -> UnsafeMutablePointer<CChar>? {
        guard let utf8 = value.cString(using: .utf8) else { return nil }
        let count = strlen(utf8) + 1
        guard let pointer = malloc(count) else { return nil }
        memcpy(pointer, utf8, count)
        return UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: CChar.self)
    }

    private static func wipe(_ pointer: inout UnsafeMutablePointer<CChar>?) {
        guard let raw = pointer else { return }
        let count = strlen(raw)
        if count > 0 {
            memset(raw, 0, count)
        }
        free(raw)
        pointer = nil
    }
}
