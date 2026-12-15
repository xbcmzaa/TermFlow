#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import Dispatch

#if canImport(os)
import os
#endif

// MARK: - 基础原语（TF-VNC-PERF-13 · Phase 1）

/// 单调时钟封装。
///
/// 关键路径只调用 `DispatchTime.now().uptimeNanoseconds`（一次 mach_absolute_time，
/// 无分配、无锁），不受系统时间调整影响，可与 GPU 的 `gpuStartTime`/`presentedTime`
/// 之前换算出的相对差值配合使用。
enum VNCClock {
	@inline(__always)
	static func nowNanos() -> UInt64 {
		DispatchTime.now().uptimeNanoseconds
	}

	@inline(__always)
	static func nowSeconds() -> Double {
		Double(nowNanos()) / 1_000_000_000
	}

	/// `start` 到现在的毫秒数。
	@inline(__always)
	static func millis(since start: UInt64) -> Double {
		Double(nowNanos() &- start) / 1_000_000
	}
}

/// 极轻量互斥（`os_unfair_lock`）；不支持的平台退回 `NSLock`。
///
/// 只用于遥测聚合：临界区是一次数组下标写入或一次拷贝，几十纳秒级。
/// 之所以不用 `OSAllocatedUnfairLock`，是因为该类型要求 macOS 13，
/// 而本包最低支持 macOS 11。
final class VNCUnfairLock {
#if canImport(os)
	private let storage: UnsafeMutablePointer<os_unfair_lock_s>

	init() {
		storage = UnsafeMutablePointer<os_unfair_lock_s>.allocate(capacity: 1)
		storage.initialize(to: os_unfair_lock_s())
	}

	deinit {
		storage.deinitialize(count: 1)
		storage.deallocate()
	}

	@inline(__always)
	func lock() {
		os_unfair_lock_lock(storage)
	}

	@inline(__always)
	func unlock() {
		os_unfair_lock_unlock(storage)
	}
#else
	private let storage = NSLock()

	@inline(__always)
	func lock() {
		storage.lock()
	}

	@inline(__always)
	func unlock() {
		storage.unlock()
	}
#endif
}

/// 定长环形直方图。
///
/// 采样点只做「写入一个槽位 + 累加」，排序与分位计算只在面板/日志读取时进行，
/// 因此不会在解码或渲染关键路径上产生排序开销，也不会按帧分配对象。
final class VNCHistogram {
	private var values: [Double]
	private var writeIndex = 0
	private var sampleCount = 0
	private var sum: Double = 0
	private var maximum: Double = 0

	init(capacity: Int = 256) {
		precondition(capacity > 0)
		values = Array(repeating: 0, count: capacity)
	}

	@inline(__always)
	func record(_ value: Double) {
		values[writeIndex] = value
		writeIndex += 1
		if writeIndex == values.count {
			writeIndex = 0
		}
		if sampleCount < values.count {
			sampleCount += 1
		}
		sum += value
		if value > maximum {
			maximum = value
		}
	}

	/// 调用方必须持锁。
	func samples() -> [Double] {
		Array(values[0..<sampleCount])
	}

	func reset() {
		writeIndex = 0
		sampleCount = 0
		sum = 0
		maximum = 0
	}

	var count: Int { sampleCount }
	var average: Double { sampleCount > 0 ? sum / Double(sampleCount) : 0 }
	var maxValue: Double { maximum }
}

/// 一个窗口内的分位统计结果（毫秒）。
public struct VNCDurationStats: Sendable {
	public var p50Ms: Double
	public var p95Ms: Double
	public var p99Ms: Double
	public var maxMs: Double
	public var averageMs: Double
	public var sampleCount: Int

	static let empty = VNCDurationStats(p50Ms: 0, p95Ms: 0, p99Ms: 0, maxMs: 0, averageMs: 0, sampleCount: 0)
}

