import Foundation

/// 远端身份纯函数校验：无 IO、无状态，便于单元测试。
enum ServerIdentityVerifier {

    /// 附加时可信度：Host Key + machine-id 为强信号；辅助信息缺失降级。
    static func attachmentConfidence(_ identity: ServerIdentitySignals) -> ServerIdentityConfidence {
        if identity.hostKeyFingerprint == nil && identity.machineIDHash == nil {
            return .low
        }
        if identity.hostKeyFingerprint == nil || identity.machineIDHash == nil {
            return .degraded
        }
        if identity.hostname == nil || identity.systemName == nil
            || identity.kernelRelease == nil || identity.bootTime == nil {
            return .degraded
        }
        return .strong
    }

    /// 绑定时基线 vs 当前信号。
    /// 明确冲突优先于降级；缺失只降级，不判冲突。
    static func verify(baseline: ServerIdentitySignals,
                       current: ServerIdentitySignals) -> ServerIdentityVerdict {
        if let base = baseline.hostKeyFingerprint,
           let now = current.hostKeyFingerprint,
           base != now {
            return .conflict(.hostKeyChanged)
        }
        if let base = baseline.machineIDHash,
           let now = current.machineIDHash,
           base != now {
            return .conflict(.machineIDChanged)
        }
        if let base = baseline.hostname, let now = current.hostname, base != now {
            return .conflict(.hostnameChanged)
        }
        if let base = baseline.systemName, let now = current.systemName, base != now {
            return .conflict(.osChanged)
        }
        if let base = baseline.kernelRelease, let now = current.kernelRelease, base != now {
            return .conflict(.kernelChanged)
        }
        if let base = baseline.bootTime, let now = current.bootTime, base != now {
            return .conflict(.bootTimeChanged)
        }

        if current.hostKeyFingerprint == nil && current.machineIDHash == nil {
            return .lowConfidence
        }

        var reasons: Set<ServerIdentityDegradedReason> = []
        if current.hostKeyFingerprint == nil { reasons.insert(.hostKeyUnavailable) }
        if current.machineIDHash == nil { reasons.insert(.machineIDUnavailable) }
        if current.hostname == nil || current.systemName == nil
            || current.kernelRelease == nil || current.bootTime == nil {
            reasons.insert(.auxiliaryIncomplete)
        }
        if !reasons.isEmpty {
            return .degraded(reasons)
        }
        return .strong
    }
}
