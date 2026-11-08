import Testing
import Foundation
import AppKit
import SwiftTerm
import Citadel
import Crypto
import NIO
import NIOFoundationCompat
import NIOSSH
@testable import XTerm

/// v0.27.2 端到端触发链测试（用户反馈：v0.27.1 输入后补全弹窗不出现）。
///
/// 事故根因一（回显悖论）：启发式三级守卫要求「150ms 无输出」，但驱动 refresh 的
/// rangeChanged 恰恰由 PTY 输出触发——打字的回显即输出：回显一到达立即触发 refresh，
/// 此时距 lastOutputAt 必然 <150ms，守卫必然失败；用户停手后又没有新输出来驱动下一次
/// refresh，候选永远出不来。此前测试全部覆盖纯函数与桥，从未跑通这条真实时序。
///
/// 事故根因二（指纹固化）：hide() 不清输入指纹时，「呈现过候选 → 命令执行收起 →
/// 重新输入同样的字」会被指纹短路错误跳过，候选再也不出现。
///
/// 本套件用真实链路（MockSSHServer + 真实 TerminalSession + SwiftTerm TerminalView）固化：
///   契约一：回显（小包 ≤32B）后立即 refresh 必须出候选（击键回显不算 shell 忙）；
///   契约二：命令输出（大包）把候选收起；空 prompt 停手后重查不复活；再键入恢复候选
///           （hide 清指纹，不被短路固化）。
@MainActor
struct SuggestionEndToEndTests {

    // MARK: - 服务端

    /// 纯回显 shell（无包装——光标行即用户输入行）
    private struct PlainEchoShell: ShellDelegate {
        func startShell(
            inbound: AsyncStream<ShellClientEvent>,
            outbound: ShellOutboundWriter,
            context: SSHShellContext
        ) async throws {
            for await event in inbound {
                if case .stdin(let buffer) = event {
                    outbound.write(String(buffer: buffer))
                }
            }
        }
    }

    /// exec 通道（真实 zsh 执行）：refresh 的命令存在性验证经 exec 请求，
    /// server 注册 exec 后与真实服务器行为一致
    private final class RealExec: ExecDelegate {
        struct Context: ExecCommandContext {
            let process: Process
            func terminate() async throws { process.terminate() }
        }

        func start(command: String, outputHandler: ExecOutputHandler) async throws -> ExecCommandContext {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-c", command]
            process.standardInput = outputHandler.stdinPipe
            process.standardOutput = outputHandler.stdoutPipe
            process.standardError = outputHandler.stderrPipe
            nonisolated(unsafe) let handler = outputHandler
            process.terminationHandler = { p in
                handler.succeed(exitCode: Int(p.terminationStatus))
            }
            try process.run()
            return Context(process: process)
        }

        func setEnvironmentValue(_ value: String, forKey key: String) async throws {}
    }

    private final class MockAuth: NIOSSHServerUserAuthenticationDelegate, Sendable {
        let username: String
        let password: String
        init(username: String, password: String) {
            self.username = username
            self.password = password
        }
        var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { [.password] }
        func requestReceived(
            request: NIOSSHUserAuthenticationRequest,
            responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>
        ) {
            if case .password(.init(password: password)) = request.request, request.username == username {
                responsePromise.succeed(.success)
            } else {
                responsePromise.succeed(.failure)
            }
        }
    }

    // MARK: - 空委托与环境搭具

