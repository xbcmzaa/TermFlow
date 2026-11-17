import Foundation
import CryptoKit
import Citadel
import NIOCore

// MARK: - 固定命令白名单

/// 探针命令必须全部来自该常量；不接受用户或 AI 输入。
enum AIProbeCommand {
    static func script(for group: ProbeFieldGroup) -> String {
        switch group {
        case .identity:
            return """
            sh -c '
              echo ___XT_PROBE_ID_HOST___
              hostname 2>/dev/null
              echo ___XT_PROBE_ID_UNAME___
              uname -srm 2>/dev/null
              echo ___XT_PROBE_ID_BOOT___
              uptime -s 2>/dev/null
              echo ___XT_PROBE_ID_MACHINE___
              cat /etc/machine-id 2>/dev/null | head -n 1
              echo ___XT_PROBE_ID_END___
            '
            """
        case .failedUnits:
            return """
            sh -c '
              if command -v systemctl >/dev/null 2>&1; then
                echo ___XT_PROBE_SYSTEMD_BEGIN___
                systemctl --failed --no-legend --no-pager 2>&1
                echo ___XT_PROBE_SYSTEMD_EXIT:$?___
                echo ___XT_PROBE_SYSTEMD_END___
              else
                echo ___XT_PROBE_SYSTEMD_UNAVAILABLE___
              fi
            '
            """
        }
    }
}

// MARK: - 探针限制策略

enum AIProbeLimits {
    static let connectTimeoutCap: TimeInterval = 5
    static let commandTimeoutCap: TimeInterval = 5
    static let outputLimit = 64 * 1_024

    /// SSHConnectionFactory 允许 3...300 秒；探针连接最多 5 秒。
    static func connectionTimeout(requested: TimeInterval) -> TimeInterval {
        min(connectTimeoutCap, max(3, requested))
    }
}

enum AIProbeOutputLimiter {
    static func cap(_ text: String, limit: Int) -> (String, Bool) {
        let bytes = text.utf8
        guard bytes.count > limit else { return (text, false) }
        var data = Data(bytes.prefix(limit))
        // 去掉被截断的半个 UTF-8 序列，保证输出字节数不超过上限。
        while !data.isEmpty, String(data: data, encoding: .utf8) == nil {
            data.removeLast()
        }
        return (String(data: data, encoding: .utf8) ?? "", true)
    }
}

// MARK: - 输出解析

enum AIProbeOutputParser {

    static func parseIdentity(_ text: String, truncated: Bool = false) -> ProbeHostIdentity? {
        let hostname = section(text, begin: "___XT_PROBE_ID_HOST___", end: "___XT_PROBE_ID_UNAME___")
        let uname = section(text, begin: "___XT_PROBE_ID_UNAME___", end: "___XT_PROBE_ID_BOOT___")
        let boot = section(text, begin: "___XT_PROBE_ID_BOOT___", end: "___XT_PROBE_ID_MACHINE___")
        let machine = section(text, begin: "___XT_PROBE_ID_MACHINE___", end: "___XT_PROBE_ID_END___")

        let unameParts = firstMeaningfulLine(uname)?
            .split(whereSeparator: { $0 == " " || $0 == "\t" })
            .map(String.init) ?? []
        let systemName = unameParts.indices.contains(0) ? unameParts[0] : nil
        let kernel = unameParts.indices.contains(1) ? unameParts[1] : nil
        let arch = unameParts.indices.contains(2) ? unameParts[2] : nil
        let host = firstMeaningfulLine(hostname)
        let bootTime = firstMeaningfulLine(boot)
        // 截断可能切掉 machine-id 尾部；此时不生成可能错误的哈希。
        let machineIDHash = truncated ? nil : firstMeaningfulLine(machine).map(hashMachineID)

        guard host != nil || systemName != nil || kernel != nil
                || bootTime != nil || machineIDHash != nil else {
            return nil
        }
        return ProbeHostIdentity(
            hostname: host,
            systemName: systemName,
            kernelRelease: kernel,
            arch: arch,
            bootTime: bootTime,
            machineIDHash: machineIDHash
        )
    }

