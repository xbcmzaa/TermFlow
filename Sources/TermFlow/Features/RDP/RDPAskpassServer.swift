import Foundation
import Darwin

// MARK: - RDP 运行中凭据请求通道（P2：FREERDP_ASKPASS 契约 + Unix 域套接字回连）
//
// FreeRDP 契约（passphrase.c:306-337，源码实证）：
// - 认证回调 sdl_authenticate_ex 优先读 FREERDP_ASKPASS 环境变量：
//   popen("/bin/sh -c \"<环境值> 'FreeRDP authentication\n<prompt>'\"", "r")
//   即环境值作为命令前缀执行，prompt 作为最后一个参数传入
// - helper 的 stdout 首行 = 密码；**退出码必须为 0**，否则视为无效
// - helper 失败（无法启动/退出码非 0）→ 回落 /from-stdin（TermFlow 已预写密码行）
//   —— belt-and-suspenders：askpass 通道异常时凭据仍可经 stdin 送达
//
// 本实现：
// - 真实会话启动时创建本服务器（每进程一个），FREERDP_ASKPASS 指向
//   TermFlow 自身 + --askpass 参数（TermFlowApp.init 最早拦截该模式）
// - 协议（行式，base64 规避 prompt 内嵌真实换行）：
//   helper → server: "ASK <base64(prompt)>\n"
//   server → helper: "OK <base64(password)>\n" 或 "DENY\n"
// - 第 1 次请求：直接答复启动时已知的密码（认证卡/凭据库来源，无 UI 交互）
// - 第 2+ 次请求：经 onReauthRequest（MainActor 异步）→ AppState 呈原生重认证卡
//
// ⚠️ 上游限制（sdl_context.cpp:242 / sdl_dialogs.cpp:136 源码实证，P2 报告如实声明）：
// sdl_authenticate_ex 的 _credentialsRead 一次性门闩——首次成功取凭据后置位，
// 后续认证请求直接跳过 ASKPASS/stdin 进入 SDL 英文认证窗。因此本通道在
// FreeRDP 3.33.0 下实际只承载第 1 次请求；第 2+ 次的决策机制（重认证卡）
// 已就绪且本地可测，待上游放开门闩即自然生效。

enum RDPAskpassDecision: Equatable, Sendable {
    case password(String)
    case deny
}

// MARK: - 行协议（纯函数，独立可测）

enum RDPAskpassProtocol {

    static let denyLine = "DENY\n"

    static func requestLine(prompt: String) -> String {
        "ASK " + Data(prompt.utf8).base64EncodedString() + "\n"
    }

    /// 解析 helper 请求行 → prompt（尾部换行/空白容忍；格式不符返回 nil）
    static func parseRequest(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("ASK "),
              let b64Text = trimmed.dropFirst(4).data(using: .utf8),
              let b64 = Data(base64Encoded: b64Text),
              let prompt = String(data: b64, encoding: .utf8) else { return nil }
        return prompt
    }

    static func responseLine(password: String) -> String {
        "OK " + Data(password.utf8).base64EncodedString() + "\n"
    }

    static func parseResponse(_ line: String) -> RDPAskpassDecision {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("OK "),
           let b64Text = trimmed.dropFirst(3).data(using: .utf8),
           let b64 = Data(base64Encoded: b64Text),
           let password = String(data: b64, encoding: .utf8) {
            return .password(password)
        }
        return .deny
    }

