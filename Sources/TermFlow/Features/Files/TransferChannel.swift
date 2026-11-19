import Foundation
import AppKit

// MARK: - 单次端点操作超时
//
// 协议层在服务端异常（delegate 抛错后连接被关闭、NIO promise 未失败）时可能
// 永不返回，任务会永久停在 running 并占住调度许可。所有端点调用都套一层空闲超时：
// 超时即失败，由用户决定重试，绝不让任务「假死」。
//
// 注意：不能用 `withThrowingTaskGroup`——任务组退出时会等待所有子任务，
// 而卡死的 NIO 请求不响应取消，反而会让超时逻辑自己也挂住。因此用
// 「continuation 竞争 + 状态闸门」：谁先到谁结算，晚到的一方直接放弃。
// 已知限制：底层请求无法被强制中断，放弃后可能仍挂在会话里（见验证报告）。

private final class TimeoutGate: @unchecked Sendable {
    private let lock = NSLock()
    private var settled = false

    func trySettle() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if settled { return false }
        settled = true
        return true
    }
}

enum TransferTimeout {
    static func run<T: Sendable>(seconds: TimeInterval,
                                 _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let gate = TimeoutGate()
        let milliseconds = max(1, Int(seconds * 1000))
        return try await withCheckedThrowingContinuation { continuation in
            let work = Task {
                do {
                    let value = try await operation()
                    if gate.trySettle() { continuation.resume(returning: value) }
                } catch {
                    if gate.trySettle() { continuation.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(for: .milliseconds(milliseconds))
                if gate.trySettle() {
                    work.cancel()
                    continuation.resume(throwing: TransferError.timeout(seconds))
                }
            }
        }
    }
}

// MARK: - 分块常量（TF-FMTS）
//
// 读取块 32KB：OpenSSH sftp-server / NIO SSH 服务端单包上限约 32KB，
// 更大的 read 请求会让服务端无法编码响应（实测连接直接挂起）。
// 写入不受此限：Citadel 的 SFTPFile.write 内部按 32_000 字节切片。
enum TransferTuning {
    static let readChunk: UInt32 = 32 * 1024
    /// 远程编辑上限：超过则只读预览（不把大文件塞进 TextEditor）
    static let maxEditableBytes = 4 * 1024 * 1024
    /// 指纹采样窗口（大文件首尾各取 256KB）
    static let fingerprintWindow = 256 * 1024
}

// MARK: - 传输通道（TF-FMTS）
//
// 把「读一端 / 写一端」抽象成统一通道，上传、下载、跨主机中继共用同一块循环，
// 避免三套重复的分块逻辑。
//
// 线程模型：
//  - 远端读写走 SFTPSession 的 nonisolated 原语（真正的网络 IO，不占主线程）；
//  - 本地读写用 FileHandle + Task.detached（同步文件 IO 不阻塞 MainActor）。

/// 一块数据的读/写能力 + 生命周期收尾
struct TransferChannel: Sendable {
    var totalBytes: UInt64?
    var readChunk: @Sendable (_ offset: UInt64, _ length: UInt32) async throws -> Data
    var writeChunk: @Sendable (_ offset: UInt64, _ data: Data) async throws -> Void
    var closeRead: @Sendable () async -> Void
    var closeWrite: @Sendable () async -> Void
}

// MARK: - 远端会话包装（跨 @Sendable 闭包传递）

/// SFTPSession 是 @MainActor 引用类型；其网络原语为 nonisolated。
/// 用 @unchecked Sendable 盒子把它带进 @Sendable 通道闭包，不修改会话声明本身。
final class RemoteSessionBox: @unchecked Sendable {
    let session: SFTPSession
    init(_ session: SFTPSession) { self.session = session }
}

// MARK: - 本地文件句柄

final class LocalTransferHandle: @unchecked Sendable {

    private final class Box: @unchecked Sendable {
        let handle: FileHandle
        init(_ handle: FileHandle) { self.handle = handle }
    }

    private let box: Box

    /// 读句柄
    init(read url: URL) throws {
        box = Box(try FileHandle(forReadingFrom: url))
    }

    /// 写句柄：不存在则创建；`truncate == true` 时清空
    init(write url: URL, truncate: Bool) throws {
        let fm = FileManager.default
        if truncate || !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        if truncate { try handle.truncate(atOffset: 0) }
        box = Box(handle)
    }

    func read(offset: UInt64, length: Int) async throws -> Data {
        let handle = box.handle
        return try await Task.detached(priority: .utility) {
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: length) ?? Data()
        }.value
    }

    func write(offset: UInt64, data: Data) async throws {
        guard !data.isEmpty else { return }
        let handle = box.handle
        try await Task.detached(priority: .utility) {
            try handle.seek(toOffset: offset)
            try handle.write(contentsOf: data)
        }.value
    }

    func close() {
        try? box.handle.close()
    }

    static func size(at url: URL) -> UInt64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? UInt64 else { return nil }
        return size
    }

