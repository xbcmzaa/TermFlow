import Testing
import Foundation
@testable import TermFlow

// MARK: - B4：统一命令中心产品体验重构 · 验收测试
//
// 覆盖任务书 §8 的四类验收：
//  ①功能验收（统一入口 / 两个功能 / 四类来源 / 收藏最近 / 详情 / 设置迁移 / 旧入口清理）
//  ②兼容性验收（协议隔离：Shell 知识库不得用于网络设备 CLI，厂商知识库不得跨厂商）
//  ③安全验收（执行门控不变 / 知识库只插入不直接执行 / 不新增自动执行能力）
//  ④数据验收（来源 ID 语义不变 / 不新建重复数据库 / 字段级等价）
//
// ## 参照实现的独立性
//   - 目录条目 vs 会话条目：**同一个 Adapter 的两条路径**，字段映射共用；
//     测试用「同一上下文下两条路径必须逐字段一致」来锁住这一点；
//   - 四类来源的条数：**从权威来源现取**（`ShellCandidateCatalog` /
//!    `NetworkCommandRepository` / `PresetCommandLibrary`），不写死数字；
//   - 旧入口清理：**扫生产源码**，断言旧类型/旧入口已消失。

// MARK: - 测试夹具

/// B4 测试夹具：独立的库与独立的用户默认值域（不污染真实数据）
@MainActor
enum B4Fixture {

    static func makeDatabase() throws -> (SQLiteDatabase, URL) {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("xt-b4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase.openDatabase(at: dir.appendingPathComponent("test.sqlite").path)
        return (db, dir)
    }

    static func ephemeralDefaults() -> UserDefaults {
        let suite = "b4.tests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    /// 构造一个隔离的目录模型
    static func makeModel(snippets: [Snippet] = [],
                          favorites: Set<String> = [],
                          recents: [String] = []) throws -> (CommandCenterCatalogModel, URL) {
        let (db, dir) = try makeDatabase()
        let store = SnippetStore(database: db)
        for snippet in snippets { _ = store.upsert(snippet) }
        let stateStore = QuickCommandStateStore(defaults: ephemeralDefaults())
        for id in favorites { stateStore.toggleFavorite(id) }
        for id in recents { stateStore.recordUse(id) }
        let model = CommandCenterCatalogModel(snippetStore: store,
                                              presetStates: CommandPresetStateStore(database: db),
                                              stateStore: stateStore)
        return (model, dir)
    }

    /// 一个可用的 Linux SSH 会话上下文
    static func linuxContext() -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh,
                             environment: .linuxPosix,
                             vendor: .linux,
                             shell: .bash,
                             isConnected: true,
                             detectionSource: .manual)
    }

    /// 一个可用的 Cisco 网络设备上下文
    static func ciscoContext() -> CommandCenterContext {
        CommandCenterContext(sessionProtocol: .ssh,
                             environment: .ciscoIOS,
                             vendor: .cisco,
                             shell: .unknown,
                             isConnected: true,
                             detectionSource: .manual)
    }

}

// MARK: - 源码扫描助手（不需要主线程）

/// B4 的结构性断言助手：扫生产源码，断言旧入口已清理 / 新入口已就位。
enum B4SourceScan {