    /// 重认证目标提取：prompt 形如 "FreeRDP authentication\nCredentials required for <target>"
    /// → target（网关名/主机名——区分目标机与网关凭据，需求 §7.3）
    static func target(from prompt: String) -> String {
        guard let range = prompt.range(of: "Credentials required for ") else { return prompt }
        return String(prompt[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - 套接字核心（nonisolated：accept 循环在专用队列线程）

/// 原始套接字循环：accept → 一连接一请求一应答。
/// 第 2+ 次请求经 reauthHandler 同步询问（调用方负责 MainActor 跳转与等待）。
private final class RDPAskpassCore: @unchecked Sendable {

    let socketPath: String
    private let firstPassword: String
    private var reauthHandler: ((String) -> RDPAskpassDecision)?
    private let queue = DispatchQueue(label: "termflow.rdp.askpass", qos: .userInitiated)
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var connectionFD: Int32 = -1
    private var stopped = false
    private var firstRequestServed = false

    struct Failure: Error, CustomStringConvertible {
        let operation: String
        let code: Int32
        var description: String { "askpass \(operation) 失败 [errno=\(code)]" }
    }

    init(firstPassword: String) throws {
        self.firstPassword = firstPassword
        // sun_path 上限 104 字节：短名 + mkdtemp（唯一 + 0700）
        let template = NSTemporaryDirectory() + "tfrdp-ask-XXXXXX"
        var templateBytes = Array(template.utf8CString)
        guard mkdtemp(&templateBytes) != nil else {
            throw Failure(operation: "mkdtemp", code: errno)
        }
        let dir = String(cString: templateBytes)
        socketPath = dir + "/s"

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure(operation: "socket", code: errno) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        withUnsafeMutableBytes(of: &addr.sun_path) { dest in
            _ = memcpy(dest.baseAddress!, pathBytes, min(pathBytes.count, dest.count))
        }
        let bindResult = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            close(fd)
            throw Failure(operation: "bind", code: errno)
        }
        guard listen(fd, 8) == 0 else {
            close(fd)
            throw Failure(operation: "listen", code: errno)
        }
        listenFD = fd
    }

    deinit {
        // 兜底（正常流程经 stop()）：进程退出路径
        if listenFD >= 0 { close(listenFD) }
        unlink(socketPath)
        try? FileManager.default.removeItem(atPath: (socketPath as NSString).deletingLastPathComponent)
    }

    func setReauthHandler(_ handler: ((String) -> RDPAskpassDecision)?) {
        lock.lock()
        defer { lock.unlock() }
        reauthHandler = handler
    }

    func start() {
        let fd = loadListenFD()
        queue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
        // 关监听 + 当前连接 → accept 返回、等待中的 helper 得 EOF 退出（stdin 兜底生效）
        lock.lock()
        let listen = listenFD
        let conn = connectionFD
        listenFD = -1
        connectionFD = -1
        lock.unlock()
        if listen >= 0 { close(listen) }
        if conn >= 0 { close(conn) }
        unlink(socketPath)
        try? FileManager.default.removeItem(atPath: (socketPath as NSString).deletingLastPathComponent)
    }

    private func loadListenFD() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        return listenFD
    }

    // MARK: accept 循环（串行：FreeRDP 逐次 popen，一次一连接一请求）

    private func acceptLoop(listenFD: Int32) {
        while true {
            let conn = accept(listenFD, nil, nil)
            guard conn >= 0 else { return }   // 监听 fd 关闭/停止 → 退出

            lock.lock()
            let stoppedNow = stopped
            if !stoppedNow { connectionFD = conn }
            lock.unlock()
            if stoppedNow { close(conn); return }

            handleConnection(conn)

            lock.lock()
            if connectionFD == conn { connectionFD = -1 }
            lock.unlock()
            close(conn)
        }
    }

    private func handleConnection(_ fd: Int32) {
        // 读超时 300s：孤儿 helper 兜底（正常路径 freerdp 阻塞在 popen 等待，不会命中）
        var tv = timeval(tv_sec: 300, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        guard let line = readLine(fd: fd, limit: 8192),
              let prompt = RDPAskpassProtocol.parseRequest(line) else { return }

        lock.lock()
        let isFirst = !firstRequestServed
        firstRequestServed = true
        let handler = reauthHandler
        lock.unlock()

        let decision: RDPAskpassDecision
        if isFirst {
            decision = .password(firstPassword)
        } else if let handler {
            decision = handler(prompt)   // 调用方闭包内完成 MainActor 决策等待
        } else {
            decision = .deny
        }

        let response: String
        switch decision {
        case .password(let password):
            response = RDPAskpassProtocol.responseLine(password: password)
        case .deny:
            response = RDPAskpassProtocol.denyLine
        }
        _ = response.withCString { cString in
            write(fd, cString, strlen(cString))
        }
    }

    private func readLine(fd: Int32, limit: Int) -> String? {
        var buffer: [UInt8] = []
        buffer.reserveCapacity(256)
        var byte: UInt8 = 0
        while buffer.count < limit {
            let n = read(fd, &byte, 1)
            guard n == 1 else { return nil }
            if byte == 0x0A {
                if buffer.last == 0x0D { buffer.removeLast() }
                return String(bytes: buffer, encoding: .utf8)
            }
            buffer.append(byte)
        }
        return nil
    }
}

// MARK: - 服务器包装（MainActor：生命周期由 AppState 按 RDP 子进程管理）

@MainActor
final class RDPAskpassServer {

    /// 第 2+ 次凭据请求决策（MainActor 异步：呈原生重认证卡等待用户输入；
    /// nil / 未设置 → 直接 DENY）
    var onReauthRequest: (@MainActor (String) async -> RDPAskpassDecision)? {
        didSet {
            guard let callback = onReauthRequest else {
                core.setReauthHandler(nil)
                return
            }
            // Core 在专用队列线程同步询问 → 这里跳 MainActor 执行用户决策再回传。
            // 阻塞该队列线程属预期（freerdp 正阻塞在 popen 上等应答）
            core.setReauthHandler { prompt in
                let semaphore = DispatchSemaphore(value: 0)
                var box: RDPAskpassDecision = .deny
                Task { @MainActor in
                    box = await callback(prompt)
                    semaphore.signal()
                }
                semaphore.wait()
                return box
            }
        }
    }

    /// 套接字路径（FREERDP_ASKPASS 接线用；测试直接断言）
    var socketPath: String { core.socketPath }

    private let core: RDPAskpassCore

    init(firstPassword: String) throws {
        core = try RDPAskpassCore(firstPassword: firstPassword)
    }

    func start() {
        core.start()
    }

    func stop() {
        core.stop()
    }
}

// MARK: - Helper 模式（本进程被 FreeRDP popen 拉起时执行）

enum RDPAskpassHelper {

    struct Spec: Equatable {
        let socketPath: String
        let prompt: String
    }

    /// 解析 helper 参数（["<bin>", "--askpass", "--socket", "<path>", "<prompt>"]；
    /// prompt 为 popen 追加的单引号参数，内含真实换行）。非 helper 调用形态返回 nil。
    static func parseSpec(from arguments: [String]) -> Spec? {
        guard arguments.contains("--askpass"),
              let socketIndex = arguments.firstIndex(of: "--socket"),
              socketIndex + 1 < arguments.count else { return nil }
        let path = arguments[socketIndex + 1]
        guard !path.isEmpty else { return nil }
        // prompt = 最后一个参数（popen 契约固定追加在尾部；排除标志/路径裸形态）
        guard let prompt = arguments.last,
              prompt != "--askpass", prompt != "--socket", prompt != path,
              !prompt.isEmpty else { return nil }
        return Spec(socketPath: path, prompt: prompt)
    }

    /// TermFlowApp.init 首行调用：helper 模式下完成问答并直接 exit；
    /// 非本进程内 helper 形态 → 安静返回，正常启动
    static func interceptIfRequested() {
        guard let spec = parseSpec(from: ProcessInfo.processInfo.arguments) else { return }
        let decision = exchange(socketPath: spec.socketPath, prompt: spec.prompt)
        switch decision {
        case .password(let password):
            // stdout 首行 = 密码；退出码必须 0（FreeRDP fgets + WEXITSTATUS 校验）
            FileHandle.standardOutput.write(Data((password + "\n").utf8))
            fflush(stdout)
            exit(0)
        case .deny:
            exit(1)   // 非 0 → FreeRDP 弃用 → 回落 stdin（EOF → 认证失败）
        }
    }

    /// 连接服务器完成一问一答（helper 进程与单元测试共用的线上行为）
    static func exchange(socketPath: String, prompt: String) -> RDPAskpassDecision {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .deny }
        defer { close(fd) }
        guard connectTo(fd: fd, path: socketPath) else { return .deny }
        // 读超时 300s：服务器死亡且未关连接时的孤儿兜底
        var tv = timeval(tv_sec: 300, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        let request = RDPAskpassProtocol.requestLine(prompt: prompt)
        guard request.withCString({ cString in write(fd, cString, strlen(cString)) }) > 0 else {
            return .deny
        }
        var buffer: [UInt8] = []
        var byte: UInt8 = 0
        while buffer.count < 65536 {
            let n = read(fd, &byte, 1)
            guard n == 1 else { return .deny }
            if byte == 0x0A {
                if buffer.last == 0x0D { buffer.removeLast() }
                return RDPAskpassProtocol.parseResponse(String(bytes: buffer, encoding: .utf8) ?? "")
            }
            buffer.append(byte)
        }
        return .deny
    }

    private static func connectTo(fd: Int32, path: String) -> Bool {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        guard pathBytes.count <= MemoryLayout<sockaddr_un>.size else { return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { dest in
            _ = memcpy(dest.baseAddress!, pathBytes, min(pathBytes.count, dest.count))
        }
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
    }
}
