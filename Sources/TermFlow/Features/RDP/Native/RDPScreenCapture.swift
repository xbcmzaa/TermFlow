import AppKit
import AVFoundation
import CoreVideo
import Foundation
import UniformTypeIdentifiers

/// 远程桌面帧 → CGImage / PNG（截图与录屏共用）。
enum RDPFrameImage {
    static func makeCGImage(data: Data, width: Int, height: Int, stride: Int) -> CGImage? {
        guard width > 0, height > 0, stride >= width * 4,
              data.count >= stride * height else { return nil }
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                                      | CGBitmapInfo.byteOrder32Little.rawValue)
        return CGImage(width: width, height: height,
                       bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: stride,
                       space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: bitmapInfo,
                       provider: provider, decode: nil,
                       shouldInterpolate: false, intent: .defaultIntent)
    }

    static func pngData(width: Int, height: Int, stride: Int, data: Data) -> Data? {
        guard let image = makeCGImage(data: data, width: width, height: height, stride: stride)
        else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    /// 按用户设置编码截图："jpeg" 走压缩质量（0.5...1.0），其余为 PNG。
    static func encodedData(width: Int, height: Int, stride: Int, data: Data,
                            format: String, quality: Double) -> Data? {
        guard let image = makeCGImage(data: data, width: width, height: height, stride: stride)
        else { return nil }
        let rep = NSBitmapImageRep(cgImage: image)
        if format == "jpeg" {
            return rep.representation(using: .jpeg,
                                      properties: [.compressionFactor: min(max(quality, 0.5), 1.0)])
        }
        return rep.representation(using: .png, properties: [:])
    }
}

struct RDPRecordingStats: Sendable {
    var frames: Int
    var width: Int
    var height: Int
    var durationSeconds: Double
    var averageCopyMs: Double
    var averageEncodeMs: Double
}

private struct RDPPendingFrame {
    let data: Data
    let width: Int
    let height: Int
    let stride: Int
    let hostTime: TimeInterval
}

/// H.264 录像写入器（AVAssetWriter 硬件编码）。
///
/// 采集在 Metal 上传完成后的同一帧锁内完成（调用方 memcpy），编码在独立串行队列；
/// 不通过外部抓屏，也不按固定 FPS 采样——每帧都进入队列。编码器跟不上时保留有限
/// 队列并显式报错停止，绝不静默丢弃帧或降帧。
final class RDPVideoRecorder: @unchecked Sendable {
    let partURL: URL
    let finalURL: URL

    private let workQueue = DispatchQueue(label: "termflow.rdp-recorder", qos: .userInitiated)
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var pending: [RDPPendingFrame] = []
    /// 待编码帧总字节数（与帧数上限共同约束峰值内存）。
    private var pendingBytes = 0
    private var targetWidth = 0
    private var targetHeight = 0
    private var firstHostTime: TimeInterval?
    private var lastPTS = CMTime.zero
    private var encodedFrames = 0
    private var encodeMsTotal = 0.0
    private var finishing = false
    private var finished = false
    private var failed = false
    private var retryScheduled = false
    private var finishCompletion: (@Sendable (Result<(URL, RDPRecordingStats), Error>) -> Void)?
    private var didReportFailure = false
    private let maximumPendingFrames = 24
    /// 待编码队列字节上限：4K 分辨率下单帧约 33MB，仅按帧数限制会让峰值内存失控。
    private let maximumPendingBytes = 128 * 1024 * 1024
    /// 画质档位：只影响 H.264 目标码率，不改变帧率与分辨率。
    private let quality: String

    /// 编码/写入失败（主线程），由 CaptureService 收尾。
    var onFailure: ((Error) -> Void)?

    init(partURL: URL, finalURL: URL, quality: String = "balanced") {
        self.partURL = partURL
        self.finalURL = finalURL
        self.quality = quality
    }

    var isActive: Bool {
        workQueue.sync { writer != nil && !finished && !failed }
    }