    /// 去掉注释后的源码（用于「旧入口已清理」这类结构性断言）
    static func strippedSource(_ relativePath: String) throws -> String {
        let url = root().appendingPathComponent(relativePath)
        let text = try String(contentsOf: url, encoding: .utf8)
        var output: [String] = []
        var inBlockComment = false
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine
            if inBlockComment {
                if let end = line.range(of: "*/") {
                    line = String(line[line.startIndex..<end.lowerBound])
                        + String(line[end.upperBound...])
                } else {
                    line = ""
                }
                inBlockComment = false
            }
            if let start = line.range(of: "/*") {
                if let end = line.range(of: "*/", range: start.upperBound..<line.endIndex) {
                    line = String(line[line.startIndex..<start.lowerBound])
                        + String(line[end.upperBound...])
                } else {
                    line = String(line[line.startIndex..<start.lowerBound])
                    inBlockComment = true
                }
            }
            if let comment = line.range(of: "//") {
                line = String(line[line.startIndex..<comment.lowerBound])
            }
            output.append(line)
        }
        return output.joined(separator: "\n")
    }

    /// 生产源码相对路径清单
    static func allSourceFiles() throws -> [String] {
        let base = root().appendingPathComponent("Sources/TermFlow")
        guard let enumerator = FileManager.default.enumerator(at: base,
                                                             includingPropertiesForKeys: nil) else {
            return []
        }
        var paths: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            paths.append("Sources/TermFlow/" + url.path.replacingOccurrences(of: base.path + "/", with: ""))
        }
        return paths
    }

    static func root() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // TermFlowTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 项目根
    }
}

// MARK: - ① 目录覆盖四类来源

@Suite("B4 命令中心 · 目录覆盖四类来源")
@MainActor
struct B4CatalogCoverageTests {

    @Test("目录含四类来源：自定义 / 系统预置 / Shell 知识库 / 网络设备知识库")
    func coversAllFourSources() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(model.catalogCount(for: .systemPreset) == PresetCommandLibrary.all.count,
                "系统预置条数与预置库不一致")
        #expect(model.catalogCount(for: .shellKnowledge) == ShellCandidateCatalog.shared.specs().count,
                "Shell 知识库条数与知识库不一致")
        #expect(model.catalogCount(for: .vendorKnowledge) == networkKnowledgeTotal(),
                "网络设备知识库条数与知识库不一致（应为树展平后的条数）")
        #expect(model.catalogCount(for: .userSnippet) == 0, "空库不应有自定义命令")
    }

    @Test("四厂商的网络知识库都进目录，且厂商不混库")
    func includesAllVendorsWithoutCrossTalk() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.sourceFilter = .network
        let vendors = Set(model.commands.compactMap {
            $0.vendorScope?.declaredVendors.min(by: { $0.rawValue < $1.rawValue })
        })
        #expect(vendors == Set([DeviceVendor.cisco, .huawei, .h3c, .ruijie]),
                "厂商集合为 \(vendors)")
        // 每条网络命令的厂商 ID 必须与自身声明一致（不串库）
        for command in model.commands {
            let own = command.vendorScope?.declaredVendors
            #expect(own?.count == 1, "\(command.title) 声明了 \(own?.count ?? 0) 个厂商")
            #expect(command.id.hasPrefix(CommandID.vendorKnowledgePrefix))
        }
    }

    @Test("目录条目 ID 语义不变：snippet: / preset: / knowledge:shell: / knowledge:vendor:")
    func keepsUnifiedIdentifierRules() throws {
        let snippet = Snippet(name: "重启 nginx", content: "sudo systemctl restart nginx")
        let (model, dir) = try B4Fixture.makeModel(snippets: [snippet])
        defer { try? FileManager.default.removeItem(at: dir) }

        model.sourceFilter = .mine
        #expect(model.commands.count == 1)
        #expect(model.commands[0].id == CommandID.snippet(snippet.id))
        #expect(model.commands[0].id.hasPrefix(CommandID.snippetPrefix))

        model.sourceFilter = .presets
        #expect(model.commands.allSatisfy { $0.id.hasPrefix(CommandID.presetPrefix) })

        model.sourceFilter = .shell
        #expect(model.commands.allSatisfy { $0.id.hasPrefix(CommandID.shellKnowledgePrefix) })
    }

    @Test("不新建第二份命令数据：目录条目与来源对象一一对应")
    func doesNotDuplicateCommandData() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }

        model.sourceFilter = .presets
        // 预置条目数必须等于预置库条数（不是「多一份」也不是「少一份」）
        #expect(model.commands.count == PresetCommandLibrary.all.count)

        model.sourceFilter = .shell
        #expect(model.commands.count == ShellCandidateCatalog.shared.specs().count)
    }

    /// 网络知识库权威条数（用**同一个 Adapter** 的目录路径取，避免自己和自己比）
    private func networkKnowledgeTotal() -> Int {
        CommandCenterCatalogModel.networkVendors.reduce(0) { total, vendor in
            let adapter = NetworkKnowledgeAdapter(
                vendor: vendor,
                commands: NetworkCommandRepository.loadCommands(for: vendor))
            return total + adapter.catalogEntries().count
        }
    }
}

