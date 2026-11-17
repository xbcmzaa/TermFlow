import Testing
import Foundation
import CryptoKit
@testable import TermFlow

private actor MockProbeTransport: AIProbeTransport {    private(set) var requests: [AIProbeRequest] = []
    private let delay: Duration
    private let builder: @Sendable (AIProbeRequest) -> AIProbeRawOutcome

    init(delay: Duration = .zero,
         builder: @escaping @Sendable (AIProbeRequest) -> AIProbeRawOutcome) {
        self.delay = delay
        self.builder = builder
    }

    func fetch(_ request: AIProbeRequest) async -> AIProbeRawOutcome {
        requests.append(request)
        if delay != .zero {
            try? await Task.sleep(for: delay)
        }
        return builder(request)
    }

    func callCount() -> Int { requests.count }
    func lastRequestGroups() -> Set<ProbeFieldGroup>? { requests.last?.groups }
}

private actor ScriptedProbeTransport: AIProbeTransport {
    private var outcomes: [AIProbeRawOutcome]
    private(set) var calls = 0

    init(_ outcomes: [AIProbeRawOutcome]) {
        self.outcomes = outcomes
    }

    func fetch(_ request: AIProbeRequest) async -> AIProbeRawOutcome {
        defer { calls += 1 }
        guard !outcomes.isEmpty else { return AIProbeRawOutcome() }
        return outcomes.removeFirst()
    }
}

@MainActor
struct AIReadOnlyProbeTests {

    private func makeConfig() -> SessionConfig {
        var config = SessionConfig()
        config.name = "probe-test"
        config.host = "192.0.2.20"
        config.username = "tester"
        return config
    }

    private nonisolated func identityOutput(hostname: String = "web-01",
                                uname: String = "Linux 6.8.0 x86_64",
                                boot: String = "2026-01-01 10:00:00",
                                machineID: String = "machine-abc") -> String {
        """
        ___XT_PROBE_ID_HOST___
        \(hostname)
        ___XT_PROBE_ID_UNAME___
        \(uname)
        ___XT_PROBE_ID_BOOT___
        \(boot)
        ___XT_PROBE_ID_MACHINE___
        \(machineID)
        ___XT_PROBE_ID_END___
        """
    }

    private nonisolated func failedUnitsOutput(units: [String], exit: Int = 0) -> String {
        """
        ___XT_PROBE_SYSTEMD_BEGIN___
        \(units.joined(separator: "\n"))
        ___XT_PROBE_SYSTEMD_EXIT:\(exit)___
        ___XT_PROBE_SYSTEMD_END___
        """
    }

    private nonisolated func rawIdentity(_ request: AIProbeRequest) -> AIProbeRawOutcome {
        var outcome = AIProbeRawOutcome()
        if request.groups.contains(.identity) {
            outcome.outputs[.identity] = identityOutput()
            outcome.capturedAt[.identity] = Date()
        }
        if request.groups.contains(.failedUnits) {
            outcome.outputs[.failedUnits] = failedUnitsOutput(units: [])
            outcome.capturedAt[.failedUnits] = Date()
        }
        return outcome
    }

    // MARK: 解析

