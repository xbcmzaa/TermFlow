#if canImport(FoundationEssentials)
import FoundationEssentials
#else
import Foundation
#endif

@_implementationOnly import Z

final class ZlibStream {
	private let stream: ZlibInflateStream

	/// 解压输出用的复用缓冲（TF-VNC-PERF-13）。
	///
	/// 旧实现每个 ZRLE 矩形都 `allocate(1 MB)` / `deallocate()` 一次，
	/// 60 FPS 下每秒几十次大块分配。`ZlibStream` 实例按连接持有，
	/// 解码只在单条接收循环内串行发生，因此可以安全复用同一块内存。
	private var scratchBuffer: UnsafeMutablePointer<UInt8>?
	private static let scratchBufferSize: UInt = 1024 * 1024

	private func reusableScratchBuffer() -> UnsafeMutablePointer<UInt8> {
		if let scratchBuffer {
			return scratchBuffer
		}

		let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Int(Self.scratchBufferSize))
		scratchBuffer = buffer

		return buffer
	}

	enum ZlibStreamError: Error {
		case decompressedDataOverflow
		case decompressedDataLengthMismatch
	}

	init() {
		do {
			self.stream = try ZlibInflateStream()
		} catch {
			fatalError("ERROR (Zlib): Failed to initialize Zlib Stream (\(error))")
		}
	}

	deinit {
		scratchBuffer?.deallocate()
		scratchBuffer = nil

		do {
			try self.stream.inflateEnd()
		} catch {
			fatalError("ERROR (Zlib): Failed to end inflate (\(error))")
		}
	}
}

extension ZlibStream {
	func reset() throws {
		try stream.inflateReset()
	}

    func decompressedData(compressedData: Data,
						  reserveCapacity: Int = 0) throws -> Data {
		let stream = self.stream
		let flush = ZlibFlush.noFlush

		let compressedSize = compressedData.count
		var mutableCompressedData = compressedData

		var decompressedData = Data()

		// 预分配：ZRLE 的 4K 全屏矩形约 33 MB，不预留容量会反复扩容拷贝。
		if reserveCapacity > 0 {
			decompressedData.reserveCapacity(reserveCapacity)
		}

		// 分块大小 100 KB → 1 MB，减少 append 次数
		let bufferSize = Self.scratchBufferSize
		let buffer = reusableScratchBuffer()

		try mutableCompressedData.withUnsafeMutableBytes { compressedDataPtr in
			guard let compressedDataBytes = compressedDataPtr.baseAddress?.assumingMemoryBound(to: Bytef.self) else {
				throw VNCError.protocol(.zlibDecompress(underlyingError: nil))
			}

			stream.totalOut = 0
			stream.nextIn = compressedDataBytes
			stream.availIn = .init(compressedSize)

			while true {
//				print("AVAILIN: \(stream.availIn)")

				if stream.availIn <= 0 {
					break
				}

				var isDone = false

				stream.nextOut = buffer
				stream.availOut = .init(bufferSize)

//					print("AVAIL OUT BEFORE INFLATE: \(stream.availOut)")

				// Inflate another chunk.
				do {
					isDone = try stream.inflate(flush: flush)

					if stream.availOut >= 0 {
						let availOut: UInt = .init(stream.availOut)

	//						print("AVAIL OUT AFTER INFLATE: \(availOut)")

						let actualOut = bufferSize - availOut

						if actualOut > 0 {
							decompressedData.append(buffer,
													count: .init(actualOut))
						}
					}
				} catch {
					throw VNCError.protocol(.zlibDecompress(underlyingError: error))
				}

				if isDone {
					break
				}
			}
		}

		return decompressedData
	}

	func decompressedData(compressedData: Data,
						  uncompressedSize: UInt) throws -> Data {
		let stream = self.stream
		let flush = ZlibFlush.noFlush

		let compressedSize = compressedData.count
		var mutableCompressedData = compressedData

		var decompressedData = Data(count: .init(uncompressedSize))

		try mutableCompressedData.withUnsafeMutableBytes { compressedDataPtr in
			guard let compressedDataBytes = compressedDataPtr.baseAddress?.assumingMemoryBound(to: Bytef.self) else {
				throw VNCError.protocol(.zlibDecompress(underlyingError: nil))
			}

			stream.totalOut = 0
			stream.nextIn = compressedDataBytes
			stream.availIn = .init(compressedSize)

			try decompressedData.withUnsafeMutableBytes { decompressedDataPtr in
				guard let decompressedDataBytes = decompressedDataPtr.baseAddress?.assumingMemoryBound(to: Bytef.self) else {
					throw VNCError.protocol(.zlibDecompress(underlyingError: nil))
				}

				while true {
					let doneBytes = stream.totalOut
					let remainingBytes = uncompressedSize - doneBytes

					if doneBytes > uncompressedSize {
						throw VNCError.protocol(.zlibDecompress(underlyingError: ZlibStreamError.decompressedDataOverflow))
					}

					stream.nextOut = decompressedDataBytes.advanced(by: .init(doneBytes))
					stream.availOut = .init(remainingBytes)

					if remainingBytes <= 0 {
						break
					}

					// Inflate another chunk.
					do {
						let isDone = try stream.inflate(flush: flush)

						if isDone {
							break
						}
					} catch {
						throw VNCError.protocol(.zlibDecompress(underlyingError: error))
					}
				}

				guard stream.totalOut == uncompressedSize else {
					throw VNCError.protocol(.zlibDecompress(underlyingError: ZlibStreamError.decompressedDataLengthMismatch))
				}
			}
		}

		return decompressedData
	}
}
