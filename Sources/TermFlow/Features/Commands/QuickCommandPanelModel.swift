import Foundation
import Combine

// MARK: - 快捷命令面板 · 统一查询数据通路（Phase B / B1-B1；B2 接入网络知识库）
//
// 职责单一：**只做数据获取**。查询过滤、展示映射、命令执行三层一概不碰：
//   - 数据获取 = 本文件（调用 `CommandCenterQueryService`，产出 `[QuickCommandItem]`）
//   - 查询过滤 = 面板既有的 `QuickCommandCatalog.filter`（分类 / 搜索 / 收藏 / 最近，一字未改）
//   - 展示映射 = B1-A 的 `QuickCommandCatalog.items(from:)`（逐字段等价，已验收）
//   - 命令执行 = `fillCommand` 闭包与既有执行路径（本层不持有、不调用）
//
// ## 为什么要有这个对象
// `CommandCenterQueryService` 按上下文签名缓存索引快照（构建 300 条约 2.5 ms）。
// 若在 `View.allItems` 里每次新建服务，SwiftUI 每次重绘都会重建索引 ——
// 直接违反 Phase B 验收条件 6。因此服务生命周期交给**长驻对象**持有：
// 面板每次打开复用同一个实例，只有**来源数据真的变了**才重建服务。
//
// ## 失效策略（不引入 Repository 缓存，Q-9 仍未决）
// 每次取数用「来源快照」比较（snippets + 停用集合 + 网络厂商）：
//   - 相同 → 复用既有服务（索引缓存命中，零重建）
//   - 不同 → 重建服务（数据变了，索引本就该变）
// 比较是纯内存结构比较，不查库、不写库。
//
// ## 网络知识库的懒加载（B2，任务书 §四「禁止复制第二份数据」+ §八 红线）
// 只有**当前厂商那一份** JSON 会被读取，且只读一次（进程内按厂商 memoize）：
//   - Shell / Linux / VNC / 未识别会话 → **永不**读网络 JSON；
//   - 厂商切换（如从 Cisco 分屏切到 Huawei 分屏）→ 各自读自己那一份，
//     不会「四厂商合并」，Huawei 会话物理上拿不到 H3C 条目。

/// 快捷命令面板的统一查询数据通路
@MainActor
final class QuickCommandPanelModel: ObservableObject {

    /// 有独立知识库的厂商（与 `NetworkCommandRepository.vendorFileNames` 一一对应）
    static let networkVendors: Set<DeviceVendor> = [.cisco, .huawei, .h3c, .ruijie]

    /// 来源快照：决定索引内容的三个输入
    ///
    /// **不含上下文** —— 上下文由服务内部按签名分桶缓存，同一实例可服务多个分屏。
    struct SourceSnapshot: Equatable {
        /// 已过滤 `showInQuickBar` 的自定义命令（与既有面板同一前置过滤）
        let snippets: [Snippet]
        /// 被停用的预置 ID（裸业务 ID）
        let disabledPresetIDs: Set<String>
        /// 本次索引是否挂载网络知识库（nil = 不挂载；值为该厂商）
        let networkVendor: DeviceVendor?
    }

    private var service: CommandCenterQueryService?
    private var snapshot: SourceSnapshot?
    /// 进程内网络知识树缓存：**每厂商最多读一次盘**，绝不合并
    private var networkTrees: [DeviceVendor: [NetworkCommandNode]] = [:]
    /// Shell 知识库快照（B3-B；进程内只解析一次，5 份 JSON / 106 条）
    ///
    /// 为什么**始终挂载**而不是「搜索时才挂」：挂载与否会改变索引内容 → 每次开合搜索
    /// 都要重建整个索引（预置 83 + 知识库）。这里改为「索引恒定包含 Shell 条目、
    /// 由 `sourceKinds` 决定是否进入结果」—— 与 B2 对网络知识库的做法一致，
    /// 查询条件负责筛选，索引不因 UI 状态抖动而重建。
    private var shellSpecs: [CommandSpec]?
    /// 最近一次查询结果（ID → 统一命令），供面板详情按 ID 精确取回**本视图**的那一条
    ///
    /// 为什么要自持而不是走 `service.byID`：去重关闭时，同一条命令的预置与知识库条目
    /// 是两条不同 ID 的结果，而 `byID` 的兜底会在折叠视图里扫 `sourceReferences`，
    /// 命中的是**主导来源（预置）**那一条 —— 详情会张冠李戴。这里按本次查询结果直取，
    /// 保证「点哪条看哪条」。
    private var lastCommands: [String: UnifiedCommand] = [:]

    /// 服务实例重建次数（诊断用；正常情况下仅随来源数据变化增长）
    private(set) var serviceBuildCount = 0

    /// 当前服务实际执行的索引构建次数（缓存命中不增加）
    var indexBuildCount: Int { service?.indexBuildCount ?? 0 }

    /// 当前服务的上下文缓存桶数（诊断用）
    var cachedContextCount: Int { service?.cachedContextCount ?? 0 }

    /// 已加载的网络厂商（诊断 / 测试用；懒加载边界由此可验）
    var loadedNetworkVendors: Set<DeviceVendor> { Set(networkTrees.keys) }

    /// 是否已解析 Shell 知识库（诊断 / 测试用；证明「只读一次」）
    var loadedShellKnowledgeCount: Int { shellSpecs?.count ?? 0 }

