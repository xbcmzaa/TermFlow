import SwiftUI

// MARK: - 传输中心浮层（v0.28.9；TF-FMTS 升级）
//
// 数据源已从「各会话 transfers 聚合」切换为 `TransferManager.jobs`：
//  - 任务生命周期独立于会话/视图，关闭本浮层不影响传输；
//  - 多会话统一展示；失败/取消的任务可单独重试；
//  - 历史来自 SQLite（重启后仍可查），不再依赖会话是否存活。
//
// `appState` 保留在签名中用于既有调用点兼容；任务数据不再从会话聚合。

/// 筛选标签（P8-D1）
///
/// 状态映射基于真实枚举，语义约束：
///  - 暂停（paused）**不得**归入排队——它是用户主动挂起，不是等待调度；
///  - 失败与中断（需要用户处理的异常）归入「需要关注」；
///  - 既有「失败 / 已取消」筛选保留，不丢失能力。
enum TransferFilter: String, CaseIterable {
    case all = "全部"
    case running = "进行中"
    case queued = "排队中"
    case attention = "需要关注"
    case done = "已完成"
    case failed = "失败"
    case cancelled = "已取消"

    func matches(_ job: TransferJob) -> Bool {
        switch self {
        case .all: return true
        case .running:
            switch job.state {
            // 暂停的任务仍未结束（且不能归入排队），跟随活动任务展示
            case .running, .pausing, .cancelling, .paused: return true
            default: return false
            }
        case .queued:
            return job.state == .queued   // 仅等待调度；暂停/中断不在此列
        case .attention:
            switch job.state {
            case .failed, .interrupted: return true   // 需要用户重试或恢复
            default: return false
            }
        case .done: return job.state == .done
        case .failed: return job.state.isFailed
        case .cancelled: return job.state == .cancelled
        }
    }
}

/// 排序（P8-D2）：基于真实创建时间；时间相同用 id 作稳定次级排序，
/// 不依赖数组当前排列顺序。
enum TransferSortOrder: String, CaseIterable {
    case newest = "最新优先"
    case oldest = "最早优先"

    func sorted(_ jobs: [TransferJob]) -> [TransferJob] {
        jobs.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return self == .newest ? lhs.createdAt > rhs.createdAt : lhs.createdAt < rhs.createdAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }
}

