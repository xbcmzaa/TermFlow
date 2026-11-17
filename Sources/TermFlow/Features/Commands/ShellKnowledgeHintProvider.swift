import Foundation

// MARK: - Shell 知识库 · 读侧提示服务（Phase B / B3-B）
//
// 架构依据：`docs/COMMAND_CENTER_DECISION_RECORD.md` **ADR-022**、
// `docs/PHASE_B_B3_AUDIT.md` §4.2。
//
// ## 它是什么 / 不是什么
//
// **是**：把「候选弹窗里某条 Shell 候选」翻译成「这条命令怎么用」的只读查询入口 ——
// 说明、参数、别名、插入模板、是否需要远端验证。
//
// **不是**：不生成候选、不排序、不参与键盘决策、不写任何存储。
// 候选集合与顺序仍由 `CommandSuggestionEngine` 决定（`SuggestionController`），
// 本服务只回答「已经出现的这条候选，知识库里怎么写的」。
//
// ## 为什么必须统一查询层取数（任务书 §4.2「不新建第二套知识库」）
//
// 知识库唯一持有者是 `CommandSpecRepository`（106 条 / 5 份 JSON）。
// 本服务内部建一个**只挂 Shell Adapter** 的 `CommandCenterQueryService`：
//   - 数据来源与面板、补全引擎**同一份 JSON**（不是复制）；
//   - 字段映射与面板 `UnifiedCommand` **同一套 Adapter**（不是第二套映射）；
//   - 因此「弹窗里看到的说明」与「面板里看到的说明」不可能漂移。
//
// ## 性能
//
// 首次查询构建 106 条索引（实测 < 2 ms），之后**按命令名 memoize**：
// 选中项在弹窗里上下移动时是字典命中，不重新查询。
// 未命中（自定义 / 历史 / 远程候选）同样缓存为「查过且不存在」，避免重复扫库。

/// Shell 知识库读侧提示服务（主线程使用）
@MainActor
final class ShellKnowledgeHintProvider {

    /// 全局实例（弹窗按选中项查询；不含任何用户数据）
    static let shared = ShellKnowledgeHintProvider()

    /// 提示查询用的固定上下文
    ///
    /// Shell 知识库**没有**环境 / 厂商 / 协议维度（`CommandSpec` 无这些字段，
    /// 见 `ShellKnowledgeAdapter` 注释），因此这里的上下文对结果**没有任何影响**，
    /// 只是 `CommandCenterQueryService` 的入参要求。
    /// 取值选「Linux + bash + 已连接」，是最不可能触发任何来源级过滤的组合。
    static let probeContext = CommandCenterContext(
        sessionProtocol: .ssh,
        environment: .linuxPosix,
        vendor: .linux,
        shell: .bash,
        isConnected: true,
        detectionSource: .manual
    )

    private var service: CommandCenterQueryService?
    private var hits: [String: UnifiedCommand] = [:]
    private var misses: Set<String> = []
    /// 实际发起过的统一查询次数（诊断 / 测试用：证明缓存命中后不再查询）
    private(set) var queryCount = 0

    init() {}

    // MARK: 查询

    /// 按命令名取知识条目（nil = 知识库里没有这条命令）
    ///
    /// - Parameter name: 候选的 `spec.name`（Shell 候选即命令名本身）
    func hint(named name: String) -> UnifiedCommand? {
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        if let cached = hits[key] { return cached }
        if misses.contains(key) { return nil }

        let results = query(keyword: key)
        // 精确同名优先：关键词是子串匹配，`ls` 会同时命中 `lsblk`，
        // 候选详情必须对得上「用户选中的那一条」，因此只接受 title 全等。
        if let exact = results.first(where: { $0.title.caseInsensitiveCompare(key) == .orderedSame }) {
            hits[key] = exact
            return exact
        }
        misses.insert(key)
        return nil
    }

    /// 按输入 token 取候选详情（供测试与将来的扩展使用；**不用于生成候选**）
    func hints(matching token: String, limit: Int = 5) -> [UnifiedCommand] {
        let key = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, limit > 0 else { return [] }
        return Array(query(keyword: key).prefix(limit))
    }

    /// 清空缓存（知识库文件变化 / 测试隔离用）
    func reset() {
        service = nil
        hits.removeAll(keepingCapacity: true)
        misses.removeAll(keepingCapacity: true)
        queryCount = 0
    }

    // MARK: 内部

    private func query(keyword: String) -> [UnifiedCommand] {
        let service = ensureService()
        queryCount += 1
        var query = CommandQuery(keyword: keyword)
        // 只查 Shell 知识库：候选详情不能把「同名预置命令」的内容拿过来展示
        query.sourceKinds = [.shellKnowledge]
        // 单来源，无跨来源折叠可言；显式关闭以避免未来接入多来源时语义漂移
        query.deduplicatesResults = false
        return service.query(query, context: Self.probeContext)
    }

    private func ensureService() -> CommandCenterQueryService {
        if let service { return service }
        let built = CommandCenterQueryService(
            adapters: [ShellKnowledgeAdapter(specs: CommandSpecRepository.loadBuiltins())]
        )
        service = built
        return built
    }
}

// MARK: - 提示的展示投影
//
// 只做「读」，不新增事实：每个字段都能在 `UnifiedCommand` 上原样指到，
// 不做拼接推断、不补默认值、不编造使用示例（知识库**没有** example 字段）。

extension UnifiedCommand {

    /// 可直接插入终端的文本（知识库 `insert_text`；nil 时与命令名相同，已由 Adapter 归一）
    var shellInsertTemplate: String? {
        guard source == .shellKnowledge else { return nil }
        return command.isEmpty ? nil : command
    }

    /// 参数 / 选项的「名称 — 说明」摘要（前 `limit` 条）。
    ///
    /// 取 `shellAttributes.options` 全量（含 `requiresValue == false` 的开关型选项）——
    /// 弹窗里用户关心「`-l` 是什么」，而 `parameters` 只装带值的选项。
    func shellOptionSummaries(limit: Int = 4) -> [String] {
        guard let options = shellAttributes?.options, !options.isEmpty else { return [] }
        return options.prefix(limit).map { option in
            let summary = option.summary.trimmingCharacters(in: .whitespacesAndNewlines)
            return summary.isEmpty ? option.name : "\(option.name) \(summary)"
        }
    }

    /// 参数（带值选项）条数（用于「还有 N 个参数」提示）
    var shellParameterCount: Int { parameters.count }

    /// 别名（知识库 `aliases`，原样）
    var shellAliases: [String] { shellAttributes?.aliases ?? [] }
}