extension VNCHistogram {
	/// 在锁外对样本副本排序并计算分位。
	func durationStats(lock: VNCUnfairLock) -> VNCDurationStats {
		lock.lock()
		var copy = samples()
		let count = sampleCount
		let average = self.average
		let maximum = maxValue
		lock.unlock()

		guard count > 0, !copy.isEmpty else {
			return .empty
		}

		copy.sort()

		func percentile(_ p: Double) -> Double {
			let clamped = min(max(p, 0), 1)
			let index = Int((Double(copy.count - 1) * clamped).rounded())
			return copy[min(max(index, 0), copy.count - 1)]
		}

		return VNCDurationStats(p50Ms: percentile(0.50),
								p95Ms: percentile(0.95),
								p99Ms: percentile(0.99),
								maxMs: maximum,
								averageMs: average,
								sampleCount: count)
	}
}

/// 事件速率统计：保存最近若干事件时间戳，读取时按 1 秒窗口计算速率。
///
/// 相比「计数 + 定时清零」，这种方式不会因为面板与日志使用不同采样周期而互相偷走计数。
final class VNCRateMeter {
	private var timestamps: [UInt64]
	private var writeIndex = 0
	private var filled = 0

	init(capacity: Int = 512) {
		precondition(capacity > 0)
		timestamps = Array(repeating: 0, count: capacity)
	}

	@inline(__always)
	func record(_ now: UInt64) {
		timestamps[writeIndex] = now
		writeIndex += 1
		if writeIndex == timestamps.count {
			writeIndex = 0
		}
		if filled < timestamps.count {
			filled += 1
		}
	}

	/// 最近 `windowSeconds` 内的平均每秒事件数。调用方必须持锁。
	func rate(now: UInt64, windowSeconds: Double = 1.0) -> Double {
		guard filled > 0, windowSeconds > 0 else { return 0 }

		let windowNanos = UInt64(windowSeconds * 1_000_000_000)
		let lowerBound = now > windowNanos ? now - windowNanos : 0

		var count = 0
		for index in 0..<filled where timestamps[index] >= lowerBound {
			count += 1
		}

		return Double(count) / windowSeconds
	}

	func reset() {
		writeIndex = 0
		filled = 0
	}
}

// MARK: - 接收/解码链路遥测

/// 「收到报文 → 解析 → 解码 → 写入 Framebuffer」链路的遥测聚合（TF-VNC-PERF-13）。
///
/// 所有数值来自真实时间戳；服务端捕获/编码耗时在客户端不可测，不在此对象内伪造。
public final class VNCPipelineDiagnostics: @unchecked Sendable {
	private let lock = VNCUnfairLock()

	private var updateMeter = VNCRateMeter()
	private var decodeMeter = VNCRateMeter()
	private var rectangleMeter = VNCRateMeter()

	private var parseHistogram = VNCHistogram()
	private var rectangleHeaderHistogram = VNCHistogram()
	private var rectangleDecodeHistogram = VNCHistogram()
	private var frameDecodeHistogram = VNCHistogram()
	private var surfaceWriteHistogram = VNCHistogram()
	private var surfaceLockWaitHistogram = VNCHistogram()

	private var updateCounter: UInt64 = 0
	private var rectangleCounter: UInt64 = 0
	private var bufferedReadCounter: UInt64 = 0
	private var socketReadCounter: UInt64 = 0
	private var socketWaitTotalMs: Double = 0
	private var socketWaitMaxMs: Double = 0
	private var bufferDepthMax: Int = 0
	private var updateIDCounter: UInt64 = 0

	public init() { }

	// MARK: 写入

	func makeUpdateID() -> UInt64 {
		lock.lock()
		updateIDCounter += 1
		let value = updateIDCounter
		lock.unlock()
		return value
	}

	@inline(__always)
	func noteParse(millis: Double) {
		lock.lock()
		parseHistogram.record(millis)
		lock.unlock()
	}

