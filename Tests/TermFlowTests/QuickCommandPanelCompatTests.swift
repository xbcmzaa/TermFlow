import Foundation
import Testing
@testable import TermFlow

// MARK: - B1-C：旧路径清理后的面板兼容性验收
//
// 与既有测试的分工（避免重复覆盖）：
//   - `QuickCommandPanelQueryTests`（B1-B）：两个**取数函数**逐位一致（TCR-1 矩阵）
//   - `CommandQueryDedupToggleTests`（B1-B2）：去重开关本身（D7-T-01~14 / N-01~04）
//   - 本套（B1-C）：**真实面板** `QuickCommandPanel.allItems` 的清理后行为 ——
//     三态（nil / 未连接 / 已连接）、VNC / RDP、预置停用、去重与顺序、源码守卫。
//
// 参照物是 `LegacyPanelReference`（清理前双来源组装方法的逐行冻结副本），
// 因此「清理前后一致」不靠人工比对，而是逐位 + 逐字段断言。

@Suite("面板旧路径清理后的兼容性（B1-C）")
@MainActor
struct QuickCommandPanelCompatTests {

    // MARK: - 夹具

    /// 面板的一种真实状态（label 用于失败定位，nil 上下文 = RDP / 文件页 / 无打开标签）
    struct PanelState: Sendable, CustomStringConvertible {
        let label: String
        let context: CommandCenterContext?
        var description: String { label }
    }