    /// 每帧调用：只有内存拷贝，不做转码。
    func append(data: Data, width: Int, height: Int, stride: Int, hostTime: TimeInterval) {
        workQueue.async { [weak self] in
            guard let self, !self.finishing, !self.failed, !self.finished else { return }
            if self.writer == nil {
                do {
                    try self.setupWriter(width: width, height: height)
                } catch {
                    self.fail(error)
                    return
                }
            }
            let frameBytes = stride * height
            if self.pending.count >= self.maximumPendingFrames
                || self.pendingBytes + frameBytes > self.maximumPendingBytes {
                self.fail(NSError(
                    domain: "TermFlow.RDPRecording", code: 2,
                    userInfo: [NSLocalizedDescriptionKey:
                                "录制编码队列积压超过上限（\(self.maximumPendingFrames) 帧 / "
                                + "\(self.maximumPendingBytes / (1024 * 1024))MB），已停止录制以避免静默降帧。"]))
                return
            }
            self.pending.append(RDPPendingFrame(data: data, width: width, height: height,
                                                stride: stride, hostTime: hostTime))
            self.pendingBytes += frameBytes
            self.drain()
        }
    }

    func finish(completion: @escaping @Sendable (Result<(URL, RDPRecordingStats), Error>) -> Void) {
        workQueue.async { [weak self] in
            guard let self else {
                completion(.failure(NSError(domain: "TermFlow.RDPRecording", code: 1)))
                return
            }
            guard !self.finished, !self.failed else {
                if self.finishCompletion == nil {
                    completion(.failure(self.failureError))
                }
                return
            }
            self.finishing = true
            self.finishCompletion = completion
            if self.writer == nil {
                self.completeFailure(NSError(
                    domain: "TermFlow.RDPRecording", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "没有捕获到可录制的画面"]))
                return
            }
            self.drain()
        }
    }

    /// 放弃录制并删除未完成文件。
    func cancel() {
        workQueue.async { [weak self] in
            guard let self, !self.finished else { return }
            self.failed = true
            self.pending.removeAll()
            self.pendingBytes = 0
            self.writer?.cancelWriting()
            try? FileManager.default.removeItem(at: self.partURL)
            self.finished = true
            self.finishCompletion = nil
        }
    }

    // MARK: - Writer

    private func setupWriter(width: Int, height: Int) throws {
        // H.264 要求偶数宽高；远端奇数尺寸时按 1px 内缩并以缩放路径补齐。
        targetWidth = max(2, width & ~1)
        targetHeight = max(2, height & ~1)
        let width = targetWidth
        let height = targetHeight
        try? FileManager.default.removeItem(at: partURL)
        let writer = try AVAssetWriter(outputURL: partURL, fileType: .mp4)
        let pixels = Double(width * height)
        let factor: Double
        switch quality {
        case "high": factor = 1.6
        case "small": factor = 0.6
        default: factor = 1.0
        }
        let bitrate = Int(max(4_000_000, min(40_000_000, pixels * 6 * factor)))
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: bitrate,
            AVVideoMaxKeyFrameIntervalKey: 60,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ])
        guard writer.canAdd(input) else {
            throw NSError(domain: "TermFlow.RDPRecording", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "当前尺寸无法创建 H.264 视频轨道"])
        }
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "TermFlow.RDPRecording", code: 5,
                                          userInfo: [NSLocalizedDescriptionKey: "无法开始写入录像"])
        }
        writer.startSession(atSourceTime: .zero)
        self.writer = writer
        self.input = input
        self.adaptor = adaptor
    }

    private var failureError: Error {
        NSError(domain: "TermFlow.RDPRecording", code: 9,
                userInfo: [NSLocalizedDescriptionKey: "录像写入已失败"])
    }

    // MARK: - Encode

    private func drain() {
        guard !failed, let input, let writer, writer.status == .writing else { return }
        while input.isReadyForMoreMediaData, !pending.isEmpty {
            let frame = pending.removeFirst()
            pendingBytes = max(0, pendingBytes - frame.stride * frame.height)
            let started = CACurrentMediaTime()
            do {
                let buffer = try makePixelBuffer(frame)
                let elapsed = max(0, frame.hostTime - (firstHostTime ?? frame.hostTime))
                var pts = CMTime(seconds: elapsed, preferredTimescale: 600)
                if pts <= lastPTS {
                    pts = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 600))
                }
                guard adaptor?.append(buffer, withPresentationTime: pts) == true else {
                    throw writer.error ?? NSError(
                        domain: "TermFlow.RDPRecording", code: 6,
                        userInfo: [NSLocalizedDescriptionKey: "视频帧写入失败"])
                }
                lastPTS = pts
                encodedFrames += 1
                encodeMsTotal += (CACurrentMediaTime() - started) * 1000
                if firstHostTime == nil { firstHostTime = frame.hostTime }
            } catch {
                fail(error)
                return
            }
        }
        if finishing, pending.isEmpty {
            finalizeWriter()
        } else if !pending.isEmpty, !retryScheduled {
            // 编码器暂未就绪：短延时重试，不阻塞主线程、不丢帧。
            retryScheduled = true
            workQueue.asyncAfter(deadline: .now() + 0.005) { [weak self] in
                guard let self else { return }
                self.retryScheduled = false
                self.drain()
            }
        }
    }

    private func makePixelBuffer(_ frame: RDPPendingFrame) throws -> CVPixelBuffer {
        guard let pool = adaptor?.pixelBufferPool else {
            throw NSError(domain: "TermFlow.RDPRecording", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "录像像素缓冲池不可用"])
        }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let buffer else {
            throw NSError(domain: "TermFlow.RDPRecording", code: 8,
                          userInfo: [NSLocalizedDescriptionKey: "无法分配录像像素缓冲"])
        }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw NSError(domain: "TermFlow.RDPRecording", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "录像像素缓冲不可写"])
        }
        let destinationStride = CVPixelBufferGetBytesPerRow(buffer)
        let sourceWidth = frame.width
        let sourceHeight = frame.height
        if sourceWidth == targetWidth, sourceHeight == targetHeight {
            frame.data.withUnsafeBytes { raw in
                guard let source = raw.baseAddress else { return }
                for row in 0..<targetHeight {
                    memcpy(base.advanced(by: row * destinationStride),
                           source.advanced(by: row * frame.stride),
                           targetWidth * 4)
                }
            }
            return buffer
        }

        // 远端动态分辨率变化：等比缩放进固定画布，黑边填充（不改变录制帧率）。
        memset(base, 0, destinationStride * targetHeight)
        guard let image = RDPFrameImage.makeCGImage(
            data: frame.data, width: sourceWidth, height: sourceHeight, stride: frame.stride),
              let context = CGContext(
                data: base, width: targetWidth, height: targetHeight,
                bitsPerComponent: 8, bytesPerRow: destinationStride,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue
                    | CGImageAlphaInfo.premultipliedFirst.rawValue) else {
            throw NSError(domain: "TermFlow.RDPRecording", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: "无法缩放录制帧"])
        }
        let scale = min(CGFloat(targetWidth) / CGFloat(sourceWidth),
                        CGFloat(targetHeight) / CGFloat(sourceHeight))
        let drawWidth = CGFloat(sourceWidth) * scale
        let drawHeight = CGFloat(sourceHeight) * scale
        context.interpolationQuality = .medium
        context.draw(image, in: CGRect(x: (CGFloat(targetWidth) - drawWidth) / 2,
                                       y: (CGFloat(targetHeight) - drawHeight) / 2,
                                       width: drawWidth, height: drawHeight))
        return buffer
    }

    // MARK: - Finish

    private func finalizeWriter() {
        guard let writer, let input, !finished else { return }
        finished = true
        input.markAsFinished()
        let partURL = self.partURL
        let finalURL = self.finalURL
        let frames = encodedFrames
        let width = targetWidth
        let height = targetHeight
        let duration = lastPTS.seconds
        let averageEncode = frames > 0 ? encodeMsTotal / Double(frames) : 0
        let completion = finishCompletion
        finishCompletion = nil
        writer.finishWriting {
            let result: Result<(URL, RDPRecordingStats), Error>
            if writer.status == .completed {
                do {
                    try? FileManager.default.removeItem(at: finalURL)
                    try FileManager.default.moveItem(at: partURL, to: finalURL)
                    try? FileManager.default.setAttributes(
                        [.posixPermissions: 0o600], ofItemAtPath: finalURL.path)
                    result = .success((finalURL, RDPRecordingStats(
                        frames: frames, width: width, height: height,
                        durationSeconds: duration, averageCopyMs: 0,
                        averageEncodeMs: averageEncode)))
                } catch {
                    result = .failure(error)
                }
            } else {
                try? FileManager.default.removeItem(at: partURL)
                result = .failure(writer.error ?? NSError(
                    domain: "TermFlow.RDPRecording", code: 12,
                    userInfo: [NSLocalizedDescriptionKey: "录像完成写入失败"]))
            }
            if let completion {
                DispatchQueue.main.async { completion(result) }
            }
        }
    }

    private func completeFailure(_ error: Error) {
        guard !finished else { return }
        finished = true
        failed = true
        pending.removeAll()
        pendingBytes = 0
        try? FileManager.default.removeItem(at: partURL)
        if let completion = finishCompletion {
            finishCompletion = nil
            DispatchQueue.main.async { completion(.failure(error)) }
        } else if !didReportFailure {
            didReportFailure = true
            DispatchQueue.main.async { [weak self] in self?.onFailure?(error) }
        }
    }

    private func fail(_ error: Error) {
        guard !failed, !finished else { return }
        failed = true
        pending.removeAll()
        pendingBytes = 0
        writer?.cancelWriting()
        try? FileManager.default.removeItem(at: partURL)
        finished = true
        if let completion = finishCompletion {
            finishCompletion = nil
            DispatchQueue.main.async { completion(.failure(error)) }
        } else if !didReportFailure {
            didReportFailure = true
            DispatchQueue.main.async { [weak self] in self?.onFailure?(error) }
        }
    }
}