    init() {}

    // MARK: 取数

    /// 取面板条目（统一查询 → 面板展示模型）。
    ///
    /// - Parameters:
    ///   - snippets: 已过滤 `showInQuickBar` 的自定义命令
    ///   - disabledPresetIDs: 被停用的预置 ID
    ///   - context: **必须是可用上下文**（调用方负责 `context != nil && isConnected`，
    ///     `nil` / 未连接一律走旧路径，见 D1）
    ///   - includeShellKnowledge: 是否把 Shell 知识库（106 条）并入结果。
    ///     面板只在**用户输入了搜索词**时传 `true`（B3-B / ADR-022）：
    ///     默认列表条目数与 B2 **逐项相同**，避免 106 条知识把用户自己的命令挤出首屏。
    /// - Returns: 顺序与旧面板一致（`preservesSourceOrder`）、默认条目数与旧面板一致
    ///   （`deduplicatesResults == false`，D7）
    func items(snippets: [Snippet],
               disabledPresetIDs: Set<String>,
               context: CommandCenterContext,
               includeShellKnowledge: Bool = false) -> [QuickCommandItem] {
        let networkVendor = networkVendor(for: context)
        let current = SourceSnapshot(snippets: snippets,
                                     disabledPresetIDs: disabledPresetIDs,
                                     networkVendor: networkVendor)

        if service == nil || current != snapshot {
            let network: (vendor: DeviceVendor, commands: [NetworkCommandNode])? =
                networkVendor.map { ($0, networkTree(for: $0)) }
            // B3-B：知识库快照取自统一查询服务入口（`ShellCandidateCatalog`），
            // 与补全引擎、详情条**同一份**解析结果 —— JSON 全进程只读一次盘。
            if shellSpecs == nil { shellSpecs = ShellCandidateCatalog.shared.specs() }
            service = CommandCenterQueryService(snippets: snippets,
                                                presets: PresetCommandLibrary.all,
                                                disabledPresetIDs: disabledPresetIDs,
                                                shellSpecs: shellSpecs,
                                                network: network)
            snapshot = current
            serviceBuildCount += 1
        }

        guard let service else { return [] }

        var query = CommandQuery()
        // 来源集合：B2 起在设备会话中追加厂商知识库；B3 起在**搜索时**追加 Shell 知识库。
        // 两者互不影响：Linux 会话永远拿不到网络条目，默认列表也永远看不到知识库条目。
        var sources: Set<CommandSourceKind> = [.userSnippet, .systemPreset]
        if networkVendor != nil { sources.insert(.vendorKnowledge) }
        if includeShellKnowledge { sources.insert(.shellKnowledge) }
        query.sourceKinds = sources
        // D7：面板保留「自定义命令与其源预置各占一条」的既有展示语义
        query.deduplicatesResults = false
        // D2：默认列表顺序沿用现状（自定义在前、预置其后、知识库最后，不因收藏/最近重排）
        query.preservesSourceOrder = true

        // 动态状态不参与：保序模式下不排序，收藏 / 最近由面板既有 `filter` 处理
        let commands = service.query(query, context: context, state: .empty)

        lastCommands = Dictionary(commands.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        return QuickCommandCatalog.items(from: commands)
    }

    /// 按面板条目 ID 取回本次查询的统一命令（nil = 不是本次结果里的条目）
    func command(id: String) -> UnifiedCommand? { lastCommands[id] }

    // MARK: 网络知识库（懒加载 + 三重门）

    /// 本次上下文是否应挂载网络知识库；nil = 不挂载。
    ///
    /// 三道门（缺一不可）：
    /// 1. **环境**必须是被手动指定为网络设备 CLI 的环境（`TargetEnvironment.isNetworkCLI`）——
    ///    自动识别路径不可能产出网络环境，因此这一条同时保证了「不是 Linux 主机」；
    /// 2. **厂商**必须是四家之一（`unknown` / `linux` 一律不加载：不确认就不假装）；
    /// 3. **厂商事实等级**必须支持确定性过滤（ADR-017：`inferred` / `unknown` 不得作为
    ///    确定性过滤依据）—— 推断出来的厂商不能用来「只显示某厂商命令、排掉其它厂商」。
    ///
    /// 设为 `static` 便于测试直接校验门禁本身（不必构造面板与服务）。
    static func networkVendor(for context: CommandCenterContext) -> DeviceVendor? {
        guard context.environment.isNetworkCLI else { return nil }
        guard networkVendors.contains(context.vendor) else { return nil }
        guard CommandFactLevels.project(from: context)
            .permitsDeterministicFiltering(\.vendor) else { return nil }
        return context.vendor
    }

    /// 实例门禁（与 `static` 同源，避免两处判定漂移）
    func networkVendor(for context: CommandCenterContext) -> DeviceVendor? {
        Self.networkVendor(for: context)
    }

    /// 取该厂商的知识树（进程内只读一次盘；失败返回空树，**不回退其它厂商**）
    private func networkTree(for vendor: DeviceVendor) -> [NetworkCommandNode] {
        if let cached = networkTrees[vendor] { return cached }
        let loaded = NetworkCommandRepository.loadCommands(for: vendor)
        networkTrees[vendor] = loaded
        return loaded
    }

    /// 失效索引缓存（来源数据之外的强制刷新入口；正常路径不需要调用）
    func invalidateCache() {
        service?.invalidateCache()
    }
}
