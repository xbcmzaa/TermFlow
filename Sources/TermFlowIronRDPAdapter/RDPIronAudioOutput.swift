import AVFoundation
import Foundation

/// RDPSND PCM 播放：16-bit 小端交错 → AVAudioEngine。
///
/// 会话线程直接调用 `enqueue`（内部串行队列），不阻塞 RDP 读循环。
/// 引擎创建/格式切换失败时只记录一次，之后丢弃音频，不影响图形链路。
public final class RDPIronAudioOutput {
    private let queue = DispatchQueue(label: "termflow.iron.audio")
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var format: AVAudioFormat?
    private var attached = false
    private var loggedFailure = false
    private var stopped = false
    private var firstPacketReported = false
    /// 本地播放音量（0...1）与静音：只影响本机输出，不改变远端音量。
    private var volume: Float = 1
    private var muted = false
    /// 第一次成功排入 PCM 时触发（音频串行队列；调用方自行切主线程）。
    public var onFirstPacket: (() -> Void)?

    public init() {}

    /// 设置本地播放音量与静音（可在任意线程调用，内部串行化）。
    public func setVolume(_ volume: Float, muted: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.volume = min(max(volume, 0), 1)
            self.muted = muted
            self.applyVolumeLocked()
        }
    }

    private func applyVolumeLocked() {
        engine.mainMixerNode.outputVolume = muted ? 0 : volume
    }

    /// 会话线程调用；data 必须是 16-bit 交错 PCM。
    public func enqueue(_ data: Data, sampleRate: Int, channels: Int) {
        guard sampleRate > 0, channels > 0, !data.isEmpty else { return }
        queue.async { [weak self] in
            self?.enqueueLocked(data, sampleRate: sampleRate, channels: channels)
        }
    }

    public func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stopped = true
            self.player.stop()
            self.engine.stop()
            self.format = nil
        }
    }

    private func enqueueLocked(_ data: Data, sampleRate: Int, channels: Int) {
        guard !stopped else { return }
        let bytesPerFrame = 2 * channels
        let frames = data.count / bytesPerFrame
        guard frames > 0 else { return }
        if format == nil
            || format?.sampleRate != Double(sampleRate)
            || format?.channelCount != AVAudioChannelCount(channels) {
            reconfigure(sampleRate: sampleRate, channels: channels)
        }
        guard let format,
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(frames)) else {
            return
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard let destination = buffer.int16ChannelData?[0] else { return }
        data.withUnsafeBytes { raw in
            guard let source = raw.bindMemory(to: Int16.self).baseAddress else { return }
            destination.update(from: source, count: frames * channels)
        }
        player.scheduleBuffer(buffer, completionHandler: nil)
        if !player.isPlaying {
            player.play()
        }
        if !firstPacketReported {
            firstPacketReported = true
            onFirstPacket?()
        }
    }

    private func reconfigure(sampleRate: Int, channels: Int) {
        player.stop()
        engine.stop()
        guard let newFormat = AVAudioFormat(commonFormat: .pcmFormatInt16,
                                            sampleRate: Double(sampleRate),
                                            channels: AVAudioChannelCount(channels),
                                            interleaved: true) else {
            logOnce("unsupported PCM format \(sampleRate)Hz/\(channels)ch")
            format = nil
            return
        }
        if !attached {
            engine.attach(player)
            attached = true
        }
        engine.disconnectNodeOutput(player)
        engine.connect(player, to: engine.mainMixerNode, format: newFormat)
        engine.prepare()
        do {
            try engine.start()
            format = newFormat
            applyVolumeLocked()
        } catch {
            logOnce("AVAudioEngine start failed: \(error.localizedDescription)")
            format = nil
        }
    }

    private func logOnce(_ message: String) {
        guard !loggedFailure else { return }
        loggedFailure = true
        NSLog("TermFlow RDP audio: %@", message)
    }
}