/// RDP 截图 / 录屏服务（每会话一个）。
@MainActor
final class RDPCaptureService {
    let config: SessionConfig
    private let engine: RDPEngine

    private(set) var isRecording = false
    private(set) var isFinalizing = false
    private(set) var recordingStartedAt: Date?
    private(set) var lastRecordingURL: URL?
    private(set) var lastScreenshotURL: URL?
    private var recorder: RDPVideoRecorder?
    private var activeRecordingURLs: [URL] = []
    private var capturedFrames = 0
    private var copyMsTotal = 0.0
    private var recordingStartedHostTime: TimeInterval?

    /// 录制状态变化（主线程）。
    var onRecordingStateChanged: ((Bool, Date?, URL?) -> Void)?
    /// 进度（采集帧数、时长）。
    var onRecordingProgress: ((Int, TimeInterval) -> Void)?
    /// 用户可见的反馈/错误。
    var onNotice: ((String) -> Void)?
    /// 保存截图后的状态。
    var onScreenshotSaved: ((URL) -> Void)?

    init(engine: RDPEngine, config: SessionConfig) {
        self.engine = engine
        self.config = config
    }

    // MARK: - 截图

    func currentFrameData() -> (data: Data, width: Int, height: Int, stride: Int)? {
        var result: (Data, Int, Int, Int)?
        engine.lockFrame { base, w, h, stride, _ in
            guard w > 0, h > 0, stride >= w * 4 else { return }
            let byteCount = Int(stride) * Int(h)
            result = (Data(bytes: base, count: byteCount), Int(w), Int(h), Int(stride))
        }
        guard let result else { return nil }
        return (result.0, result.1, result.2, result.3)
    }

