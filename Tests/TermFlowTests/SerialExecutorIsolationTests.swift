import Testing
import Foundation
import Darwin
@testable import TermFlow

/// 串口执行器隔离回归（v0.32.0 稳定性补充）
///
/// 背景：v0.31.0 崩溃报告 Thread 3 / `termflow.serial.io` / SIGTRAP：
/// `_dispatch_assert_queue_fail` → `dispatch_assert_queue`
/// → `_swift_task_checkIsolatedSwift` → `closure #1 in SerialSession.start()`。
/// 根因是 DispatchSourceRead 的事件闭包在 io 队列上同步调用 `@MainActor`
/// 的读取方法。本测试用 PTY 主从对稳定触发读事件，覆盖：
/// 连接 → 接收 → 发送 → 断开 → 重连（新会话实例，与应用关窗重开路径一致）。
@Suite("串口执行器隔离（io 队列 → MainActor）")
@MainActor
struct SerialExecutorIsolationTests {

    // MARK: - PTY 夹具

    private struct PTY {
        let master: Int32
        let slavePath: String
    }

    private func makePTY() throws -> PTY {
        var master: Int32 = -1
        var slave: Int32 = -1
        guard openpty(&master, &slave, nil, nil, nil) == 0 else {
            throw NSError(domain: "SerialExecutorIsolationTests", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "openpty 失败：\(String(cString: strerror(errno)))"])
        }
        guard let name = ttyname(slave) else {
            close(master); close(slave)
            throw NSError(domain: "SerialExecutorIsolationTests", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "ttyname 失败"])
        }
        let path = String(cString: name)
        close(slave)   // SerialSession 自行按路径打开从端
        // 主端非阻塞：测试轮询读取发送结果
        let flags = fcntl(master, F_GETFL)
        _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        return PTY(master: master, slavePath: path)
    }

    private func makeConfig(path: String) -> SessionConfig {
        var config = SessionConfig()
        config.proto = .serial
        config.protoSettings.serialPath = path
        config.protoSettings.baudRate = 9_600
        return config
    }

    private func writeAll(_ fd: Int32, _ bytes: [UInt8]) {
        bytes.withUnsafeBytes { pointer in
            guard let base = pointer.baseAddress else { return }
            _ = Darwin.write(fd, base, bytes.count)
        }
    }

    private func readSome(_ fd: Int32) -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: 512)
        let capacity = buffer.count
        let count = buffer.withUnsafeMutableBytes { pointer -> Int in
            guard let base = pointer.baseAddress else { return -1 }
            return Darwin.read(fd, base, capacity)
        }
        guard count > 0 else { return [] }
        return Array(buffer.prefix(count))
    }

    /// 主线程轮询等待（每 10ms 让出执行器，接收回调可落在 MainActor）
    private func waitUntil(timeout: TimeInterval = 3,
                           _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    // MARK: - 生命周期回归

    @Test("连接/接收/发送/断开/重连：读回调跨执行器不崩溃且数据完整")
    func serialLifecycleAcrossExecutorHop() async throws {
        let pty = try makePTY()
        defer { close(pty.master) }

        // ---- 连接 + 接收（修复前：读事件在 io 队列调用 MainActor 方法 → SIGTRAP）
        let session = SerialSession(config: makeConfig(path: pty.slavePath))
        var received: [UInt8] = []
        session.attachOutputSink { received.append(contentsOf: $0) }
        session.start()
        #expect(session.phase == .connected, "PTY 从端应成功打开并完成 termios 配置")

        writeAll(pty.master, [0x41, 0x42, 0x43])   // "ABC"
        await waitUntil { received.count >= 3 }
        #expect(Array(received.prefix(3)) == [0x41, 0x42, 0x43],
                "io 队列读到的数据应完整交回 MainActor sink（实际 \(received)）")

        // 连续多个读事件：跨执行器投递必须保持字节顺序
        writeAll(pty.master, [0x44, 0x45, 0x46])   // "DEF"
        try? await Task.sleep(nanoseconds: 20_000_000)
        writeAll(pty.master, [0x47, 0x48, 0x49])   // "GHI"
        await waitUntil { received.count >= 9 }
        #expect(Array(received.prefix(9)) == Array("ABCDEFGHI".utf8),
                "多读事件跨执行器投递应保持顺序（实际 \(received)）")

        // ---- 发送（io 队列写从端 → 主端可读）
        session.send([0x31, 0x32])                 // "12"
        var echoed: [UInt8] = []
        // 轮询主端读取（发送是异步的，可能在短暂延迟后到达）
        let deadline = Date().addingTimeInterval(2)
        while echoed.count < 2 && Date() < deadline {
            echoed.append(contentsOf: readSome(pty.master))
            if echoed.count < 2 { try? await Task.sleep(nanoseconds: 10_000_000) }
        }
        #expect(Array(echoed.prefix(2)) == [0x31, 0x32],
                "send 应经 io 队列写入从端（主端实际读到 \(echoed)）")

        // ---- 断开（cancel handler 在 io 队列关闭 fd，不得触发隔离断言）
        session.disconnect()
        #expect(session.phase == .closed)
        try? await Task.sleep(nanoseconds: 120_000_000)

        // ---- 重连：与应用「关窗重开」同路径——同路径新建会话实例
        let reconnected = SerialSession(config: makeConfig(path: pty.slavePath))
        var receivedAgain: [UInt8] = []
        reconnected.attachOutputSink { receivedAgain.append(contentsOf: $0) }
        reconnected.start()
        #expect(reconnected.phase == .connected, "断开后同一 PTY 路径应可重新打开（重连）")

        writeAll(pty.master, [0x5A])               // "Z"
        await waitUntil { receivedAgain.count >= 1 }
        #expect(receivedAgain.first == 0x5A, "重连后读事件仍应正常投递（实际 \(receivedAgain)）")

        reconnected.disconnect()
        try? await Task.sleep(nanoseconds: 120_000_000)
    }

    @Test("EOF：对端关闭后取消读源并进入 closed，不重复触发")
    func eofClosesAndReleasesSource() async throws {
        let pty = try makePTY()
        let session = SerialSession(config: makeConfig(path: pty.slavePath))
        session.attachOutputSink { _ in }
        session.start()
        #expect(session.phase == .connected)

        close(pty.master)   // 模拟设备拔出/对端关闭
        await waitUntil { session.phase == .closed }
        #expect(session.phase == .closed, "EOF 应进入 closed")
        try? await Task.sleep(nanoseconds: 120_000_000)  // 等 cancel handler 关闭 fd

        // 幂等断开：读源已释放，不得崩溃
        session.disconnect()
        #expect(session.phase == .closed)
    }

    @Test("fd 生命周期：连续 5 轮打开/断开，每次均可重新打开")
    func repeatedOpenCloseCycles() async throws {
        let pty = try makePTY()
        defer { close(pty.master) }

        for index in 0..<5 {
            let session = SerialSession(config: makeConfig(path: pty.slavePath))
            session.start()
            #expect(session.phase == .connected, "第 \(index + 1) 轮应成功打开")
            session.disconnect()
            #expect(session.phase == .closed, "第 \(index + 1) 轮应正常关闭")
            try? await Task.sleep(nanoseconds: 80_000_000)  // 让 cancel handler 完成 close
        }
    }

    @Test("断开后 send 为空操作，延迟投递不崩溃")
    func sendAfterDisconnectIsInert() async throws {
        let pty = try makePTY()
        defer { close(pty.master) }
        let session = SerialSession(config: makeConfig(path: pty.slavePath))
        var received: [UInt8] = []
        session.attachOutputSink { received.append(contentsOf: $0) }
        session.start()
        #expect(session.phase == .connected)

        session.disconnect()
        let countAfterDisconnect = received.count
        session.send([0x99])   // descriptor 已置 -1：应直接返回
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(session.phase == .closed)
        #expect(received.count == countAfterDisconnect, "断开后的迟到输出不得投递")
    }
}