    static func makeDB() throws -> SQLiteDatabase {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("b1c-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try AppDatabase.openDatabase(at: dir.appendingPathComponent("b1c.sqlite").path)
    }

    static func makeSnippet(id: String = "BBBBBBBB-0000-0000-0000-000000000001",
                            name: String = "磁盘",
                            content: String = "df -h",
                            protocolsRaw: String? = "ssh",
                            environmentsRaw: String? = "linux.posix",
                            vendorsRaw: String? = "linux",
                            showInQuickBar: Bool = true) -> Snippet {
        var snippet = Snippet()
        snippet.id = UUID(uuidString: id)!
        snippet.name = name
        snippet.content = content
        snippet.note = name
        snippet.category = "运维"
        snippet.protocolsRaw = protocolsRaw
        snippet.environmentsRaw = environmentsRaw
        snippet.vendorsRaw = vendorsRaw
        snippet.showInQuickBar = showInQuickBar
        return snippet
    }

    struct Harness {
        let store: SnippetStore
        let presetStates: CommandPresetStateStore
        let stateStore: QuickCommandStateStore
        let appState: AppState
    }

    static func harness(_ snippets: [Snippet]) throws -> Harness {
        let db = try makeDB()
        let store = SnippetStore(database: db)
        for snippet in snippets { _ = store.upsert(snippet) }
        let defaults = UserDefaults(suiteName: "B1CCompat.\(UUID().uuidString)")!
        return Harness(store: store,
                       presetStates: CommandPresetStateStore(database: db),
                       stateStore: QuickCommandStateStore(defaults: defaults),
                       appState: AppState(store: SessionStore(database: db)))
    }

    /// 真实面板（`allItems` 即生产取数路径）
    static func panel(_ h: Harness,
                      context: CommandCenterContext?,
                      model: QuickCommandPanelModel = QuickCommandPanelModel()) -> QuickCommandPanel {
        QuickCommandPanel(store: h.store,
                          stateStore: h.stateStore,
                          presetStateStore: h.presetStates,
                          context: context,
                          appState: h.appState,
                          model: model,
                          fillCommand: { _, _ in true },
                          canFill: true,
                          focusSessionID: nil,
                          currentInputLine: { "" },
                          clearInputLine: {},
                          onManage: {},
                          isPresented: .constant(true))
    }

    /// 清理前的面板产出（冻结基线）。输入取自同一个 `SnippetStore`，保证插入序一致。
    static func baseline(_ h: Harness, context: CommandCenterContext?) -> [QuickCommandItem] {
        let visible = h.store.snippets.filter(\.showInQuickBar)
        var presets: [PresetCommand] = []
        if let context, context.isConnected {
            presets = PresetCommandLibrary.visible(in: context,
                                                   isEnabled: { h.presetStates.isEnabled($0) })
        }
        return LegacyPanelReference.items(snippets: visible, presets: presets, context: context)
    }

    // MARK: - 上下文夹具

    nonisolated static func linux(connected: Bool = true) -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh, environment: .linuxPosix,
                             vendor: .linux, shell: .bash, sessionID: UUID(),
                             isConnected: connected, detectionSource: .manual,
                             systemdAvailable: true)
    }

    nonisolated static var vnc: CommandCenterContext {
        CommandCenterContext(sessionProtocol: .vnc, environment: .unknownDesktop,
                             vendor: .unknown, isConnected: true, detectionSource: .manual)
    }

    nonisolated static func panelStates() -> [PanelState] {
        [
            PanelState(label: "Linux SSH", context: linux()),
            PanelState(label: "BusyBox SSH",
                       context: CommandCenterContext(sessionProtocol: .ssh,
                                                     environment: .linuxBusybox,
                                                     vendor: .linux, shell: .ash,
                                                     isConnected: true,
                                                     detectionSource: .manual,
                                                     systemdAvailable: false)),
            PanelState(label: "Cisco SSH",
                       context: CommandCenterContext(sessionProtocol: .ssh,
                                                     environment: .ciscoIOS,
                                                     vendor: .cisco, isConnected: true,
                                                     detectionSource: .manual,
                                                     currentCLIMode: .privilegedView)),
            PanelState(label: "Huawei SSH",
                       context: CommandCenterContext(sessionProtocol: .ssh,
                                                     environment: .huaweiVRP,
                                                     vendor: .huawei, isConnected: true,
                                                     detectionSource: .manual,
                                                     currentCLIMode: .userView)),
            PanelState(label: "H3C SSH",
                       context: CommandCenterContext(sessionProtocol: .ssh,
                                                     environment: .h3cComware,
                                                     vendor: .h3c, isConnected: true,
                                                     detectionSource: .manual,
                                                     currentCLIMode: .userView)),
            PanelState(label: "Ruijie SSH",
                       context: CommandCenterContext(sessionProtocol: .ssh,
                                                     environment: .ruijieRGOS,
                                                     vendor: .ruijie, isConnected: true,
                                                     detectionSource: .manual,
                                                     currentCLIMode: .userView)),
            PanelState(label: "Telnet",
                       context: CommandCenterContext(sessionProtocol: .telnet,
                                                     environment: .genericTerminal,
                                                     vendor: .unknown, isConnected: true,
                                                     detectionSource: .manual)),
            PanelState(label: "Serial",
                       context: CommandCenterContext(sessionProtocol: .serial,
                                                     environment: .genericTerminal,
                                                     vendor: .unknown, isConnected: true,
                                                     detectionSource: .manual)),
            PanelState(label: "VNC 已连接", context: vnc),
            PanelState(label: "未连接 SSH", context: linux(connected: false)),
            PanelState(label: "RDP / 文件页 / 无标签（nil）", context: nil),
        ]
    }

    static func fixtureSnippets() -> [Snippet] {
        [
            makeSnippet(id: "BBBBBBBB-0000-0000-0000-000000000001", name: "磁盘", content: "df -h"),
            makeSnippet(id: "BBBBBBBB-0000-0000-0000-000000000002", name: "内存", content: "free -m"),
            // 旧命令形态（三列皆空）：仅 SSH 可见
            makeSnippet(id: "BBBBBBBB-0000-0000-0000-000000000003", name: "旧命令", content: "uptime",
                        protocolsRaw: nil, environmentsRaw: nil, vendorsRaw: nil),
            // 仅 telnet：SSH 上下文不可见
            makeSnippet(id: "BBBBBBBB-0000-0000-0000-000000000004", name: "telnet 命令",
                        content: "show version", protocolsRaw: "telnet",
                        environmentsRaw: nil, vendorsRaw: nil),
            // 不进快捷栏：任何路径都不得出现
            makeSnippet(id: "BBBBBBBB-0000-0000-0000-000000000005", name: "隐藏命令",
                        content: "echo hidden", showInQuickBar: false),
        ]
    }

    // MARK: - 一、真实面板：三态行为

    @Test("C1 nil 上下文（RDP/文件页）：只出自定义、不做上下文过滤、无预置")
    func nilContextKeepsLegacySemantics() throws {
        let h = try Self.harness(Self.fixtureSnippets())
        let items = Self.panel(h, context: nil).allItems

        #expect(items.allSatisfy { $0.source == .custom }, "nil 上下文不得出现预置")
        #expect(items.contains { $0.id.hasSuffix("000000000004") },
                "nil 上下文不做上下文过滤：仅 telnet 的命令也应出现（旧行为）")
        #expect(!items.contains { $0.id.hasSuffix("000000000005") }, "showInQuickBar=false 不得出现")
        #expect(items.map(\.id) == Self.baseline(h, context: nil).map(\.id))
    }

    @Test("C1 未连接上下文：只出自定义，但仍按上下文过滤")
    func disconnectedContextFiltersSnippets() throws {
        let h = try Self.harness(Self.fixtureSnippets())
        let context = Self.linux(connected: false)
        let items = Self.panel(h, context: context).allItems

        #expect(items.allSatisfy { $0.source == .custom }, "未连接不得出现预置")
        #expect(!items.contains { $0.id.hasSuffix("000000000004") },
                "仅 telnet 的命令在 SSH 未连接上下文中应被过滤（旧行为）")
        #expect(items == Self.baseline(h, context: context))
    }

    @Test("C1 已连接上下文：走统一查询，与清理前逐位、逐字段一致")
    func connectedContextMatchesBaseline() throws {
        let h = try Self.harness(Self.fixtureSnippets())
        let context = Self.linux()
        let items = Self.panel(h, context: context).allItems

        #expect(items.map(\.id) == Self.baseline(h, context: context).map(\.id),
                "完整 ID 数组必须逐位相等")
        #expect(items == Self.baseline(h, context: context), "13 个字段任一漂移都会失败")
        #expect(items.contains { $0.source == .system }, "已连接上下文必须出现预置")
    }

    // MARK: - 二、上下文矩阵（含 VNC / RDP）

    @Test("C1 矩阵：11 种面板状态 —— 旧路径部分逐字段不变，设备会话末尾追加本厂商知识库",
          arguments: panelStates())
    func compatibilityAcrossPanelStates(state: PanelState) throws {
        let h = try Self.harness(Self.fixtureSnippets())
        let items = Self.panel(h, context: state.context).allItems
        let baseline = Self.baseline(h, context: state.context)
        // B2 起设备会话会刻意多出厂商知识库（追加在末尾、不重排旧条目）——
        // 判据因此是「旧路径部分逐字段相等 + 追加段与 Adapter 产出逐位相等」。
        let expectedIDs = baseline.map(\.id)
            + VendorKnowledgeTestSupport.visibleNetworkIDs(state.context)

        #expect(items.map(\.id) == expectedIDs, "\(state.label)：ID 数组必须逐位相等")
        #expect(Array(items.prefix(baseline.count)) == baseline,
                "\(state.label)：旧路径部分 13 个字段必须全等")

        if state.context == nil || state.context?.isConnected == false {
            #expect(items.allSatisfy { $0.source == .custom }, "\(state.label)：不得凭空出现预置")
        }
    }

    @Test("C1 RDP 无上下文、VNC 有上下文（决定各自走哪条通路）")
    func resolveProtocols() {
        var rdp = SessionConfig()
        rdp.proto = .rdp
        #expect(CommandCenterContext.resolve(for: rdp, isConnected: true) == nil,
                "RDP 无命令上下文 → 必须走回退通路")

        var vncConfig = SessionConfig()
        vncConfig.proto = .vnc
        let vncContext = CommandCenterContext.resolve(for: vncConfig, isConnected: true)
        #expect(vncContext != nil, "VNC 有上下文 → 走统一查询（与旧路径等价）")
        #expect(vncContext?.sessionProtocol == .vnc)
    }

    // MARK: - 三、预置停用与去重（面板语义）

    @Test("C1 停用预置：真实面板同步排除该条")
    func disabledPresetExcluded() throws {
        let h = try Self.harness([])
        let context = Self.linux()
        guard let target = PresetCommandLibrary.visible(in: context, isEnabled: { _ in true }).first else {
            Issue.record("Linux 上下文无可见预置")
            return
        }
        h.presetStates.setEnabled(target.id, false)

        let items = Self.panel(h, context: context).allItems
        #expect(!items.contains { $0.id == "preset:\(target.id)" })
        #expect(items.map(\.id) == Self.baseline(h, context: context).map(\.id))
    }

    @Test("C1 去重关闭：预置与其复制品各占一条（真实面板）")
    func presetAndCopyBothVisible() throws {
        let context = Self.linux()
        guard let preset = PresetCommandLibrary.visible(in: context, isEnabled: { _ in true })
            .first(where: { $0.vendors.count == 1 && !$0.requiresParameters }) else {
            Issue.record("预置库中没有可用于复制测试的单厂商无参命令")
            return
        }
        // 「复制为自定义命令」的真实产物
        var copy = Self.makeSnippet(id: "BBBBBBBB-0000-0000-0000-000000000009",
                                    name: preset.name, content: preset.commandTemplate)
        copy.vendorsRaw = preset.vendors.first!.rawValue
        let h = try Self.harness([copy])

        let items = Self.panel(h, context: context).allItems
        #expect(items.contains { $0.id == "preset:\(preset.id)" }, "源预置必须仍然可见")
        #expect(items.contains { $0.id == "snippet:BBBBBBBB-0000-0000-0000-000000000009" },
                "复制品必须独立成条（面板显式 deduplicatesResults=false）")
        #expect(items.map(\.id) == Self.baseline(h, context: context).map(\.id))
    }

    @Test("C1 面板不因收藏 / 最近使用重排（动态状态不进入投影）")
    func favoritesDoNotReorderPanel() throws {
        let h = try Self.harness(Self.fixtureSnippets())
        let panel = Self.panel(h, context: Self.linux())
        let before = panel.allItems.map(\.id)
        #expect(before.count > 2, "夹具应产出多条命令")

        let favoriteID = try #require(before.last)
        h.stateStore.toggleFavorite(favoriteID)
        h.stateStore.recordUse(favoriteID)

        let after = panel.allItems.map(\.id)
        #expect(after == before, "收藏 / 最近使用不得改变面板默认顺序")
        #expect(after.first != favoriteID, "收藏项不得被提到队首")
    }

    // MARK: - 四、源码守卫（防止旧路径被以任何形式复活）

    private static func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // TermFlowTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 仓库根
    }

    private static func sourceText(_ relativePath: String) throws -> String {
        try String(contentsOf: repositoryRoot().appendingPathComponent(relativePath),
                   encoding: .utf8)
    }

    /// 取某个函数体（从签名到下一个顶层 `func`），避免注释与相邻函数干扰
    private static func body(of signature: String, until nextSignature: String,
                             in text: String) -> String? {
        guard let start = text.range(of: signature) else { return nil }
        let rest = text[start.upperBound...]
        guard let end = rest.range(of: nextSignature) else { return String(rest) }
        return String(rest[..<end.lowerBound])
    }

    @Test("C1 守卫：生产代码已无双来源组装方法，回退通路只出自定义命令")
    func noLegacyDualSourceAssembly() throws {
        let catalog = try Self.sourceText("Sources/TermFlow/Features/Commands/QuickCommandCatalog.swift")
        #expect(!catalog.contains("presets: [PresetCommand]"), "旧双来源签名不得复活")
        #expect(!catalog.contains("for preset in presets"), "预置组装分支不得复活")
        #expect(catalog.contains("static func makeSnippetItems"), "回退通路必须存在且只处理自定义命令")

        let panel = try Self.sourceText("Sources/TermFlow/Views/Workspace/QuickCommandPanel.swift")
        #expect(panel.contains("QuickCommandCatalog.makeSnippetItems"), "回退分支必须走 makeSnippetItems")
        #expect(!panel.contains("makeItems("), "不得再引用已删除的 makeItems")
        #expect(!panel.contains("PresetCommandLibrary.visible"),
                "面板不得退回旧的预置取数（预置组装权已移交统一查询）")
    }

    @Test("C1 守卫：SEC-B 边界未因清理改变（面板只插入、执行仍确认）")
    func panelStillInsertOnly() throws {
        let panel = try Self.sourceText("Sources/TermFlow/Views/Workspace/QuickCommandPanel.swift")
        let commit = try #require(
            Self.body(of: "private func commit(", until: "private func sendDirect(", in: panel),
            "找不到 commit 提交入口，守卫前提已失效")
        #expect(!commit.contains("\\n"), "Snippet 插入不得追加换行")
        #expect(panel.contains("HighRiskConfirmation.confirm"), "预置直接执行必须保留高风险确认")
    }
}
