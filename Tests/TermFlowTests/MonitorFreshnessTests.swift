import Testing
import Foundation
@testable import TermFlow

/// Phase 6 第一阶段：监控分档新鲜度只读访问器。
/// 不启动采集、不建立 SSH，仅通过 DEBUG 注入采样时刻与指标。
@MainActor
struct MonitorFreshnessTests {

    private func makeConfig() -> SessionConfig {
        var config = SessionConfig()
        config.name = "freshness-test"
        config.host = "192.0.2.10"
        return config
    }

    private func makeSession(interval: TimeInterval = 5) -> MonitorSession {
        let session = MonitorSession(
            config: makeConfig(),
            credentials: .password("test-password"),
            hostKeyDecider: { _ in true }
        )
        session.interval = interval
        return session
    }

    private func fullMetrics() -> MonitorSession.Metrics {
        var metrics = MonitorSession.Metrics()
        metrics.cpuPercent = 12.5
        metrics.netRxBytes = 1_024
        metrics.load1 = 0.5
        metrics.memTotalBytes = 2_048
        metrics.processCount = 10
        metrics.uptimeSeconds = 3_600
        metrics.cpuCount = 4
        metrics.disks = [
            MonitorSession.DiskUsage(
                mount: "/", device: "/dev/disk1",
                usedBytes: 500, totalBytes: 1_000, percent: 50
            )
        ]
        metrics.host.osName = "Linux"
        metrics.host.hostname = "host-a"
        return metrics
    }

    @Test("从未采集：三档均无效，默认阈值 10/60/300")
    func emptySessionHasInvalidTiers() {
        let session = makeSession()
        let freshness = session.sessionFreshness()

        #expect(freshness.fast.tier == .fast)
        #expect(freshness.slow.tier == .slow)
        #expect(freshness.capacity.tier == .capacity)

        #expect(freshness.fast.staleAfter == 10)
        #expect(freshness.slow.staleAfter == 60)
        #expect(freshness.capacity.staleAfter == 300)

        for tier in [freshness.fast, freshness.slow, freshness.capacity] {
            #expect(tier.sampledAt == nil)
            #expect(tier.age == nil)
            #expect(!tier.isValid)
            #expect(tier.isExpired)
            #expect(tier.invalidReason == "尚未采集")
        }
    }

    @Test("快档阈值随监控间隔动态校准，慢档/容量档保持不变")
    func fastThresholdFollowsMonitorInterval() {
        let session = makeSession(interval: 10)
        var freshness = session.sessionFreshness()
        #expect(freshness.fast.staleAfter == 20)
        #expect(freshness.slow.staleAfter == 60)
        #expect(freshness.capacity.staleAfter == 300)

        session.interval = 5
        freshness = session.sessionFreshness()
        #expect(freshness.fast.staleAfter == 10)

        session.interval = 2
        freshness = session.sessionFreshness()
        #expect(freshness.fast.staleAfter == 5)

        session.interval = 1
        freshness = session.sessionFreshness()
        #expect(freshness.fast.staleAfter == 5)
    }

    @Test("三档分别返回采集时间、年龄并保持有效")
    func tiersExposeIndependentAges() {
        let session = makeSession()
        session.debugInjectMetrics(
            fullMetrics(),
            cpu: [], net: [], diskIO: []
        )
        session.debugSetTierAges(fast: 2, slow: 42, capacity: 240)

        let freshness = session.sessionFreshness()
        #expect(freshness.fast.isValid)
        #expect(freshness.slow.isValid)
        #expect(freshness.capacity.isValid)
        #expect(!freshness.fast.isExpired)
        #expect(!freshness.slow.isExpired)
        #expect(!freshness.capacity.isExpired)

        #expect(abs((freshness.fast.age ?? -1) - 2) < 0.5)
        #expect(abs((freshness.slow.age ?? -1) - 42) < 0.5)
        #expect(abs((freshness.capacity.age ?? -1) - 240) < 0.5)
        #expect(freshness.fast.sampledAt != nil)
        #expect(freshness.slow.sampledAt != nil)
        #expect(freshness.capacity.sampledAt != nil)
    }

