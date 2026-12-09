import Foundation
import Combine

// MARK: - 命令中心 · 快捷命令目录模型（B4）
//
// ## 职责
//   1. 持有统一查询服务的**目录实例**（四类来源，不做会话上下文过滤）；
//   2. 承载来源筛选 / 关键词 / 收藏 / 最近使用的投影；
//   3. 给出「当前会话可用集合」——「插入当前终端」的判定依据。
//
// ## 不负责
//   - 命令执行（由 `CommandExecutionGate` 把关，UI 层调用）；
//   - UI 布局与键盘分发（终端键盘行为一律不碰）。
//
// ## 为什么目录查询与会话查询是同一份服务的两个入口
//   - 会话查询 `query(_:context:state:)` → `adapter.entries(context:)` —— **过滤到当前会话**；
//     消费者：快捷命令面板 / 快捷命令栏 / 补全。
//   - 目录查询 `catalog(_:snapshotKey:state:)` → `adapter.catalogEntries()` —— **不过滤**，浏览全量目录；
//     消费者：命令中心。
//
// 过滤 / 排序 / 去重 / 收藏命中的实现**完全共用**（`CommandCenterQueryService.project`），
// 差别只在「进入结果集合之前的那一步」—— 杜绝两套语义漂移。

// MARK: - 来源筛选

/// 命令中心 · 快捷命令的来源筛选
enum CommandCenterSourceFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case mine = "我的命令"
    case favorites = "收藏"
    case recent = "最近使用"
    case presets = "系统预置"
    case shell = "Shell 知识库"
    case network = "网络设备知识库"

    var id: String { rawValue }

    /// 分段筛选栏的短标签；完整名称走 tooltip
    var shortLabel: String {
        switch self {
        case .all: return "全部"
        case .mine: return "我的"
        case .favorites: return "收藏"
        case .recent: return "最近"
        case .presets: return "预设"
        case .shell: return "Shell"
        case .network: return "网络"
        }
    }

    var icon: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .mine: return "person"
        case .favorites: return "star"
        case .recent: return "clock"
        case .presets: return "shippingbox"
        case .shell: return "terminal"
        case .network: return "network"
        }
    }

    /// 对应的来源集合（nil = 不限来源）
    var sourceKinds: Set<CommandSourceKind>? {
        switch self {
        case .all, .favorites, .recent: return nil
        case .mine: return [.userSnippet]
        case .presets: return [.systemPreset]
        case .shell: return [.shellKnowledge]
        case .network: return [.vendorKnowledge]
        }
    }

    /// 是否为「动态状态」筛选（收藏 / 最近使用）
    var isDynamicState: Bool {
        self == .favorites || self == .recent
    }
}

// MARK: - 模型

/// 命令中心 · 快捷命令目录模型
@MainActor
final class CommandCenterCatalogModel: ObservableObject {

    /// 有独立知识库的厂商（与 `NetworkCommandRepository.vendorFileNames` 一一对应）
    static let networkVendors: [DeviceVendor] = [.cisco, .huawei, .h3c, .ruijie]

    // MARK: 输入

    private let snippetStore: SnippetStore
    private let presetStates: CommandPresetStateStore
    private let stateStore: QuickCommandStateStore

    // MARK: 输出

    /// 搜索关键词
    @Published var keyword: String = "" {
        didSet { if keyword != oldValue { applyQuery() } }
    }

    /// 来源筛选
    @Published var sourceFilter: CommandCenterSourceFilter = .all {
        didSet { if sourceFilter != oldValue { applyQuery() } }
    }

    /// 当前目录结果（已过滤 + 已排序）
    @Published private(set) var commands: [UnifiedCommand] = []

    /// 选中的命令 ID（详情面板）
    @Published var selectionID: String? {
        didSet {
            guard selectionID != oldValue else { return }
            // 选中项消失时（例如切了来源筛选）不要留着悬空选中
            if let selectionID, !commands.contains(where: { $0.id == selectionID }) {
                self.selectionID = nil
            }
        }
    }

    // MARK: 内部

    private var service: CommandCenterQueryService?
    /// 来源快照（决定是否重建服务）
    private var sourceSnapshot: SourceSnapshot?
    /// 来源快照代号（服务内目录索引的缓存键）
    private var snapshotToken = 0
    /// Shell 知识库快照（进程内只解析一次）
    private var shellSpecs: [CommandSpec]?
    /// 网络知识树（**每厂商只读一次盘**；进程内 memoize）
    private var networkTrees: [DeviceVendor: [NetworkCommandNode]] = [:]
    /// 「当前会话可用集合」缓存（键 = 上下文签名）
    private var applicableCacheKey: String?
    private var applicableCache: Set<String> = []

    private var cancellables = Set<AnyCancellable>()

    /// 来源快照：用户自定义命令的内容（其余来源是代码内置 / 只读知识库，运行期不变）
    struct SourceSnapshot: Equatable {
        let snippets: [Snippet]
    }

