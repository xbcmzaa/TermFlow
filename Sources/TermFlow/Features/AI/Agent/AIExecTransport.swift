import Foundation
import CryptoKit
import Citadel
import NIOCore

// MARK: - 独立执行通道（Phase 7B）
//
// 每次执行建立独立 SSH 连接（独立 exec channel），绝不写入用户交互 PTY，
// 也不复用 MonitorSession / SFTP 的业务连接。
// 通过带随机标记的包装脚本分别捕获 stdout / stderr / 退出码，
// 并在远端先做字节上限截断，避免大输出拖垮本地或触发通道保护。

struct AIExecutionTarget: Sendable {
    let configID: UUID
    let runtimeSessionID: UUID
    let connectionInstanceID: UUID
    let displayName: String
    let config: SessionConfig
    let credentials: TerminalSession.Credentials
    let hostKeyDecider: @Sendable (HostKeyChallenge) async -> Bool
    let jumpPlan: SSHJumpPlan
}

struct AIExecRequest: Sendable {
    let target: AIExecutionTarget
    /// 由工具层生成、权限网关放行后的命令或脚本
    let command: String
    let timeout: TimeInterval
    let stdoutLimit: Int
    let stderrLimit: Int
}

struct AIExecResult: Equatable, Sendable {
    let exitCode: Int
    let stdout: String
    let stderr: String
    let stdoutTruncated: Bool
    let stderrTruncated: Bool
    let duration: TimeInterval
    /// 远端输出是否完整解析到标记（false = 输出异常或被截断到标记之外）
    let markersComplete: Bool

    var isSuccess: Bool { exitCode == 0 && markersComplete }
}

/// 远端进程状态（7.1）：只有解析到完整 EXIT 标记才算「确认退出」。
enum AIRemoteProcessState: String, Sendable, Equatable, Codable {
    /// 远端包装脚本已写回退出码与大小标记，进程确认结束
    case confirmedExited = "confirmed_exited"
    /// 本地超时 / 取消 / 通道中断：无法确认远端进程是否仍在运行
    case unknown
}

enum AIExecutionError: Error, Equatable, Sendable {
    case connectionTimeout
    case commandTimeout
    case connectionFailed
    case authenticationFailed
    case hostKeyRejected
    case missingCredential
    case invalidConfiguration
    case outputTooLarge
    case channelInterrupted
    case outputIncomplete
    case commandFailed
    case cancelled

    var message: String {
        switch self {
        case .connectionTimeout: return "连接超时"
        case .commandTimeout: return "命令执行超时，远端进程状态未知，可能仍在运行"
        case .connectionFailed: return "SSH 连接失败"
        case .authenticationFailed: return "SSH 认证失败"
        case .hostKeyRejected: return "主机密钥被拒绝"
        case .missingCredential: return "缺少登录凭据"
        case .invalidConfiguration: return "连接配置无效"
        case .outputTooLarge: return "输出超过限制，远端执行结果不完整"
        case .channelInterrupted: return "SSH 通道中断，远端进程状态未知"
        case .outputIncomplete: return "未收到完整执行标记，远端进程状态未知"
        case .commandFailed: return "命令执行失败"
        case .cancelled: return "执行已取消，远端进程状态未知"
        }
    }

    /// 命令已发往远端之后的异常一律视为「远端可能仍在运行」；
    /// 连接/认证类错误发生在发送之前，可以确定远端未执行。
    var remoteMayStillRun: Bool {
        switch self {
        case .commandTimeout, .cancelled, .channelInterrupted,
             .outputIncomplete, .outputTooLarge:
            return true
        case .connectionTimeout, .connectionFailed, .authenticationFailed,
             .hostKeyRejected, .missingCredential, .invalidConfiguration,
             .commandFailed:
            return false
        }
    }
}

enum AIExecLimits {
    static let connectTimeoutCap: TimeInterval = 15
    static let defaultTimeout: TimeInterval = 60
    static let maxTimeout: TimeInterval = 600
    static let defaultOutputLimit = 32 * 1_024
    static let maxOutputLimit = 256 * 1_024
}