    static func parseFailedUnits(_ text: String) -> ProbeFailedUnitsResult? {
        if text.contains("___XT_PROBE_SYSTEMD_UNAVAILABLE___") {
            return ProbeFailedUnitsResult(
                status: .unsupported,
                units: [],
                message: "systemctl 不可用或非 systemd 主机"
            )
        }
        guard text.contains("___XT_PROBE_SYSTEMD_BEGIN___"),
              text.contains("___XT_PROBE_SYSTEMD_END___") else {
            let lower = text.lowercased()
            if lower.contains("command not found") || lower.contains("not found") {
                return ProbeFailedUnitsResult(
                    status: .unsupported,
                    units: [],
                    message: "systemctl 不可用"
                )
            }
            return ProbeFailedUnitsResult(
                status: .failed,
                units: [],
                message: "systemctl 输出不完整"
            )
        }

        let body = section(
            text,
            begin: "___XT_PROBE_SYSTEMD_BEGIN___",
            end: "___XT_PROBE_SYSTEMD_EXIT:"
        ) ?? ""
        let exitLine = lineContaining("___XT_PROBE_SYSTEMD_EXIT:", in: text)
        let exitCode = exitLine
            .flatMap { Int($0.replacingOccurrences(of: "___XT_PROBE_SYSTEMD_EXIT:", with: "")
                .replacingOccurrences(of: "___", with: "")
                .trimmingCharacters(in: .whitespaces)) }

        let lower = body.lowercased()
        let message = body
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
            .map { String($0.prefix(200)) }

        if lower.contains("permission denied") || lower.contains("access denied") {
            return ProbeFailedUnitsResult(status: .permissionDenied, units: [], message: message)
        }
        if lower.contains("failed to connect to bus") {
            return ProbeFailedUnitsResult(status: .failed, units: [], message: message)
        }
        if let exitCode, exitCode != 0 {
            return ProbeFailedUnitsResult(status: .failed, units: [], message: message)
        }
        guard exitCode != nil else {
            return ProbeFailedUnitsResult(status: .failed, units: [], message: "systemctl 退出码缺失")
        }

        let units = body
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return ProbeFailedUnitsResult(status: .available, units: units, message: nil)
    }

    private static func section(_ text: String, begin: String, end: String) -> String? {
        guard let beginRange = text.range(of: begin) else { return nil }
        let rest = text[beginRange.upperBound...]
        guard let endRange = rest.range(of: end) else { return String(rest) }
        return String(rest[..<endRange.lowerBound])
    }

