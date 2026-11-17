import Testing
import Foundation
import Combine
@testable import TermFlow

// MARK: - SEC-B · Snippet 执行前风险确认门控测试
//
// 对应任务书 §六 S1–S8 与 §五 SEC-B-01 ~ SEC-B-04。
// 分成两组：
//   1. 纯门控逻辑（不认识 UI、不认识会话，只认识 `CommandRisk`）—— 可并行；
//   2. 真实执行入口集成（`RawSessionQuickBar.run` + 会话替身）—— 串行，
//      因为要覆盖 `HighRiskConfirmation.handler` 这个进程级注入点。
//
// 断言口径：远端「零字节」一律用**累计字节数**判定，不只看调用次数。

// MARK: - 一、纯门控逻辑

@MainActor
struct SnippetExecutionGateTests {

    /// 五种命令形态（S6）：普通 / 含空格 / 含引号 / 含管道重定向 / 原本带换行
    static let commandShapes: [String] = [
        "uptime",
        "show interface GigabitEthernet 0/1",
        "echo 'hello world'",
        "cat /var/log/syslog | grep -i error > /tmp/err.log",
        "reload\n",
    ]

    // MARK: S1 未标注风险

    @Test("S1 未标注风险：不触发确认，原样执行一次")
    func unmarkedRiskProceedsWithoutConfirmation() {
        var confirmCalls = 0
        var executed: [String] = []

        let allowed = CommandExecutionGate.perform(
            risk: nil,
            command: "router ospf 1",
            confirm: { _, _ in confirmCalls += 1; return true }
        ) { executed.append($0) }

        #expect(allowed)
        #expect(confirmCalls == 0, "未标注风险不得弹确认")
        #expect(executed == ["router ospf 1"])
        #expect(CommandExecutionGate.decision(for: nil) == .proceed)
    }

    // MARK: S2 显式只读

    @Test("S2 显式只读：不触发确认，正常执行一次")
    func explicitReadOnlyProceedsWithoutConfirmation() {
        var confirmCalls = 0
        var executed: [String] = []

        let allowed = CommandExecutionGate.perform(
            risk: .readOnly,
            command: "show version",
            confirm: { _, _ in confirmCalls += 1; return true }
        ) { executed.append($0) }

        #expect(allowed)
        #expect(confirmCalls == 0)
        #expect(executed == ["show version"])
        #expect(CommandExecutionGate.decision(for: .readOnly) == .proceed)
    }

    // MARK: S3 非高风险（低 / 中）

    @Test("S3 低风险与中风险：不触发高风险确认，正常执行一次",
          arguments: [CommandRisk.low, CommandRisk.medium])
    func nonHighRiskProceeds(risk: CommandRisk) {
        var confirmCalls = 0
        var executed: [String] = []

        let allowed = CommandExecutionGate.perform(
            risk: risk,
            command: "systemctl restart nginx",
            confirm: { _, _ in confirmCalls += 1; return true }
        ) { executed.append($0) }

        #expect(allowed)
        #expect(confirmCalls == 0)
        #expect(executed == ["systemctl restart nginx"])
        #expect(CommandExecutionGate.decision(for: risk) == .proceed)
    }

    // MARK: S4 高风险确认通过

    @Test("S4 高风险：确认处理器触发一次，通过后执行一次")
    func highRiskConfirmsThenExecutes() {
        var confirmCalls: [(command: String, riskLabel: String)] = []
        var executed: [String] = []

        let allowed = CommandExecutionGate.perform(
            risk: .high,
            command: "reload",
            confirm: { command, riskLabel in
                confirmCalls.append((command, riskLabel))
                return true
            }
        ) { executed.append($0) }

        #expect(allowed)
        #expect(confirmCalls.count == 1, "只能触发一次确认")
        #expect(confirmCalls.first?.command == "reload", "确认弹窗必须展示将要执行的原文")
        #expect(confirmCalls.first?.riskLabel == "高风险")
        #expect(executed == ["reload"], "确认通过后执行一次")
        #expect(CommandExecutionGate.decision(for: .high) == .confirm(riskLabel: "高风险"))
    }

    // MARK: S5 高风险确认取消

    @Test("S5 高风险确认取消：确认一次、执行零次、远端累计零字节")
    func highRiskCancelSendsNothing() {
        var confirmCalls = 0
        var sentBytes: [UInt8] = []

        let allowed = CommandExecutionGate.perform(
            risk: .high,
            command: "format flash:",
            confirm: { _, _ in confirmCalls += 1; return false }
        ) { sentBytes.append(contentsOf: Array($0.utf8)) }

        #expect(allowed == false)
        #expect(confirmCalls == 1, "取消路径必须经过确认，且只经过一次")
        #expect(sentBytes.isEmpty, "取消后远端不得收到任何字节")
        #expect(sentBytes.count == 0)
    }

