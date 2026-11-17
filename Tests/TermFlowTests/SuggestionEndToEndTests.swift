import Testing
import Foundation
import AppKit
@testable import SwiftTerm
import Citadel
import Crypto
import NIO
import NIOFoundationCompat
import NIOSSH
@testable import TermFlow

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
///
/// 帧驱动说明（v0.27.3）：生产链路 feed → markDirty → display link（由窗口提供，
/// viewDidMoveToWindow 时 bind 安装）→ frameTick → applyFrameSideEffects →
/// rangeChanged → refresh。测试 view 不进窗口 → 无节拍后端 → frameTick 永不执行
/// → rangeChanged 永不触发（无窗口环境断链）。故 sink 内以 requestImmediateFrame()
/// 驱动同一 frameTick → rangeChanged → refresh 链（走生产同一条代码路径，仅节拍源
/// 由 vsync 换成立即帧）——若契约仍红，断点必在链路本身而非测试环境。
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
        /// 与生产 Coordinator 同构的转发（rangeChanged → MainActor refresh）
        var onRangeChanged: (@MainActor () -> Void)?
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
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {
            Task { @MainActor [weak self] in
                self?.onRangeChanged?()
            }
        }
    }

    /// 完整接线的一套环境：真实 session（连接回显服务器）+ 真实 view + 补全控制器。
    /// 与生产同构：sink → feed + 打点；rangeChanged → MainActor refresh 自动链
    /// （不再手动调 refresh——v0.27.2 用户反馈后补上的生产链路验证）
    @MainActor
    private final class Harness {
        let session: TerminalSession
        let view: TermFlowTerminalView
        let controller: SuggestionController
        private let delegate = NullViewDelegate()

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
            view.terminalDelegate = delegate
            let controller = SuggestionController(engine: .shared)
            delegate.onRangeChanged = { [weak controller] in
                controller?.refresh()
            }
            view.suggestionController = controller
            controller.attach(view: view, session: session)
            view.notifyUpdateChanges = true
            session.attachOutputSink(token: UUID()) { [weak view] bytes in
                view?.feed(byteArray: bytes)
                controller.noteOutput(byteCount: bytes.count)
                // 帧驱动（v0.27.3）：生产由 display link 消费 markDirty；测试 view 无窗口
                // 无后端，用立即帧驱动同一条 frameTick → rangeChanged 链路
                Task { @MainActor [weak view] in
                    view?.requestImmediateFrame()
                }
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

        // 模拟已渲染 prompt（登录 banner 之后的稳态），键入 "d" 经真实 SSH 回显。
        // 全自动链：回显 → feed → frame 副作用 rangeChanged → coordinator 同构转发 → refresh → 候选呈现。
        // 修复前（回显悖论）：回显即输出 → 打点重置空闲计时 → 150ms 守卫必然失败 → 候选永远出不来
        harness.view.feed(byteArray: Array("root@0422454:~# ".utf8)[...])
        harness.session.send(Array("d".utf8))
        let appeared = await waitUntil {
            harness.controller.isVisible
                && harness.controller.candidates.map(\.displayName).contains("df")
        }
        #expect(appeared, "回显驱动的自动链应呈现候选（无任何手动触发），实际 isVisible=\(harness.controller.isVisible)")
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

        // 前置：全自动链出候选（prompt + 回显 d）
        harness.view.feed(byteArray: Array("root@0422454:~# ".utf8)[...])
        harness.session.send(Array("d".utf8))
        let appeared = await waitUntil { harness.controller.isVisible }
        #expect(appeared, "前置：自动链应先呈现候选")

        // 命令执行输出（大包 + CRLF 重绘光标行为空 prompt）→ 候选应被自动链撤下
        // （自动刷新被频控拦时由 ~180ms busyRecheck 兜底）
        harness.controller.noteOutput(byteCount: 500)
        harness.view.feed(byteArray: Array("\r\nlog output line\r\nroot@0422454:~# ".utf8)[...])
        // 直接 feed 绕过 sink（无帧驱动）——手动补一次立即帧，等价 sink 的帧驱动行为
        harness.view.requestImmediateFrame()
        let withdrawn = await waitUntil { !harness.controller.isVisible }
        #expect(withdrawn, "命令输出后光标行已重绘为空 prompt，候选应被撤下")

        // 停手后的延迟重查不复活候选（token 已空）
        try? await Task.sleep(for: .milliseconds(400))   // busyRecheck ~180ms 后自动重查
        #expect(!harness.controller.isVisible, "空 prompt 无输入，重查后也不应复活候选")

        // 再键入 → 回显 → 自动链恢复候选（hide 已清指纹，不被短路固化）
        // 判定用光标列内容：回显 d 写在 prompt 后的第 16 列，行尾有终端填充空格，suffix 判定会失真
        harness.session.send(Array("d".utf8))
        let recovered = await waitUntil {
            harness.controller.isVisible
                && harness.controller.candidates.map(\.displayName).contains("df")
        }
        #expect(recovered, "输出停止后再键入应自动恢复候选（指纹不固化隐藏态）")

        harness.session.disconnect()
    }
}