    // MARK: 初始化

    init(snippetStore: SnippetStore,
         presetStates: CommandPresetStateStore = .shared,
         stateStore: QuickCommandStateStore = .shared) {
        self.snippetStore = snippetStore
        self.presetStates = presetStates
        self.stateStore = stateStore

        // 来源数据变化 → 重建服务（索引本就该变）
        snippetStore.$snippets
            .sink { [weak self] _ in self?.rebuildIfNeeded() }
            .store(in: &cancellables)
        // 预置启停变化 → 目录里的「已停用」标记要跟着变
        presetStates.$states
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        // 收藏 / 最近使用变化 → 重新投影
        stateStore.$favorites
            .combineLatest(stateStore.$recents)
            .sink { [weak self] _, _ in self?.applyQuery() }
            .store(in: &cancellables)

        rebuildIfNeeded()
    }

    // MARK: 服务与目录

    /// 来源数据变了才重建服务（**不是每次重绘都重建**）
    private func rebuildIfNeeded() {
        let snippets = snippetStore.snippets
        guard service == nil || sourceSnapshot?.snippets != snippets else {
            applyQuery()
            return
        }
        sourceSnapshot = SourceSnapshot(snippets: snippets)
        snapshotToken += 1
        applicableCacheKey = nil
        applicableCache = []

        if shellSpecs == nil {
            shellSpecs = ShellCandidateCatalog.shared.specs()
        }
        var adapters: [any CommandSourceAdapter] = [
            UserSnippetAdapter(snippets: snippets),
            // 目录**包含已停用的预置** —— 用户要能看见并重新启用；
            // 停用状态由 UI 层用 `CommandPresetStateStore` 标注（预置内容在代码、启停在表，两套数据严格分离）
            PresetCommandAdapter(presets: PresetCommandLibrary.all, disabledPresetIDs: []),
            ShellKnowledgeAdapter(specs: shellSpecs ?? []),
        ]
        // 网络设备知识库：四厂商各建一个 Adapter（每家只读自己那一份 JSON，绝不合并）
        for vendor in Self.networkVendors {
            adapters.append(NetworkKnowledgeAdapter(vendor: vendor,
                                                    commands: networkTree(for: vendor)))
        }
        service = CommandCenterQueryService(adapters: adapters)
        refreshCatalogCounts()
        applyQuery()
    }

    /// 统计各来源的目录条数（侧栏用；不受筛选影响）
    private func refreshCatalogCounts() {
        guard let service else { return }
        var counts: [CommandSourceKind: Int] = [:]
        for command in service.catalogIndex(snapshotKey: String(snapshotToken)).original.commands {
            counts[command.source, default: 0] += 1
        }
        catalogCounts = counts
    }

    /// 取该厂商的知识树（进程内只读一次盘；失败返回空树，**不回退其它厂商**）
    private func networkTree(for vendor: DeviceVendor) -> [NetworkCommandNode] {
        if let cached = networkTrees[vendor] { return cached }
        let loaded = NetworkCommandRepository.loadCommands(for: vendor)
        networkTrees[vendor] = loaded
        return loaded
    }

    /// 把当前筛选条件投影到目录结果
    private func applyQuery() {
        guard let service else { return }
        var query = CommandQuery()
        query.keyword = keyword
        if let kinds = sourceFilter.sourceKinds {
            query.sourceKinds = kinds
        }
        query.favoritesOnly = sourceFilter == .favorites
        query.recentOnly = sourceFilter == .recent
        // 目录是**管理视角**：每个来源各占一行（用户自定义命令与其源预置不折叠），
        // 排序走标准序列（收藏 → 最近 → 匹配质量 → 来源优先级 → 标题）。
        query.deduplicatesResults = false
        query.preservesSourceOrder = false

        let state = DynamicCommandState(favorites: stateStore.favorites,
                                        recents: stateStore.recentIDs())
        commands = service.catalog(query, snapshotKey: String(snapshotToken), state: state)
    }

    // MARK: 收藏 / 最近使用

    /// 是否已收藏
    func isFavorite(_ command: UnifiedCommand) -> Bool {
        stateStore.isFavorite(command.id)
    }

    /// 切换收藏（写入既有 `QuickCommandStateStore`，**不改存储格式**）
    func toggleFavorite(_ command: UnifiedCommand) {
        stateStore.toggleFavorite(command.id)
    }

    /// 最近使用排名（0 = 最近；nil = 不在最近列表）
    func recentRank(_ command: UnifiedCommand) -> Int? {
        DynamicCommandState(favorites: stateStore.favorites,
                            recents: stateStore.recentIDs()).recentRank(of: command)
    }

    /// 记录一次使用（插入 / 执行成功后调用）
    func recordUse(_ command: UnifiedCommand) {
        stateStore.recordUse(command.id)
    }

