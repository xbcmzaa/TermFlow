import Foundation

/// 简易线程安全箱（NSLock 实现，接口对齐 NIO 的 NIOLockedValueBox）
/// 用于网络域状态在 NIO 线程与并发域之间的安全共享
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func withLockedValue<R>(_ body: (inout T) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}