    static func modified(at url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    /// 只读一段字节（续传指纹校验用；窗口 64KB 量级，同步读无压力）
    static func readAt(path: String, offset: UInt64, length: Int) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: URL(fileURLWithPath: path)) else {
            return nil
        }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: offset)
            return try handle.read(upToCount: length)
        } catch {
            return nil
        }
    }
}

// MARK: - 通道工厂

enum TransferChannelFactory {

    /// 上传：本地读 → 远端写
    static func upload(local: URL,
                       session: SFTPSession,
                       remoteTempPath: String,
                       offset: UInt64,
                       timeout: TimeInterval = 30) async throws -> TransferChannel {
        let localHandle = try LocalTransferHandle(read: local)
        let box = RemoteSessionBox(session)
        let writeHandle: RemoteTransferWriteHandle
        do {
            writeHandle = try await TransferTimeout.run(seconds: timeout) {
                try await box.session.transferEndpointOpenWrite(path: remoteTempPath, offset: offset)
            }
        } catch {
            localHandle.close()
            throw error
        }
        let total = LocalTransferHandle.size(at: local)
        return TransferChannel(
            totalBytes: total,
            readChunk: { offset, length in
                try await localHandle.read(offset: offset, length: Int(length))
            },
            writeChunk: { offset, data in
                try await TransferTimeout.run(seconds: timeout) {
                    try await writeHandle.write(data, at: offset)
                }
            },
            closeRead: { localHandle.close() },
            closeWrite: {
                try? await TransferTimeout.run(seconds: timeout) { try await writeHandle.close() }
            }
        )
    }

    /// 下载：远端读 → 本地写
    static func download(session: SFTPSession,
                         remotePath: String,
                         localTemp: URL,
                         offset: UInt64,
                         timeout: TimeInterval = 30) async throws -> TransferChannel {
        let box = RemoteSessionBox(session)
        let readHandle = try await TransferTimeout.run(seconds: timeout) {
            try await box.session.transferEndpointOpenRead(path: remotePath)
        }
        let total = (try? await TransferTimeout.run(seconds: timeout) {
            try await box.session.transferEndpointSize(path: remotePath)
        }) ?? nil
        let localHandle: LocalTransferHandle
        do {
            localHandle = try LocalTransferHandle(write: localTemp, truncate: offset == 0)
        } catch {
            try? await readHandle.close()
            throw error
        }
        return TransferChannel(
            totalBytes: total,
            readChunk: { offset, length in
                try await TransferTimeout.run(seconds: timeout) {
                    try await readHandle.read(offset: offset, length: length)
                }
            },
            writeChunk: { offset, data in
                try await localHandle.write(offset: offset, data: data)
            },
            closeRead: {
                try? await TransferTimeout.run(seconds: timeout) { try await readHandle.close() }
            },
            closeWrite: { localHandle.close() }
        )
    }

    /// 跨主机中继：远端 A 读 → 远端 B 写（有界缓冲，不整文件入内存）
    static func relay(source: SFTPSession,
                      sourcePath: String,
                      target: SFTPSession,
                      targetTempPath: String,
                      offset: UInt64,
                      timeout: TimeInterval = 30) async throws -> TransferChannel {
        let sourceBox = RemoteSessionBox(source)
        let targetBox = RemoteSessionBox(target)
        let readHandle = try await TransferTimeout.run(seconds: timeout) {
            try await sourceBox.session.transferEndpointOpenRead(path: sourcePath)
        }
        let total = (try? await TransferTimeout.run(seconds: timeout) {
            try await sourceBox.session.transferEndpointSize(path: sourcePath)
        }) ?? nil
        let writeHandle: RemoteTransferWriteHandle
        do {
            writeHandle = try await TransferTimeout.run(seconds: timeout) {
                try await targetBox.session.transferEndpointOpenWrite(path: targetTempPath,
                                                                     offset: offset)
            }
        } catch {
            try? await readHandle.close()
            throw error
        }
        return TransferChannel(
            totalBytes: total,
            readChunk: { offset, length in
                try await TransferTimeout.run(seconds: timeout) {
                    try await readHandle.read(offset: offset, length: length)
                }
            },
            writeChunk: { offset, data in
                try await TransferTimeout.run(seconds: timeout) {
                    try await writeHandle.write(data, at: offset)
                }
            },
            closeRead: {
                try? await TransferTimeout.run(seconds: timeout) { try await readHandle.close() }
            },
            closeWrite: {
                try? await TransferTimeout.run(seconds: timeout) { try await writeHandle.close() }
            }
        )
    }
}