    // MARK: S6 命令内容完整性

    @Test("S6 命令内容逐字节不变（确认通过路径）")
    func commandBytesAreUnchangedAfterConfirmation() {
        for shape in Self.commandShapes {
            var received: [UInt8] = []
            _ = CommandExecutionGate.perform(risk: .high, command: shape,
                                            confirm: { _, _ in true }) {
                received = Array($0.utf8)
            }
            #expect(received == Array(shape.utf8), "命令被改写：\(shape.debugDescription)")
        }
    }

    @Test("S6 命令内容逐字节不变（无需确认路径）")
    func commandBytesAreUnchangedOnProceed() {
        for shape in Self.commandShapes {
            var received: [UInt8] = []
            _ = CommandExecutionGate.perform(risk: nil, command: shape, confirm: nil) {
                received = Array($0.utf8)
            }
            #expect(received == Array(shape.utf8), "命令被改写：\(shape.debugDescription)")
        }
    }

    // MARK: S7 重复执行与「迟到回调」

    @Test("S7 一次门控最多执行一次")
    func executesAtMostOnce() {
        var executed = 0
        _ = CommandExecutionGate.perform(risk: .high, command: "reload",
                                        confirm: { _, _ in true }) { _ in executed += 1 }
        #expect(executed == 1)
    }

    @Test("S7 取消后迟到调用确认处理器，不会补执行")
    func lateConfirmationCannotResurrectCancelledExecution() {
        // 捕获处理器，模拟「用户在弹窗上取消后，某个迟到回调再次触达处理器」
        var capturedHandler: ((String, String) -> Bool)?
        var executed = 0
        var sentBytes: [UInt8] = []

        let allowed = CommandExecutionGate.perform(
            risk: .high,
            command: "delete startup-config",
            confirm: { command, riskLabel in
                capturedHandler = { _, _ in
                    _ = command; _ = riskLabel
                    return true     // 迟到回调即使返回 true
                }
                return false        // 当次：用户取消
            }
        ) { sentBytes.append(contentsOf: Array($0.utf8)); executed += 1 }

        #expect(allowed == false)
        #expect(executed == 0)

        // 迟到回调触发：门控无状态、无续延，因此不可能补执行
        _ = capturedHandler?("delete startup-config", "高风险")
        #expect(executed == 0, "取消后不得被迟到回调重新执行")
        #expect(sentBytes.isEmpty, "取消后累计字节必须为零")
    }

    @Test("S7 门控全同步：返回即已执行完，无异步写入窗口")
    func gateIsSynchronous() {
        var executed = 0
        let returned = CommandExecutionGate.perform(risk: .high, command: "reload",
                                                   confirm: { _, _ in true }) { _ in executed += 1 }
        // 没有 await 也成立：返回时执行已经发生
        #expect(returned)
        #expect(executed == 1)
    }

    // MARK: 语义边界（禁止项回归）

    @Test("未标注与显式只读：结果相同但输入不同（不得归一成同一个风险值）")
    func unmarkedIsNotNormalizedToReadOnly() {
        // 两者都不需要确认 —— 但判定输入仍是「来源自己声明的值」：
        // nil 走「未标注」分支，不经过任何 `?? .readOnly` 兜底。
        #expect(CommandExecutionGate.decision(for: nil) == .proceed)
        #expect(CommandExecutionGate.decision(for: .readOnly) == .proceed)
        // 高风险仍是唯一需要确认的等级（复用 CommandRisk，不新增阈值）
        let requiresConfirmation = CommandRisk.allCases.filter {
            CommandExecutionGate.decision(for: $0) != .proceed
        }
        #expect(requiresConfirmation == [.high])
    }

    // MARK: S8 源码级锁定（防止门控被后续改动摘掉）

    @Test("S8 唯一执行入口已接入门控，且读取的是来源声明的 risk")
    func runEntranceIsGatedInSource() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // TermFlowTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 仓库根
        let entrance = repositoryRoot
            .appendingPathComponent("Sources/TermFlow/Features/Commands/RawSessionQuickBar.swift")
        let text = try String(contentsOf: entrance, encoding: .utf8)

