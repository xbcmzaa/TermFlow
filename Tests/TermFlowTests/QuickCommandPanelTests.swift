import Testing
import Foundation
@testable import TermFlow

// MARK: - 快捷命令面板测试（v0.36.0）
//
// 覆盖：分类映射、状态持久化（收藏/最近使用）、数据源适配与来源隔离、
// 300 条命令下的搜索/分类性能。补全引擎与网络知识库不在本套件范围（由原有测试保障）。

@MainActor
@Suite("快捷命令面板 v0.36.0")
struct QuickCommandPanelTests {

    @Test("分类映射：既有 category/tags 单向映射，未知分类返回 nil")
    func categoryMapping() {
        #expect(QuickCommandCategory.map(category: "网络诊断", tags: []) == .network)
        #expect(QuickCommandCategory.map(category: "服务与日志", tags: ["日志"]) == .logs)
        #expect(QuickCommandCategory.map(category: "进程与资源", tags: ["CPU"]) == .cpuMemory)
        #expect(QuickCommandCategory.map(category: "基础信息", tags: []) == .systemInfo)
        #expect(QuickCommandCategory.map(category: "文件与磁盘", tags: []) == .diskFiles)
        #expect(QuickCommandCategory.map(category: "devops", tags: []) == .docker)
        #expect(QuickCommandCategory.map(category: "未知分类", tags: []) == nil)
        #expect(QuickCommandCategory.paletteOrder.count == QuickCommandCategory.allCases.count)
    }

    @Test("状态存储：收藏切换、最近使用去重与上限、清空、跨实例持久化")
    func statePersistence() {
        let suiteName = "QuickCommandPanelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = QuickCommandStateStore(defaults: defaults)
        let presetID = "preset:linux.posix.uptime"

        #expect(!store.isFavorite(presetID))
        store.toggleFavorite(presetID)
        #expect(store.isFavorite(presetID))
        store.toggleFavorite(presetID)
        #expect(!store.isFavorite(presetID))
        store.toggleFavorite(presetID)

        for index in 0..<25 {
            store.recordUse("snippet:\(index)")
        }
        #expect(store.recentIDs().count == 20, "最近使用应有上限 20")
        #expect(store.recentIDs().first == "snippet:24", "最近使用应倒序")
        store.recordUse("snippet:3")
        #expect(store.recentIDs().first == "snippet:3", "重复使用应移到队首")
        #expect(store.recentIDs().filter { $0 == "snippet:3" }.count == 1, "不应产生重复项")

        let reloaded = QuickCommandStateStore(defaults: defaults)
        #expect(reloaded.isFavorite(presetID), "收藏应持久化")
        #expect(reloaded.recentIDs().count == 20, "最近使用应持久化")
        reloaded.clearRecents()
        #expect(reloaded.recentIDs().isEmpty, "清空最近使用")
        #expect(reloaded.isFavorite(presetID), "清空最近不应影响收藏")
    }

    @Test("数据源适配：自定义与内置命令来源隔离，不写回对方存储")
    func sourceIsolation() {
        var snippet = Snippet(name: "我的命令", content: "echo hi", note: "测试")
        snippet.category = "监控"
        let preset = PresetCommand(
            id: "test.posix.uptime", name: "运行时间", commandTemplate: "uptime",
            description: "查看运行时间", category: "基础信息",
            protocols: [.ssh], environments: [.genericTerminal], vendors: [.unknown]
        )
        let context = CommandCenterContext(sessionProtocol: .ssh, environment: .genericTerminal,
                                           vendor: .unknown, isConnected: true,
                                           detectionSource: .manual)

        // B1-C：两来源装配的唯一生产入口已收敛到统一查询（面板回退通路只出自定义命令）
        let commands = UserSnippetAdapter(snippets: [snippet]).entries(context: context)
            + PresetCommandAdapter(presets: [preset]).entries(context: context)
        let items = QuickCommandCatalog.items(from: commands)

        #expect(items.count == 2)
        let custom = items.first { $0.source == .custom }
        let system = items.first { $0.source == .system }
        #expect(custom?.id.hasPrefix("snippet:") == true)
        #expect(custom?.snippetID != nil)
        #expect(system?.id == "preset:test.posix.uptime")
        #expect(system?.presetID == "test.posix.uptime")
        #expect(system?.category == .systemInfo)
    }

    @Test("300 条命令：适配、搜索与分类过滤性能")
    func performanceWith300Commands() {
        var snippets: [Snippet] = []
        for index in 0..<300 {
            var snippet = Snippet(
                name: "命令 \(index)",
                content: "echo command-\(index)",
                note: "第 \(index) 条测试命令"
            )
            snippet.category = index % 2 == 0 ? "网络诊断" : "服务与日志"
            snippets.append(snippet)
        }

        let start = Date()
        let items = QuickCommandCatalog.makeSnippetItems(snippets: snippets, context: nil)
        #expect(items.count == 300)

        let network = QuickCommandCatalog.filter(items: items, category: .network,
                                                 searchText: "", favoriteIDs: [], recentIDs: [])
        #expect(network.count == 150)

        let searched = QuickCommandCatalog.filter(items: items, category: .all,
                                                  searchText: "命令 299",
                                                  favoriteIDs: [], recentIDs: [])
        #expect(searched.count == 1)

        let empty = QuickCommandCatalog.filter(items: items, category: .all,
                                               searchText: "不存在的命令xyz",
                                               favoriteIDs: [], recentIDs: [])
        #expect(empty.isEmpty)

        let elapsed = Date().timeIntervalSince(start)
        #expect(elapsed < 2.0, "300 条命令的适配+搜索+分类应在 2 秒内完成（实测 \(elapsed) 秒）")
    }
}