    @Test("解析主机身份，machine-id 只输出本地哈希")
    func parsesIdentityAndHashesMachineID() throws {
        let identity = try #require(AIProbeOutputParser.parseIdentity(identityOutput()))
        #expect(identity.hostname == "web-01")
        #expect(identity.systemName == "Linux")
        #expect(identity.kernelRelease == "6.8.0")
        #expect(identity.arch == "x86_64")
        #expect(identity.bootTime == "2026-01-01 10:00:00")

        let expected = SHA256.hash(data: Data("machine-abc".utf8))
            .map { String(format: "%02x", $0) }.joined()
        #expect(identity.machineIDHash == expected)
        #expect(identity.machineIDHash != "machine-abc")

        let truncated = try #require(
            AIProbeOutputParser.parseIdentity(identityOutput(), truncated: true)
        )
        #expect(truncated.hostname == "web-01")
        #expect(truncated.machineIDHash == nil, "截断输出不得生成可能错误的 machine-id 哈希")
    }

    @Test("systemctl 成功、空、不可用、权限、失败、超时状态区分")
    func parsesFailedUnitsStates() {
        let zero = AIProbeOutputParser.parseFailedUnits(failedUnitsOutput(units: []))
        #expect(zero?.status == .available)
        #expect(zero?.units.isEmpty == true)

        let two = AIProbeOutputParser.parseFailedUnits(
            failedUnitsOutput(units: ["nginx.service loaded failed failed", "redis.service loaded failed failed"])
        )
        #expect(two?.status == .available)
        #expect(two?.units.count == 2)

        let unavailable = AIProbeOutputParser.parseFailedUnits("___XT_PROBE_SYSTEMD_UNAVAILABLE___")
        #expect(unavailable?.status == .unsupported)
        #expect(unavailable?.units.isEmpty == true)

        let denied = AIProbeOutputParser.parseFailedUnits("""
        ___XT_PROBE_SYSTEMD_BEGIN___
        Access denied
        ___XT_PROBE_SYSTEMD_EXIT:1___
        ___XT_PROBE_SYSTEMD_END___
        """)
        #expect(denied?.status == .permissionDenied)

        let failed = AIProbeOutputParser.parseFailedUnits("""
        ___XT_PROBE_SYSTEMD_BEGIN___
        Failed to connect to bus
        ___XT_PROBE_SYSTEMD_EXIT:1___
        ___XT_PROBE_SYSTEMD_END___
        """)
        #expect(failed?.status == .failed)

        let incomplete = AIProbeOutputParser.parseFailedUnits("garbage")
        #expect(incomplete?.status == .failed)
    }

    // MARK: 探针行为

    @Test("只请求给定字段组，不额外采集")
    func requestsOnlyGivenGroups() async {
        let mock = MockProbeTransport { rawIdentity($0) }
        let probe = AIReadOnlyProbe(transport: mock, minimumInterval: 0)
        let config = makeConfig()

        _ = await probe.probe(
            groups: [.identity], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        let firstGroups = await mock.lastRequestGroups()
        #expect(firstGroups == [.identity])

        _ = await probe.probe(
            groups: [.failedUnits], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        let secondGroups = await mock.lastRequestGroups()
        #expect(secondGroups == [.failedUnits])
    }

    @Test("探针结果固定标记为 independent_probe")
    func snapshotIsMarkedIndependentProbe() async {
        let mock = MockProbeTransport { rawIdentity($0) }
        let probe = AIReadOnlyProbe(transport: mock, minimumInterval: 0)

        let snapshot = await probe.probe(
            groups: [.identity], config: makeConfig(),
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        #expect(snapshot.source == .independentProbe)
        #expect(snapshot.source.rawValue == "independent_probe")
    }

    @Test("并发不同字段组：复用在途结果并补齐缺失组")
    func singleFlightCoversDifferentGroups() async {
        let mock = MockProbeTransport(delay: .milliseconds(100)) { request in
            var outcome = AIProbeRawOutcome()
            if request.groups.contains(.identity) {
                outcome.outputs[.identity] = identityOutput()
                outcome.capturedAt[.identity] = Date()
            }
            if request.groups.contains(.failedUnits) {
                outcome.outputs[.failedUnits] = failedUnitsOutput(units: [])
                outcome.capturedAt[.failedUnits] = Date()
            }
            return outcome
        }
        let probe = AIReadOnlyProbe(transport: mock, minimumInterval: 0)
        let config = makeConfig()

        async let identityOnly = probe.probe(
            groups: [.identity], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        async let unitsOnly = probe.probe(
            groups: [.failedUnits], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        let identityResult = await identityOnly
        let unitsResult = await unitsOnly

        #expect(identityResult.identity?.hostname == "web-01")
        #expect(unitsResult.failedUnits?.status == .available)
        #expect(unitsResult.errors[.failedUnits] == nil)
        let count = await mock.callCount()
        #expect(count == 2, "在途结果不含所需字段组时应补采一次")
    }

    @Test("同一配置的缓存字段不重复探测")
    func cacheAvoidsRepeatedProbe() async {
        let mock = MockProbeTransport { rawIdentity($0) }
        let probe = AIReadOnlyProbe(transport: mock, minimumInterval: 5)
        let config = makeConfig()

        let first = await probe.probe(
            groups: [.identity], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        #expect(first.identity?.hostname == "web-01")
        let firstCount = await mock.callCount()
        #expect(firstCount == 1)

        let second = await probe.probe(
            groups: [.identity], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        #expect(second.identity?.hostname == "web-01")
        let secondCount = await mock.callCount()
        #expect(secondCount == 1)
    }

    @Test("失败后限流，下一次请求不立刻重复探测")
    func rateLimitsAfterFailure() async {
        let mock = MockProbeTransport { _ in
            var outcome = AIProbeRawOutcome()
            outcome.errors[.identity] = .connectionFailed
            return outcome
        }
        let probe = AIReadOnlyProbe(transport: mock, minimumInterval: 60)
        let config = makeConfig()

        _ = await probe.probe(
            groups: [.identity], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        let second = await probe.probe(
            groups: [.identity], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )

        let count = await mock.callCount()
        #expect(count == 1)
        if case .rateLimited = second.errors[.identity] {
            // expected
        } else {
            Issue.record("第二次请求应被限流，实际为 \(String(describing: second.errors[.identity]))")
        }
        #expect(second.identity == nil)
    }

    @Test("并发请求合并为一次探测（single-flight）")
    func singleFlightMergesConcurrentRequests() async {
        let mock = MockProbeTransport(delay: .milliseconds(100)) { rawIdentity($0) }
        let probe = AIReadOnlyProbe(transport: mock, minimumInterval: 0)
        let config = makeConfig()

        async let first = probe.probe(
            groups: [.identity], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        async let second = probe.probe(
            groups: [.identity], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        let firstResult = await first
        let secondResult = await second
        let results = [firstResult, secondResult]

        let count = await mock.callCount()
        #expect(count == 1)
        #expect(results.allSatisfy { $0.identity?.hostname == "web-01" })
    }

    @Test("部分成功：身份可用，systemctl 超时不被伪装成 0 故障")
    func partialFailureKeepsIdentityAndMarksTimeout() async {
        let mock = MockProbeTransport { request in
            var outcome = AIProbeRawOutcome()
            if request.groups.contains(.identity) {
                outcome.outputs[.identity] = identityOutput()
                outcome.capturedAt[.identity] = Date()
            }
            if request.groups.contains(.failedUnits) {
                outcome.errors[.failedUnits] = .commandTimeout
            }
            return outcome
        }
        let probe = AIReadOnlyProbe(transport: mock, minimumInterval: 0)

        let snapshot = await probe.probe(
            groups: [.identity, .failedUnits], config: makeConfig(),
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )

        #expect(snapshot.identity?.hostname == "web-01")
        #expect(snapshot.failedUnits?.status == .timeout)
        #expect(snapshot.failedUnits?.units.isEmpty == true)
        #expect(snapshot.errors[.failedUnits] == .commandTimeout)
        #expect(snapshot.groups == [.identity, .failedUnits])
    }

    @Test("探针失败保留旧数据与原始采集时间，同时记录失败")
    func failurePreservesPreviousDataAndTimestamp() async {
        let firstCapturedAt = Date(timeIntervalSince1970: 1_700_000_000)
        var success = AIProbeRawOutcome()
        success.outputs[.identity] = identityOutput()
        success.capturedAt[.identity] = firstCapturedAt

        var failure = AIProbeRawOutcome()
        failure.errors[.identity] = .connectionFailed

        let transport = ScriptedProbeTransport([success, failure])
        let probe = AIReadOnlyProbe(transport: transport, minimumInterval: 0)
        let config = makeConfig()

        let first = await probe.probe(
            groups: [.identity], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        let second = await probe.probe(
            groups: [.identity], config: config,
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )

        #expect(first.errors.isEmpty)
        #expect(second.identity?.hostname == "web-01")
        #expect(second.errors[.identity] == .connectionFailed)
        #expect(second.groupCapturedAt[.identity] == firstCapturedAt)
        let calls = await transport.calls
        #expect(calls == 2)
    }

    @Test("空输出不产生伪造身份")
    func emptyOutputDoesNotFabricateIdentity() async {
        let mock = MockProbeTransport { _ in
            var outcome = AIProbeRawOutcome()
            outcome.outputs[.identity] = ""
            outcome.capturedAt[.identity] = Date()
            return outcome
        }
        let probe = AIReadOnlyProbe(transport: mock, minimumInterval: 0)

        let snapshot = await probe.probe(
            groups: [.identity], config: makeConfig(),
            credentials: .password("pw"), hostKeyDecider: { _ in true }, jumpPlan: .direct
        )
        #expect(snapshot.identity == nil)
        #expect(snapshot.errors[.identity] == .invalidOutput)
    }

    // MARK: 命令白名单与限制

    @Test("命令白名单只包含身份和 systemctl 固定片段")
    func whitelistContainsOnlyReadOnlyCommands() {
        let identity = AIProbeCommand.script(for: .identity)
        #expect(identity.contains("hostname"))
        #expect(identity.contains("uname -srm"))
        #expect(identity.contains("uptime -s"))
        #expect(identity.contains("/etc/machine-id"))
        #expect(!identity.contains("systemctl"))
        #expect(!identity.contains("journalctl"))
        #expect(!identity.lowercased().contains("sudo"))

        let systemd = AIProbeCommand.script(for: .failedUnits)
        #expect(systemd.contains("systemctl --failed"))
        #expect(!systemd.contains("journalctl"))
        #expect(!systemd.lowercased().contains("sudo"))
    }

    @Test("输出上限按 UTF-8 字节截断并标记")
    func outputLimiterCapsBytes() {
        let (capped, truncated) = AIProbeOutputLimiter.cap(String(repeating: "测", count: 10), limit: 7)
        #expect(truncated)
        #expect(capped.utf8.count <= 7)

        let (unchanged, notTruncated) = AIProbeOutputLimiter.cap("short", limit: 7)
        #expect(!notTruncated)
        #expect(unchanged == "short")
    }

    @Test("连接超时上限为 5 秒且不低于 3 秒")
    func connectionTimeoutIsCapped() {
        #expect(AIProbeLimits.connectionTimeout(requested: 30) == 5)
        #expect(AIProbeLimits.connectionTimeout(requested: 4) == 4)
        #expect(AIProbeLimits.connectionTimeout(requested: 1) == 3)
    }

    @Test("命令超时竞速返回 commandTimeout")
    func commandTimeoutReturnsProbeError() async {
        do {
            _ = try await withProbeTimeout(seconds: 0.05) {
                try await Task.sleep(for: .seconds(5))
                return "late"
            }
            Issue.record("应触发命令超时")
        } catch let error as AIProbeError {
            #expect(error == .commandTimeout)
        } catch {
            Issue.record("意外错误：\(error)")
        }
    }
}