protocol AIExecutionTransport: Sendable {
    func execute(_ request: AIExecRequest) async throws -> AIExecResult
}

// MARK: - 包装脚本

enum AIExecScript {
    static func wrap(command: String,
                     stdoutLimit: Int,
                     stderrLimit: Int,
                     token: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")) -> String {
        let outCap = max(1, stdoutLimit)
        let errCap = max(1, stderrLimit)
        return """
        __XT_SCRIPT=$(mktemp 2>/dev/null) || { echo "___XT_\(token)_SETUP_FAIL___"; exit 97; }
        __XT_OUT=$(mktemp 2>/dev/null) || { rm -f "$__XT_SCRIPT"; echo "___XT_\(token)_SETUP_FAIL___"; exit 97; }
        __XT_ERR=$(mktemp 2>/dev/null) || { rm -f "$__XT_SCRIPT" "$__XT_OUT"; echo "___XT_\(token)_SETUP_FAIL___"; exit 97; }
        cat > "$__XT_SCRIPT" <<'___XT_CMD_\(token)___'
        \(command)
        ___XT_CMD_\(token)___
        sh "$__XT_SCRIPT" >"$__XT_OUT" 2>"$__XT_ERR"
        __XT_CODE=$?
        __XT_OUT_SIZE=$(wc -c < "$__XT_OUT" 2>/dev/null || echo 0)
        __XT_ERR_SIZE=$(wc -c < "$__XT_ERR" 2>/dev/null || echo 0)
        echo "___XT_\(token)_OUT_BEGIN___"
        # 安全加固：命令可读取自身脚本文件（$0）获知随机 token 并伪造标记，
        # 因此在回显前把所有标记前缀中和掉，标记只能由外层包装脚本产生。
        if command -v sed >/dev/null 2>&1; then
            LC_ALL=C sed -e 's/___XT_/___XT_REDACTED_/g' "$__XT_OUT" 2>/dev/null | head -c \(outCap)
        else
            head -c \(outCap) "$__XT_OUT" 2>/dev/null
        fi
        echo ""
        echo "___XT_\(token)_OUT_END___"
        echo "___XT_\(token)_ERR_BEGIN___"
        if command -v sed >/dev/null 2>&1; then
            LC_ALL=C sed -e 's/___XT_/___XT_REDACTED_/g' "$__XT_ERR" 2>/dev/null | head -c \(errCap)
        else
            head -c \(errCap) "$__XT_ERR" 2>/dev/null
        fi
        echo ""
        echo "___XT_\(token)_ERR_END___"
        echo "___XT_\(token)_EXIT:${__XT_CODE}___"
        echo "___XT_\(token)_SIZE:${__XT_OUT_SIZE}:${__XT_ERR_SIZE}___"
        rm -f "$__XT_SCRIPT" "$__XT_OUT" "$__XT_ERR"
        """
    }

    struct Parsed {
        var stdout = ""
        var stderr = ""
        var exitCode: Int = -1
        var stdoutSize = 0
        var stderrSize = 0
        var sawExitMarker = false
        var sawSizeMarker = false
        var markersComplete = false
    }

