import Testing
import Foundation
@testable import TermFlow

// MARK: - 命令管理（补全）：使用频次 / 置顶 / 加锁 / 删除 / 自定义命令

@MainActor
@Suite("命令补全·命令管理")
struct CommandCompletionStoreTests {

    private func makeStore() -> (CommandCompletionStore, UserDefaults, String) {
        let suite = "CommandCompletionStoreTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let specs = [
            CommandSpec(name: "ls", summary: "列出目录", summaryEN: "list", category: .basic),
            CommandSpec(name: "lsof", summary: "打开的文件", summaryEN: "list open files", category: .system),
            CommandSpec(name: "grep", summary: "文本搜索", summaryEN: "search", category: .basic)
        ]
        let store = CommandCompletionStore.makeForTesting(builtins: specs, defaults: defaults)
        return (store, defaults, suite)
    }

    @Test("使用频次记录：过滤路径/参数/变量，未知命令进入历史库")
    func recordUsageFiltersNoise() throws {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        for name in ["git", "git", "git", "./script.sh", "~/bin/tool", "--flag", "$HOME", "a=b", "#注释"] {
            store.recordUsage(name)
        }

        #expect(store.entry(for: "git").usage == 3)
        #expect(store.entry(for: "./script.sh").usage == 0)
        #expect(store.entry(for: "--flag").usage == 0)
        #expect(store.entry(for: "$HOME").usage == 0)
        #expect(store.entry(for: "a=b").usage == 0)

        let catalog = store.catalog
        #expect(catalog.contains { $0.name == "git" }, "历史命令应进入补全命令库")
        #expect(!catalog.contains { $0.name == "./script.sh" })
    }

    @Test("置顶与频次加成：置顶永远排第一，加成提升同级排序")
    func rankingAffectsOrder() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let base = CommandMatcher.candidates(for: "l", in: store.catalog, maxCount: 10,
                                             ranking: store.ranking)
        #expect(base.first?.spec.name == "ls")

        store.setBoost("lsof", to: 5)
        let boosted = CommandMatcher.candidates(for: "l", in: store.catalog, maxCount: 10,
                                                ranking: store.ranking)
        #expect(boosted.first?.spec.name == "lsof", "加成后 lsof 应排到 ls 前")

        store.setBoost("lsof", to: 0)
        store.togglePinned("lsof")
        let pinned = CommandMatcher.candidates(for: "l", in: store.catalog, maxCount: 10,
                                               ranking: store.ranking)
        #expect(pinned.first?.spec.name == "lsof", "置顶永远排第一")
    }

    @Test("删除内置命令后不再出候选，恢复后回归")
    func hideAndRestore() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.hide("grep")
        #expect(!store.catalog.contains { $0.name == "grep" })
        #expect(store.visiblePromptCount == 2)

        store.restore("grep")
        #expect(store.catalog.contains { $0.name == "grep" })
    }

    @Test("加锁：禁止删除，且清空记录时保留使用次数")
    func lockProtectsRecords() {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.recordUsage("ls")
        store.recordUsage("grep")
        store.toggleLocked("ls")
        store.setBoost("ls", to: 3)

        store.clearRecords()
        #expect(store.entry(for: "ls").usage == 1)
        #expect(store.entry(for: "ls").boost == 3)
        #expect(store.entry(for: "grep").usage == 0)

        let countBeforeHide = store.catalog.count
        store.hide("ls")
        #expect(store.catalog.count == countBeforeHide, "加锁命令不可删除")
    }

    @Test("自定义命令：参与补全、支持说明、重名与空命令被拒绝")
    func customCommands() throws {
        let (store, defaults, suite) = makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        try store.upsertCustom(CustomCompletionCommand(command: "kubectl get pods -A",
                                                       note: "查看全部 Pod"))
        #expect(store.catalog.contains { $0.name == "kubectl get pods -A" })

        let candidates = CommandSuggestionEngine(specs: store.catalog)
            .commandSuggestions(for: "kubectl", catalog: store.catalog, ranking: store.ranking)
        #expect(candidates.first?.displayName == "kubectl get pods -A",
                "自定义命令应能被补全")
        #expect(candidates.first?.displaySummary == "查看全部 Pod")

        #expect(throws: CommandCompletionStore.CustomValidationError.self) {
            try store.upsertCustom(CustomCompletionCommand(command: "ls", note: "内置重名"))
        }
        #expect(throws: CommandCompletionStore.CustomValidationError.self) {
            try store.upsertCustom(CustomCompletionCommand(command: "   ", note: "空命令"))
        }

        let id = try #require(store.customCommands.first?.id)
        store.deleteCustom(id: id)
        #expect(!store.catalog.contains { $0.name == "kubectl get pods -A" })
    }

    @Test("自定义整条命令按原样填入（不整体加引号）")
    func acceptPayloadForCustomCommandLine() {
        let raw = SuggestionController.acceptPayload(
            leading: "kubectl", target: "kubectl get pods -A",
            trailingSpace: false, rawCommandLine: true)
        #expect(String(decoding: raw, as: UTF8.self) == " get pods -A")

        let tab = SuggestionController.acceptPayload(
            leading: "kubectl", target: "kubectl get pods -A",
            trailingSpace: true, rawCommandLine: true)
        #expect(String(decoding: tab, as: UTF8.self) == " get pods -A ")
    }

    @Test("管理版本号进入补全指纹：管理变更会触发候选重算")
    func managementRevisionInFingerprint() {
        let context = CommandContextParser.parse(line: "ls", cursorOffset: 2)
        let before = SuggestionController.inputFingerprint(
            context: context, mode: .heuristic, dismissedToken: nil,
            suggestionEnabled: true, minChars: 1, maxSuggestions: 10,
            remoteEnabled: true, managementRevision: 1)
        let after = SuggestionController.inputFingerprint(
            context: context, mode: .heuristic, dismissedToken: nil,
            suggestionEnabled: true, minChars: 1, maxSuggestions: 10,
            remoteEnabled: true, managementRevision: 2)
        #expect(before != after)
    }
}