struct TransferCenterView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var manager: TransferManager
    var onClose: () -> Void

    @State private var filter: TransferFilter = .all
    /// 默认最新优先（真实 createdAt 排序 + id 稳定次级键）
    @State private var sortOrder: TransferSortOrder = .newest
    @State private var hoveredJobID: UUID?
    /// 分组方式（P8-D3：不分组/时间/来源/目标/类型；与筛选、排序自由组合）
    @State private var groupMode: TransferGroupMode = .time
    /// 已折叠的分组 id（吸顶标题可点击折叠/展开）
    @State private var collapsedGroups: Set<String> = []
    /// 展开详情的任务（P8-D5）
    @State private var expandedJobID: UUID?
    /// 从主页摘要定位进入时的高亮任务
    var focusJobID: UUID?
    /// 解除隔离被拒时的说明（不静默失败）
    @State private var quarantineError: String?
    /// 作用域（P8-G）：当前工作区 / 全部活动 / 历史记录
    @State private var scope: TransferScope = .workspace
    /// 历史筛选（时间窗 / 协议 / 连接 / 方向 / 文件名）
    @State private var historyQuery = TransferHistoryQuery()
    /// 历史清理的二次确认（清理不可撤销）
    @State private var clearConfirm = false
    /// 列表实际内容高度（用于把短列表按内容撑开、长列表限制在 340）
    @State private var contentHeight: CGFloat = 120
    /// 当前文件工作区（由双栏窗口登记；测试/快照可注入独立实例）
    @ObservedObject private var workspaceRegistry: TransferWorkspaceRegistry

    /// `manager` 可注入：快照测试与预览需要一份带样例任务、不启动传输的实例
    init(appState: AppState,
         onClose: @escaping () -> Void,
         manager: TransferManager = .shared,
         focusJobID: UUID? = nil,
         initialScope: TransferScope = .workspace,
         workspaceRegistry: TransferWorkspaceRegistry = .shared) {
        self.appState = appState
        self._manager = ObservedObject(wrappedValue: manager)
        self._workspaceRegistry = ObservedObject(wrappedValue: workspaceRegistry)
        self.onClose = onClose
        self.focusJobID = focusJobID
        self._scope = State(initialValue: initialScope)
    }

    private var allJobs: [TransferJob] { manager.jobs }

    /// 当前工作区标识（没有文件窗口打开时为 nil）
    private var currentWorkspaceID: String? { workspaceRegistry.current?.id }

    /// 作用域内的任务（未排序前）
    private var scopedJobs: [TransferJob] {
        switch scope {
        case .workspace, .active:
            return manager.jobs(scope: scope, workspaceID: currentWorkspaceID)
        case .history:
            // 历史来自内存中的终态任务（启动时已从仓储加载），按查询条件过滤
            return manager.jobs(scope: .history, workspaceID: nil)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            scopeBar
            if scope != .history {
                quarantineSection
                filterBar
            } else {
                historyFilterBar
            }
            jobList
            footer
        }
        .frame(width: 460)
        .background(TermFlowPalette.panelBackground)
        .onAppear { manager.ensureBootstrap() }
        // 历史清理不可撤销：明确列出将删除多少条、依据什么筛选
        .alert("清理历史记录", isPresented: $clearConfirm) {
            Button("删除", role: .destructive) {
                _ = manager.clearHistory(historyQuery)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(clearConfirmMessage)
        }
        // Esc 关闭（隐藏按钮承载快捷键）
        .background(
            Button("") { onClose() }
                .keyboardShortcut(.cancelAction)
                .opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
        )
    }
    // MARK: 标题区

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.up.arrow.down")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("传输中心")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(subtitleText)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }
            Spacer()
            TermFlowIconButton(systemImage: "xmark", size: .compact, help: "关闭（Esc）", action: onClose)
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private var subtitleText: String {
        let jobs = allJobs
        let running = jobs.filter { $0.state == .running }.count
        let queued = jobs.filter { $0.state == .queued || $0.state == .paused }.count
        let totalSpeed = jobs.filter { $0.state == .running }.reduce(0.0) { $0 + $1.bytesPerSecond }
        return "\(running) 个进行中 · \(MonitorFormatting.bytesText(UInt64(totalSpeed)))/s · \(queued) 等待"
    }

    // MARK: 作用域

    /// 三个入口：当前工作区（默认）/ 全部活动 / 历史记录。
    /// 三者读同一份 `TransferManager.jobs`，只是判据不同，不存在第二份任务列表。
    private var scopeBar: some View {
        HStack(spacing: 4) {
            ForEach(TransferScope.allCases) { item in
                let active = scope == item
                Button {
                    scope = item
                } label: {
                    HStack(spacing: 4) {
                        Text(item.rawValue)
                            .font(.system(size: 10, weight: active ? .semibold : .regular))
                        Text("\(scopeCount(item))")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(active ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                    }
                    .foregroundStyle(active ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6)
                            .fill(active ? TermFlowPalette.accent.opacity(0.12) : Color.clear)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(active ? TermFlowPalette.accent.opacity(0.35) : Color.clear,
                                          lineWidth: 0.5)
                    )
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help(item == .workspace
                      ? "只看当前文件工作区发起的任务（\(workspaceRegistry.current?.label ?? "当前没有打开文件工作区")）"
                      : item.rawValue)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .frame(height: 32)
        .background(TermFlowPalette.panelSubBackground.opacity(0.6))
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private func scopeCount(_ item: TransferScope) -> Int {
        switch item {
        case .workspace:
            return manager.jobs(scope: .workspace, workspaceID: currentWorkspaceID).count
        case .active:
            return manager.jobs(scope: .active, workspaceID: nil).count
        case .history:
            return manager.jobs(scope: .history, workspaceID: nil).count
        }
    }

    // MARK: 历史筛选

    private var historyFilterBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                historyMenu(title: historyQuery.window.rawValue,
                            help: "时间范围") {
                    ForEach(TransferHistoryQuery.Window.allCases) { window in
                        Button {
                            historyQuery.window = window
                        } label: {
                            if window == historyQuery.window {
                                Label(window.rawValue, systemImage: "checkmark")
                            } else {
                                Text(window.rawValue)
                            }
                        }
                    }
                }
                historyMenu(title: historyQuery.protocolKind?.label ?? "全部协议",
                            help: "协议") {
                    Button {
                        historyQuery.protocolKind = nil
                    } label: {
                        if historyQuery.protocolKind == nil {
                            Label("全部协议", systemImage: "checkmark")
                        } else {
                            Text("全部协议")
                        }
                    }
                    ForEach(TransferProtocol.allCases) { kind in
                        Button {
                            historyQuery.protocolKind = kind
                        } label: {
                            if historyQuery.protocolKind == kind {
                                Label(kind.label, systemImage: "checkmark")
                            } else {
                                Text(kind.label)
                            }
                        }
                    }
                }
                historyMenu(title: historyQuery.kind?.label ?? "全部方向",
                            help: "传输方向") {
                    Button {
                        historyQuery.kind = nil
                    } label: {
                        if historyQuery.kind == nil {
                            Label("全部方向", systemImage: "checkmark")
                        } else {
                            Text("全部方向")
                        }
                    }
                    ForEach([TransferJob.Kind.upload, .download, .remoteToRemote, .localCopy],
                            id: \.self) { kind in
                        Button {
                            historyQuery.kind = kind
                        } label: {
                            if historyQuery.kind == kind {
                                Label(kind.label, systemImage: "checkmark")
                            } else {
                                Text(kind.label)
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
                if !historyQuery.isEmpty {
                    Button {
                        historyQuery = TransferHistoryQuery()
                    } label: {
                        Text("重置")
                            .font(.system(size: 9))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(TermFlowPalette.accent)
                    .clickableCursor()
                }
            }
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                TextField("搜索文件名或路径", text: $historyQuery.searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 10))
                if !historyQuery.searchText.isEmpty {
                    Button {
                        historyQuery.searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(RoundedRectangle(cornerRadius: 5).fill(TermFlowPalette.panelSubBackground))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private func historyMenu<Content: View>(title: String,
                                            help: String,
                                            @ViewBuilder content: () -> Content) -> some View {
        Menu {
            content()
        } label: {
            HStack(spacing: 3) {
                Text(title).font(.system(size: 9.5))
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .semibold))
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 6)
            .frame(height: 22)
            .background(Capsule().fill(TermFlowPalette.panelSubBackground))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(help)
    }

    // MARK: 筛选

    private var filterBar: some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(TransferFilter.allCases, id: \.self) { item in
                        filterChip(item, count: scopedJobs.filter { item.matches($0) }.count)
                    }
                }
            }
            // 分组方式（P8-D3）：五选一菜单
            Menu {
                ForEach(TransferGroupMode.allCases) { mode in
                    Button {
                        groupMode = mode
                    } label: {
                        if mode == groupMode {
                            Label(mode.rawValue, systemImage: "checkmark")
                        } else {
                            Text(mode.rawValue)
                        }
                    }
                }
            } label: {
                Image(systemName: "rectangle.split.3x1")
                    .font(.system(size: 11))
                    .foregroundStyle(groupMode == .none ? TermFlowPalette.textSecondary : TermFlowPalette.accent)
                    .frame(width: 22, height: 22)
                    .background(Capsule().fill(TermFlowPalette.panelSubBackground))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("分组：\(groupMode.rawValue)")
            // 排序方向（P8-D2）：真实创建时间 + 稳定次级键
            TermFlowIconButton(systemImage: sortOrder == .newest ? "arrow.down.circle" : "arrow.up.circle",
                               size: .compact,
                               isActive: true,
                               help: sortOrder == .newest ? "当前最新任务在前" : "当前最早任务在前") {
                sortOrder = sortOrder == .newest ? .oldest : .newest
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private func filterChip(_ item: TransferFilter, count: Int) -> some View {
        let isActive = filter == item
        return Button {
            filter = item
        } label: {
            Text("\(item.rawValue) \(count)")
                .font(.system(size: 10))
                .foregroundStyle(isActive ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .padding(.horizontal, TermFlowControlTokens.gapMD)
                .frame(height: TermFlowControlTokens.controlStandard)
                .background(
                    Capsule().fill(isActive ? TermFlowPalette.accent.opacity(TermFlowControlTokens.fillAlpha)
                                            : TermFlowPalette.panelSubBackground)
                )
                .overlay(Capsule().strokeBorder(isActive ? TermFlowPalette.accent.opacity(0.4)
                                                         : TermFlowPalette.divider, lineWidth: 0.5))
        }
        .buttonStyle(.plain).clickableCursor()
    }

    // MARK: 隔离目标（D-3）

    /// 目标级隔离的可见入口：为什么隔离、哪台服务器、哪个任务、
    /// 以及「解除」按钮 —— 解除需要证明旧连接已关闭，拿不到证据就拒绝并说明原因。
    @ViewBuilder
    private var quarantineSection: some View {
        if !manager.quarantines.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.shield")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.statusError)
                    Text("已隔离的目标（\(manager.quarantines.count)）")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                    Spacer()
                }
                ForEach(manager.quarantines) { record in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(record.displayTitle)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(2)
                            .textSelection(.enabled)
                        Text(record.reason)
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            Text(record.restoredFromPreviousRun ? "上次运行遗留" : "本运行触发")
                                .font(.system(size: 8))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                            Spacer()
                            Button("解除隔离") {
                                let session = record.sessionConfigID.flatMap { appState.sidebarFiles(for: $0) }
                                if let reason = manager.releaseQuarantine(record.id, session: session) {
                                    quarantineError = reason
                                } else {
                                    quarantineError = nil
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(TermFlowPalette.panelSubBackground))
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(TermFlowPalette.statusError.opacity(0.35), lineWidth: 0.5))
                }
                if let quarantineError {
                    Text(quarantineError)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.statusError)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
        }
    }

    // MARK: 列表

    /// 会被「清理历史」删除的条数：只含完成 / 已取消。
    /// 失败任务仍有重试与错误查看需求，不随批量清理删除。
    private var clearableHistoryCount: Int {
        historyQuery.filter(scopedJobs).filter { !$0.state.isFailed }.count
    }

    /// 当前筛选命中、但会被保留的失败任务数（用于在确认框里如实说明）
    private var retainedFailureCount: Int {
        historyQuery.filter(scopedJobs).filter { $0.state.isFailed }.count
    }

    /// 清理历史确认文案：说清删多少、留多少、为什么留
    private var clearConfirmMessage: String {
        let removable = clearableHistoryCount
        let retained = retainedFailureCount
        if removable == 0 {
            return retained > 0
                ? "没有可清理的记录；\(retained) 条失败任务需要先处理（重试或移除）。"
                : "当前筛选下没有可清理的记录。"
        }
        let base = historyQuery.isEmpty
            ? "将删除全部 \(removable) 条已完成/已取消记录（进行中/暂停的任务不受影响）。"
            : "将删除符合当前筛选的 \(removable) 条记录，其余保留。"
        return retained > 0
            ? base + "\(retained) 条失败任务会保留——它们还需要重试或查看错误。"
            : base
    }

    /// 当前作用域 + 当前筛选后的任务（唯一展示入口）
    private var visibleJobs: [TransferJob] {
        switch scope {
        case .workspace, .active:
            return sortOrder.sorted(scopedJobs.filter { filter.matches($0) })
        case .history:
            return sortOrder.sorted(historyQuery.filter(scopedJobs))
        }
    }

    @ViewBuilder
    private var jobList: some View {
        let visible = visibleJobs
        // 扫描活动只在「还在跑」的两个作用域里有意义
        let scans = scope == .history ? [] : manager.scans
        if visible.isEmpty && scans.isEmpty {
            emptyState(hasAnyJob: !scopedJobs.isEmpty, hasAnyOverall: !allJobs.isEmpty)
        } else {
            listContent(visible: visible)
        }
    }

    /// 空状态区分（P8-D4 / P8-G）：作用域内无任务 vs 筛选无结果 vs 全局都没有
    private func emptyState(hasAnyJob: Bool, hasAnyOverall: Bool) -> some View {
        let inScope = hasAnyJob || hasAnyOverall
        return VStack(spacing: 8) {
            Image(systemName: scope == .history ? "clock.arrow.circlepath" : "folder")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(inScope ? (scope == .history ? "没有匹配的历史记录" : "当前筛选无任务")
                         : scope.emptyHint)
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Text(hintText(inScope: inScope))
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if inScope {
                Button(scope == .history ? "重置筛选" : "查看全部") {
                    if scope == .history {
                        historyQuery = TransferHistoryQuery()
                    } else {
                        filter = .all
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .clickableCursor()
            } else if scope == .workspace {
                Button("查看全部活动") { scope = .active }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .clickableCursor()
            }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
        .frame(height: 170)
    }

    private func hintText(inScope: Bool) -> String {
        if inScope {
            return scope == .history
                ? "换一个时间范围、协议或关键词"
                : "换一个筛选条件，或点击下方按钮查看全部任务"
        }
        switch scope {
        case .workspace:
            // 归属来自创建时记录，不按路径推测——这里如实说明为什么看不到别的任务
            return workspaceRegistry.current == nil
                ? "当前没有打开的文件工作区。任务归属按创建时的窗口记录，不会被路径相同的窗口认领。"
                : "只有本工作区发起的传输会出现在这里；其他连接的任务在「全部活动」里。"
        case .active:
            return "所有连接与协议的活动任务都会显示在这里"
        case .history:
            return "已完成、失败、已取消的任务会进入历史；进行中的任务不在这里"
        }
    }

    @ViewBuilder
    private func listContent(visible: [TransferJob]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                    // P8-D6：目录扫描活动（真实计数；枚举结束即消失）
                    ForEach(manager.scans) { scan in
                        scanRow(scan)
                        Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 0.5)
                    }
                    if groupMode == .none {
                        ForEach(visible) { job in
                            jobBlock(job)
                        }
                    } else {
                        ForEach(TransferTaskGrouping.groups(visible, mode: groupMode)) { group in
                            let collapsed = collapsedGroups.contains(group.id)
                            Section {
                                if !collapsed {
                                    ForEach(group.jobs) { job in
                                        jobBlock(job)
                                    }
                                }
                            } header: {
                                groupHeader(group) {
                                    if collapsed {
                                        collapsedGroups.remove(group.id)
                                    } else {
                                        collapsedGroups.insert(group.id)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.bottom, 4)
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: TransferListContentHeightKey.self,
                                               value: geo.size.height)
                    }
                )
            }
            // 高度按**实测内容**决定，上限 340：
            // 之前按 58pt/行估算，失败行多一行错误文案、分组头也占高度，
            // 短列表的最后一行会被裁掉。这里不改结构，只把估算换成测量。
            .frame(height: min(max(contentHeight, 120), 340))
            // 主页摘要定位：展开详情并滚动到对应任务
            .onPreferenceChange(TransferListContentHeightKey.self) { height in
                // 容差 0.5pt：避免布局回环时的抖动
                if abs(height - contentHeight) > 0.5 { contentHeight = height }
            }
            .onAppear {
                guard let focusJobID else { return }
                if let job = focusedJob, filter != .all, !filter.matches(job) {
                    filter = .all
                }
                expandedJobID = focusJobID
                proxy.scrollTo(focusJobID, anchor: .center)
            }
        }
    }

    private var focusedJob: TransferJob? {
        guard let focusJobID else { return nil }
        return allJobs.first { $0.id == focusJobID }
    }

    /// 单个任务块：行 + 可选展开详情（P8-D5）
    @ViewBuilder
    private func jobBlock(_ job: TransferJob) -> some View {
        row(job)
        if expandedJobID == job.id {
            TransferJobDetailView(job: job)
            Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 0.5)
        } else {
            Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 0.5)
        }
    }

    /// 扫描活动行：进行中的目录枚举（总量未知时明确显示「正在扫描」，不冒充传输进度）
    private func scanRow(_ scan: TransferScanActivity) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass.circle")
                .font(.system(size: 15))
                .foregroundStyle(TermFlowPalette.statusInfo)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("\(scan.phaseLabel)：\(scan.rootName)")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(scan.kindLabel)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Spacer(minLength: 4)
                }
                HStack(spacing: 6) {
                    Text(scan.summaryLine)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Spacer(minLength: 4)
                }
                ProgressView()
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .frame(height: 3)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    /// 分组标题（吸顶；数量 + 折叠状态，点击切换）
    private func groupHeader(_ group: TransferTaskGrouping.Group, action: @escaping () -> Void) -> some View {
        let collapsed = collapsedGroups.contains(group.id)
        return Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: collapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(group.title)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("\(group.jobs.count)")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .frame(maxWidth: .infinity)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider.opacity(0.6)).frame(height: 0.5)
        }
        .accessibilityLabel("\(group.title)，\(group.jobs.count) 个任务，\(collapsed ? "已折叠" : "已展开")")
    }

    private func row(_ job: TransferJob) -> some View {
        let hovering = hoveredJobID == job.id
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Image(systemName: iconName(job))
                    .font(.system(size: 15))
                    .foregroundStyle(iconColor(job))
                    .frame(width: 18)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(job.sourceName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(job.displayStateLabel)
                            .font(.system(size: 9))
                            .foregroundStyle(stateColor(job))
                        Spacer(minLength: 4)
                        Text(speedText(job))
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(TermFlowPalette.panelSubBackground)
                            Capsule().fill(job.state.isFailed ? TermFlowPalette.statusError
                                                             : TermFlowPalette.accent)
                                .frame(width: geo.size.width * job.progress)
                        }
                    }
                    .frame(height: 3)

                    HStack(spacing: 6) {
                        // 分阶段任务在「还没有真实总量」的阶段不显示字节行：
                        // 「0 B / —」会被读成「传输卡住了」，而其实是在压缩/解压
                        if !(job.stage != nil && job.totalBytes == nil) {
                            Text("\(MonitorFormatting.bytesText(job.transferredBytes)) / \(job.totalBytes.map { MonitorFormatting.bytesText($0) } ?? "—")")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                            if let eta = job.etaSeconds {
                                Text("· 剩余 \(etaText(eta))")
                                    .font(.system(size: 9, design: .monospaced))
                                    .foregroundStyle(TermFlowPalette.textTertiary)
                            }
                        }
                        Spacer(minLength: 4)
                        if hovering {
                            actions(job)
                        } else {
                            // 协议是任务属性，不是入口：同一列表里用小标签说明来源协议
                            Text(job.protocolKind.label)
                                .font(.system(size: 8, weight: .medium))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(TermFlowPalette.panelSubBackground))
                            Text(job.kindLabel)
                                .font(.system(size: 9))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                        Image(systemName: expandedJobID == job.id ? "chevron.up" : "chevron.down")
                            .font(.system(size: 7, weight: .semibold))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }

                    // 分阶段任务（文件夹智能上传）：没有真实总量时展示阶段说明，
                    // 不拿「0 B / —」冒充进度
                    if let stage = job.stage, job.state == .running, job.totalBytes == nil {
                        Text(job.stageNote ?? stage.label)
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    // P8-D4：失败任务在行内直接突出错误原因（完整文本在详情中可选中复制）
                    if case .failed(let message) = job.state {
                        Text(message)
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.statusError)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(hovering ? TermFlowPalette.rowHover : Color.clear)
        .contentShape(Rectangle())
        // P8-D5：点击任务行展开/收起详情
        .onTapGesture {
            expandedJobID = expandedJobID == job.id ? nil : job.id
        }
        .onHover { hoveredJobID = $0 ? job.id : (hoveredJobID == job.id ? nil : hoveredJobID) }
        .help(tooltip(job))
    }

    @ViewBuilder
    private func actions(_ job: TransferJob) -> some View {
        HStack(spacing: 4) {
            if job.state.isPausable {
                actionButton("pause", "暂停") { manager.pause(job.id) }
            }
            if job.state == .paused || job.state == .interrupted {
                actionButton("play", "继续") { manager.resume(job.id) }
            }
            if job.state.isRetryable || job.state == .cancelled {
                actionButton("arrow.clockwise", "重试") { manager.retry(job.id) }
            }
            if job.state.isCancellable {
                actionButton("xmark", "取消") { manager.cancel(job.id) }
            }
        }
    }

    private func actionButton(_ symbol: String, _ help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 20, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(TermFlowPalette.textSecondary)
        .clickableCursor()
        .help(help)
    }

    // MARK: 底部

    private var footer: some View {
        HStack(spacing: 12) {
            stat("checkmark.circle", TermFlowPalette.statusOK,
                 "完成 \(allJobs.filter { $0.state == .done }.count)")
            stat("exclamationmark.circle", TermFlowPalette.statusError,
                 "失败 \(allJobs.filter { $0.state.isFailed }.count)")
            Text("累计 \(MonitorFormatting.bytesText(allJobs.filter { $0.state == .done }.reduce(UInt64(0)) { $0 + $1.transferredBytes }))")
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Spacer(minLength: 8)
            // 历史独立管理：只有历史视图提供清理入口，活动视图不提供（避免误删待处理任务）
            if scope == .history {
                Button(role: .destructive) {
                    clearConfirm = true
                } label: {
                    Label(historyQuery.isEmpty ? "清空历史" : "清理所显示", systemImage: "trash")
                        .font(.system(size: 10))
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.small)
                .clickableCursor()
                .disabled(clearableHistoryCount == 0)
                .help(historyQuery.isEmpty
                      ? "删除全部已完成/已取消记录（失败任务需先处理，进行中保留）"
                      : "只删除当前筛选命中的已完成/已取消记录")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private func stat(_ icon: String, _ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(color)
            Text(text)
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
    }

    // MARK: 辅助

    private func iconName(_ job: TransferJob) -> String {
        switch job.kind {
        case .upload: return "arrow.up.circle"
        case .download: return "arrow.down.circle"
        case .remoteToRemote: return "arrow.left.arrow.right.circle"
        case .localCopy: return "arrow.triangle.2.circlepath.circle"
        }
    }

    private func iconColor(_ job: TransferJob) -> Color {
        switch job.kind {
        case .upload: return TermFlowPalette.chartYellow
        case .download: return TermFlowPalette.statusInfo
        case .remoteToRemote: return TermFlowPalette.accent
        case .localCopy: return TermFlowPalette.chartGreen
        }
    }

    private func stateColor(_ job: TransferJob) -> Color {
        switch job.state {
        case .done: return TermFlowPalette.statusOK
        case .failed: return TermFlowPalette.statusError
        case .running: return TermFlowPalette.accent
        case .queued: return TermFlowPalette.textTertiary
        case .cancelling, .pausing, .paused: return TermFlowPalette.statusWarn
        case .cancelled, .interrupted: return TermFlowPalette.textTertiary
        }
    }

    private func speedText(_ job: TransferJob) -> String {
        guard job.state == .running, job.bytesPerSecond > 0 else { return "" }
        return "\(MonitorFormatting.bytesText(UInt64(job.bytesPerSecond)))/s"
    }

    private func etaText(_ seconds: Double) -> String {
        if seconds < 60 { return "\(Int(seconds)) 秒" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分" }
        return String(format: "%.1f 时", seconds / 3600)
    }

    private func tooltip(_ job: TransferJob) -> String {
        var lines = ["\(job.sourceLabel) → \(job.targetLabel)"]
        let origin = [job.protocolKind.label,
                      job.workspaceLabel.isEmpty ? "未分类工作区" : job.workspaceLabel,
                      job.originPane.map { $0 == "left" ? "左栏" : "右栏" } ?? "非双栏"]
            .joined(separator: " · ")
        lines.append(origin)
        if case .failed(let message) = job.state { lines.append("错误：\(message)") }
        if !job.atomicReplace { lines.append("注意：目标文件系统不支持原子替换，已降级") }
        return lines.joined(separator: "\n")
    }
}

// MARK: - 任务展示辅助

private extension TransferJob {
    var kindLabel: String {
        switch kind {
        case .upload: return "上传"
        case .download: return "下载"
        case .remoteToRemote: return "主机间中继"
        case .localCopy: return "本机复制"
        }
    }
}

/// 传输中心列表的内容高度（P8-G：短列表按内容撑开，避免最后一行被裁）
private struct TransferListContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
