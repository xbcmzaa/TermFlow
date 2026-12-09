import Foundation
import Combine
import CoreGraphics
import QuartzCore
import AppKit
import UniformTypeIdentifiers
import TermFlowIronRDPAdapter

/// 远端文件承诺（NSFilePromiseProvider）的等待/兑现器。
///
/// 远端文件列表到达时，本机粘贴板**只能**提供文件表示：写入文件承诺而不是
/// 文本。这样 Finder 首次粘贴不会把旧文本落成 `.textClipping`；下载完成后
/// 承诺被兑现为真实文件；下载失败/取消则让等待中的粘贴明确失败。
final class RDPFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    private let lock = NSLock()
    private var readyFiles: [String: URL] = [:]
    private var failure: Error?
    private var waiters: [(name: String, completion: (Result<URL, Error>) -> Void)] = []
    private var resolved = false

    func reset() {
        lock.lock()
        readyFiles = [:]
        failure = nil
        waiters = []
        resolved = false
        lock.unlock()
    }

    /// 下载完成：兑现承诺（按文件名匹配到落盘文件）。
    func resolve(files: [String: URL]) {
        lock.lock()
        readyFiles = files
        failure = nil
        resolved = true
        let pending = waiters
        waiters = []
        lock.unlock()
        for item in pending {
            if let url = files[item.name] {
                item.completion(.success(url))
            } else {
                item.completion(.failure(RDPFilePromiseError.notReady(item.name)))
            }
        }
    }

    /// 下载失败/取消/被替代：让等待中的粘贴立刻得到明确错误，而不是挂住。
    func reject(_ error: Error) {
        lock.lock()
        failure = error
        resolved = true
        let pending = waiters
        waiters = []
        lock.unlock()
        for item in pending {
            item.completion(.failure(error))
        }
    }

    func waitForFile(_ name: String, completion: @escaping (Result<URL, Error>) -> Void) {
        lock.lock()
        if let url = readyFiles[name] {
            lock.unlock()
            completion(.success(url))
            return
        }
        if let failure {
            lock.unlock()
            completion(.failure(failure))
            return
        }
        if resolved {
            lock.unlock()
            completion(.failure(RDPFilePromiseError.notReady(name)))
            return
        }
        waiters.append((name, completion))
        lock.unlock()
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                             fileNameForType fileType: String) -> String {
        (filePromiseProvider.userInfo as? String) ?? "file"
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider,
                             writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        let name = (filePromiseProvider.userInfo as? String) ?? url.lastPathComponent
        waitForFile(name) { result in
            switch result {
            case .success(let source):
                do {
                    let manager = FileManager.default
                    if manager.fileExists(atPath: url.path) {
                        try manager.removeItem(at: url)
                    }
                    try manager.copyItem(at: source, to: url)
                    completionHandler(nil)
                } catch {
                    completionHandler(error)
                }
            case .failure(let error):
                completionHandler(error)
            }
        }
    }
}

enum RDPFilePromiseError: LocalizedError {
    case notReady(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notReady(let name): return "远端文件 \(name) 尚未接收完成"
        case .cancelled: return "文件接收已取消"
        }
    }
}

/// RDP 文件剪贴板传输状态（上传 / 下载共用）。
/// 只承载协议层真实字节数与真实终态，不做任何估算。
struct RDPFileTransferEvent: Equatable {
    enum Direction: Equatable { case upload, download }
    enum State: Equatable { case progress, completed, cancelled, failed }

    var direction: Direction
    var fileName: String?
    var fileIndex: Int
    var fileCount: Int
    var transferred: UInt64
    var total: UInt64
    var state: State
    var message: String?
}

/// IronRDP 正式会话引擎：把 `RDPIronEngine`（Rust 协议核心 + C ABI）适配成
/// 现有会话引擎的公共表面，使 RDPWorkspaceView / RDPMetalView 无需改行为。
///
/// 已实现：连接、NLA、BGRA 图形帧、鼠标/键盘/Unicode 输入、动态分辨率
/// （DisplayControl，随窗口/全屏/跨屏自动下发）、连接遥测（真实 TCP RTT / 收发）。
/// 明确未实现（返回真实“不可用”而非假装成功）：音频、驱动器、剪贴板、多显示器。
@MainActor
final class RDPIronSessionEngine: ObservableObject {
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

    let config: SessionConfig
    private let username: String
    private let domain: String?
    private var password: String?
    private let fingerprint: String?

    // 与会话界面同名、同语义的只读能力位。
    let audioEnabled: Bool
    let driveShareName: String?
    let drivePath: String?
    private(set) var driveShares: [RDPDriveShare]
    private(set) var effectiveDriveShares: [RDPDriveShare] = []
    /// 本次会话每个共享目录的 RDPDR deviceID（首个保留 1；运行中新增从 10 起）。
    @Published private(set) var driveDeviceIDs: [UUID: UInt32] = [:]
    var hasDriveConfiguration: Bool { !driveShares.isEmpty }
    private var didSyncAdditionalDrives = false
    var driveShareSummary: String {
        driveShares.isEmpty ? "" : driveShares.map(\.shareName).joined(separator: ", ")
    }
    /// 文件剪贴板（小文件直传）；文字剪贴板始终启用。
    private let fileClipboardEnabled: Bool
    private let driveReadOnly: Bool
    private let audioOutput = RDPIronAudioOutput()

    @Published private(set) var phase: Phase = .preparing
    @Published private(set) var desktopSize = CGSize.zero
    @Published private(set) var stage: Stage = .preparing
    @Published private(set) var connectLog: [ConnectLogLine] = []
    @Published private(set) var audioState: AudioState = .disabled
    /// 本地播放音量（0...1）与静音：只影响本机输出。
    @Published private(set) var audioVolume: Double = 1
    @Published private(set) var audioMuted = false
    @Published private(set) var driveState: DriveState = .none