    static func parse(_ text: String, token: String,
                      stdoutLimit: Int, stderrLimit: Int) -> Parsed {
        var parsed = Parsed()
        let outBegin = "___XT_\(token)_OUT_BEGIN___"
        let outEnd = "___XT_\(token)_OUT_END___"
        let errBegin = "___XT_\(token)_ERR_BEGIN___"
        let errEnd = "___XT_\(token)_ERR_END___"

        guard let outBeginRange = text.range(of: outBegin),
              let outEndRange = text.range(of: outEnd, range: outBeginRange.upperBound..<text.endIndex),
              let errBeginRange = text.range(of: errBegin, range: outEndRange.upperBound..<text.endIndex),
              let errEndRange = text.range(of: errEnd, range: errBeginRange.upperBound..<text.endIndex) else {
            return parsed
        }
        parsed.stdout = clean(String(text[outBeginRange.upperBound..<outEndRange.lowerBound]))
        parsed.stderr = clean(String(text[errBeginRange.upperBound..<errEndRange.lowerBound]))

        let tail = text[errEndRange.upperBound...]
        for line in tail.split(separator: "\n") {
            let value = line.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("___XT_\(token)_EXIT:"),
               let code = Int(value
                   .replacingOccurrences(of: "___XT_\(token)_EXIT:", with: "")
                   .replacingOccurrences(of: "___", with: "")
                   .trimmingCharacters(in: .whitespaces)) {
                parsed.exitCode = code
                parsed.sawExitMarker = true
            }
            if value.hasPrefix("___XT_\(token)_SIZE:") {
                let body = value
                    .replacingOccurrences(of: "___XT_\(token)_SIZE:", with: "")
                    .replacingOccurrences(of: "___", with: "")
                let parts = body.split(separator: ":").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                if parts.count == 2 {
                    parsed.stdoutSize = Int(parts[0]) ?? 0
                    parsed.stderrSize = Int(parts[1]) ?? 0
                    parsed.sawSizeMarker = true
                }
            }
        }
        // 必须同时拿到退出码与大小标记：只收到一半的尾流不能当作完整执行
        parsed.markersComplete = parsed.sawExitMarker && parsed.sawSizeMarker
        return parsed
    }

    /// 去掉包装脚本为分隔追加的尾随换行，并清理被截断的半个 UTF-8 字符。
    private static func clean(_ raw: String) -> String {
        var text = raw
        if text.hasSuffix("\n") { text.removeLast() }
        if text.hasSuffix("\r") { text.removeLast() }
        // String(decoding:) 已用替换字符处理非法序列；去掉尾部的替换字符
        while text.hasSuffix("\u{FFFD}") { text.removeLast() }
        return text
    }
}

// MARK: - 真实 SSH 执行通道

struct SSHExecTransport: AIExecutionTransport {

    func execute(_ request: AIExecRequest) async throws -> AIExecResult {
        let started = Date()
        try Task.checkCancellation()

        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let stdoutLimit = min(max(1_024, request.stdoutLimit), AIExecLimits.maxOutputLimit)
        let stderrLimit = min(max(1_024, request.stderrLimit), AIExecLimits.maxOutputLimit)
        let script = AIExecScript.wrap(command: request.command,
                                       stdoutLimit: stdoutLimit,
                                       stderrLimit: stderrLimit,
                                       token: token)

        var config = request.target.config
        config.connectTimeoutSeconds = Int(min(
            AIExecLimits.connectTimeoutCap,
            max(3, request.target.config.connectTimeoutSeconds > 0
                ? Double(request.target.config.connectTimeoutSeconds)
                : AIExecLimits.connectTimeoutCap)
        ))
        let hop = SSHHop(config: config,
                         credentials: request.target.credentials,
                         hostKeyDecider: request.target.hostKeyDecider)

        let connection: SSHConnection
        do {
            connection = try await SSHConnectionFactory.connect(
                target: hop,
                plan: cappedPlan(request.target.jumpPlan)
            )
        } catch {
            throw mapConnectionError(error)
        }
        let box = ExecConnectionBox(connection)

        let buffer: ByteBuffer
        do {
            buffer = try await withAIExecTimeout(seconds: request.timeout) {
                try await box.connection.client.executeCommand(
                    script,
                    maxResponseSize: stdoutLimit + stderrLimit + 8_192
                )
            }
        } catch {
            await connection.close()
            if error is CancellationError { throw AIExecutionError.cancelled }
            if error as? AIExecutionError == .commandTimeout {
                throw AIExecutionError.commandTimeout
            }
            throw mapCommandError(error)
        }
        await connection.close()
        // 取消发生在命令返回之后时也要给出统一语义（不把取消当成普通失败）
        if Task.isCancelled { throw AIExecutionError.cancelled }

        let text = String(decoding: buffer.readableBytesView, as: UTF8.self)
        let parsed = AIExecScript.parse(text, token: token,
                                        stdoutLimit: stdoutLimit,
                                        stderrLimit: stderrLimit)
        guard parsed.markersComplete else {
            // 命令已发出但没有完整退出标记：无法确认远端是否仍在执行
            throw AIExecutionError.outputIncomplete
        }
        return AIExecResult(
            exitCode: parsed.exitCode,
            stdout: parsed.stdout,
            stderr: parsed.stderr,
            stdoutTruncated: parsed.stdoutSize > stdoutLimit,
            stderrTruncated: parsed.stderrSize > stderrLimit,
            duration: Date().timeIntervalSince(started),
            markersComplete: true
        )
    }

