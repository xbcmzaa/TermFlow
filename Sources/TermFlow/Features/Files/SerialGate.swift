import Foundation

/// 串行闸门（TF-FMTS Phase 6-E）
///
/// 用途：同一 SSH 会话上的 `mkdir -p` 必须串行。
/// 并发的「检查 → 创建」会在共享父目录上互相踩：两个任务同时发现 `a/b` 不存在，
/// 同时发 MKDIR，后到的那个被服务端判为「已存在」并（部分服务端）直接断连，
/// 后续所有请求都变成 `ChannelError/outputClosed`——目录上传整批失败。
///
/// 建目录是廉价操作（每个目录一次往返），串行化不会影响吞吐；
/// 文件数据传输仍走有界并发调度器，不受此闸门限制。
actor SerialGate {

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            waiters.removeFirst().resume()
        }
    }

    /// 便捷用法：保证 body 在闸门内执行
    func run<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }
}