    private static func lineContaining(_ marker: String, in text: String) -> String? {
        text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.contains(marker) }
    }

    private static func firstMeaningfulLine(_ text: String?) -> String? {
        guard let text else { return nil }
        return text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }

    private static func hashMachineID(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - 独立 SSH 探针传输

/// 每次探针建立独立 SSH 连接，只执行白名单中的固定命令；
/// 不写用户 PTY、不触碰 MonitorSession。
struct SSHProbeTransport: AIProbeTransport {

    func fetch(_ request: AIProbeRequest) async -> AIProbeRawOutcome {
        let started = Date()
        var outcome = AIProbeRawOutcome()

        // 从本次握手的 TOFU 挑战中捕获目标主机公钥指纹。
        // 该挑战由 NIOSSH 在 validateHostKey 阶段用真实服务器公钥构造，
        // 不读取配置、地址或 known_hosts 历史值。
        let hostKeyCapture = ProbeHostKeyCapture()
        let originalDecider = request.hostKeyDecider
        let target = SSHHop(
            config: cappedConfig(request.config, timeout: request.connectTimeout),
            credentials: request.credentials,
            hostKeyDecider: { challenge in
                hostKeyCapture.record(challenge)
                return await originalDecider(challenge)
            }
        )
        let plan = cappedPlan(request.jumpPlan, timeout: request.connectTimeout)

        let connection: SSHConnection
        do {
            connection = try await SSHConnectionFactory.connect(target: target, plan: plan)
        } catch {
            let mapped = mapConnectionError(error)
            for group in request.groups {
                outcome.errors[group] = mapped
            }
            outcome.hostKeyFingerprint = hostKeyCapture.value?.fingerprint
            outcome.hostKeyKeyType = hostKeyCapture.value?.keyType
            outcome.duration = Date().timeIntervalSince(started)
            return outcome
        }
        let connectionBox = ProbeConnectionBox(connection)

        for group in ProbeFieldGroup.allCases where request.groups.contains(group) {
            do {
                let buffer = try await withProbeTimeout(seconds: request.commandTimeout) {
                    try await connectionBox.connection.client.executeCommand(
                        AIProbeCommand.script(for: group)
                    )
                }
                let raw = String(buffer: buffer)
                let (text, truncated) = AIProbeOutputLimiter.cap(raw, limit: request.outputLimit)
                outcome.outputs[group] = text
                outcome.capturedAt[group] = Date()
                outcome.truncated = outcome.truncated || truncated
            } catch {
                outcome.errors[group] = mapCommandError(error)
            }
        }

        await connection.close()
        outcome.hostKeyFingerprint = hostKeyCapture.value?.fingerprint
        outcome.hostKeyKeyType = hostKeyCapture.value?.keyType
        outcome.duration = Date().timeIntervalSince(started)
        return outcome
    }

    // MARK: 连接隔离与超时

    private func cappedConfig(_ config: SessionConfig, timeout: TimeInterval) -> SessionConfig {
        var copy = config
        // SSHConnectionFactory 的 connectTimeoutSeconds 允许范围是 3...300；
        // 探针连接限制在最多 5 秒，避免占用资源。
        copy.connectTimeoutSeconds = Int(AIProbeLimits.connectionTimeout(requested: timeout))
        return copy
    }

    private func cappedPlan(_ plan: SSHJumpPlan, timeout: TimeInterval) -> SSHJumpPlan {
        switch plan {
        case .direct:
            return .direct
        case .broken(let reason):
            return .broken(reason)
        case .via(let hops):
            return .via(hops.map { hop in
                SSHHop(
                    config: cappedConfig(hop.config, timeout: timeout),
                    credentials: hop.credentials,
                    hostKeyDecider: hop.hostKeyDecider
                )
            })
        }
    }

    // MARK: 错误映射

    private func mapConnectionError(_ error: Error) -> AIProbeError {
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

    private func mapCommandError(_ error: Error) -> AIProbeError {
        if let probeError = error as? AIProbeError { return probeError }
        if error.localizedDescription.lowercased().contains("timeout") {
            return .commandTimeout
        }
        return .commandFailed
    }

    private func isAuthenticationError(_ error: Error) -> Bool {
        let text = String(describing: error).lowercased()
        return text.contains("auth") || text.contains("password") || text.contains("permission denied")
    }
}

// MARK: - 单命令超时竞速

/// 仅在本次探针内使用的连接盒子：SSHConnection 本身不 Sendable，
/// 但探针命令严格串行，且连接只由本次 fetch 持有，不存在并发访问。
private final class ProbeConnectionBox: @unchecked Sendable {
    let connection: SSHConnection

    init(_ connection: SSHConnection) {
        self.connection = connection
    }
}

/// 捕获本次 SSH 握手实际下发的 Host Key 挑战（NIO 回调线程 → 探针线程）。
private final class ProbeHostKeyCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var challenge: HostKeyChallenge?

    func record(_ challenge: HostKeyChallenge) {
        lock.lock()
        self.challenge = challenge
        lock.unlock()
    }

    var value: HostKeyChallenge? {
        lock.lock()
        defer { lock.unlock() }
        return challenge
    }
}

/// 与 MonitorSession 相同的竞速语义：executeCommand 可能不响应取消，
/// 因此用 continuation 竞速，超时后丢弃迟到结果，不让任务组等待挂死任务。
private final class ProbeTimeoutGate<T: Sendable>: @unchecked Sendable {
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

func withProbeTimeout<T: Sendable>(
    seconds: TimeInterval,
    _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await withCheckedThrowingContinuation { continuation in
        let gate = ProbeTimeoutGate(continuation)
        let task = Task {
            do {
                gate.resolve(.success(try await operation()))
            } catch {
                gate.resolve(.failure(error))
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            gate.resolve(.failure(AIProbeError.commandTimeout))
            task.cancel()
        }
    }
}