    var displayMode: DisplayMode { .single }
    var isAutoResolutionEnabled = true
    var isInputEnabled = true
    var isClipboardSyncEnabled = true {
        didSet {
            guard started, !closed else { return }
            if isClipboardSyncEnabled {
                startClipboardWatcher()
            } else {
                clipboardTimer?.invalidate()
                clipboardTimer = nil
            }
        }
    }
    @Published private(set) var displayState: DisplayChannelState = .unavailable
    @Published private(set) var displayFailureReason: DisplayFailureReason = .none
    @Published private(set) var displayCapabilities = RDPMonitorCapabilities.unavailable
    @Published private(set) var displayMonitorCount = 0
    @Published private(set) var displayRequestedSize = CGSize.zero
    @Published private(set) var displayActualSize = CGSize.zero
    @Published private(set) var displayTimedOut = false
    @Published private(set) var activeMonitorLayout: RDPMonitorLayout?

    @Published private(set) var telemetry: Telemetry?
    @Published private(set) var initialRemoteSize: CGSize?
    @Published private(set) var uiScaleEffective = 100
    @Published private(set) var uiScaleRequestPending: Int?

    var onFrameReady: (() -> Void)?
    var onDesktopResize: ((CGSize) -> Void)?
    var onFileClipboardAvailable: ((Int) -> Void)?
    /// 远端文件批次到达：数量、传输 ID、总字节（下载进度 / 取消需要）。
    var onRemoteFileBatch: ((_ count: Int, _ transferID: Int, _ totalBytes: UInt64) -> Void)?
    var onLocalFilesCopied: ((Int, UInt64) -> Void)?
    /// 统一的上传 / 下载状态（真实字节 + 终态）。
    var onFileTransferEvent: ((RDPFileTransferEvent) -> Void)?
    var onShortcutSent: (() -> Void)?

    private(set) var frameConsumerToken: UUID?
    private(set) var diagEnabled = false
    var closed = false
    var isClosed: Bool { closed }
    private(set) var started = false
    private(set) var debugScancodeKeyEvents = 0
    private(set) var debugUnicodeKeyEvents = 0
    var debugIsTornDown: Bool { closed }

    private var iron: RDPIronEngine?
    private var cancellables: Set<AnyCancellable> = []
    private var telemetryTimer: AnyCancellable?
    private var clipboardTimer: Timer?
    private var lastClipboardChangeCount = -1
    private var lastLocalClipboardText = ""
    /// 文件剪贴板传输状态（仅供进度命名与终态判断，不参与协议）。
    private var remoteFiles: [RDPIronRemoteFile] = []
    private var remoteTransferID = 0
    private var remoteBatchTotal: UInt64 = 0
    private var localFileNames: [String] = []
    private var localBatchTotal: UInt64 = 0
    /// 最近一次文件剪贴板错误（供终态判断取消 / 失败原因）。
    private var pendingTransferError: (code: Int, message: String)?
    private var suppressUploadTerminal = false
    /// 远端文件承诺：下载期间粘贴板只暴露文件，不暴露文本。
    private let filePromiseDelegate = RDPFilePromiseDelegate()
    private var promiseProviders: [NSFilePromiseProvider] = []
    private var promisePasteboardChangeCount = -1
    private var audioConnected = false
    private var logSequence = 0
    /// 动态分辨率请求被拒绝的日志只记一次（不刷屏）。
    private var resizeRejectedLogged = false
    /// 首帧呈现耗时（T0 口径）起点；只用于诊断时间线，不参与调度。
    private var engineStartedAt: Date?

    // 帧生命周期计数（RDPMetalView 回调）
    private var totalTakenFrames: UInt64 = 0
    private var totalSubmittedFrames: UInt64 = 0
    private var totalPresentedFrames: UInt64 = 0
    private var totalDroppedInFlight: UInt64 = 0
    private var totalDroppedHidden: UInt64 = 0
    private var totalCoalescedDraws: UInt64 = 0
    private var renderQueueSumMs: Double = 0
    private var renderQueueSamples = 0
    private var gpuSumMs: Double = 0
    private var gpuSamples = 0
    private var frameRenderStart: CFTimeInterval?

    // 遥测采样基线
    private var lastSampleDate: Date?
    private var lastDecoded: UInt64 = 0
    private var lastPresented: UInt64 = 0
    private var lastRx: UInt64?
    private var lastTx: UInt64?

    init(config: SessionConfig, username: String, domain: String?, password: String,
         fingerprint: String?, initialSize: CGSize,
         audioEnabled: Bool = true, fileClipboardEnabled: Bool = true,
         driveShares: [RDPDriveShare] = [], driveReadOnly: Bool = false) {
        self.config = config
        self.username = username
        self.domain = domain
        self.password = password
        self.fingerprint = fingerprint
        self.audioEnabled = audioEnabled
        self.fileClipboardEnabled = fileClipboardEnabled
        self.driveReadOnly = driveReadOnly
        let shares = driveShares
            .filter { !$0.path.trimmingCharacters(in: .whitespaces).isEmpty }
            .prefix(RDPDriveMapping.maxShares)
        self.driveShares = Array(shares)
        self.driveShareName = shares.first?.shareName
        self.drivePath = shares.first?.path
        self.effectiveDriveShares = []
        // 启动前即反映配置意图（与旧界面语义一致）：音频等待通道、驱动器待映射。
        self.audioState = audioEnabled ? .waiting : .disabled
        self.driveState = shares.isEmpty ? .none : .pending
        var ids: [UUID: UInt32] = [:]
        for (index, share) in shares.enumerated() {
            ids[share.id] = index == 0 ? 1 : UInt32(9 + index)
        }
        self.driveDeviceIDs = ids
    }

    // MARK: - 生命周期

    /// 远端桌面宽高必须是偶数：首连尺寸与后续 resize 使用同一取整规则，
    /// 避免测量值 ±1px 导致连接后立刻触发一次不必要的 Deactivation/ResetGraphics。
    private static func evenDimension(_ value: CGFloat, minimum: Int, maximum: Int) -> Int {
        let rounded = Int(value.rounded())
        let clamped = min(max(rounded, minimum), maximum)
        guard clamped % 2 != 0 else { return clamped }
        return min(clamped + 1, maximum)
    }