    private final class NullViewDelegate: TerminalViewDelegate {
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func send(source: TerminalView, data: ArraySlice<UInt8>) {}
        func scrolled(source: TerminalView, position: Double) {}
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {}
        func bell(source: TerminalView) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func clipboardRead(source: TerminalView) -> Data? { nil }
        func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
        func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }
        func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
        func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
        func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
        func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    }

    /// 完整接线的一套环境：真实 session（连接回显服务器）+ 真实 view + 补全控制器
    /// ——与生产同构：sink → feed + 打点；refresh 由 rangeChanged 时机驱动（测试手动模拟）
    @MainActor
    private final class Harness {
        let session: TerminalSession
        let view: TermFlowTerminalView
        let controller: SuggestionController

        init(port: Int) {
            var config = SessionConfig()
            config.host = "127.0.0.1"
            config.port = port
            config.username = "e2e"
            config.auth = .password
            let session = TerminalSession(config: config, credentials: .password("p"),
                                          hostKeyDecider: { _ in true })

            var options = TerminalOptions.default
            options.cols = 80
            options.rows = 24
            let view = TermFlowTerminalView(
                frame: NSRect(x: 0, y: 0, width: 560, height: 320),
                font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                options: options
            )
            view.terminalDelegate = NullViewDelegate()
            let controller = SuggestionController(engine: .shared)
            view.suggestionController = controller
            controller.attach(view: view, session: session)
            view.notifyUpdateChanges = true
            session.attachOutputSink { [weak view] bytes in
                view?.feed(byteArray: bytes)
                controller.noteOutput(byteCount: bytes.count)
            }
            self.session = session
            self.view = view
            self.controller = controller
        }
    }

    private func startServer(port: Int) async throws -> SSHServer {
        let hostKey = Curve25519.Signing.PrivateKey()
        let server = try await SSHServer.host(
            host: "127.0.0.1",
            port: port,
            hostKeys: [NIOSSHPrivateKey(ed25519Key: hostKey)],
            authenticationDelegate: MockAuth(username: "e2e", password: "p")
        )
        server.enableShell(withDelegate: PlainEchoShell())
        server.enableExec(withDelegate: RealExec())
        return server
    }

    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let start = Date()
        while Date().timeIntervalSince(start) < timeout {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return condition()
    }

    // MARK: - 契约一：回显悖论（击键回显不算 shell 忙）

    @Test("契约一：击键回显后立即刷新出候选（回显不算 shell 忙）")
    func echoParadoxEndToEnd() async throws {
        let port = 30000 + Int.random(in: 0...999)
        let server = try await startServer(port: port)
        defer {
            nonisolated(unsafe) let s = server
            Task { try? await s.close() }
        }
        let harness = Harness(port: port)
        harness.session.start()
        let connected = await waitUntil { harness.session.phase == .connected }
        #expect(connected, "应连上回显服务器，实际: \(harness.session.phase)")

        // 模拟已渲染 prompt（登录 banner 之后的稳态），键入 "d" 经真实 SSH 回显
        harness.view.feed(byteArray: Array("root@0422454:~# ".utf8)[...])
        harness.session.send(Array("d".utf8))
        let echoed = await waitUntil {
            harness.view.termFlowCursorLineSnapshot()?.lineText.contains("~# d") == true
        }
        #expect(echoed, "击键回显应到达终端（光标行应含输入），实际: \(harness.view.termFlowCursorLineSnapshot()?.lineText ?? "nil")")

        // 回显（小包）后【立即】refresh 必须出候选——
        // 修复前：回显即输出 → 打点重置空闲计时 → 150ms 守卫必然失败 → 候选永远出不来
        harness.controller.refresh()
        #expect(harness.controller.isVisible, "击键回显不算 shell 忙，回显后立即刷新应出候选")
        let names = harness.controller.candidates.map(\.displayName)
        // 锚定非 requiresRemoteValidation 命令（df 不受远程存在性过滤影响）
        #expect(names.contains("df"), "输入 d 应出 df 等命令候选，实际: \(names)")

        harness.session.disconnect()
    }

    // MARK: - 契约二：输出撤下与恢复循环（hide 清指纹 + 延迟重查）

    @Test("契约二：命令输出撤下候选、空输入重查不复活、再键入恢复")
    func outputCycleEndToEnd() async throws {
        let port = 31000 + Int.random(in: 0...999)
        let server = try await startServer(port: port)
        defer {
            nonisolated(unsafe) let s = server
            Task { try? await s.close() }
        }
        let harness = Harness(port: port)
        harness.session.start()
        let connected = await waitUntil { harness.session.phase == .connected }
        #expect(connected, "应连上回显服务器，实际: \(harness.session.phase)")

        // 前置：先呈现候选（prompt + 回显 d，同契约一路径）
        harness.view.feed(byteArray: Array("root@0422454:~# ".utf8)[...])
        harness.session.send(Array("d".utf8))
        let echoed = await waitUntil {
            harness.view.termFlowCursorLineSnapshot()?.lineText.contains("~# d") == true
        }
        #expect(echoed, "回显应到达")
        harness.controller.refresh()
        #expect(harness.controller.isVisible, "前置：先呈现候选")

        // 命令执行输出（大包 + CRLF 重绘光标行为空 prompt）→ 候选应被撤下
        // 先跨过 30ms 频控窗口：前置 refresh 刚更新频控时间戳，紧邻的 refresh 会被直接跳过
        // （生产中 rangeChanged 由输出自然驱动，间隔远大于窗口，无此人为竞态）
        try? await Task.sleep(for: .milliseconds(60))
        harness.controller.noteOutput(byteCount: 500)
        harness.view.feed(byteArray: Array("\r\nlog output line\r\nroot@0422454:~# ".utf8)[...])
        harness.controller.refresh()
        #expect(!harness.controller.isVisible, "命令输出后光标行已重绘为空 prompt，候选应被撤下")

        // 停手后的延迟重查不复活候选（token 已空）
        try? await Task.sleep(for: .milliseconds(400))   // busyRecheck ~180ms 后自动重查
        #expect(!harness.controller.isVisible, "空 prompt 无输入，重查后也不应复活候选")

        // 再键入 → 回显 → 候选恢复（hide 已清指纹，不被短路固化隐藏态）
        // 判定用光标列内容：回显 d 写在 prompt 后的第 16 列，行尾有终端填充空格，suffix 判定会失真
        harness.session.send(Array("d".utf8))
        let echoedAgain = await waitUntil {
            guard let snap = harness.view.termFlowCursorLineSnapshot() else { return false }
            let units = Array(snap.lineText)
            return units.count > 16 && units[16] == "d"
        }
        #expect(echoedAgain, "再次键入的回显应到达（第 16 列）")
        harness.controller.refresh()
        #expect(harness.controller.isVisible, "输出停止后再键入应恢复候选（指纹不固化隐藏态）")
        #expect(harness.controller.candidates.map(\.displayName).contains("df"),
                "恢复的候选应含非标记命令 df")

        harness.session.disconnect()
    }
}
