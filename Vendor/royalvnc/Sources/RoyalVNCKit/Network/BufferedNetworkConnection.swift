#if canImport(Network)
#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

import Dispatch
import Network

/// 带读缓冲的 `NetworkConnection` 包装。
///
/// 为什么需要：RFB 的报文头由大量 1/2/4 字节的小字段组成（矩形头、编码类型、
/// 压缩长度……）。如果每个字段都直接调用一次
/// `NWConnection.receive(minimumIncompleteLength:maximumLength:)`，每帧画面会派生成
/// 上千次异步回调，接收循环的时间几乎全花在调度上，表现为画面刷新滞后。
///
/// 这里一次向底层最多索取 `fetchChunkSize` 字节，随后的字段读取直接从内存缓冲切片，
/// 大块数据仍然按协议要求分片返回（不改变 `read(minimumLength:maximumLength:)` 语义）。
final class BufferedNetworkConnection: NetworkConnection {
	static let fetchChunkSize = 1024 * 1024
	/// 缓冲消费到该阈值后才做一次紧凑化，避免每次切片都搬运整块内存。
	private static let compactionThreshold = 64 * 1024

	private let underlying: NWConnection
	private let bufferLock = NSLock()
	private var storage = Data()
	private var storageOffset = 0

	/// 预读控制（见 `startSpeculativeReadIfNeeded`）
	private let readControlLock = NSLock()
	private var speculativeRead: Task<Data, Error>?
	private var isCancelled = false

	/// 累计「等待数据到达」时间（含服务端编码延迟与传输时间），用于诊断拆分
	private var readWaitTotal: TimeInterval = 0

	/// 接收链路遥测（TF-VNC-PERF-13 · Phase 1）；由 `VNCConnection` 注入。
	var diagnostics: VNCPipelineDiagnostics?

	var totalReadWaitDuration: TimeInterval {
		bufferLock.lock()
		defer { bufferLock.unlock() }
		return readWaitTotal
	}

	private func recordReadWait(_ duration: TimeInterval) {
		bufferLock.lock()
		readWaitTotal += duration
		bufferLock.unlock()
	}

	/// 累计从底层读到的字节数（TF-VNC-ENGINE-02 · Phase 3 带宽遥测）。
	private var _totalBytesRead: UInt64 = 0

	var totalBytesRead: UInt64 {
		bufferLock.lock()
		defer { bufferLock.unlock() }
		return _totalBytesRead
	}

	init(settings: NetworkConnectionSettings) {
		self.underlying = NWConnection(settings: settings)
	}

	// MARK: - NetworkConnection

	var status: NetworkConnectionStatus {
		underlying.status
	}

	var isReady: Bool {
		underlying.isReady
	}

	func setStatusUpdateHandler(_ statusUpdateHandler: NetworkConnectionStatusUpdateHandler?) {
		underlying.setStatusUpdateHandler(statusUpdateHandler)
	}

	func cancel() {
		readControlLock.lock()
		isCancelled = true
		let pendingRead = speculativeRead
		speculativeRead = nil
		readControlLock.unlock()

		pendingRead?.cancel()
		underlying.cancel()
	}

	func start(queue: DispatchQueue) {
		underlying.start(queue: queue)
	}

	// MARK: - NetworkConnectionWriting

	func write(data: Data) async throws {
		try await underlying.write(data: data)
	}

	// MARK: - NetworkConnectionReading

	func read(minimumLength: Int, maximumLength: Int) async throws -> Data {
		let waitStart = CFAbsoluteTimeGetCurrent()
		defer {
			// 记录本次读取中「等待数据到达」的耗时，用于把网络等待与本地解码分开。
			recordReadWait(CFAbsoluteTimeGetCurrent() - waitStart)
		}

		if let chunk = takeBuffered(minimumLength: minimumLength, maximumLength: maximumLength) {
			// 命中内存缓冲：这次读取没有等待 socket，归类为「缓冲命中」，
			// 避免把纯本地切片时间算进网络等待（TF-VNC-PERF-13）。
			diagnostics?.noteBufferedRead()
			startSpeculativeReadIfNeeded()
			return chunk
		}

		// 缓冲区不足：向底层要一大块，再按请求语义切片。
		while true {
			let fetchStart = VNCClock.nowNanos()
			let fetched = try await takeFetchedChunk()
			diagnostics?.noteSocketRead(waitMillis: VNCClock.millis(since: fetchStart))
			appendToBuffer(fetched)

			if let chunk = takeBuffered(minimumLength: minimumLength, maximumLength: maximumLength) {
				startSpeculativeReadIfNeeded()
				return chunk
			}
		}
	}

	// MARK: - 预读（TF-VNC-PERF-09）

	/// 每次把缓冲交给调用方后，立刻发起一次「投机读取」。
	///
	/// 目的：ZRLE/Tight 的流程是「先把整块矩形读完 → 再解压解码」。如果不预读，
	/// 解压期间没有任何 `receive` 在途，TCP 接收窗口只能靠内核缓冲继续吸收数据，
	/// 大帧时窗口很快被填满，服务端被迫降速，表现为卡顿与「追赶」。
	/// 预读保持一次 `receive` 始终在途，解码与传输重叠。
	private func takeFetchedChunk() async throws -> Data {
		readControlLock.lock()
		let pending = speculativeRead
		speculativeRead = nil
		readControlLock.unlock()

		if let pending {
			return try await pending.value
		}

		return try await underlying.read(minimumLength: 1,
										 maximumLength: Self.fetchChunkSize)
	}

	private func startSpeculativeReadIfNeeded() {
		readControlLock.lock()
		guard speculativeRead == nil, !isCancelled else {
			readControlLock.unlock()
			return
		}

		let underlying = self.underlying
		speculativeRead = Task {
			try await underlying.read(minimumLength: 1,
									  maximumLength: Self.fetchChunkSize)
		}
		readControlLock.unlock()
	}

	// MARK: - 私有

	private func appendToBuffer(_ data: Data) {
		bufferLock.lock()
		storage.append(data)
		_totalBytesRead += UInt64(data.count)
		bufferLock.unlock()
	}

	private func takeBuffered(minimumLength: Int, maximumLength: Int) -> Data? {
		bufferLock.lock()
		defer { bufferLock.unlock() }

		let available = storage.count - storageOffset
		guard available > 0 else { return nil }

		let wanted = max(minimumLength, 1)
		guard available >= wanted else { return nil }

		let take = min(max(maximumLength, wanted), available)

		let start = storage.index(storage.startIndex, offsetBy: storageOffset)
		let end = storage.index(start, offsetBy: take)
		let chunk = Data(storage[start..<end])

		diagnostics?.noteBufferDepth(available - take)

		storageOffset += take
		if storageOffset >= Self.compactionThreshold || storageOffset >= storage.count {
			storage.removeFirst(storageOffset)
			storageOffset = 0
		}

		return chunk
	}
}
#endif