	@inline(__always)
	func noteRectangleHeader(millis: Double) {
		lock.lock()
		rectangleHeaderHistogram.record(millis)
		lock.unlock()
	}

	@inline(__always)
	func noteRectangleDecoded(millis: Double) {
		let now = VNCClock.nowNanos()
		lock.lock()
		rectangleDecodeHistogram.record(millis)
		rectangleMeter.record(now)
		rectangleCounter += 1
		lock.unlock()
	}

	/// 一次 `FramebufferUpdate` 结束（成功解码完成）。
	@inline(__always)
	func noteFrameDecoded(millis: Double, rectangleCount: Int) {
		let now = VNCClock.nowNanos()
		lock.lock()
		frameDecodeHistogram.record(millis)
		updateMeter.record(now)
		updateCounter += 1
		if rectangleCount > 0 {
			decodeMeter.record(now)
		}
		lock.unlock()
	}

	@inline(__always)
	func noteSurfaceWrite(millis: Double) {
		lock.lock()
		surfaceWriteHistogram.record(millis)
		lock.unlock()
	}

	@inline(__always)
	func noteSurfaceLockWait(millis: Double) {
		lock.lock()
		surfaceLockWaitHistogram.record(millis)
		lock.unlock()
	}

	/// 读请求直接由内存缓冲满足（未等待 socket）。
	@inline(__always)
	func noteBufferedRead() {
		lock.lock()
		bufferedReadCounter += 1
		lock.unlock()
	}

	/// 读请求需要等待底层 socket 数据；`waitMillis` 为真实等待时长。
	@inline(__always)
	func noteSocketRead(waitMillis: Double) {
		lock.lock()
		socketReadCounter += 1
		socketWaitTotalMs += waitMillis
		if waitMillis > socketWaitMaxMs {
			socketWaitMaxMs = waitMillis
		}
		lock.unlock()
	}

	/// 读缓冲内剩余可读字节数（用于观察是否长期积压）。
	@inline(__always)
	func noteBufferDepth(_ depth: Int) {
		lock.lock()
		if depth > bufferDepthMax {
			bufferDepthMax = depth
		}
		lock.unlock()
	}

	// MARK: 读取

	public func snapshot() -> VNCPipelineDiagnosticsSnapshot {
		let now = VNCClock.nowNanos()

		let parse = parseHistogram.durationStats(lock: lock)
		let rectangleHeader = rectangleHeaderHistogram.durationStats(lock: lock)
		let rectangleDecode = rectangleDecodeHistogram.durationStats(lock: lock)
		let frameDecode = frameDecodeHistogram.durationStats(lock: lock)
		let surfaceWrite = surfaceWriteHistogram.durationStats(lock: lock)
		let surfaceLockWait = surfaceLockWaitHistogram.durationStats(lock: lock)

		lock.lock()
		let snapshot = VNCPipelineDiagnosticsSnapshot(
			updateFPS: updateMeter.rate(now: now),
			decodeFPS: decodeMeter.rate(now: now),
			rectanglePerSecond: rectangleMeter.rate(now: now),
			updatesTotal: updateCounter,
			rectanglesTotal: rectangleCounter,
			bufferedReads: bufferedReadCounter,
			socketReads: socketReadCounter,
			socketWaitAverageMs: socketReadCounter > 0 ? socketWaitTotalMs / Double(socketReadCounter) : 0,
			socketWaitMaxMs: socketWaitMaxMs,
			bufferDepthMax: bufferDepthMax,
			parse: parse,
			rectangleHeader: rectangleHeader,
			rectangleDecode: rectangleDecode,
			frameDecode: frameDecode,
			surfaceWrite: surfaceWrite,
			surfaceLockWait: surfaceLockWait
		)
		lock.unlock()

		return snapshot
	}

	/// 每 5 秒滚动一次：峰值只代表最近窗口。
	public func resetPeaks() {
		lock.lock()
		socketWaitMaxMs = 0
		bufferDepthMax = 0
		lock.unlock()
	}
}

