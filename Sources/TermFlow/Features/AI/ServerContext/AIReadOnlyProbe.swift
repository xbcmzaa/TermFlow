import Foundation

/// 独立只读探针入口。
/// 负责限流、single-flight、字段组合并；不写 MonitorSession，不触碰用户终端。
actor AIReadOnlyProbe {

    private struct CacheEntry {
        var outputs: [ProbeFieldGroup: String]
        var capturedAt: [ProbeFieldGroup: Date]
        var truncated: Bool
        var hostKeyFingerprint: String?
        var hostKeyKeyType: String?
    }

    private struct InFlight {
        let groups: Set<ProbeFieldGroup>
        let task: Task<AIProbeRawOutcome, Never>
    }

    private let transport: any AIProbeTransport
    private let minimumInterval: TimeInterval
    private var cache: [UUID: CacheEntry] = [:]
    private var inFlight: [UUID: InFlight] = [:]
    private var lastAttempt: [UUID: Date] = [:]

    init(transport: any AIProbeTransport = SSHProbeTransport(),
         minimumInterval: TimeInterval = 5) {
        self.transport = transport
        self.minimumInterval = minimumInterval
    }

    /// 只请求调用方明确给出的字段组；调用方负责根据监控快照判断缺失/过期。
    /// 同一配置 5 秒内只允许一次新探测；已缓存字段不会重复采集。
    func probe(groups: Set<ProbeFieldGroup>,
               config: SessionConfig,
               credentials: TerminalSession.Credentials,
               hostKeyDecider: @Sendable @escaping (HostKeyChallenge) async -> Bool,
               jumpPlan: SSHJumpPlan) async -> AIProbeSnapshot {
        let requested = groups
        guard !requested.isEmpty else {
            return AIProbeSnapshot(
                configID: config.id, groups: [], identity: nil, failedUnits: nil,
                errors: [:], groupCapturedAt: [:], duration: 0, truncated: false,
                hostKeyFingerprint: nil, hostKeyKeyType: nil
            )
        }

        let now = Date()
        let existingCache = cache[config.id]
        var cachedOutputs: [ProbeFieldGroup: String] = [:]
        var cachedTimes: [ProbeFieldGroup: Date] = [:]
        if let existingCache {
            for group in requested {
                guard let date = existingCache.capturedAt[group],
                      now.timeIntervalSince(date) <= minimumInterval,
                      let text = existingCache.outputs[group] else { continue }
                cachedOutputs[group] = text
                cachedTimes[group] = date
            }
        }
        let needed = requested.subtracting(cachedOutputs.keys)
        if needed.isEmpty {
            return makeSnapshot(
                configID: config.id,
                requested: requested,
                outputs: cachedOutputs,
                errors: [:],
                capturedAt: cachedTimes,
                duration: 0,
                truncated: existingCache?.truncated ?? false,
                hostKeyFingerprint: existingCache?.hostKeyFingerprint,
                hostKeyKeyType: existingCache?.hostKeyKeyType
            )
        }

        if let flight = inFlight[config.id] {
            let raw = await flight.task.value
            var outputs = cachedOutputs
            var times = cachedTimes
            var errors: [ProbeFieldGroup: AIProbeError] = [:]
            var duration = raw.duration
            var truncated = raw.truncated
            var fingerprint = raw.hostKeyFingerprint ?? existingCache?.hostKeyFingerprint
            var keyType = raw.hostKeyKeyType ?? existingCache?.hostKeyKeyType
            absorb(raw, outputs: &outputs, times: &times, errors: &errors)

            // 进行中的探测可能只覆盖了另一组字段；
            // 同一次调用内补采尚未覆盖的部分，避免把缺失误判为解析失败。
            let stillNeeded = needed.subtracting(flight.groups)
            if !stillNeeded.isEmpty {
                let followUp = AIProbeRequest(
                    configID: config.id,
                    groups: stillNeeded,
                    config: config,
                    credentials: credentials,
                    hostKeyDecider: hostKeyDecider,
                    jumpPlan: jumpPlan,
                    connectTimeout: AIProbeLimits.connectTimeoutCap,
                    commandTimeout: AIProbeLimits.commandTimeoutCap,
                    outputLimit: AIProbeLimits.outputLimit
                )
                let extra = await transport.fetch(followUp)
                absorb(extra, outputs: &outputs, times: &times, errors: &errors)
                duration += extra.duration
                truncated = truncated || extra.truncated
                fingerprint = extra.hostKeyFingerprint ?? fingerprint
                keyType = extra.hostKeyKeyType ?? keyType
            }

            if !outputs.isEmpty {
                cache[config.id] = CacheEntry(
                    outputs: outputs,
                    capturedAt: times,
                    truncated: truncated,
                    hostKeyFingerprint: fingerprint,
                    hostKeyKeyType: keyType
                )
            }
            return makeSnapshot(
                configID: config.id, requested: requested,
                outputs: outputs, errors: errors,
                capturedAt: times, duration: duration,
                truncated: truncated,
                hostKeyFingerprint: fingerprint,
                hostKeyKeyType: keyType
            )
        }

        if let last = lastAttempt[config.id],
           now.timeIntervalSince(last) < minimumInterval {
            let retryAfter = minimumInterval - now.timeIntervalSince(last)
            var errors: [ProbeFieldGroup: AIProbeError] = [:]
            for group in requested { errors[group] = .rateLimited(retryAfter: retryAfter) }
            return makeSnapshot(
                configID: config.id, requested: requested,
                outputs: cachedOutputs, errors: errors,
                capturedAt: cachedTimes, duration: 0,
                truncated: existingCache?.truncated ?? false,
                hostKeyFingerprint: existingCache?.hostKeyFingerprint,
                hostKeyKeyType: existingCache?.hostKeyKeyType
            )
        }

        lastAttempt[config.id] = now
        let request = AIProbeRequest(
            configID: config.id,
            groups: needed,
            config: config,
            credentials: credentials,
            hostKeyDecider: hostKeyDecider,
            jumpPlan: jumpPlan,
            connectTimeout: AIProbeLimits.connectTimeoutCap,
            commandTimeout: AIProbeLimits.commandTimeoutCap,
            outputLimit: AIProbeLimits.outputLimit
        )
        let task = Task { await transport.fetch(request) }
        inFlight[config.id] = InFlight(groups: needed, task: task)
        let raw = await task.value
        inFlight[config.id] = nil

        var mergedOutputs = existingCache?.outputs ?? [:]
        var mergedTimes = existingCache?.capturedAt ?? [:]
        var errors: [ProbeFieldGroup: AIProbeError] = [:]
        // 只有本次探针成功返回的字段组才清除错误；
        // 旧缓存即使被保留，也不能掩盖本次失败。
        absorb(raw, outputs: &mergedOutputs, times: &mergedTimes, errors: &errors)
        let mergedTruncated = (existingCache?.truncated ?? false) || raw.truncated
        let fingerprint = raw.hostKeyFingerprint ?? existingCache?.hostKeyFingerprint
        let keyType = raw.hostKeyKeyType ?? existingCache?.hostKeyKeyType
        if !mergedOutputs.isEmpty {
            cache[config.id] = CacheEntry(
                outputs: mergedOutputs,
                capturedAt: mergedTimes,
                truncated: mergedTruncated,
                hostKeyFingerprint: fingerprint,
                hostKeyKeyType: keyType
            )
        }

        return makeSnapshot(
            configID: config.id, requested: requested,
            outputs: mergedOutputs, errors: errors,
            capturedAt: mergedTimes, duration: raw.duration,
            truncated: raw.truncated,
            hostKeyFingerprint: fingerprint,
            hostKeyKeyType: keyType
        )
    }

    /// 合并原始结果：成功组写入输出并清除旧错误，失败组记录错误但不覆盖旧输出。
    private func absorb(_ raw: AIProbeRawOutcome,
                        outputs: inout [ProbeFieldGroup: String],
                        times: inout [ProbeFieldGroup: Date],
                        errors: inout [ProbeFieldGroup: AIProbeError]) {
        for (group, text) in raw.outputs {
            outputs[group] = text
            errors[group] = nil
            if let date = raw.capturedAt[group] { times[group] = date }
        }
        for (group, error) in raw.errors {
            errors[group] = error
        }
    }

    private func makeSnapshot(configID: UUID,
                              requested: Set<ProbeFieldGroup>,
                              outputs: [ProbeFieldGroup: String],
                              errors: [ProbeFieldGroup: AIProbeError],
                              capturedAt: [ProbeFieldGroup: Date],
                              duration: TimeInterval,
                              truncated: Bool,
                              hostKeyFingerprint: String? = nil,
                              hostKeyKeyType: String? = nil) -> AIProbeSnapshot {
        var finalErrors = errors

        var identity: ProbeHostIdentity?
        if requested.contains(.identity) {
            if let text = outputs[.identity] {
                identity = AIProbeOutputParser.parseIdentity(text, truncated: truncated)
                if identity == nil { finalErrors[.identity] = .invalidOutput }
            } else if finalErrors[.identity] == nil {
                finalErrors[.identity] = .invalidOutput
            }
        }

        var failedUnits: ProbeFailedUnitsResult?
        if requested.contains(.failedUnits) {
            if let text = outputs[.failedUnits] {
                failedUnits = AIProbeOutputParser.parseFailedUnits(text)
                if failedUnits == nil { finalErrors[.failedUnits] = .invalidOutput }
            } else if let error = finalErrors[.failedUnits] {
                failedUnits = ProbeFailedUnitsResult(
                    status: error == .commandTimeout ? .timeout : .failed,
                    units: [],
                    message: errorMessage(error)
                )
            } else {
                finalErrors[.failedUnits] = .invalidOutput
            }
        }

        return AIProbeSnapshot(
            configID: configID,
            groups: requested,
            identity: identity,
            failedUnits: failedUnits,
            errors: finalErrors,
            groupCapturedAt: capturedAt.filter { requested.contains($0.key) },
            duration: duration,
            truncated: truncated,
            hostKeyFingerprint: hostKeyFingerprint,
            hostKeyKeyType: hostKeyKeyType
        )
    }

    private func errorMessage(_ error: AIProbeError) -> String {
        switch error {
        case .connectionTimeout: return "连接超时"
        case .commandTimeout: return "命令超时"
        case .connectionFailed: return "连接失败"
        case .authenticationFailed: return "认证失败"
        case .hostKeyRejected: return "主机密钥被拒绝"
        case .missingCredential: return "缺少凭据"
        case .invalidConfiguration: return "连接配置无效"
        case .rateLimited(let retryAfter): return "触发限流，请 \(Int(ceil(retryAfter))) 秒后重试"
        case .invalidOutput: return "输出无法解析"
        case .commandFailed: return "命令执行失败"
        }
    }
}
