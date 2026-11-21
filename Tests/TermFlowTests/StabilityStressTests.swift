import Testing
import Foundation
@testable import TermFlow

// MARK: - 长期稳定性压力测试（TF-CODE-QUALITY Phase 8）
//
// 场景：多 Workspace/多 Shell 注册注销循环、1000+ 传输任务终态收敛、
// 断网重连收敛、输出缓存字节上限、Monitor 超时竞速。
// 资源检查：Registry 占用清零、广播 Manager 登记清零、allJobs 有界、
// 物理内存足迹（phys_footprint）不随轮数增长。
// 时长驱动：环境变量 TF_STABILITY_SECONDS（默认 30s 快验；真机/专项跑 1800 = 30 分钟）。
@MainActor
@Suite(.serialized)
struct StabilityStressTests {

    // MARK: 内存足迹

    private func physFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return -1 }
        return Double(info.phys_footprint) / (1024 * 1024)
    }

    private var stabilitySeconds: TimeInterval {
        if let raw = ProcessInfo.processInfo.environment["TF_STABILITY_SECONDS"],
           let seconds = TimeInterval(raw), seconds > 0 {
            return seconds
        }
        return 30
    }

    // MARK: 场景 1：多 Workspace / 多 Shell / 广播循环

    private struct ChurnFixture {
        let dir: URL
        let store: SessionStore
    }

    private func makeChurnFixture() throws -> ChurnFixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-stability-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        WorkspaceService.overrideDatabase = db
        return ChurnFixture(dir: dir,
                            store: SessionStore(database: db))
    }

    private func teardownChurn(_ fixture: ChurnFixture) {
        WorkspaceService.overrideDatabase = nil
        try? FileManager.default.removeItem(at: fixture.dir)
    }

    private func churnConfig(_ name: String) -> SessionConfig {
        var config = SessionConfig()
        config.name = name
        config.host = "127.0.0.1"
        config.port = 1
        config.auth = .key
        config.keyPath = "/nonexistent/id_ed25519"
        return config
    }

    /// 一轮：3 个 Workspace 分占 6 个 Shell，广播开启 → 100 次按键分发 →
    /// 目标切换 → 全部注销。断言：登记与占用清零。
    private func workspaceChurnRound(appState: AppState) throws {
        let config = churnConfig("churn")

        let shells: [TerminalSession] = (0..<6).map { _ in
            let s = TerminalSession(config: config,
                                    credentials: .keyFile(config.keyPath, passphrase: nil),
                                    hostKeyDecider: { _ in false })
            s.isRestored = true
            return s
        }

        let workspaceIDs = [UUID(), UUID(), UUID()]
        var managers: [BroadcastManager] = []
        for wsID in workspaceIDs {
            let manager = BroadcastManager()
            managers.append(manager)
            // 模拟 MainWorkspaceView 接线：注册 + 本 Workspace 独占占用
            for shell in shells where appState.shellRegistry.workspaceID(occupying: shell.id) == nil {
                appState.shellRegistry.acquire(shell.id, by: wsID)
            }
            appState.registerWorkspaceBroadcast(manager, for: wsID)
            manager.shellsProvider = { [weak appState] in
                guard let appState else { return [] }
                return shells.compactMap { shell -> (shell: BroadcastShell, session: TerminalSession)? in
                    guard appState.shellRegistry.workspaceID(occupying: shell.id) == wsID else { return nil }
                    return (shell: BroadcastShell(id: shell.id, sessionID: shell.id, sessionName: "c",
                                                  shellIndex: 1, oscTitle: nil,
                                                  isConnected: true, isTerminallyDead: false),
                            session: shell)
                }
            }
        }
        // 广播开启 + 100 次按键
        for manager in managers {
            manager.isEnabled = true
            manager.selectAll()
        }
        let data = Array("stability-keystroke".utf8)
        for _ in 0..<100 {
            for shell in shells {
                _ = appState.broadcastInput(data, from: shell.id)
            }
        }
        // 目标切换噪声
        for manager in managers {
            for shell in shells {
                manager.toggleTarget(shell.id)
            }
        }
        // 全部注销：release + unregister（真实路径 = 窗口关闭 WindowCloseWatcher）
        for (index, wsID) in workspaceIDs.enumerated() {
            let manager = managers[index]
            manager.clearAll()
            manager.isEnabled = false
            for shell in shells {
                appState.shellRegistry.release(shell.id, from: wsID)
            }
            appState.shellRegistry.releaseWorkspace(wsID)
            appState.unregisterWorkspaceBroadcast(for: wsID)
        }
        // 不变量：登记清零、占用清零
        #expect(appState.workspaceBroadcasts.isEmpty, "注销后广播登记必须清零，实际 \(appState.workspaceBroadcasts.count)")
        for shell in shells {
            #expect(appState.shellRegistry.workspaceID(occupying: shell.id) == nil,
                    "Shell 占用必须清零：\(shell.title)")
        }
    }

    // MARK: 场景 2：传输任务终态收敛

    private func transferChurnRound(manager: TransferManager) {
        var ids: [UUID] = []
        for i in 0..<100 {
            var job = TransferJob(kind: .upload,
                                  sourceName: "churn-\(i)",
                                  destination: "/tmp/churn-\(i)",
                                  totalBytes: 1_000)
            job.state = .queued
            let id = manager.registerExternalJob(job)
            ids.append(id)
            manager.updateExternalProgress(id: id, transferred: 500, total: 1_000)
            manager.finishExternalJob(id: id, state: .done)
        }
    }

    // MARK: 场景 3：断网重连收敛（127.0.0.1:1 立即拒绝）

    private func reconnectChurnRound() async {
        var sessions: [TerminalSession] = []
        for _ in 0..<3 {
            let session = TerminalSession(config: churnConfig("reconnect"),
                                          credentials: .password("x"),
                                          hostKeyDecider: { _ in false })
            session.maxReconnectAttemptsOverride = 1 // 立即达上限 → failed
            sessions.append(session)
            session.start()
        }
        // 等待收敛为 failed（上限 10s）
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if sessions.allSatisfy({ $0.isEnded }) { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        for session in sessions {
            #expect(session.isEnded, "重连上限收敛：\(session.title) 应进入终态")
            session.disconnect()
        }
    }

    // MARK: 场景 4+5：输出缓存 + Monitor 超时

    private func backlogChurnRound() {
        let session = TerminalSession(config: churnConfig("backlog"),
                                      credentials: .password("x"),
                                      hostKeyDecider: { _ in false })
        // 12.8MB 无订阅输出 → 双重上限裁剪
        let chunk = [UInt8](repeating: 0x53, count: 64 * 1024)
        for _ in 0..<200 {
            session.debugEmitOutput(chunk)
        }
        #expect(session.debugBacklogBytes <= 8 << 20)
        // 挂载订阅者 → flush 清空
        session.attachOutputSink(token: UUID()) { _ in }
        #expect(session.debugBacklogBytes == 0)
    }

    private func monitorChurnRound(session: MonitorSession) async {
        for _ in 0..<50 {
            let value = try? await session.withTimeout(seconds: 5) { () -> Int in
                1 // 立即完成（定时器即撤）
            }
            #expect(value == 1)
        }
    }

    // MARK: 时长驱动的混合压力

    @Test("稳定性压力循环：混合场景反复执行，资源有界、足迹不增长")
    func mixedScenarioStressLoop() async throws {
        let fixture = try makeChurnFixture()
        defer { teardownChurn(fixture) }
        let appState = AppState(store: fixture.store)

        // 传输管理器：独立 DB（不与 churn fixture 抢全局 override 的语义）
        let transferPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-stability-transfer-\(UUID().uuidString).sqlite").path
        let transferDB = try AppDatabase.openDatabase(at: transferPath)
        let transferRepo = TransferRepository(db: transferDB)
        let transferManager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                              quarantineStore: InMemoryQuarantineStore())
        transferManager.bootstrap(repository: transferRepo)
        transferManager.historyRetentionLimit = 500

        let monitor = MonitorSession(config: churnConfig("monitor"),
                                     credentials: .password("x"),
                                     hostKeyDecider: { _ in false })

        let started = Date()
        var rounds = 0
        let footprintAtStart = physFootprintMB()

        while Date().timeIntervalSince(started) < stabilitySeconds {
            rounds += 1
            // Workspace / 广播 / Registry
            try workspaceChurnRound(appState: appState)
            // 传输终态收敛（每轮 100 条 → 30 分钟约 2 万条，验证有界裁剪）
            transferChurnRound(manager: transferManager)
            #expect(transferManager.jobs.count <= 570,
                    "传输内存必须有界，实际 \(transferManager.jobs.count)（第 \(rounds) 轮）")
            // 断网重连收敛
            await reconnectChurnRound()
            // 输出缓存
            backlogChurnRound()
            // Monitor 超时竞速
            await monitorChurnRound(session: monitor)
        }

        let footprintAtEnd = physFootprintMB()
        let growth = footprintAtEnd - footprintAtStart
        let elapsedMinutes = Date().timeIntervalSince(started) / 60
        print("[TF-CODE-QUALITY P8] 稳定性压力：\(rounds) 轮 / \(String(format: "%.1f", elapsedMinutes)) 分钟 | 传输内存 \(transferManager.jobs.count) 条 | 足迹 \(String(format: "%.1f", footprintAtStart))MB → \(String(format: "%.1f", footprintAtEnd))MB（增长 \(String(format: "%.1f", growth))MB）")
        #expect(growth < 300, "内存足迹增长必须有限，实际 \(String(format: "%.1f", growth))MB")
        #expect(rounds >= 1)
    }

    // MARK: 单场景短测（终态滞留检查，进入常规回归）

    @Test("1000 传输任务终态收敛：内存与历史有界、活跃任务保留")
    func thousandTransferJobsConverge() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-stability-1k-\(UUID().uuidString).sqlite").path
        let db = try AppDatabase.openDatabase(at: path)
        defer { try? FileManager.default.removeItem(atPath: path) }
        let repo = TransferRepository(db: db)
        let manager = TransferManager(scheduler: TransferScheduler(maxConcurrent: 2),
                                      quarantineStore: InMemoryQuarantineStore())
        manager.bootstrap(repository: repo)
        manager.historyRetentionLimit = 500

        // 3 个活跃任务不参与裁剪
        var activeIDs: [UUID] = []
        for _ in 0..<3 {
            let job = TransferJob(kind: .upload, sourceName: "keep",
                                  destination: "/keep", totalBytes: 1)
            activeIDs.append(manager.registerExternalJob(job))
        }
        for i in 0..<1000 {
            var job = TransferJob(kind: .upload, sourceName: "t-\(i)",
                                  destination: "/t-\(i)", totalBytes: 1_000)
            job.state = .queued
            let id = manager.registerExternalJob(job)
            manager.finishExternalJob(id: id, state: .done)
        }
        #expect(manager.jobs.count <= 570, "内存收敛（上限+迟滞带），实际 \(manager.jobs.count)")
        #expect(manager.history.count <= 570)
        #expect(manager.jobs.filter(\.isTerminal).count <= 570)
        for id in activeIDs {
            #expect(manager.job(id) != nil, "活跃任务不得丢失")
        }
        let dbCount = repo.history(limit: 10_000).count
        #expect(dbCount <= 570, "DB 同步收敛，实际 \(dbCount)")
    }
}
