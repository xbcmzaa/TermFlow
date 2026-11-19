import Foundation

// MARK: - 连接代号（TF-FMTS Phase 7-2 / D-3）
//
// 目标隔离解除需要证据：「触发超时的那条传输通道已经不存在」。
// 单个 SFTPSession 对象内部自增不够用 —— 应用在重连时通常**新建**一个会话对象，
// 新对象又从 0 开始数，永远无法与旧记录比较大小。
//
// 因此代号按「服务器配置」计数：同一 configID 的每一次成功连接都拿到一个更大的号。
// 同一个 configID 在同一时刻只应有一个文件会话（AppState 的 sidebarFileSessions 保证），
// 所以「代号更大的会话已连接」等价于「旧连接已被关闭并被新连接取代」。

enum SessionGenerationRegistry {

    private static let lock = NSLock()
    private nonisolated(unsafe) static var counters: [UUID: Int] = [:]

    /// 连接成功时调用，返回该配置的新代号（从 1 开始）
    static func next(for configID: UUID) -> Int {
        lock.lock(); defer { lock.unlock() }
        let value = (counters[configID] ?? 0) + 1
        counters[configID] = value
        return value
    }

    /// 当前代号（诊断用）
    static func current(for configID: UUID) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counters[configID] ?? 0
    }

    /// 测试隔离用：清空计数
    static func reset() {
        lock.lock(); defer { lock.unlock() }
        counters.removeAll()
    }
}