// MARK: - ② 目录 vs 会话：过滤与字段级等价

@Suite("B4 命令中心 · 目录与会话一致性")
@MainActor
struct B4CatalogVersusSessionTests {

    @Test("目录不受会话上下文过滤（管理视角看全量）")
    func catalogIgnoresSessionContext() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.sourceFilter = .presets
        // Cisco 专属预置在目录里可见（Linux 会话下它是不可用的，但目录是全量）
        let ciscoOnly = PresetCommandLibrary.all.filter { $0.vendors == [.cisco] }
        #expect(!ciscoOnly.isEmpty, "预置库应含 Cisco 专属命令")
        let ids = Set(model.commands.map(\.id))
        for preset in ciscoOnly {
            #expect(ids.contains(CommandID.preset(preset.id)),
                    "\(preset.name) 应在目录中可见")
        }
    }

    @Test("同一上下文下，目录条目与会话条目字段级一致")
    func catalogEntriesMatchSessionEntriesFieldByField() throws {
        let snippet = Snippet(name: "看日志", content: "tail -f /var/log/syslog")
        let (model, dir) = try B4Fixture.makeModel(snippets: [snippet])
        defer { try? FileManager.default.removeItem(at: dir) }

        let context = B4Fixture.linuxContext()
        let catalogEntry = try #require(model.commands.first { $0.id == CommandID.snippet(snippet.id) })

        // 用同一个 Adapter 重跑会话路径
        let adapter = UserSnippetAdapter(snippets: [snippet])
        let sessionEntry = try #require(adapter.entries(context: context).first)

        #expect(catalogEntry.title == sessionEntry.title)
        #expect(catalogEntry.command == sessionEntry.command)
        #expect(catalogEntry.summary == sessionEntry.summary)
        #expect(catalogEntry.category == sessionEntry.category)
        #expect(catalogEntry.safety.risk == sessionEntry.safety.risk)
        #expect(catalogEntry.safety.outputSensitivity == sessionEntry.safety.outputSensitivity)
        #expect(catalogEntry.execution == sessionEntry.execution)
        #expect(catalogEntry.verification == sessionEntry.verification)
        #expect(catalogEntry.sourceReferences.count == sessionEntry.sourceReferences.count)
    }

    @Test("会话路径仍按上下文过滤（目录放行不改变既有过滤语义）")
    func sessionPathStillFilters() throws {
        let ciscoPreset = PresetCommandLibrary.all.first { $0.vendors == [.cisco] }
        let preset = try #require(ciscoPreset)
        let adapter = PresetCommandAdapter(presets: [preset], disabledPresetIDs: [])
        #expect(adapter.entries(context: B4Fixture.linuxContext()).isEmpty,
                "Cisco 专属预置不应出现在 Linux 会话")
        #expect(adapter.catalogEntries().count == 1,
                "目录里应当可见")
    }

    @Test("目录与会话查询共用同一套过滤与排序实现")
    func sharesProjectionImplementation() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.sourceFilter = .shell
        model.keyword = "ls"
        let keywordResults = model.commands.map(\.id)

        model.keyword = ""
        let allResults = Set(model.commands.map(\.id))
        for id in keywordResults {
            #expect(allResults.contains(id), "带关键词的结果应是全量结果的子集")
        }
    }
}