    func start(initialSize: CGSize, uiScalePercent: Int = 100) {
        guard !started, !closed else { return }
        started = true
        let width = Self.evenDimension(initialSize.width, minimum: 200, maximum: 8192)
        let height = Self.evenDimension(initialSize.height, minimum: 150, maximum: 8192)
        let scale = min(max(uiScalePercent, 100), 500)
        initialRemoteSize = CGSize(width: width, height: height)
        uiScaleEffective = scale
        phase = .connecting
        stage = .securing
        appendLog(.info, "连接 \(config.host):\(config.port)，初始 \(width)×\(height)，缩放 \(scale)%")

        guard let fingerprint, !fingerprint.isEmpty else {
            phase = .failed("缺少服务器证书指纹：需要先完成证书信任")
            appendLog(.failure, "未提供 SHA-256 指纹，拒绝建立未验证 TLS")
            return
        }

        let configuration = RDPIronConfig(
            host: config.host,
            port: UInt16(clamping: config.port),
            username: username,
            domain: domain,
            password: password ?? "",
            fingerprint: fingerprint,
            width: UInt32(width),
            height: UInt32(height),
            desktopScalePercent: UInt32(scale),
            enableAudio: audioEnabled,
            enableClipboard: true,
            enableFileClipboard: fileClipboardEnabled,
            drivePath: drivePath,
            driveName: driveShareName,
            driveReadOnly: driveShares.first?.readOnly ?? driveReadOnly
        )
        password = nil
        audioState = audioEnabled ? .waiting : .disabled
        driveState = hasDriveConfiguration ? .pending : .none
        audioOutput.setVolume(Float(audioVolume), muted: audioMuted)

        let engine = RDPIronEngine(config: configuration)
        engine.onFrameReady = { [weak self] in
            guard let self, !self.closed, self.phase == .connected else { return }
            self.onFrameReady?()
        }
        engine.onDesktopResize = { [weak self] size in
            guard let self else { return }
            self.desktopSize = size
            // 远端确认新尺寸到达 = 本次 UI 缩放请求已被服务端应用。
            if let pending = self.uiScaleRequestPending {
                self.uiScaleEffective = pending
                self.uiScaleRequestPending = nil
            }
            self.onDesktopResize?(size)
        }
        audioOutput.onFirstPacket = { [weak self] in
            Task { @MainActor in self?.markAudioConnected() }
        }
        engine.audioSink = { [weak self] data, rate, channels in
            self?.audioOutput.enqueue(data, sampleRate: rate, channels: channels)
        }
        engine.onRemoteClipboardText = { [weak self] text in
            self?.acceptRemoteClipboardText(text)
        }
        engine.onRemoteFiles = { [weak self] files, transferID in
            guard let self else { return }
            self.remoteFiles = files
            self.remoteTransferID = transferID
            self.remoteBatchTotal = files.reduce(0) { $0 + $1.size }
            // 文件列表阶段：粘贴板只提供「文件承诺」，清掉旧文本表示，
            // 首次粘贴不会再落成 .textClipping；下载完成后兑现。
            self.publishFilePromises(for: files)
            self.onFileClipboardAvailable?(files.count)
            self.onRemoteFileBatch?(files.count, transferID, self.remoteBatchTotal)
            self.appendLog(.info, "远端剪贴板文件 \(files.count) 个，开始接收（#\(transferID)）")
        }
        engine.onFileProgress = { [weak self] transferID, index, transferred, total in
            guard let self else { return }
            let direction: RDPFileTransferEvent.Direction = transferID == 0 ? .upload : .download
            self.emitTransfer(direction: direction, index: index,
                              transferred: transferred, total: total,
                              state: .progress, message: nil)
        }
        engine.onFileComplete = { [weak self] transferID, directory, ok in
            guard let self else { return }
            let pending = self.pendingTransferError
            self.pendingTransferError = nil
            if transferID == 0 {
                if self.suppressUploadTerminal {
                    self.suppressUploadTerminal = false
                    return
                }
                let total = self.localBatchTotal
                let count = self.localFileNames.count
                let state: RDPFileTransferEvent.State
                if ok {
                    state = .completed
                } else if pending?.code == 13 {
                    state = .cancelled
                } else {
                    state = .failed
                }
                self.onFileTransferEvent?(RDPFileTransferEvent(
                    direction: .upload,
                    fileName: self.localFileNames.last,
                    fileIndex: max(0, count - 1),
                    fileCount: count,
                    transferred: ok ? total : 0,
                    total: total,
                    state: state,
                    message: ok ? nil : (pending?.message ?? "发送被中断")))
                return
            }
            // 被新的剪贴板快照替代：静默丢弃旧批次，不发失败提示。
            if !ok, pending?.code == 14 { return }
            self.finishRemoteFiles(directory: directory, ok: ok)
            let total = self.remoteBatchTotal
            let state: RDPFileTransferEvent.State
            if ok {
                state = .completed
            } else if pending?.code == 13 {
                state = .cancelled
            } else {
                state = .failed
            }
            self.onFileTransferEvent?(RDPFileTransferEvent(
                direction: .download,
                fileName: nil,
                fileIndex: 0,
                fileCount: self.remoteFiles.count,
                transferred: ok ? total : 0,
                total: total,
                state: state,
                message: ok ? nil : (state == .failed ? (pending?.message ?? "接收失败") : nil)))
            if ok { self.remoteTransferID = 0 }
        }
        engine.onClipboardError = { [weak self] code, message in
            guard let self else { return }
            self.appendLog(.failure, "剪贴板：\(message)")
            if code == 2 || code == 13 || code == 14 {
                self.pendingTransferError = (code, message)
            }
            // 未进入传输就被拒绝（数量/大小/目录/本地文件校验）也要让 UI 收尾，
            // 不能只写日志、让状态条停在“正在接收…”。
            if (4...9).contains(code) {
                self.onFileTransferEvent?(RDPFileTransferEvent(
                    direction: .download, fileName: nil, fileIndex: 0, fileCount: 0,
                    transferred: 0, total: 0, state: .failed, message: message))
            } else if code == 10 || code == 11 {
                self.onFileTransferEvent?(RDPFileTransferEvent(
                    direction: .upload, fileName: nil, fileIndex: 0,
                    fileCount: self.localFileNames.count, transferred: 0,
                    total: self.localBatchTotal, state: .failed, message: message))
            }
        }
        engine.onDriveState = { [weak self] state in
            self?.applyDriveStateRaw(state)
        }
        engine.$phase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] phase in self?.handleIronPhase(phase) }
            .store(in: &cancellables)
        // 底层协议日志（英文/内部细节）只写入诊断时间线，不进入用户可见的连接日志。

        iron = engine
        engineStartedAt = Date()
        appendLog(.info, "诊断时间线：\(RDPIronTimeline.filePath ?? "不可写")")
        engine.start()
        startTelemetrySampling()
        startClipboardWatcher()
    }

    func close() {
        guard !closed else { return }
        closed = true
        stopTelemetrySampling(clearSnapshot: true)
        cancellables.removeAll()
        clipboardTimer?.invalidate()
        clipboardTimer = nil
        audioOutput.stop()
        // 断线/关闭：清掉传输身份与悬空的文件承诺。
        resetClipboardTransferState()
        iron?.close()
        iron = nil
        if case .failed = phase {
            // 保留失败原因，便于状态卡继续显示
        } else {
            phase = .disconnected
        }
        appendLog(.info, "会话已关闭")
    }

    // MARK: - 音频 / 剪贴板 / 映射盘

    private func markAudioConnected() {
        guard !closed, audioEnabled, audioState != .connected else { return }
        audioState = .connected
        appendLog(.success, "远端音频已开始在本机播放")
    }

    /// 本地播放音量（0...1）：只调整本机混音器，不改变远端系统音量。
    func setAudioVolume(_ value: Double) {
        audioVolume = min(max(value, 0), 1)
        audioOutput.setVolume(Float(audioVolume), muted: audioMuted)
    }

    /// 本地静音：保留音量值，恢复时回到原音量。
    func setAudioMuted(_ muted: Bool) {
        audioMuted = muted
        audioOutput.setVolume(Float(audioVolume), muted: muted)
    }

    private func applyDriveStateRaw(_ raw: Int) {
        switch raw {
        case 2:
            driveState = .mapped
            if effectiveDriveShares.isEmpty {
                effectiveDriveShares = driveShares
            }
        case 1: driveState = .pending
        case 3: driveState = .failed
        default: driveState = hasDriveConfiguration ? .pending : .none
        }
    }

    private func startClipboardWatcher() {
        guard started, !closed, isClipboardSyncEnabled, clipboardTimer == nil else { return }
        lastClipboardChangeCount = NSPasteboard.general.changeCount
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollClipboard() }
        }
        RunLoop.main.add(timer, forMode: .common)
        clipboardTimer = timer
    }

    private func pollClipboard() {
        guard !closed, phase == .connected, isClipboardSyncEnabled else { return }
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != lastClipboardChangeCount else { return }
        lastClipboardChangeCount = pasteboard.changeCount
        // 文件优先：Finder 复制文件时可能同时提供文本表示（文件名），
        // 若先读文本会把文件复制误当成纯文本发给远端。
        if fileClipboardEnabled {
            let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
            if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] {
                let fileURLs = urls.filter(\.isFileURL)
                if !fileURLs.isEmpty {
                    let paths = fileURLs.map(\.path)
                    recordLocalFileBatch(fileURLs)
                    iron?.setClipboardFiles(paths)
                    RDPIronTimeline.append("swift-clipboard", "local_files count=\(paths.count)")
                    appendLog(.info, "已把 \(paths.count) 个本地文件放入剪贴板（≤1 GB/个）")
                    return
                }
            }
        }
        if let text = pasteboard.string(forType: .string), !text.isEmpty {
            guard text != lastLocalClipboardText else { return }
            lastLocalClipboardText = text
            iron?.setClipboardText(text)
            RDPIronTimeline.append("swift-clipboard", "local_text bytes=\(text.utf8.count)")
        }
    }

    /// 记录本机文件批次（名称 + 真实字节数），供上传进度命名与总量使用。
    private func recordLocalFileBatch(_ urls: [URL]) {
        localFileNames = urls.map(\.lastPathComponent)
        localBatchTotal = urls.reduce(0) { total, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + UInt64(max(0, size))
        }
        suppressUploadTerminal = false
    }

    /// 发出统一传输事件（文件名按方向从本地 / 远端列表取）。
    private func emitTransfer(direction: RDPFileTransferEvent.Direction,
                              index: Int, transferred: UInt64, total: UInt64,
                              state: RDPFileTransferEvent.State, message: String?) {
        let names: [String] = direction == .upload ? localFileNames : remoteFiles.map(\.name)
        let name = index >= 0 && index < names.count ? names[index] : nil
        onFileTransferEvent?(RDPFileTransferEvent(
            direction: direction, fileName: name, fileIndex: index,
            fileCount: names.count, transferred: transferred, total: total,
            state: state, message: message))
    }

    /// 用户取消当前文件传输（上传 / 下载）：UI 立即收尾，协议端随后停止。
    func cancelFileTransfer(direction: RDPFileTransferEvent.Direction) {
        guard !closed else { return }
        switch direction {
        case .upload:
            iron?.cancelUpload()
            suppressUploadTerminal = true
            onFileTransferEvent?(RDPFileTransferEvent(
                direction: .upload, fileName: localFileNames.last,
                fileIndex: max(0, localFileNames.count - 1),
                fileCount: localFileNames.count, transferred: 0,
                total: localBatchTotal, state: .cancelled, message: nil))
        case .download:
            guard remoteTransferID > 0 else { return }
            iron?.cancelTransfer(remoteTransferID)
        }
    }

    private func acceptRemoteClipboardText(_ text: String) {
        guard isClipboardSyncEnabled, !text.isEmpty, !closed else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        lastClipboardChangeCount = pasteboard.changeCount
        lastLocalClipboardText = text
        appendLog(.info, "已接收远端剪贴板文本（\(text.count) 字）")
    }

    private func finishRemoteFiles(directory: String, ok: Bool) {
        guard isClipboardSyncEnabled else { return }
        let pasteboard = NSPasteboard.general
        guard ok else {
            filePromiseDelegate.reject(RDPFilePromiseError.cancelled)
            if pasteboard.changeCount == promisePasteboardChangeCount {
                pasteboard.clearContents()
                promisePasteboardChangeCount = -1
            }
            lastClipboardChangeCount = pasteboard.changeCount
            appendLog(.failure, "远端文件传输失败或已取消")
            return
        }
        let dir = URL(fileURLWithPath: directory)
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )) ?? []
        guard !files.isEmpty else {
            filePromiseDelegate.reject(RDPFilePromiseError.notReady(""))
            appendLog(.failure, "远端没有可用的剪贴板文件")
            return
        }
        // 兑现承诺：之前已经按 Cmd+V 的粘贴会在这里拿到真实文件。
        let mapping = Dictionary(files.map { ($0.lastPathComponent, $0) },
                                 uniquingKeysWith: { first, _ in first })
        filePromiseDelegate.resolve(files: mapping)
        // 粘贴板若仍归本轮文件所有，替换成真实文件 URL，后续粘贴无需再等待。
        if pasteboard.changeCount == promisePasteboardChangeCount {
            pasteboard.clearContents()
            pasteboard.writeObjects(files as [NSURL])
            promisePasteboardChangeCount = -1
        }
        lastClipboardChangeCount = pasteboard.changeCount
        appendLog(.success, "远端文件已放入本机剪贴板（\(files.count) 个）")
    }

    /// 远端文件列表到达：粘贴板只发布文件承诺，并清掉旧文本表示。
    private func publishFilePromises(for files: [RDPIronRemoteFile]) {
        guard isClipboardSyncEnabled, !files.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        // 上一批仍在等待的承诺明确失败，避免 Finder 的粘贴一直挂住。
        filePromiseDelegate.reject(RDPFilePromiseError.cancelled)
        filePromiseDelegate.reset()
        pasteboard.clearContents()
        promiseProviders = files.map { file in
            let ext = (file.name as NSString).pathExtension
            let type = UTType(filenameExtension: ext) ?? .data
            let provider = NSFilePromiseProvider(fileType: type.identifier,
                                                 delegate: filePromiseDelegate)
            provider.userInfo = file.name
            return provider
        }
        if !promiseProviders.isEmpty {
            pasteboard.writeObjects(promiseProviders)
        }
        promisePasteboardChangeCount = pasteboard.changeCount
        lastClipboardChangeCount = pasteboard.changeCount
        RDPIronTimeline.append("swift-clipboard", "promise_files count=\(files.count)")
    }

    #if DEBUG
    /// 快照/状态机测试钩子：按 C 状态码驱动 UI（不发起连接、不伪造像素）。
    func handleStateForTesting(_ state: Int32, lastError: UInt32) {
        switch state {
        case 0: handleIronPhase(.connecting)
        case 1: handleIronPhase(.connected)
        case 2: handleIronPhase(.disconnected)
        case 3: handleIronPhase(.failed("连接失败，请查看诊断日志"))
        case 4: handleIronPhase(.channelsReady)
        default: break
        }
    }

    func setDesktopSizeForTesting(_ size: CGSize) {
        desktopSize = size
    }

    func notifyFrameForTesting() {
        onFrameReady?()
    }
    #endif

    private func handleIronPhase(_ phase: RDPIronEngine.Phase) {
        switch phase {
        case .preparing:
            break
        case .connecting:
            self.phase = .connecting
            stage = .securing
        case .channelsReady:
            // 通道已建立，剩下只等服务器发首帧；用 .syncing 如实表达，
            // 不再显示容易误解的“初始化远程桌面/协商通道”。
            self.phase = .connecting
            stage = .syncing
            appendLog(.success, "安全协商完成，虚拟通道已建立，等待服务器首帧")
            RDPIronTimeline.append("swift-phase", "channels_ready_waiting_first_frame")
        case .connected:
            self.phase = .connected
            stage = .ready
            RDPIronTimeline.append("swift-phase", "connected_first_frame")
            if let size = iron?.desktopSize, size.width > 0, size.height > 0 {
                desktopSize = size
            }
            appendLog(.success, "首帧已解码，远程画面可显示")
            refreshTelemetry()
            syncAdditionalDrivesIfNeeded()
            // 首帧通知可能发生在 Metal 视图挂载之前（连接态切换晚一拍）。
            // 这里再主动请求一次消费：Rust 侧暂存帧保持最新，重复请求不会丢像素。
            requestRepaint()
        case .disconnected:
            self.phase = .disconnected
            didSyncAdditionalDrives = false
            stopTelemetrySampling(clearSnapshot: true)
            resetClipboardTransferState()
            if audioState == .connected { audioState = audioEnabled ? .waiting : .disabled }
            if driveState == .mapped || driveState == .pending { driveState = .disconnected }
            appendLog(.info, "会话已断开")
        case .failed(let message):
            self.phase = .failed(message)
            didSyncAdditionalDrives = false
            stopTelemetrySampling(clearSnapshot: true)
            resetClipboardTransferState()
            if audioState == .connected { audioState = audioEnabled ? .waiting : .disabled }
            if hasDriveConfiguration { driveState = .failed }
            appendLog(.failure, message)
        }
    }

    // MARK: - 运行期共享目录（RDPDR 热插拔）

    /// 首帧后把除首个之外的共享目录逐个通告给服务器，无需重连。
    private func syncAdditionalDrivesIfNeeded() {
        guard !didSyncAdditionalDrives, phase == .connected, let iron else { return }
        didSyncAdditionalDrives = true
        for share in driveShares.dropFirst() {
            guard let deviceID = driveDeviceIDs[share.id] else { continue }
            if iron.addDrive(deviceID: deviceID, path: share.path,
                             name: share.shareName, readOnly: share.readOnly) {
                appendLog(.success, "共享目录已挂载：\(share.shareName)")
            } else {
                appendLog(.failure, "共享目录挂载失败：\(share.shareName)")
            }
        }
    }

    /// 运行中立即挂载一个目录；返回 false 表示会话/参数不允许。
    @discardableResult
    func addDriveShare(_ share: RDPDriveShare) -> Bool {
        guard phase == .connected, let iron else { return false }
        guard driveShares.count < RDPDriveMapping.maxShares,
              !driveShares.contains(where: { $0.id == share.id || $0.path == share.path })
        else { return false }
        let deviceID = nextDriveDeviceID()
        guard iron.addDrive(deviceID: deviceID, path: share.path,
                            name: share.shareName, readOnly: share.readOnly) else {
            return false
        }
        driveShares.append(share)
        effectiveDriveShares.append(share)
        driveDeviceIDs[share.id] = deviceID
        if driveState == .none || driveState == .disconnected {
            driveState = .mapped
        }
        appendLog(.success, "共享目录已挂载：\(share.shareName)")
        return true
    }

    /// 运行中立即取消挂载；返回 false 表示该目录不在本次会话中。
    @discardableResult
    func removeDriveShare(_ share: RDPDriveShare) -> Bool {
        guard let deviceID = driveDeviceIDs[share.id] else { return false }
        if let iron, !iron.removeDrive(deviceID: deviceID) { return false }
        driveShares.removeAll { $0.id == share.id }
        effectiveDriveShares.removeAll { $0.id == share.id }
        driveDeviceIDs[share.id] = nil
        if driveShares.isEmpty { driveState = .none }
        appendLog(.info, "共享目录已卸载：\(share.shareName)")
        return true
    }

    private func nextDriveDeviceID() -> UInt32 {
        let used = Set(driveDeviceIDs.values)
        var candidate: UInt32 = 10
        while used.contains(candidate) { candidate += 1 }
        return candidate
    }

    /// 非正常结束（断线/失败）：丢弃传输身份，避免旧进度残留或误取消新传输。
    private func resetClipboardTransferState() {
        remoteTransferID = 0
        remoteFiles = []
        remoteBatchTotal = 0
        pendingTransferError = nil
        suppressUploadTerminal = false
        // 文件承诺也要收尾：等待中的粘贴立即失败，粘贴板不能留着悬空的承诺。
        filePromiseDelegate.reject(RDPFilePromiseError.cancelled)
        let pasteboard = NSPasteboard.general
        if pasteboard.changeCount == promisePasteboardChangeCount {
            pasteboard.clearContents()
            lastClipboardChangeCount = pasteboard.changeCount
        }
        promisePasteboardChangeCount = -1
        promiseProviders = []
    }



    private func appendLog(_ level: ConnectLogLine.Level, _ text: String) {
        logSequence += 1
        connectLog.append(ConnectLogLine(id: logSequence, level: level, text: text, date: Date()))
        if connectLog.count > 200 {
            connectLog.removeFirst(connectLog.count - 200)
        }
    }

    // MARK: - 帧通道

    func lockFrame(_ body: (UnsafePointer<UInt8>, Int32, Int32, Int32, [TFRDPRect]) -> Void) {
        guard let iron else { return }
        iron.withLockedFrame { base, width, height, stride, rects in
            // 无脏区（视图重挂载/强制重绘）→ 合成整幅脏区，避免沿用未定义纹理内容。
            let mapped: [TFRDPRect]
            if rects.isEmpty {
                mapped = [TFRDPRect(x: 0, y: 0, w: Int32(width), h: Int32(height))]
            } else {
                mapped = rects.map { TFRDPRect(x: $0.x, y: $0.y, w: $0.w, h: $0.h) }
            }
            body(base, Int32(width), Int32(height), Int32(stride), mapped)
        }
    }

    func requestRepaint() {
        guard !closed, phase == .connected else { return }
        onFrameReady?()
    }

    func attachRenderConsumer(token: UUID,
                              onFrame: @escaping () -> Void,
                              onResize: @escaping (CGSize) -> Void) {
        frameConsumerToken = token
        onFrameReady = onFrame
        onDesktopResize = onResize
        // 新视图（首次挂载/Tab 切回/全屏重建）可能错过了此前的帧通知。
        // 暂存缓冲仍保存最近一帧，主动消费一次即可立即上屏；没有新帧时为空操作。
        requestRepaint()
    }

    func detachRenderConsumer(_ token: UUID) {
        guard frameConsumerToken == token else { return }
        frameConsumerToken = nil
        onFrameReady = nil
        onDesktopResize = nil
        onShortcutSent = nil
    }

    /// 帧路径事件（swift_take/metal_*）按 250ms 采样落盘，连接期事件全量记录。
    private var lastFrameDiagAt = Date.distantPast

    func diag(_ event: String, _ fields: @autoclosure () -> String = "{}") {
        guard RDPIronTimeline.isEnabled else { return }
        let isFramePath = event.hasPrefix("swift_take")
            || event.hasPrefix("swift_draw")
            || event.hasPrefix("metal_")
            || event.hasPrefix("swift_batch")
        if isFramePath {
            let now = Date()
            guard now.timeIntervalSince(lastFrameDiagAt) >= 0.25 else { return }
            lastFrameDiagAt = now
        }
        RDPIronTimeline.append("swift", "\(event) \(fields())")
    }

    func recordFrameTaken() {
        totalTakenFrames += 1
        frameRenderStart = CACurrentMediaTime()
    }

    func recordFrameSubmitted() {
        totalSubmittedFrames += 1
        if let start = frameRenderStart {
            renderQueueSumMs += (CACurrentMediaTime() - start) * 1000
            renderQueueSamples += 1
            frameRenderStart = nil
        }
    }

    func recordFramePresented(gpuMs: Double?) {
        let firstPresent = totalPresentedFrames == 0
        totalPresentedFrames += 1
        if firstPresent, let start = engineStartedAt {
            // T9：首帧真正完成 GPU 呈现（区别于“首帧解码/通知”）。
            let ms = Date().timeIntervalSince(start) * 1000
            RDPIronTimeline.append("swift", "first_frame_display ms=\(String(format: "%.1f", ms))")
        }
        if let gpuMs, gpuMs.isFinite, gpuMs >= 0 {
            gpuSumMs += gpuMs
            gpuSamples += 1
        }
    }

    func recordFrameDroppedInFlight() { totalDroppedInFlight += 1 }
    func recordFrameDroppedHidden() { totalDroppedHidden += 1 }
    func recordDrawCoalesced() { totalCoalescedDraws += 1 }

    // MARK: - 输入

    func sendMouse(flags: UInt32, x: UInt32, y: UInt32) {
        guard isInputEnabled, !closed else { return }
        iron?.sendMouse(flags: flags, x: x, y: y)
    }

    func sendKey(down: Bool, keyCode: UInt16) {
        guard isInputEnabled, !closed else { return }
        guard let scancode = RDPKeymap.scancode(for: keyCode) else { return }
        debugScancodeKeyEvents += 1
        iron?.sendKey(down: down, scancode: scancode.code, extended: scancode.extended)
    }

    func sendKey(down: Bool, scancode: RDPKeymap.Scancode) {
        guard isInputEnabled, !closed else { return }
        debugScancodeKeyEvents += 1
        iron?.sendKey(down: down, scancode: scancode.code, extended: scancode.extended)
    }

    func sendUnicodeKey(down: Bool, codeUnit: UInt16) {
        guard isInputEnabled, !closed else { return }
        debugUnicodeKeyEvents += 1
        iron?.sendUnicodeKey(down: down, codeUnit: codeUnit)
    }

    func sendCtrlAltDelete() {
        sendShortcut(.ctrlAltDel)
    }

    func sendShortcut(_ shortcut: Shortcut) {
        guard isInputEnabled, !closed else { return }
        let keys = shortcut.scancodes
        for key in keys {
            iron?.sendKey(down: true, scancode: key.code, extended: key.extended)
        }
        for key in keys.reversed() {
            iron?.sendKey(down: false, scancode: key.code, extended: key.extended)
        }
        onShortcutSent?()
    }

    func releaseAllRemoteKeys() {
        guard !closed else { return }
        let modifiers = [
            RDPKeymap.Scancode(0x2A),                 // Shift
            RDPKeymap.Scancode(0x1D),                 // Ctrl
            RDPKeymap.Scancode(0x38),                 // Alt
            RDPKeymap.Scancode(0x5B, true),           // Win
        ]
        for key in modifiers {
            iron?.sendKey(down: false, scancode: key.code, extended: key.extended)
        }
    }

    func sendClipboardTextAsKeystrokes() -> Bool { false }

    func pushLocalClipboardNow() {
        lastClipboardChangeCount = -1
        pollClipboard()
    }

    func sendLocalFilesToRemote(_ urls: [URL]) -> Int {
        guard fileClipboardEnabled, !closed else { return 0 }
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty else { return 0 }
        recordLocalFileBatch(fileURLs)
        iron?.setClipboardFiles(fileURLs.map(\.path))
        onLocalFilesCopied?(fileURLs.count, localBatchTotal)
        return fileURLs.count
    }

    // MARK: - 显示 / 分辨率（DisplayControl）

    /// 最近的单屏目标（自动分辨率关闭时只记录，切回自适应时使用）。
    private var lastSingleResize: (size: CGSize, scale: Int)?

    /// 窗口/全屏/跨屏变化时由 RDPMetalView / RDPWorkspaceView 上报；
    /// 去抖与去重由 Rust 引擎（500ms 静默窗口 + 尺寸/缩放去重）完成。
    func requestResize(_ size: CGSize, uiScalePercent: Int, force: Bool = false) {
        guard !closed else { return }
        let scale = min(max(uiScalePercent, 100), 500)
        if !isAutoResolutionEnabled {
            lastSingleResize = (size, scale)
            return
        }
        sendSingleResize(size, uiScalePercent: scale, force: force)
    }

    func applyFixedRemoteResolution(_ size: CGSize, uiScalePercent: Int) {
        guard !closed, iron != nil else { return }
        isAutoResolutionEnabled = false
        let scale = min(max(uiScalePercent, 100), 500)
        appendLog(.info, "固定远程分辨率 \(Int(size.width))×\(Int(size.height))")
        sendSingleResize(size, uiScalePercent: scale, force: true)
    }

    private func sendSingleResize(_ size: CGSize, uiScalePercent: Int, force: Bool) {
        guard let iron else { return }
        let width = Int32(Self.evenDimension(size.width, minimum: 200, maximum: 8192))
        let height = Int32(Self.evenDimension(size.height, minimum: 200, maximum: 8192))
        lastSingleResize = (CGSize(width: Int(width), height: Int(height)), uiScalePercent)
        let accepted = iron.requestResize(width: width, height: height,
                                          desktopScalePercent: UInt32(uiScalePercent),
                                          force: force)
        if !accepted, !resizeRejectedLogged {
            resizeRejectedLogged = true
            appendLog(.info, "动态分辨率请求未被接受（会话未就绪）")
        }
        if accepted {
            uiScaleRequestPending = uiScalePercent
        }
        RDPIronTimeline.append("swift-resize",
                                "target=\(width)x\(height) scale=\(uiScalePercent)% force=\(force) accepted=\(accepted)")
    }

    func refreshDisplayCapabilities() {}

    func displayFailureText(_ reason: DisplayFailureReason) -> String { "" }

    @discardableResult
    func activateMultiMonitor(enabledIDs: Set<String>? = nil,
                              primaryID: String? = nil)
        -> Result<RDPMonitorLayout, RDPMonitorPlanError> {
        .failure(.notConnected)
    }

    @discardableResult
    func refreshMultiMonitorLayout(primaryID: String? = nil)
        -> Result<RDPMonitorLayout, RDPMonitorPlanError> {
        .failure(.notConnected)
    }

    func switchToSingleDisplay() {}

    @discardableResult
    func activateDualMonitor(primaryID: String? = nil)
        -> Result<RDPMonitorLayout, RDPMonitorPlanError> {
        .failure(.notConnected)
    }

    // MARK: - 遥测

    private func startTelemetrySampling() {
        telemetryTimer = Timer.publish(every: 1.0, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in self?.refreshTelemetry() }
    }

    private func stopTelemetrySampling(clearSnapshot: Bool) {
        telemetryTimer?.cancel()
        telemetryTimer = nil
        if clearSnapshot {
            telemetry = nil
            lastSampleDate = nil
            lastRx = nil
            lastTx = nil
        }
    }

    private func refreshTelemetry() {
        guard let iron, !closed else { return }
        iron.refreshTelemetry()
        guard let stats = iron.telemetry else { return }
        let now = Date()
        let previous = lastSampleDate ?? now
        let dt = max(0.001, now.timeIntervalSince(previous))
        let decodedDelta = Double(stats.framesDecoded >= lastDecoded ? stats.framesDecoded - lastDecoded : 0)
        let presentedDelta = Double(totalPresentedFrames >= lastPresented ? totalPresentedFrames - lastPresented : 0)

        let renderQueueMs = renderQueueSamples > 0 ? renderQueueSumMs / Double(renderQueueSamples) : nil
        let gpuMs = gpuSamples > 0 ? gpuSumMs / Double(gpuSamples) : nil
        let rxBps = lastRx.map { Double(stats.rxBytes >= $0 ? stats.rxBytes - $0 : 0) / dt }
        let txBps = lastTx.map { Double(stats.txBytes >= $0 ? stats.txBytes - $0 : 0) / dt }

        telemetry = Telemetry(
            rttMs: stats.rttMs.map { Int($0.rounded()) },
            rxBytes: stats.rxBytes,
            txBytes: stats.txBytes,
            rxBps: rxBps,
            txBps: txBps,
            encryption: iron.secureTransport,
            decodeFPS: decodedDelta / dt,
            presentFPS: presentedDelta / dt,
            receivedFrames: stats.framesDecoded,
            decodeTimeMs: nil,
            stagingMs: nil,
            renderQueueMs: renderQueueMs,
            gpuMs: gpuMs,
            decodedFrames: stats.framesDecoded,
            stagedFrames: stats.framesDecoded,
            notifications: stats.framesNotified,
            coalescedFrames: stats.framesCoalesced,
            takenFrames: totalTakenFrames,
            submittedFrames: totalSubmittedFrames,
            presentedFrames: totalPresentedFrames,
            droppedInFlight: totalDroppedInFlight,
            droppedHidden: totalDroppedHidden,
            coalescedDraws: totalCoalescedDraws,
            desktopWidth: Int(stats.desktopWidth),
            desktopHeight: Int(stats.desktopHeight),
            updatedAt: now
        )

        lastSampleDate = now
        lastDecoded = stats.framesDecoded
        lastPresented = totalPresentedFrames
        lastRx = stats.rxBytes
        lastTx = stats.txBytes
        logTimingSnapshot()
    }

    /// 每 5s 落一条耗时分布（p50/p90/p99/max），避免逐帧刷盘。
    private var lastTimingLogAt = Date.distantPast

    private func logTimingSnapshot() {
        guard RDPIronTimeline.isEnabled else { return }
        let now = Date()
        guard now.timeIntervalSince(lastTimingLogAt) >= 5 else { return }
        lastTimingLogAt = now
        guard let t = iron?.timingSnapshot() else { return }
        RDPIronTimeline.append(
            "timing",
            "channels_ready=\(t.channelsReadyMs)ms first_pdu=\(t.firstPDUMs)ms "
                + "first_graphics=\(t.firstGraphicsMs)ms first_notify=\(t.firstNotifyMs)ms "
                + "egfx_ready=\(t.graphicsReadyMs)ms first_decode=\(t.firstDecodeMs)ms "
                + "egfx_updates=\(t.egfxUpdates) "
                + "input[n=\(t.inputCount) p50=\(t.inputP50US)us p90=\(t.inputP90US)us "
                + "p99=\(t.inputP99US)us max=\(t.inputMaxUS)us] "
                + "copy[n=\(t.copyCount) p50=\(t.copyP50US)us p90=\(t.copyP90US)us "
                + "p99=\(t.copyP99US)us max=\(t.copyMaxUS)us bytes=\(t.copyBytes) rects=\(t.copyRects)] "
                + "process[n=\(t.processCount) p50=\(t.processP50US)us p90=\(t.processP90US)us "
                + "p99=\(t.processP99US)us max=\(t.processMaxUS)us] "
                + "notify_interval[n=\(t.notifyIntervalCount) p50=\(t.notifyIntervalP50Ms)ms "
                + "p90=\(t.notifyIntervalP90Ms)ms p99=\(t.notifyIntervalP99Ms)ms "
                + "max=\(t.notifyIntervalMaxMs)ms] "
                + "taken=\(totalTakenFrames) submitted=\(totalSubmittedFrames) "
                + "presented=\(totalPresentedFrames)"
        )
    }
}