    // MARK: 内部

    private func cappedPlan(_ plan: SSHJumpPlan) -> SSHJumpPlan {
        switch plan {
        case .direct:
            return .direct
        case .broken(let reason):
            return .broken(reason)
        case .via(let hops):
            return .via(hops.map { hop in
                var config = hop.config
                config.connectTimeoutSeconds = Int(min(
                    AIExecLimits.connectTimeoutCap,
                    max(3, Double(config.connectTimeoutSeconds))
                ))
                return SSHHop(config: config,
                              credentials: hop.credentials,
                              hostKeyDecider: hop.hostKeyDecider)
            })
        }
    }

    private func mapConnectionError(_ error: Error) -> AIExecutionError {
        if error is HostKeyRejected { return .hostKeyRejected }
        if let factoryError = error as? SSHConnectionFactoryError {
            switch factoryError {
            case .brokenChain:
                return .invalidConfiguration
            case .missingHopCredential:
                return .missingCredential
            case .hopFailed(_, let underlying):
                if underlying is HostKeyRejected { return .hostKeyRejected }
                if isAuthenticationError(underlying) { return .authenticationFailed }
                return .connectionFailed
            }
        }
        if isAuthenticationError(error) { return .authenticationFailed }
        if error.localizedDescription.lowercased().contains("timeout") {
            return .connectionTimeout
        }
        return .connectionFailed
    }

    private func mapCommandError(_ error: Error) -> AIExecutionError {
        if let execError = error as? AIExecutionError { return execError }
        if let citadelError = error as? CitadelError {
            switch citadelError {
            case .commandOutputTooLarge:
                return .outputTooLarge
            default:
                break
            }
        }
        if let failed = error as? SSHClient.CommandFailed {
            // 命令已发出但没有拿到包装脚本的退出标记，远端状态无法确认
            _ = failed
            return .channelInterrupted
        }
        if error.localizedDescription.lowercased().contains("timeout") {
            return .commandTimeout
        }
        // 兜底：命令发出后的任何异常都不能断言远端已终止
        return .channelInterrupted
    }

    private func isAuthenticationError(_ error: Error) -> Bool {
        let text = String(describing: error).lowercased()
        return text.contains("auth") || text.contains("password") || text.contains("permission denied")
    }
}

/// SSHConnection 非 Sendable；执行期间只由一个任务串行持有。
private final class ExecConnectionBox: @unchecked Sendable {
    let connection: SSHConnection
    init(_ connection: SSHConnection) { self.connection = connection }
}

private final class ExecTimeoutGate<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var finished = false

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resolve(_ result: Result<T, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// 与探针一致的竞速语义：远端命令可能不响应取消，超时后丢弃迟到结果。
func withAIExecTimeout<T: Sendable>(
    seconds: TimeInterval,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let gate = ExecTimeoutGate(continuation)
        let task = Task {
            do {
                gate.resolve(.success(try await operation()))
            } catch {
                gate.resolve(.failure(error))
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(max(1, seconds)))
            gate.resolve(.failure(AIExecutionError.commandTimeout))
            task.cancel()
        }
    }
}