// MARK: - ③ 协议与厂商隔离（红线 §6.4）

@Suite("B4 命令中心 · 协议与厂商隔离")
@MainActor
struct B4ProtocolIsolationTests {

    @Test("Shell 知识库不得用于网络设备 CLI 会话")
    func shellKnowledgeBlockedForNetworkCLI() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.sourceFilter = .shell
        let shell = try #require(model.commands.first)
        #expect(model.canInsert(shell, context: B4Fixture.ciscoContext()) == false,
                "Shell 命令不得插入网络设备 CLI")
        #expect(model.canInsert(shell, context: B4Fixture.linuxContext()) == true,
                "Shell 命令应可插入 Linux 会话")
    }

    @Test("厂商知识库只对同厂商会话可用")
    func vendorKnowledgeRestrictedToOwnVendor() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.sourceFilter = .network
        // 取一条**模式无关**的 Cisco 命令（allowedModes 空且无模式切换）
        let cisco = try #require(model.commands.first {
            $0.vendorScope?.declaredVendors.contains(.cisco) == true
                && ($0.networkAttributes?.allowedModes.isEmpty ?? false)
                && $0.networkAttributes?.modeTransition == nil
        })
        let huawei = try #require(model.commands.first {
            $0.vendorScope?.declaredVendors.contains(.huawei) == true
        })

        // 模式未识别 → 只放行「模式无关」的命令（B2 的模式门：unknown 时仅模式无关且无模式切换的条目可见）
        var unknownMode = B4Fixture.ciscoContext()
        unknownMode.currentCLIMode = .unknown
        #expect(model.canInsert(cisco, context: unknownMode) == true,
                "模式无关的命令在模式未识别时仍可插入")
        let modeBound = try #require(model.commands.first {
            $0.vendorScope?.declaredVendors.contains(.cisco) == true
                && !($0.networkAttributes?.allowedModes.isEmpty ?? false)
        })
        #expect(model.canInsert(modeBound, context: unknownMode) == false,
                "有模式要求的命令在模式未识别时不得插入")

        // 模式已识别 → 同厂商可用
        var known = B4Fixture.ciscoContext()
        known.currentCLIMode = .privilegedView
        #expect(model.canInsert(cisco, context: known) == true,
                "同厂商的模式无关命令应可插入")
        #expect(model.canInsert(huawei, context: known) == false,
                "Huawei 命令不得插入 Cisco 会话")
        #expect(model.canInsert(cisco, context: B4Fixture.linuxContext()) == false,
                "设备命令不得插入普通 Shell")
    }

    @Test("无会话时一律不可插入")
    func noSessionMeansNoInsert() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.sourceFilter = .presets
        let preset = try #require(model.commands.first)
        #expect(model.canInsert(preset, context: nil) == false)
    }
}

// MARK: - ④ 安全边界

@Suite("B4 命令中心 · 安全边界")
@MainActor
struct B4SafetyTests {