        let runBody = try #require(Self.functionBody(named: "func run(_ command: Snippet)", in: text),
                                   "找不到 Snippet 执行入口 run(_:)，审计前提已失效")
        #expect(runBody.contains("CommandExecutionGate.perform"),
                "执行入口必须经门控，不得直接发送")
        #expect(runBody.contains("command.risk"),
                "门控必须读取 Snippet 自己声明的 risk")
        #expect(runBody.contains("CommandSanitizer.isSafeToSend"),
                "既有控制字符校验不得被门控取代")
    }

    @Test("S8 门控不得使用展示字段 declaredRisk，也不得自带序列化")
    func gateDoesNotUseDisplayOnlyFields() throws {
        let repositoryRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let gate = repositoryRoot
            .appendingPathComponent("Sources/TermFlow/Features/Commands/CommandExecutionGate.swift")
        let text = try String(contentsOf: gate, encoding: .utf8)
        // 只看代码行：注释里写明「不读取 declaredRisk」是**要求**，不是违规
        let code = Self.codeOnly(text)

        #expect(!code.contains("declaredRisk"), "declaredRisk 是展示字段，不得参与安全判定")
        #expect(!code.contains("CaseIterable"), "门控不得引入第二套风险枚举")
        #expect(!code.contains("Codable"), "门控不得被序列化")
    }

    /// 去掉 `//` / `///` 注释行后的代码文本
    private static func codeOnly(_ source: String) -> String {
        source.components(separatedBy: "\n")
            .filter { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !trimmed.hasPrefix("//")
            }
            .joined(separator: "\n")
    }

    /// 取顶层（缩进 4 空格）函数体：从签名行到下一个同缩进的 `}`
    private static func functionBody(named signature: String, in source: String) -> String? {
        let lines = source.components(separatedBy: "\n")
        guard let start = lines.firstIndex(where: { $0.contains(signature) }) else { return nil }
        var body: [String] = []
        for line in lines[start...] {
            body.append(line)
            if body.count > 1, line == "    }" { return body.joined(separator: "\n") }
        }
        return body.isEmpty ? nil : body.joined(separator: "\n")
    }
}

// MARK: - 二、真实执行入口集成（`RawSessionQuickBar.run` → 会话替身）

/// 会话替身：只记录实际写入的字节，不做任何协议处理
@MainActor
private final class GateMockSession: ObservableObject, RawTerminalSession {
    nonisolated let id = UUID()
    let title = "gate-mock"
    @Published var statusText = "已连接"
    let config: SessionConfig
    private(set) var sent: [[UInt8]] = []

    var sentByteCount: Int { sent.reduce(0) { $0 + $1.count } }

    init(config: SessionConfig) { self.config = config }

    var connectionPhase: RawConnectionPhase { .connected }
    var connectStage: Int { 3 }
    var connectStartedAt: Date? { nil }
    var connectLog: [ConnectionProgressEntry] { [] }
    func attachOutputSink(_ sink: @escaping ([UInt8]) -> Void) {}
    func detachOutputSink() {}
    func start() {}
    func reconnect() {}
    func send(_ bytes: [UInt8]) { sent.append(bytes) }
    func resize(cols: Int, rows: Int) {}
    func disconnect() { statusText = "已断开" }
}

/// 串行执行：本组覆盖 `HighRiskConfirmation.handler` 进程级注入点
@MainActor
@Suite(.serialized)
struct SnippetExecutionGateIntegrationTests {

    private func makeSnippet(_ content: String, risk: CommandRisk?) -> Snippet {
        var snippet = Snippet()
        snippet.name = "SEC-B 用例"
        snippet.content = content
        snippet.showInQuickBar = true
        snippet.riskRaw = risk?.rawValue
        return snippet
    }