/// 接收/解码链路的只读快照。
public struct VNCPipelineDiagnosticsSnapshot: Sendable {
	/// 每秒完成的 FramebufferUpdate 数（Update FPS）
	public var updateFPS: Double
	/// 每秒完成解码的更新数（Decode FPS）
	public var decodeFPS: Double
	/// 每秒解码完成的 Rectangle 数
	public var rectanglePerSecond: Double
	public var updatesTotal: UInt64
	public var rectanglesTotal: UInt64
	public var bufferedReads: UInt64
	public var socketReads: UInt64
	public var socketWaitAverageMs: Double
	public var socketWaitMaxMs: Double
	public var bufferDepthMax: Int
	/// 帧头（padding + 矩形数）解析耗时
	public var parse: VNCDurationStats
	/// 单个矩形头解析耗时
	public var rectangleHeader: VNCDurationStats
	/// 单个矩形解码耗时
	public var rectangleDecode: VNCDurationStats
	/// 整帧解码耗时
	public var frameDecode: VNCDurationStats
	/// 写 Framebuffer 耗时（含 IOSurface 写锁）
	public var surfaceWrite: VNCDurationStats
	/// 等待 IOSurface 写锁的耗时
	public var surfaceLockWait: VNCDurationStats

	public static let empty = VNCPipelineDiagnosticsSnapshot(
		updateFPS: 0, decodeFPS: 0, rectanglePerSecond: 0,
		updatesTotal: 0, rectanglesTotal: 0,
		bufferedReads: 0, socketReads: 0,
		socketWaitAverageMs: 0, socketWaitMaxMs: 0, bufferDepthMax: 0,
		parse: .empty, rectangleHeader: .empty, rectangleDecode: .empty,
		frameDecode: .empty, surfaceWrite: .empty, surfaceLockWait: .empty)
}

// MARK: - 渲染/呈现链路遥测

/// 「入队 → 取 Drawable → 提交 → GPU 完成 → 上屏」链路的遥测聚合（TF-VNC-PERF-13）。
///
/// GPU 时间来自 `MTLCommandBuffer.gpuStartTime/gpuEndTime`，呈现时间来自
/// `MTLDrawable.presentedTime`；两者都是非阻塞回调，不使用 `waitUntilCompleted`。
public final class VNCRenderDiagnostics: @unchecked Sendable {
	private let lock = VNCUnfairLock()

	private var submitMeter = VNCRateMeter()
	private var gpuCompleteMeter = VNCRateMeter()
	private var presentedMeter = VNCRateMeter()

	private var drawableWaitHistogram = VNCHistogram()
	private var renderCPUHistogram = VNCHistogram()
	private var gpuHistogram = VNCHistogram()
	private var presentLatencyHistogram = VNCHistogram()

	private var queueDepth = 0
	private var inFlightDrawables = 0
	private var submittedTotal: UInt64 = 0
	private var gpuCompletedTotal: UInt64 = 0
	private var presentedTotal: UInt64 = 0

	public init() { }

	// MARK: 写入

	@inline(__always)
	func noteEnqueued() {
		lock.lock()
		queueDepth += 1
		lock.unlock()
	}

	@inline(__always)
	func noteDequeued() {
		lock.lock()
		if queueDepth > 0 {
			queueDepth -= 1
		}
		lock.unlock()
	}

	@inline(__always)
	func noteDrawableWait(millis: Double) {
		lock.lock()
		drawableWaitHistogram.record(millis)
		lock.unlock()
	}

	@inline(__always)
	func noteRenderCPU(millis: Double) {
		lock.lock()
		renderCPUHistogram.record(millis)
		lock.unlock()
	}

	@inline(__always)
	func noteCommit() {
		let now = VNCClock.nowNanos()
		lock.lock()
		submitMeter.record(now)
		submittedTotal += 1
		inFlightDrawables += 1
		lock.unlock()
	}