    /// 已收藏的命令条数（筛选 chip 上的计数）
    var favoriteCount: Int { stateStore.favorites.count }

    /// 最近使用的命令条数（筛选 chip 上的计数）
    var recentCount: Int { stateStore.recents.count }

    /// 清空最近使用
    func clearRecents() {
        stateStore.clearRecents()
    }

    // MARK: 预置启停

    /// 预置命令是否启用（仅系统预置有启停概念）
    func isPresetEnabled(_ command: UnifiedCommand) -> Bool {
        guard command.source == .systemPreset else { return true }
        return presetStates.isEnabled(CommandID.localID(of: command.id))
    }

    /// 启用 / 停用系统预置命令
    func setPresetEnabled(_ command: UnifiedCommand, _ enabled: Bool) {
        guard command.source == .systemPreset else { return }
        presetStates.setEnabled(CommandID.localID(of: command.id), enabled)
    }

    /// 预置命令 → 业务 ID
    func preset(for command: UnifiedCommand) -> PresetCommand? {
        guard command.source == .systemPreset else { return nil }
        return PresetCommandLibrary.byID(CommandID.localID(of: command.id))
    }

    // MARK: 当前会话可用性

    /// 当前会话可用的命令 ID 集合
    ///
    /// **用同一套 Adapter 的 `entries(context:)` 判定** —— 不另写一套「适用性」规则，
    /// 因此与快捷命令面板 / 快捷栏看到的「当前会话可用」**逐条一致**。
    func applicableIDs(context: CommandCenterContext?) -> Set<String> {
        guard let context, let service else { return [] }
        let key = CommandCenterQueryService.signature(of: context)
        if applicableCacheKey == key { return applicableCache }
        var query = CommandQuery()
        query.deduplicatesResults = false
        query.preservesSourceOrder = true
        let result = Set(service.query(query, context: context, state: .empty).map(\.id))
        applicableCacheKey = key
        applicableCache = result
        return result
    }

    /// 命令能否插入当前会话
    ///
    /// 红线（任务书 §6.4「各协议独立性」）：
    /// - 只有**终端型会话**能填入命令（VNC / RDP 没有可输入的命令行）；
    /// - **Shell 命令知识库不得用于网络设备 CLI**（否则就是把 Shell 命令送进设备）；
    /// - 厂商知识库只对**同厂商**的网络设备会话有效（Adapter 的厂商门已保证）。
    func canInsert(_ command: UnifiedCommand, context: CommandCenterContext?) -> Bool {
        guard let context else { return false }
        switch context.sessionProtocol {
        case .ssh, .telnet, .serial: break
        case .vnc, .rdp: return false
        }
        if command.source == .shellKnowledge {
            return !context.environment.isNetworkCLI
        }
        return applicableIDs(context: context).contains(command.id)
    }

    /// 命令能否**直接执行**（而不只是插入输入行）
    ///
    /// 只有**系统预置命令**有直接执行通道，且必须通过 `PresetCommand.allowsDirectExecution(context:)`；
    /// 知识库命令（Shell / 厂商）**只有插入，没有直接执行** —— 不把知识库命令默认变成可执行命令。
    func canExecuteDirectly(_ command: UnifiedCommand, context: CommandCenterContext?) -> Bool {
        guard let context, command.source == .systemPreset else { return false }
        guard let preset = preset(for: command) else { return false }
        return preset.allowsDirectExecution(context: context)
    }

    // MARK: 诊断

    /// 目录索引的构建次数（测试 / 诊断用）
    var catalogIndexBuildCount: Int { service?.catalogIndexBuildCount ?? 0 }

    /// 目录里某来源的命令条数（**不受当前筛选影响** —— 用于侧栏统计）
    func catalogCount(for source: CommandSourceKind) -> Int {
        catalogCounts[source] ?? 0
    }

    /// 某个来源筛选下的条目数（界面 chip 上的计数）
    ///
    /// 放在模型层而不是视图层：这样可以**被单测直接覆盖** ——
    /// 视图层曾经在这里写成 `count(.all)` 递归调用自己，真机跑快照时栈溢出。
    func filterCount(for filter: CommandCenterSourceFilter) -> Int {
        switch filter {
        case .all:
            // 「全部」= 四类来源之和（**必须排除 `.all` 自身**，否则递归无限）
            return CommandCenterSourceFilter.allCases
                .filter { $0 != .all && !$0.isDynamicState }
                .reduce(0) { $0 + filterCount(for: $1) }
        case .mine: return catalogCount(for: .userSnippet)
        case .favorites: return favoriteCount
        case .recent: return recentCount
        case .presets: return catalogCount(for: .systemPreset)
        case .shell: return catalogCount(for: .shellKnowledge)
        case .network: return catalogCount(for: .vendorKnowledge)
        }
    }

    /// 各来源的目录条数（随服务重建刷新）
    private var catalogCounts: [CommandSourceKind: Int] = [:]
}