    private func makeBar(connected: Bool = true) throws -> (bar: RawSessionQuickBar<GateMockSession>,
                                                           session: GateMockSession,
                                                           cleanup: () -> Void) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("secb-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = SnippetStore(database: try AppDatabase.openDatabase(
            at: dir.appendingPathComponent("test.sqlite").path))

        var config = SessionConfig()
        config.host = "secb-mock"
        config.proto = .serial
        let session = GateMockSession(config: config)
        if !connected { session.statusText = "已断开" }
        let context = CommandCenterContext(sessionProtocol: config.proto,
                                          environment: .genericTerminal,
                                          vendor: .unknown,
                                          sessionID: config.id,
                                          isConnected: connected,
                                          detectionSource: .none)
        let bar = RawSessionQuickBar(session: session, store: store, context: context)
        return (bar, session, { try? FileManager.default.removeItem(at: dir) })
    }

    @Test("SEC-B-01 未标注风险：不弹确认，命令原样发送一次")
    func unmarkedSnippetExecutesWithoutDialog() throws {
        let (bar, session, cleanup) = try makeBar()
        defer { cleanup() }
        var confirmCalls = 0
        HighRiskConfirmation.handler = { _, _ in confirmCalls += 1; return true }
        defer { HighRiskConfirmation.handler = nil }

        bar.run(makeSnippet("uptime", risk: nil))

        #expect(confirmCalls == 0)
        #expect(session.sent.count == 1)
        #expect(session.sent.first == Array("uptime\n".utf8))
    }

    @Test("SEC-B-02 显式只读：不弹确认，命令原样发送一次")
    func readOnlySnippetExecutesWithoutDialog() throws {
        let (bar, session, cleanup) = try makeBar()
        defer { cleanup() }
        var confirmCalls = 0
        HighRiskConfirmation.handler = { _, _ in confirmCalls += 1; return true }
        defer { HighRiskConfirmation.handler = nil }

        bar.run(makeSnippet("show version", risk: .readOnly))

        #expect(confirmCalls == 0)
        #expect(session.sent.first == Array("show version\n".utf8))
    }

    @Test("SEC-B-03 高风险确认通过：先确认，后发送一次，字节不变")
    func highRiskSnippetSendsAfterConfirmation() throws {
        let (bar, session, cleanup) = try makeBar()
        defer { cleanup() }
        var confirmCalls: [(String, String)] = []
        HighRiskConfirmation.handler = { command, riskLabel in
            confirmCalls.append((command, riskLabel))
            return true
        }
        defer { HighRiskConfirmation.handler = nil }

        bar.run(makeSnippet("reload", risk: .high))

        #expect(confirmCalls.count == 1)
        #expect(confirmCalls.first?.0 == "reload", "确认弹窗展示的是原文，不含追加换行")
        #expect(confirmCalls.first?.1 == "高风险")
        #expect(session.sent.count == 1)
        #expect(session.sent.first == Array("reload\n".utf8), "换行只追加一次")
    }

    @Test("SEC-B-04 高风险确认取消：远端累计零字节")
    func highRiskSnippetCancelSendsZeroBytes() throws {
        let (bar, session, cleanup) = try makeBar()
        defer { cleanup() }
        var confirmCalls = 0
        HighRiskConfirmation.handler = { _, _ in confirmCalls += 1; return false }
        defer { HighRiskConfirmation.handler = nil }

        bar.run(makeSnippet("format flash:", risk: .high))

        #expect(confirmCalls == 1)
        #expect(session.sent.isEmpty, "取消后不得有任何写入调用")
        #expect(session.sentByteCount == 0, "取消后远端累计字节为零")
    }

    @Test("回归：断开状态下高风险 Snippet 仍不发送、也不弹确认")
    func disconnectedHighRiskSnippetStaysSilent() throws {
        let (bar, session, cleanup) = try makeBar(connected: false)
        defer { cleanup() }
        var confirmCalls = 0
        HighRiskConfirmation.handler = { _, _ in confirmCalls += 1; return true }
        defer { HighRiskConfirmation.handler = nil }

        bar.run(makeSnippet("reload", risk: .high))

        #expect(session.sent.isEmpty)
        #expect(confirmCalls == 0, "连接守卫先于确认，不应打扰用户")
    }

    @Test("回归：含控制字符的内容仍被既有校验拦下（不进入确认，也不发送）")
    func controlCharactersStillBlockedBeforeGate() throws {
        let (bar, session, cleanup) = try makeBar()
        defer { cleanup() }
        var confirmCalls = 0
        HighRiskConfirmation.handler = { _, _ in confirmCalls += 1; return true }
        defer { HighRiskConfirmation.handler = nil }

        bar.run(makeSnippet("reload\nshow version", risk: .high))

        #expect(session.sent.isEmpty, "控制字符校验语义不变（含换行即拒绝）")
        #expect(confirmCalls == 0, "被既有校验拦下的内容不应弹确认")
    }

    @Test("预置命令路径不受本次改动影响（高风险管理仍走原逻辑）")
    func presetPathUnaffected() throws {
        let (bar, session, cleanup) = try makeBar()
        defer { cleanup() }
        var confirmCalls = 0
        HighRiskConfirmation.handler = { _, _ in confirmCalls += 1; return false }
        defer { HighRiskConfirmation.handler = nil }

        let preset = try #require(PresetCommandLibrary.byID("cisco.ios.show-clock"))
        bar.insertPreset(preset)

        // 预置「插入终端」语义不变：只发命令本身，不追加换行，也不经 Snippet 门控
        #expect(session.sent.count == 1)
        #expect(confirmCalls == 0)
        #expect(session.sent.first.map { String(decoding: $0, as: UTF8.self) }
                == preset.render(arguments: [:]))
    }
}
