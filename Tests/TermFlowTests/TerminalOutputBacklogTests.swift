import Testing
import Foundation
@testable import TermFlow

// MARK: - 无订阅者输出缓存双重上限（TF-CODE-QUALITY Phase 4）
//
// outputBacklog 上限 = 2000 段 且 ≤ 8MB，超限从最旧丢弃并累计 droppedBacklogBytes；
// 挂载订阅者时一次性 flush 剩余缓存（顺序与 emit 一致）。
@MainActor
@Suite(.serialized)
struct TerminalOutputBacklogTests {

    private func makeSession() -> TerminalSession {
        var config = SessionConfig()
        config.name = "backlog-test"
        config.host = "127.0.0.1"
        config.port = 1
        config.auth = .key
        config.keyPath = "/nonexistent/id_ed25519"
        return TerminalSession(
            config: config,
            credentials: .keyFile(config.keyPath, passphrase: nil),
            hostKeyDecider: { _ in false })
    }

    private static let maxBytes = 8 << 20

    @Test("字节上限：大量输出无订阅者时缓存 ≤ 8MB，丢弃字节精确累计")
    func byteLimitBoundsBacklog() {
        let session = makeSession()
        let chunk = [UInt8](repeating: 0x41, count: 64 * 1024) // 64KB × 200 = 12.8MB 总量
        let totalChunks = 200
        for _ in 0..<totalChunks {
            session.debugEmitOutput(chunk)
        }
        let totalEmitted = totalChunks * chunk.count
        #expect(session.debugBacklogBytes <= Self.maxBytes, "缓存字节必须有界（≤ 8MB），实际 \(session.debugBacklogBytes)")
        #expect(session.debugDroppedBacklogBytes > 0, "超限输出应计入丢弃统计")
        #expect(session.debugBacklogBytes + session.debugDroppedBacklogBytes == totalEmitted,
                "缓存 + 丢弃 = 总输出：\(session.debugBacklogBytes) + \(session.debugDroppedBacklogBytes) != \(totalEmitted)")
    }

    @Test("片段上限：3000 小段仍收敛到 2000 段内，字节统计一致")
    func segmentLimitStillEnforced() {
        let session = makeSession()
        let chunk = [UInt8](repeating: 0x42, count: 100) // 100B × 3000 = 300KB（远小于字节上限）
        for _ in 0..<3000 {
            session.debugEmitOutput(chunk)
        }
        #expect(session.debugBacklogSegments <= 2000, "片段上限仍生效，实际 \(session.debugBacklogSegments)")
        #expect(session.debugBacklogBytes + session.debugDroppedBacklogBytes == 3000 * chunk.count)
    }

    @Test("字节与片段双限取严：混合大小输出同时满足两个上限")
    func mixedLimitsBothHold() {
        let session = makeSession()
        // 大块顶到字节上限 + 小块顶到片段上限交替
        for i in 0..<3000 {
            session.debugEmitOutput([UInt8](repeating: UInt8(i % 251), count: i % 3 == 0 ? 16 * 1024 : 64))
        }
        #expect(session.debugBacklogSegments <= 2000)
        #expect(session.debugBacklogBytes <= Self.maxBytes)
    }

    @Test("挂载订阅者：flush 剩余缓存顺序一致，且只含未被丢弃的最新内容")
    func flushDeliversRemainingBacklogInOrder() {
        let session = makeSession()
        // 50KB × 100 = 5MB（不触发字节上限），确保 flush 全量到达
        let chunk = [UInt8](repeating: 0x43, count: 50 * 1024)
        for i in 0..<100 {
            var bytes = chunk
            bytes[0] = UInt8(i) // 首字节标记序号，验证顺序
            session.debugEmitOutput(bytes)
        }
        #expect(session.debugDroppedBacklogBytes == 0, "未超限不得丢弃")
        var received: [[UInt8]] = []
        session.attachOutputSink(token: UUID()) { received.append([UInt8]($0)) }
        #expect(received.count == 100, "未超限时 flush 应全量到达，实际 \(received.count)")
        #expect(received.first?.first == 0, "flush 顺序与 emit 一致（首段序号 0）")
        #expect(received.last?.first == 99, "flush 顺序与 emit 一致（末段序号 99）")
        #expect(session.debugBacklogBytes == 0, "flush 后缓存清空")
    }

    @Test("超限后挂载订阅者：flush 只送达被保留的最新内容，丢弃字节不再出现")
    func flushAfterTrimDeliversKeptSuffixOnly() {
        let session = makeSession()
        let chunk = [UInt8](repeating: 0x44, count: 64 * 1024)
        let totalChunks = 200 // 12.8MB，必触发裁剪
        for i in 0..<totalChunks {
            var bytes = chunk
            bytes[0] = UInt8(i % 251)
            session.debugEmitOutput(bytes)
        }
        let keptBytes = session.debugBacklogBytes
        let dropped = session.debugDroppedBacklogBytes
        #expect(keptBytes + dropped == totalChunks * chunk.count)
        var receivedBytes = 0
        var firstChunk: [UInt8]?
        session.attachOutputSink(token: UUID()) {
            if firstChunk == nil { firstChunk = [UInt8]($0) }
            receivedBytes += $0.count
        }
        #expect(receivedBytes == keptBytes, "flush 字节 = 裁剪后保留字节：\(receivedBytes) != \(keptBytes)")
        // 被丢弃的是最旧的段：flush 首段不可能是序号 0 附近的内容（64KB × >128 段已被裁）
        #expect(session.debugBacklogBytes == 0)
    }
}