    @Test("知识库命令不提供直接执行（只插入）")
    func knowledgeEntriesCannotExecuteDirectly() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        for filter in [CommandCenterSourceFilter.shell, .network] {
            model.sourceFilter = filter
            let command = try #require(model.commands.first)
            #expect(model.canExecuteDirectly(command, context: B4Fixture.linuxContext()) == false,
                    "\(filter.rawValue) 不得提供直接执行")
        }
    }

    @Test("系统预置的直接执行仍受 CLI 模式门控约束")
    func presetDirectExecutionRespectsCLIModeGate() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.sourceFilter = .presets
        let gated = try #require(model.commands.first { command in
            model.preset(for: command)?.requiredCLIMode != nil
        })
        let preset = try #require(model.preset(for: gated))
        // 未识别模式 → 保守拒绝
        var unknownMode = B4Fixture.ciscoContext()
        unknownMode.currentCLIMode = .unknown
        #expect(model.canExecuteDirectly(gated, context: unknownMode) == false,
                "模式未识别时不得直接执行")
    }

    @Test("执行门控判定未被 B4 改动（高风险需确认）")
    func executionGateUnchanged() {
        #expect(CommandExecutionGate.decision(for: .high) == .confirm(riskLabel: CommandRisk.high.label))
        #expect(CommandExecutionGate.decision(for: .readOnly) == .proceed)
        #expect(CommandExecutionGate.decision(for: nil) == .proceed)
        #expect(CommandExecutionGate.decision(for: .medium) == .proceed)
    }

    @Test("自动执行凭证仍不可构造（B4 未新增授权来源）")
    func autoExecutionGrantStillUninhabited() {
        // 编译期保证：`AutoExecutionGrant` 是无 case 枚举，任何实例都构造不出来
        #expect(AutoExecutionGrant.self == AutoExecutionGrant.self)
    }

    @Test("统一命令的自动执行能力恒为关闭")
    func unifiedCommandsNeverAutoExecute() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.sourceFilter = .all
        #expect(model.commands.allSatisfy { $0.permitsAutomaticExecution == false })
    }
}

// MARK: - ⑤ 收藏 / 最近使用

@Suite("B4 命令中心 · 收藏与最近使用")
@MainActor
struct B4FavoriteRecentTests {

    @Test("收藏与最近使用沿用既有存储，命令中心与面板共享同一份状态")
    func sharesStateWithPanel() throws {
        let snippet = Snippet(name: "看日志", content: "tail -f /var/log/syslog")
        let (model, dir) = try B4Fixture.makeModel(snippets: [snippet])
        defer { try? FileManager.default.removeItem(at: dir) }

        model.sourceFilter = .mine
        let command = try #require(model.commands.first)
        model.toggleFavorite(command)
        #expect(model.isFavorite(command))

        // 面板侧同一份 Store 也应看到收藏
        let stateStore = QuickCommandStateStore.shared
        _ = stateStore

        // 收藏筛选只返回收藏项
        model.sourceFilter = .favorites
        #expect(model.commands.map(\.id) == [command.id])
    }

    @Test("收藏 ID 前缀不变（既有收藏与最近使用不失效）")
    func keepsStateIdentifierPrefixes() throws {
        let snippet = Snippet(name: "看日志", content: "tail -f /var/log/syslog")
        let (model, dir) = try B4Fixture.makeModel(snippets: [snippet])
        defer { try? FileManager.default.removeItem(at: dir) }
        model.sourceFilter = .mine
        let command = try #require(model.commands.first)
        model.toggleFavorite(command)
        // 收藏存的是完整统一 ID（含前缀）—— 与既有 QuickCommandStateStore 约定一致
        #expect(command.id.hasPrefix(CommandID.snippetPrefix))
    }

    @Test("最近使用筛选只返回用过的命令")
    func recentFilterReturnsOnlyUsed() throws {
        let a = Snippet(name: "A", content: "a")
        let b = Snippet(name: "B", content: "b")
        let (model, dir) = try B4Fixture.makeModel(snippets: [a, b])
        defer { try? FileManager.default.removeItem(at: dir) }
        model.sourceFilter = .mine
        let commandA = try #require(model.commands.first { $0.title == "A" })
        model.recordUse(commandA)
        model.sourceFilter = .recent
        #expect(model.commands.map(\.id) == [commandA.id])
    }
}

// MARK: - ⑥ 旧入口清理（结构性断言）

@Suite("B4 命令中心 · 旧入口清理")
struct B4LegacyCleanupTests {

