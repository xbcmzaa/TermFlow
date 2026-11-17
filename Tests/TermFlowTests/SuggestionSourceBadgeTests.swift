import Testing
import Foundation
@testable import TermFlow

// MARK: - 候选来源标注（v0.32.0 技术方案 §2.5，测试映射「候选来源 v2/v3」）
//
// source（候选如何产生）与 knowledgeSource（知识资料出处）严格分开：
// 两者混用断言不存在——知识库 JSON 无候选级 source 字段、候选无资料级字段。

@Suite("候选来源·标注与徽标（§2.5）")
@MainActor
struct SuggestionSourceBadgeTests {

    private func makeStore() throws -> (CommandCompletionStore, UserDefaults) {
        let suite = "source-badge-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let specs = [
            CommandSpec(name: "ls", summary: "列出文件", summaryEN: "list",
                        category: .basic, origin: .builtin),
            CommandSpec(name: "lsof", summary: "打开文件列表", summaryEN: "list open files",
                        category: .system, origin: .builtin)
        ]
        let store = CommandCompletionStore.makeForTesting(builtins: specs, defaults: defaults)
        return (store, defaults)
    }

    @Test("目录组装标注 origin：内置 builtin / 历史 history；候选 source 按此映射")
    func catalogOriginAnnotation() throws {
        let (store, _) = try makeStore()
        // 记录一条历史命令（非内置、非自定义 → 历史条目）
        store.recordUsage("htop")
        let catalog = store.catalog
        #expect(catalog.first { $0.name == "ls" }?.origin == .builtin)
        #expect(catalog.first { $0.name == "htop" }?.origin == .history,
                "历史命令条目应标 origin = history")

        // 匹配层映射：历史候选 source == .history；内置候选 source == .knowledge
        let candidates = CommandMatcher.candidates(for: "l", in: catalog, maxCount: 10)
        let ls = candidates.first { $0.spec.name == "ls" }
        #expect(ls?.source == .knowledge, "内置命令候选应标 source = knowledge")
        let historyCandidates = CommandMatcher.candidates(for: "ht", in: catalog, maxCount: 10)
        let htop = historyCandidates.first { $0.spec.name == "htop" }
        #expect(htop?.source == .history, "历史命令候选应标 source = history")
    }

    @Test("五级匹配（全等/前缀/别名/模糊/关键词）的来源标注一致")
    func allMatchKindsCarrySource() throws {
        let (_, _) = try makeStore()
        let specs = [
            CommandSpec(name: "git", summary: "版本控制", summaryEN: "git",
                        category: .devops, aliases: ["g"], keywords: ["版本"],
                        origin: .builtin),
            CommandSpec(name: "gustom", summary: "历史", summaryEN: "",
                        category: .basic, origin: .history)
        ]
        // 全等 / 前缀 / 别名 / 模糊 / 关键词 五种命中路径都携带正确 source
        let exact = CommandMatcher.candidates(for: "git", in: specs).first { $0.spec.name == "git" }
        #expect(exact?.source == .knowledge)
        let prefix = CommandMatcher.candidates(for: "gi", in: specs).first { $0.spec.name == "git" }
        #expect(prefix?.source == .knowledge)
        let alias = CommandMatcher.candidates(for: "g", in: specs).first { $0.spec.name == "git" }
        #expect(alias?.source == .knowledge)
        let fuzzy = CommandMatcher.candidates(for: "gus", in: specs).first { $0.spec.name == "gustom" }
        #expect(fuzzy?.source == .history, "模糊命中的历史命令也必须标 history")
        let keyword = CommandMatcher.candidates(for: "版本", in: specs).first { $0.spec.name == "git" }
        #expect(keyword?.source == .knowledge)
    }

    @Test("徽标文案：未验证网络候选「知识库·未验证」；历史「历史」；Shell 内置/远程不显示")
    func badgeLabels() {
        // 网络 verified=false（首批全部如此）——如实展示未验证
        let unverified = SuggestionCandidate.makeNetwork(
            nodeName: "display", fullCommandText: "display",
            summary: "查看设备状态", token: "dis", vendor: .huawei,
            verified: false, knowledgeSource: "华为产品文档整理（未实机核实）")
        #expect(unverified.sourceBadgeLabel == "知识库·未验证")

        // 未来实机核实后（verified=true）显示「知识库」——不冒充已验证是红线
        let verified = SuggestionCandidate.makeNetwork(
            nodeName: "display", fullCommandText: "display",
            summary: "查看设备状态", token: "dis", vendor: .huawei,
            verified: true, knowledgeSource: "实机核实")
        #expect(verified.sourceBadgeLabel == "知识库")

        // 历史候选
        let history = SuggestionCandidate(
            spec: CommandSpec(name: "htop", summary: "历史", summaryEN: "",
                               category: .basic, origin: .history),
            matchKind: .prefix, highlightRanges: [], source: .history)
        #expect(history.sourceBadgeLabel == "历史")

        // Shell 内置/自定义/远程候选：分类标签已表达来源，不加徽标（避免噪声）
        let builtin = SuggestionCandidate(
            spec: CommandSpec(name: "ls", summary: "列出", summaryEN: "",
                               category: .basic, origin: .builtin),
            matchKind: .prefix, highlightRanges: [])
        #expect(builtin.source == .knowledge)
        #expect(builtin.sourceBadgeLabel == nil)
        let remote = SuggestionCandidate.makeRemote(
            RemoteCandidate(kind: .path, displayName: "docs/",
                            insertText: "docs/", summary: "远程目录"),
            token: "cd", parentCommand: nil)
        #expect(remote.source == .remote)
        #expect(remote.sourceBadgeLabel == nil)
    }

    @Test("两类来源不混用：知识库 JSON 无候选级 source 字段；候选结构无资料级 knowledgeSource")
    func noFieldMixing() throws {
        // ① 知识库 JSON（物理文本）不含候选级 "source" 字段名
        for (_, fileName) in NetworkCommandRepository.vendorFileNames {
            let url = try #require(Bundle.module.url(forResource: fileName, withExtension: "json"))
            let text = try String(contentsOf: url, encoding: .utf8)
            #expect(!text.contains("\"source\""),
                    "\(fileName) 不得含候选级 source 字段（来源标注属候选结构）")
        }
        // ② 候选的资料出处只经 network 载荷携带（knowledgeSource 在
        // NetworkSuggestionInfo 内，与 SuggestionCandidateSource 枚举互不相干）：
        // 网络候选的 source 恒 .knowledge（产生机制），knowledgeSource 是资料出处
        let candidate = SuggestionCandidate.makeNetwork(
            nodeName: "show", fullCommandText: "show version",
            summary: "查看版本", token: "sh", vendor: .cisco,
            verified: false, knowledgeSource: "Cisco 官方配置指南整理（未实机核实）")
        #expect(candidate.source == .knowledge)
        #expect(candidate.network?.knowledgeSource == "Cisco 官方配置指南整理（未实机核实）")
        // ③ 非网络候选不携带资料出处载荷
        let shell = SuggestionCandidate(
            spec: CommandSpec(name: "ls", summary: "", summaryEN: "", category: .basic),
            matchKind: .prefix, highlightRanges: [])
        #expect(shell.network == nil)
    }
}