	@inline(__always)
	func noteGPUComplete(startTime: CFTimeInterval, endTime: CFTimeInterval) {
		let now = VNCClock.nowNanos()
		let duration = endTime > startTime && startTime > 0 ? (endTime - startTime) * 1000 : 0

		lock.lock()
		if duration > 0 {
			gpuHistogram.record(duration)
		}
		gpuCompleteMeter.record(now)
		gpuCompletedTotal += 1
		if inFlightDrawables > 0 {
			inFlightDrawables -= 1
		}
		lock.unlock()
	}

	@inline(__always)
	func notePresented(presentedTime: CFTimeInterval, commitHostTime: CFTimeInterval) {
		guard presentedTime > 0 else { return }

		let now = VNCClock.nowNanos()
		let latency = commitHostTime > 0 ? max(0, presentedTime - commitHostTime) * 1000 : 0

		lock.lock()
		presentedMeter.record(now)
		presentedTotal += 1
		if latency > 0 {
			presentLatencyHistogram.record(latency)
		}
		lock.unlock()
	}

	// MARK: 读取

	public func snapshot() -> VNCRenderDiagnosticsSnapshot {
		let now = VNCClock.nowNanos()

		let drawableWait = drawableWaitHistogram.durationStats(lock: lock)
		let renderCPU = renderCPUHistogram.durationStats(lock: lock)
		let gpu = gpuHistogram.durationStats(lock: lock)
		let presentLatency = presentLatencyHistogram.durationStats(lock: lock)

		lock.lock()
		let snapshot = VNCRenderDiagnosticsSnapshot(
			renderSubmitFPS: submitMeter.rate(now: now),
			gpuCompleteFPS: gpuCompleteMeter.rate(now: now),
			presentedFPS: presentedMeter.rate(now: now),
			submittedTotal: submittedTotal,
			gpuCompletedTotal: gpuCompletedTotal,
			presentedTotal: presentedTotal,
			queueDepth: queueDepth,
			inFlightDrawables: inFlightDrawables,
			drawableWait: drawableWait,
			renderCPU: renderCPU,
			gpu: gpu,
			presentLatency: presentLatency
		)
		lock.unlock()

		return snapshot
	}
}

/// 渲染/呈现链路的只读快照。
public struct VNCRenderDiagnosticsSnapshot: Sendable {
	/// 每秒 `commandBuffer.commit()` 次数
	public var renderSubmitFPS: Double
	/// 每秒 GPU 完成回调数
	public var gpuCompleteFPS: Double
	/// 每秒真正上屏的帧数
	public var presentedFPS: Double
	public var submittedTotal: UInt64
	public var gpuCompletedTotal: UInt64
	public var presentedTotal: UInt64
	/// 已入队但尚未开始的渲染请求数
	public var queueDepth: Int
	/// 已提交但 GPU 尚未完成的上限（提交数 - 完成数）
	public var inFlightDrawables: Int
	/// `nextDrawable()` 等待耗时
	public var drawableWait: VNCDurationStats
	/// 渲染提交的 CPU 耗时（编码命令 + commit）
	public var renderCPU: VNCDurationStats
	/// GPU 执行耗时（gpuEndTime - gpuStartTime）
	public var gpu: VNCDurationStats
	/// 提交到上屏的延迟（presentedTime - commit 时间）
	public var presentLatency: VNCDurationStats

	public static let empty = VNCRenderDiagnosticsSnapshot(
		renderSubmitFPS: 0, gpuCompleteFPS: 0, presentedFPS: 0,
		submittedTotal: 0, gpuCompletedTotal: 0, presentedTotal: 0,
		queueDepth: 0, inFlightDrawables: 0,
		drawableWait: .empty, renderCPU: .empty, gpu: .empty, presentLatency: .empty)
}