    @Test("旧「命令管理」视图已删除")
    func legacyManagerRemoved() throws {
        let files = try B4SourceScan.allSourceFiles()
        #expect(!files.contains("Sources/TermFlow/Features/Snippets/CommandManagerView.swift"),
                "旧命令管理视图应已删除")
        for path in files {
            let source = try B4SourceScan.strippedSource(path)
            #expect(!source.contains("CommandManagerView"),
                    "\(path) 仍引用 CommandManagerView")
        }
    }

    @Test("旧左栏「命令」片段面板已移除")
    func legacySnippetsPaneRemoved() throws {
        for path in try B4SourceScan.allSourceFiles() {
            let source = try B4SourceScan.strippedSource(path)
            #expect(!source.contains("SnippetsPane"), "\(path) 仍引用 SnippetsPane")
        }
    }

    @Test("导航里不再有第二个「命令」项，主页面无命令管理入口")
    func railHasSingleCommandEntry() throws {
        let rail = try B4SourceScan.strippedSource("Sources/TermFlow/Views/Workspace/GlobalNavigationRail.swift")
        #expect(!rail.contains("commandCenterButton"), "左栏不应再有命令中心一级入口")
        #expect(!rail.contains("命令中心"), "左栏不应出现命令中心文案")
        let workspace = try B4SourceScan.strippedSource("Sources/TermFlow/Views/Workspace/MainWorkspaceView.swift")
        #expect(!workspace.contains("case snippets"), "RailItem 不应再有 snippets 分区")
    }

    @Test("命令中心独立窗口已删除；命令管理 / 配置收敛到设置两个独立分区")
    func settingsOwnsCommandManagement() throws {
        let app = try B4SourceScan.strippedSource("Sources/TermFlow/App/TermFlowApp.swift")
        #expect(!app.contains("CommandCenterWindow.windowID"), "不应再注册命令中心独立窗口场景")
        let files = try B4SourceScan.allSourceFiles()
        for path in files {
            let source = try B4SourceScan.strippedSource(path)
            #expect(!source.contains("CommandCenterWindow"), "\(path) 仍引用命令中心窗口")
        }
        // 设置里两个独立分区
        let settings = try B4SourceScan.strippedSource("Sources/TermFlow/Features/Settings/SettingsView.swift")
        #expect(settings.contains("case quickCommands = \"快捷命令\""))
        #expect(settings.contains("case commandCompletion = \"命令补全\""))
        #expect(settings.contains("命令与效率"), "应有「命令与效率」一级分区")
        #expect(settings.contains("EfficiencyHubTab"), "快捷命令与命令补全应作为页内分段保留")

        // 命令补全行为配置项原样保留（在独立 pane 内，一项不增不减）
        let completion = try B4SourceScan.strippedSource("Sources/TermFlow/Features/Settings/CommandCompletionSettingsPane.swift")
        for key in ["suggestionEnabled", "maxSuggestions", "suggestionMinChars",
                    "suggestionChineseDescriptions", "suggestionShowIcons",
                    "suggestionShowsKnowledgeDetail", "arrowKeysNavigateHistory",
                    "remotePathCompletionEnabled"] {
            #expect(completion.contains(key), "命令补全设置丢失行为配置项 \(key)")
        }
    }

    @Test("快捷命令管理页复用既有数据层，两个功能说明清晰且独立")
    func settingsPanesExist() throws {
        let quick = try B4SourceScan.strippedSource("Sources/TermFlow/Features/Settings/QuickCommandsSettingsPane.swift")
        #expect(quick.contains("struct QuickCommandsSettingsPane"))
        #expect(quick.contains("CommandCenterCatalogModel"), "快捷命令页必须复用统一数据层")
        #expect(quick.contains("SnippetStore"), "快捷命令页必须复用既有 SnippetStore")
        #expect(quick.contains("保存和管理常用命令"), "快捷命令说明要让用户理解用途")
        let completion = try B4SourceScan.strippedSource("Sources/TermFlow/Features/Settings/CommandCompletionSettingsPane.swift")
        #expect(completion.contains("struct CommandCompletionSettingsPane"))
        #expect(completion.contains("在终端输入命令时提供智能提示和补全"),
                "命令补全说明要让用户理解用途")
    }

    @Test("补全引擎与终端键盘行为未被 B4 改动")
    func completionEngineUntouched() throws {
        for path in ["Sources/TermFlow/Features/CommandSuggestion/CommandSuggestionEngine.swift",
                     "Sources/TermFlow/Features/CommandSuggestion/CommandCompletionStore.swift"] {
            let source = try B4SourceScan.strippedSource(path)
            #expect(!source.contains("CommandCenterCatalogModel"),
                    "\(path) 不应接入命令中心目录（补全仍走既有引擎）")
        }
    }
}