    func snapshotPNG() -> Data? {
        guard let frame = currentFrameData() else { return nil }
        return RDPFrameImage.pngData(width: frame.width, height: frame.height,
                                     stride: frame.stride, data: frame.data)
    }

    func copyScreenshotToPasteboard() {
        guard let png = snapshotPNG() else {
            onNotice?("截图失败：当前没有可捕获的远程画面")
            return
        }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setData(png, forType: .png) else {
            onNotice?("截图失败：无法写入剪贴板")
            return
        }
        onNotice?("截图已复制到剪贴板（\(png.count / 1024) KB）")
    }

    func saveScreenshotWithPanel() {
        guard let frame = currentFrameData() else {
            onNotice?("截图失败：当前没有可捕获的远程画面")
            return
        }
        let settings = TerminalSettings.shared
        let isJPEG = settings.screenshotFormat == "jpeg"
        guard let data = RDPFrameImage.encodedData(
            width: frame.width, height: frame.height, stride: frame.stride, data: frame.data,
            format: settings.screenshotFormat, quality: settings.screenshotQuality) else {
            onNotice?("截图编码失败")
            return
        }
        let url = ConnectionLogStore.shared.screenshotURL(config: config)
        try? ConnectionLogStore.shared.ensureDirectory(url.deletingLastPathComponent())
        let panel = NSSavePanel()
        panel.allowedContentTypes = [isJPEG ? .jpeg : .png]
        panel.canCreateDirectories = true
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = url.lastPathComponent
        panel.prompt = "保存"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try data.write(to: destination, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                   ofItemAtPath: destination.path)
            lastScreenshotURL = destination
            onScreenshotSaved?(destination)
            onNotice?("截图已保存：\(destination.lastPathComponent)")
        } catch {
            onNotice?("截图保存失败：\(error.localizedDescription)")
        }
    }

    func revealLastScreenshot() {
        if let lastScreenshotURL {
            ConnectionLogStore.shared.reveal(lastScreenshotURL)
        } else {
            ConnectionLogStore.shared.openSessionDirectory(kind: .rdp, config: config)
        }
    }

    // MARK: - 录屏

    @discardableResult
    func startRecording() -> Bool {
        guard !isRecording, !isFinalizing else { return false }
        guard !engine.isClosed else {
            onNotice?("连接未建立，无法开始录制")
            return false
        }
        let store = ConnectionLogStore.shared
        let finalURL = store.newLogURL(kind: .rdp, config: config, ext: "mp4")
        do {
            try store.ensureDirectory(finalURL.deletingLastPathComponent())
        } catch {
            onNotice?("无法创建录像目录：\(error.localizedDescription)")
            return false
        }
        let partURL = URL(fileURLWithPath: finalURL.path + ".part")
        let recorder = RDPVideoRecorder(partURL: partURL, finalURL: finalURL,
                                        quality: TerminalSettings.shared.rdpRecordingQuality)
        recorder.onFailure = { [weak self] error in
            self?.handleRecorderFailure(error)
        }
        self.recorder = recorder
        capturedFrames = 0
        copyMsTotal = 0
        recordingStartedHostTime = CACurrentMediaTime()
        recordingStartedAt = Date()
        isRecording = true
        activeRecordingURLs = [partURL, finalURL]
        store.registerActive(partURL)
        store.registerActive(finalURL)
        onRecordingStateChanged?(true, recordingStartedAt, nil)
        onNotice?("开始录制 \(Int(engine.desktopSize.width))×\(Int(engine.desktopSize.height)) H.264 画面")

        // 首帧立即入队，保证即使画面静止也有可播放的视频。
        if let frame = currentFrameData() {
            let copied = CACurrentMediaTime()
            recorder.append(data: frame.data, width: frame.width, height: frame.height,
                            stride: frame.stride, hostTime: CACurrentMediaTime())
            copyMsTotal += (CACurrentMediaTime() - copied) * 1000
            capturedFrames = 1
            onRecordingProgress?(capturedFrames, 0)
        }
        return true
    }

    func stopRecording(reason: String = "已停止录制") {
        guard let recorder, isRecording, !isFinalizing else { return }
        isRecording = false
        isFinalizing = true
        let startedAt = recordingStartedAt
        recorder.finish { [weak self] result in
            // Recorder 保证在主线程回调；用 assumeIsolated 显式声明隔离。
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isFinalizing = false
                self.recorder = nil
                let store = ConnectionLogStore.shared
                for url in self.activeRecordingURLs {
                    store.unregisterActive(url)
                }
                self.activeRecordingURLs = []
                switch result {
                case .success(let (url, recorderStats)):
                    self.lastRecordingURL = url
                    let averageCopy = recorderStats.frames > 0
                        ? self.copyMsTotal / Double(recorderStats.frames) : 0
                    self.writeRecordingSidecar(url: url, stats: recorderStats,
                                               averageCopyMs: averageCopy,
                                               startedAt: startedAt)
                    self.onRecordingStateChanged?(false, nil, url)
                    self.onNotice?(reason + "，已保存：\(url.lastPathComponent)")
                    store.pruneInBackground()
                case .failure(let error):
                    self.recordingStartedAt = nil
                    self.onRecordingStateChanged?(false, nil, nil)
                    self.onNotice?("录制失败：\(error.localizedDescription)")
                    store.pruneInBackground()
                }
                self.capturedFrames = 0
                self.copyMsTotal = 0
                self.recordingStartedHostTime = nil
            }
        }
    }

    func toggleRecording() {
        if isRecording {
            stopRecording()
        } else {
            startRecording()
        }
    }

    /// Metal 上传完成后调用（主线程，帧锁内）：仅做内存拷贝。
    func captureFrame(base: UnsafePointer<UInt8>, width: Int, height: Int, stride: Int) {
        guard isRecording, let recorder else { return }
        let copyStart = CACurrentMediaTime()
        let byteCount = stride * height
        let data = Data(bytes: base, count: byteCount)
        let now = CACurrentMediaTime()
        recorder.append(data: data, width: width, height: height, stride: stride, hostTime: now)
        copyMsTotal += (CACurrentMediaTime() - copyStart) * 1000
        capturedFrames += 1
        if capturedFrames % 30 == 0 {
            let elapsed = recordingStartedHostTime.map { now - $0 } ?? 0
            onRecordingProgress?(capturedFrames, elapsed)
        }
    }

    func revealLastRecording() {
        if let lastRecordingURL {
            ConnectionLogStore.shared.reveal(lastRecordingURL)
        } else {
            ConnectionLogStore.shared.openSessionDirectory(kind: .rdp, config: config)
        }
    }

    /// 异步收尾（会话关闭/断开时调用），不阻塞 UI。
    func stopForSessionEnd() {
        stopRecording(reason: "会话结束，录像已保存")
    }

    private func handleRecorderFailure(_ error: Error) {
        guard isRecording else { return }
        isRecording = false
        isFinalizing = false
        recorder = nil
        capturedFrames = 0
        copyMsTotal = 0
        recordingStartedHostTime = nil
        recordingStartedAt = nil
        for url in activeRecordingURLs {
            ConnectionLogStore.shared.unregisterActive(url)
        }
        activeRecordingURLs = []
        onRecordingStateChanged?(false, nil, nil)
        onNotice?("录制失败：\(error.localizedDescription)")
    }

    private func writeRecordingSidecar(url: URL, stats: RDPRecordingStats,
                                       averageCopyMs: Double, startedAt: Date?) {
        let payload: [String: Any] = [
            "session": config.displayName,
            "host": "\(config.host):\(config.port)",
            "username": config.username,
            "protocol": "rdp",
            "startedAt": ISO8601DateFormatter().string(from: startedAt ?? Date()),
            "endedAt": ISO8601DateFormatter().string(
                from: (startedAt ?? Date()).addingTimeInterval(stats.durationSeconds)),
            "durationSeconds": stats.durationSeconds,
            "width": stats.width,
            "height": stats.height,
            "frames": stats.frames,
            "videoCodec": "H.264 / AVAssetWriter (hardware)",
            "audio": "none",
            "averageFrameCopyMs": averageCopyMs,
            "averageEncodeMs": stats.averageEncodeMs,
            "localUsername": NSUserName(),
            "localHostname": ProcessInfo.processInfo.hostName,
            "saved": false,
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) else { return }
        let sidecar = url.deletingPathExtension().appendingPathExtension("json")
        try? data.write(to: sidecar, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: sidecar.path)
    }
}