    @Test("超过各档阈值时标记过期，但不丢失数据")
    func expiredTiersKeepData() {
        let session = makeSession()
        session.debugInjectMetrics(
            fullMetrics(),
            cpu: [], net: [], diskIO: []
        )
        session.debugSetTierAges(fast: 11, slow: 61, capacity: 301)

        let freshness = session.sessionFreshness()
        #expect(freshness.fast.isValid)
        #expect(freshness.slow.isValid)
        #expect(freshness.capacity.isValid)
        #expect(freshness.fast.isExpired)
        #expect(freshness.slow.isExpired)
        #expect(freshness.capacity.isExpired)
        #expect(freshness.fast.age != nil)
        #expect(freshness.slow.age != nil)
        #expect(freshness.capacity.age != nil)
    }

    @Test("有采样时刻但缺少该档指标时，标记无效并给出原因")
    func missingTierFieldsAreInvalid() {
        let session = makeSession()
        var metrics = MonitorSession.Metrics()
        metrics.load1 = 0.8
        session.debugInjectMetrics(metrics, cpu: [], net: [], diskIO: [])
        session.debugSetTierAges(fast: 1, slow: 1, capacity: 1)

        let freshness = session.sessionFreshness()
        #expect(!freshness.fast.isValid)
        #expect(freshness.fast.invalidReason == "该档位暂无可用指标")
        #expect(freshness.slow.isValid)
        #expect(!freshness.capacity.isValid)
        #expect(freshness.capacity.invalidReason == "该档位暂无可用指标")
    }

    @Test("MonitorEntry 汇总暂停、Stale 与连接状态")
    func entryFreshnessIncludesLifecycleState() {
        let session = makeSession()
        let entry = MonitorEntry(
            configID: session.config.id,
            runtimeSessionID: UUID(),
            session: session
        )
        session.debugInjectMetrics(
            fullMetrics(),
            cpu: [], net: [], diskIO: []
        )
        session.debugSetTierAges(fast: 2, slow: 2, capacity: 2)
        entry.setPaused(true)
        entry.markStale(reason: "网络中断")

        let freshness = entry.freshness()
        #expect(freshness.isUserPaused)
        #expect(freshness.staleReason == "网络中断")
        #expect(freshness.phaseConnected)
        #expect(freshness.fast.isValid)

        session.stop()
        #expect(!entry.freshness().phaseConnected)
    }

    @Test("读取新鲜度不触发采集、不改变 lastUpdated")
    func freshnessIsReadOnly() {
        let session = makeSession()
        session.debugInjectMetrics(
            fullMetrics(),
            cpu: [], net: [], diskIO: []
        )
        session.debugSetTierAges(fast: 1, slow: 1, capacity: 1)

        let before = session.lastUpdated
        let phaseBefore = session.phase
        _ = session.sessionFreshness()
        _ = session.sessionFreshness()

        #expect(session.lastUpdated == before)
        #expect(session.phase == phaseBefore)
        #expect(session.interval == 5)
    }

    @Test("各档有效性互不影响")
    func tierValidityIsIndependent() {
        let session = makeSession()
        var metrics = MonitorSession.Metrics()
        metrics.cpuPercent = 20
        session.debugInjectMetrics(metrics, cpu: [], net: [], diskIO: [])
        session.debugSetTierAges(fast: 1, slow: 30, capacity: 30)

        let freshness = session.sessionFreshness()
        #expect(freshness.fast.isValid)
        #expect(!freshness.slow.isValid)
        #expect(!freshness.capacity.isValid)
        #expect(freshness.slow.isExpired)
        #expect(freshness.capacity.isExpired)
    }
}