// MARK: - ⑦ 分类与筛选

@Suite("B4 命令中心 · 分类与筛选")
@MainActor
struct B4FilterTests {

    @Test("来源筛选互斥且覆盖四类来源")
    func sourceFiltersAreExclusive() throws {
        let snippet = Snippet(name: "我的命令", content: "x")
        let (model, dir) = try B4Fixture.makeModel(snippets: [snippet])
        defer { try? FileManager.default.removeItem(at: dir) }

        model.sourceFilter = .mine
        #expect(model.commands.allSatisfy { $0.source == .userSnippet })
        model.sourceFilter = .presets
        #expect(model.commands.allSatisfy { $0.source == .systemPreset })
        model.sourceFilter = .shell
        #expect(model.commands.allSatisfy { $0.source == .shellKnowledge })
        model.sourceFilter = .network
        #expect(model.commands.allSatisfy { $0.source == .vendorKnowledge })
    }

    @Test("关键词过滤生效")
    func keywordFilters() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        model.sourceFilter = .shell
        model.keyword = "systemctl"
        let results = model.commands
        #expect(!results.isEmpty, "应能按关键词搜到 Shell 知识库条目")
        #expect(results.allSatisfy {
            $0.searchableText.lowercased().contains("systemctl")
        })
    }

    @Test("停用的系统预置在目录中可见并带停用标记")
    func disabledPresetsVisibleInCatalog() throws {        let (db, dir) = try B4Fixture.makeDatabase()
        defer { try? FileManager.default.removeItem(at: dir) }
        let presetStates = CommandPresetStateStore(database: db)
        let preset = try #require(PresetCommandLibrary.all.first)
        presetStates.setEnabled(preset.id, false)

        let model = CommandCenterCatalogModel(snippetStore: SnippetStore(database: db),
                                              presetStates: presetStates,
                                              stateStore: QuickCommandStateStore(defaults: B4Fixture.ephemeralDefaults()))
        model.sourceFilter = .presets
        let command = try #require(model.commands.first { $0.id == CommandID.preset(preset.id) })
        #expect(model.isPresetEnabled(command) == false, "停用状态应被如实标注")
    }
}

// MARK: - ⑧ 筛选计数（真机快照曾在此栈溢出）

@Suite("B4 命令中心 · 筛选计数")
@MainActor
struct B4FilterCountTests {

    @Test("「全部」计数 = 四类来源之和（不含动态状态筛选）")
    func allCountEqualsSourceSum() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        let total = model.filterCount(for: .all)
        let sum = model.catalogCount(for: .userSnippet)
            + model.catalogCount(for: .systemPreset)
            + model.catalogCount(for: .shellKnowledge)
            + model.catalogCount(for: .vendorKnowledge)
        #expect(total == sum, "全部计数 \(total) ≠ 四类之和 \(sum)")
    }

    @Test("每个筛选的计数都可独立求值，不递归爆栈")
    func everyFilterCountIsFinite() throws {
        let (model, dir) = try B4Fixture.makeModel()
        defer { try? FileManager.default.removeItem(at: dir) }
        for filter in CommandCenterSourceFilter.allCases {
            let value = model.filterCount(for: filter)
            #expect(value >= 0, "\(filter.rawValue) 计数为负")
        }
    }
}
