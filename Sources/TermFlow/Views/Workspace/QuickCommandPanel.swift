import SwiftUI
import AppKit

// MARK: - SSH 快捷命令浮动面板（v0.36.0）
//
// 设计目标：底部单一入口 + Spotlight/Raycast 式浮动面板；搜索、分类、收藏、最近使用
// 快速定位大量命令。选择命令只插入终端输入区、不自动回车（任务书红线）。
// 数据来自 QuickCommandCatalog 适配层，不直接依赖 SQLite 表或补全知识库。

struct QuickCommandPanel: View {
    @ObservedObject var store: SnippetStore
    @ObservedObject var stateStore: QuickCommandStateStore
    @ObservedObject var presetStateStore: CommandPresetStateStore
    let context: CommandCenterContext?
    @ObservedObject var appState: AppState
    /// Phase B（B1-B1）：统一查询数据通路。**生命周期由工作台持有**，
    /// 面板每次打开复用同一实例，索引不会因重绘 / 重开而重建。
    let model: QuickCommandPanelModel

    /// 填入终端（不带换行；回车由用户自行决定）。返回 false = 当前工作区无填入目标
    let fillCommand: (_ name: String, _ command: String) -> Bool
    /// 当前工作区是否具备终端填入能力（VNC/RDP/运维中心等为 false）
    let canFill: Bool
    /// 面板关闭后恢复焦点的会话 ID（SSH pane / Telnet / Serial）；nil = 无终端目标
    let focusSessionID: UUID?
    /// 读取当前终端输入行（SSH=OSC 133；Telnet/Serial=提示符启发式）
    let currentInputLine: () -> String
    /// 清除当前输入行（Ctrl+U，用于"替换"分支）
    let clearInputLine: () -> Void
    var onManage: () -> Void
    @Binding var isPresented: Bool

    private enum FocusArea: Hashable { case search, categories }

    @State private var searchText = ""
    @State private var selectedCategory: QuickCommandCategory = .all
    @State private var selectedIndex = 0
    /// 仅键盘 ↑↓ 移动时自动滚动列表；鼠标移动/单击不触发滚动，避免列表跟随鼠标
    @State private var autoScrollOnSelection = false
    @FocusState private var focusArea: FocusArea?
    @State private var parameterPreset: PresetCommand?
    @State private var detailPreset: PresetCommand?
    /// 网络知识库命令详情（B2；数据来自 `model.command(id:)`，不走预置库）
    @State private var detailCommand: UnifiedCommand?
    /// 插入冲突：当前终端已有未完成输入，等待用户明确选择
    @State private var pendingInsert: (item: QuickCommandItem, command: String)?
    @State private var showConflictAlert = false
    @State private var fillDenied = false

    // MARK: - 数据源（经适配层，不碰表）

    /// 面板条目（**真实取数路径，测试直接校验这里**）。
    ///
    /// **两条通路（D1）**：
    /// - 上下文可用（`context != nil && isConnected`）→ 统一查询（B1-B1），
    ///   显式 `deduplicatesResults = false` + `preservesSourceOrder = true`，
    ///   条目集合与顺序都与旧路径一致；
    /// - 其余情况（`context == nil` / 未连接）→ **回退通路** `makeSnippetItems`
    ///   （B1-C 已删除其中的预置组装：该分支自 B1-B1 起输入恒为空）。
    ///
    /// 未连接时回退通路的预置恒为空，因此这里不是「收紧」，而是保持旧语义。
    ///
    /// B3-B：本属性是**默认列表**（不含 Shell 知识库）—— 条目数与 B2 逐项相同。
    /// 搜索态请用 `allItems(includeShellKnowledge:)`。
    var allItems: [QuickCommandItem] { allItems(includeShellKnowledge: false) }

    /// 面板条目（可显式并入 Shell 知识库）。
    ///
    /// - Parameter includeShellKnowledge: 仅当用户**正在搜索**时传 `true`（`filteredItems` 负责判断）。
    ///   语义：知识库是「按需检索的资料」，不是「默认清单的一部分」——
    ///   否则 106 条知识会排到用户自己的命令前面（D7 展示语义回归）。
    func allItems(includeShellKnowledge: Bool) -> [QuickCommandItem] {
        let snippets = store.snippets.filter(\.showInQuickBar)

        if let context, context.isConnected {
            return model.items(snippets: snippets,
                               disabledPresetIDs: presetStateStore.disabledIDs,
                               context: context,
                               includeShellKnowledge: includeShellKnowledge)
        }

        // 回退通路（Phase A 之前的面板取数；预置组装已移交统一查询）
        // 未连接时没有可用上下文 → 不展示知识库（与 B2 对网络知识库的处理一致）
        return QuickCommandCatalog.makeSnippetItems(snippets: snippets, context: context)
    }

    private var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var filteredItems: [QuickCommandItem] {
        QuickCommandCatalog.filter(items: allItems(includeShellKnowledge: isSearching),
                                   category: selectedCategory,
                                   searchText: searchText,
                                   favoriteIDs: stateStore.favorites,
                                   recentIDs: stateStore.recentIDs())
    }

    /// 网络设备会话的 CLI 模式状态条（B2 提示 + B3 确认态）。
    ///
    /// 三种状态，**只表达事实，不改变过滤**：
    /// - 非网络会话 → 无条；
    /// - 网络会话 + 模式未确认 → 警示条（B2 既有文案），因为用户会看到「命令比预期少」；
    /// - 网络会话 + 模式已确认（提示符跨代次稳定匹配）→ 信息条，标明当前模式，
    ///   解释「为什么这条命令出现了 / 没出现」。
    ///
    /// 过滤规则本身仍由 `NetworkCommandNode.isVisible(in:)` 决定 —— 本视图不复制任何模式规则。
    private enum NetworkModeBanner: Equatable {
        case confirmed(String)
        case unconfirmed
    }

    private var networkModeBanner: NetworkModeBanner? {
        guard let context, context.isConnected, context.environment.isNetworkCLI else { return nil }
        guard context.cliModeObserved, context.currentCLIMode != .unknown else { return .unconfirmed }
        return .confirmed(context.currentCLIMode.label)
    }

    // MARK: - 视图

    var body: some View {
        ZStack {
            // 透明点击区：点面板外关闭，不遮暗整个窗口（沿用现有命令面板范式）
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { close() }

            VStack(alignment: .leading, spacing: 0) {
                header
                categoryBar
                if let banner = networkModeBanner { networkModeNotice(banner) }
                Divider().background(TermFlowPalette.divider)
                commandList
                if !canFill { fillTargetNotice }
                footer
            }
            .frame(width: 640)
            .background(TermFlowPalette.panelBackground)
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(TermFlowPalette.divider))
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .shadow(color: .black.opacity(0.28), radius: 24, y: 8)
        }
        // 面板底部对齐到底部工具栏上方（34pt 底栏 + 8pt 间距）
        .padding(.bottom, 42)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        // 键盘：隐藏按钮承载快捷键（与 TermFlowCommandPalette 同一已验证范式）
        .background(
            Group {
                Button("") { move(1) }
                    .keyboardShortcut(.downArrow, modifiers: []).hiddenShortcut()
                Button("") { move(-1) }
                    .keyboardShortcut(.upArrow, modifiers: []).hiddenShortcut()
                Button("") { insertSelected() }
                    .keyboardShortcut(.return, modifiers: []).hiddenShortcut()
                Button("") { close() }
                    .keyboardShortcut(.escape, modifiers: []).hiddenShortcut()
                Button("") { switchFocus() }
                    .keyboardShortcut(KeyEquivalent("\t"), modifiers: []).hiddenShortcut()
            }
        )
        .onAppear {
            selectedIndex = 0
            focusArea = .search
        }
        .onChange(of: searchText) { _, _ in selectedIndex = 0 }
        .onChange(of: selectedCategory) { _, _ in selectedIndex = 0 }
        .sheet(item: $parameterPreset) { preset in
            CommandParameterSheet(preset: preset) { command in
                guard let id = presetID(for: preset) else { return }
                requestInsert(item: nil, command: command, fallbackID: id, fallbackName: preset.name)
            }
        }
        .sheet(item: $detailPreset) { preset in
            PresetDetailSheet(preset: preset, vendor: context?.vendor)
        }
        // B2：网络知识库命令详情（与预置详情同一版式族，入口只在厂商知识库条目上出现）
        .sheet(item: $detailCommand) { command in
            CommandKnowledgeDetailSheet(command: command, vendor: context?.vendor)
        }
        .alert("终端已有未完成的输入", isPresented: $showConflictAlert) {
            Button("替换", role: .destructive) {
                guard let pending = pendingInsert else { return }
                clearInputLine()
                commit(pending.item, command: pending.command)
            }
            Button("追加") {
                guard let pending = pendingInsert else { return }
                commit(pending.item, command: pending.command)
            }
            Button("取消", role: .cancel) { pendingInsert = nil }
        } message: {
            Text("当前输入：\(currentInputLine())\n\n选择「替换」会先清除该行再插入命令；「追加」直接接在光标处。任何选项都不会自动执行。")
        }
        .alert("当前工作区不支持填入命令", isPresented: $fillDenied) {
            Button("知道了", role: .cancel) { }
        } message: {
            Text("快捷命令可搜索、收藏与管理，但只有 SSH / Telnet / 串口终端会话支持填入。请切换到对应终端后重试；本面板不会自动执行命令。")
        }
    }

    // MARK: 顶部搜索区

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(TermFlowPalette.statusWarn)

            Text("快捷命令")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                TextField("搜索名称、描述、命令内容、分类或标签", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12))
                    .focused($focusArea, equals: .search)
            }
            .padding(.horizontal, 9)
            .frame(height: 30)
            .background(TermFlowPalette.panelSubBackground)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

            Button(action: close) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            .buttonStyle(.plain)
            .help("关闭（Esc）")
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
    }

    // MARK: 分类导航（横向滚动，不撑大面板）

    private var categoryBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(QuickCommandCategory.paletteOrder.enumerated()), id: \.element) { index, cat in
                    Button {
                        selectedCategory = cat
                        focusArea = .search
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: cat.icon)
                                .font(.system(size: 9))
                            Text(cat.label)
                                .font(.system(size: 10, weight: selectedCategory == cat ? .semibold : .regular))
                        }
                        .foregroundStyle(selectedCategory == cat
                                         ? TermFlowPalette.accent
                                         : TermFlowPalette.textSecondary)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(selectedCategory == cat
                                      ? TermFlowPalette.accent.opacity(0.12)
                                      : TermFlowPalette.panelSubBackground)
                        )
                    }
                    .buttonStyle(.plain)
                    .focused($focusArea, equals: .categories)
                    .help(cat.label)
                    .id(index == 0 ? "firstCategory" : nil)
                }
            }
            .padding(.horizontal, 16)
        }
        .frame(height: 34)
    }

    // MARK: 网络模式提示（B2 未确认 / B3 已确认）

    @ViewBuilder
    private func networkModeNotice(_ banner: NetworkModeBanner) -> some View {
        HStack(spacing: 6) {
            Image(systemName: banner == .unconfirmed ? "questionmark.circle" : "checkmark.circle")
                .font(.system(size: 10))
                .foregroundStyle(banner == .unconfirmed ? TermFlowPalette.statusWarn : TermFlowPalette.textTertiary)
            Text(bannerText(banner))
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            if case .confirmed = banner {
                Text("来自提示符识别")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 22)
        .background((banner == .unconfirmed ? TermFlowPalette.statusWarn : TermFlowPalette.textTertiary)
            .opacity(0.06))
        .overlay(alignment: .bottom) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private func bannerText(_ banner: NetworkModeBanner) -> String {
        switch banner {
        case .confirmed(let label):
            return "当前 CLI 模式：\(label)（只显示该模式下可用的网络命令）"
        case .unconfirmed:
            return "CLI 模式未确认：仅显示模式无关的网络命令；系统视图 / 接口视图等命令需确认模式后出现"
        }
    }

    // MARK: 命令列表

    private var commandList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if filteredItems.isEmpty {
                        emptyState
                    } else {
                        ForEach(Array(filteredItems.enumerated()), id: \.element.id) { index, item in
                            commandRow(item, index: index)
                                .id(item.id)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            }
            .frame(maxHeight: 390)
            .onChange(of: selectedIndex) { _, newValue in
                guard autoScrollOnSelection else { return }
                autoScrollOnSelection = false
                if filteredItems.indices.contains(newValue) {
                    withAnimation(.easeOut(duration: 0.12)) {
                        proxy.scrollTo(filteredItems[newValue].id, anchor: .center)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: searchText.isEmpty ? "tray" : "magnifyingglass")
                .font(.system(size: 22, weight: .light))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(searchText.isEmpty ? "该分类暂无命令" : "未找到匹配的命令")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textSecondary)
            Button("管理命令…") {
                close()
                onManage()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11))
            .foregroundStyle(TermFlowPalette.accent)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    private func commandRow(_ item: QuickCommandItem, index: Int) -> some View {
        let isSelected = index == selectedIndex
        return HStack(spacing: 10) {
            Image(systemName: item.source == .custom ? "pencil.line" : "sparkles")
                .font(.system(size: 12))
                .foregroundStyle(isSelected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(item.name)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                    if !item.verified {
                        Text("未验证")
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    }
                    if item.isSensitive {
                        Image(systemName: "exclamationmark.shield.fill")
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.statusWarn)
                    }
                }
                HStack(spacing: 6) {
                    Text(item.detail.isEmpty ? item.content : item.detail)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(1)
                    if let platform = item.platformLabel {
                        Text(platform)
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    // B3-D：厂商用可读名（Huawei 而不是 huawei），
                    // 取值仍来自 `vendorScope`（不是从命令文本推断）
                    if let vendor = item.vendorLabel {
                        Text(Self.vendorDisplayName(vendor))
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    // B3-D：网络知识库的模式要求（模式无关 / 用户视图 / 系统视图 …）
                    if let mode = item.modeLabel {
                        Text(mode)
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    Text(item.sourceLabel)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                Text(item.content)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 0)

            Button {
                stateStore.toggleFavorite(item.id)
            } label: {
                Image(systemName: stateStore.isFavorite(item.id) ? "star.fill" : "star")
                    .font(.system(size: 11))
                    .foregroundStyle(stateStore.isFavorite(item.id)
                                     ? TermFlowPalette.statusWarn
                                     : TermFlowPalette.textTertiary)
            }
            .buttonStyle(.plain)
            .help(stateStore.isFavorite(item.id) ? "取消收藏" : "收藏")
        }
        .padding(.horizontal, 10)
        .frame(height: 52)
        .background(isSelected ? TermFlowPalette.rowSelected : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())
        // 单击只选中，绝不发送；发送只走底部「发送到终端」按钮或回车
        .onTapGesture {
            autoScrollOnSelection = false
            selectedIndex = index
        }
        .contextMenu {
            Button("插入终端（回车后执行）") { insert(item) }
            if let preset = presetFor(item), !preset.requiresParameters,
               let context, preset.allowsDirectExecution(context: context) {
                Button("直接执行") {
                    if preset.requiresConfirmation {
                        guard HighRiskConfirmation.confirm(command: preset.commandTemplate,
                                                           riskLabel: preset.risk.label) else { return }
                    }
                    sendDirect(preset.commandTemplate)
                }
            }
            if let preset = presetFor(item) {
                Button("查看详情…") { detailPreset = preset }
                Button("复制为自定义命令") { copyAsCustom(preset) }
            }
            // B2：网络知识库条目只提供「详情」，**不提供「直接执行」**
            // （任务书 §七：知识库命令默认只是知识 / 插入建议，不得自动执行）
            // B3-B：Shell 知识库条目同一待遇（知识 = 插入建议，不是执行授权）
            if item.isKnowledgeEntry, let command = model.command(id: item.id) {
                Button("查看详情…") { detailCommand = command }
            }
            Divider()
            Button(stateStore.isFavorite(item.id) ? "取消收藏" : "收藏") {
                stateStore.toggleFavorite(item.id)
            }
        }
    }

    // MARK: 底部提示栏

    /// v0.37.0 验收修复：无可填入目标时给出**常驻可见**的原因说明，
    /// 不再只依赖发送按钮的 tooltip（禁用按钮无法悬停出提示）。
    private var fillTargetNotice: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.statusWarn)
            Text("当前工作区没有终端输入目标（VNC / RDP / 运维中心 / 连接页 / 已断开的会话）")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            Text("仍可搜索、收藏与管理")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .padding(.horizontal, 16)
        .frame(height: 26)
        .background(TermFlowPalette.statusWarn.opacity(0.08))
        .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text("↑↓ 选择").frame(width: 44, alignment: .leading)
            Text("单击选中 · ⏎ 发送").frame(width: 116, alignment: .leading)
            Text("Tab 切换焦点")
            Text("Esc 关闭")
            Spacer()
            // v0.37.0：按钮规格对齐全局 — 24pt 高 / 11pt 字 / 8pt 圆角 / 9pt 内边距
            Button {
                insertSelected()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.right.to.line.alt")
                        .font(.system(size: 10, weight: .semibold))
                    Text("发送到终端")
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(TermFlowPalette.accent)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(TermFlowPalette.accent.opacity(0.10))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(TermFlowPalette.accent.opacity(0.28))
                )
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .disabled(filteredItems.isEmpty || !canFill)
            .help(canFill
                  ? "把选中命令填入终端，不自动执行（回车同效）"
                  : "当前工作区（VNC / RDP / 运维中心等）不支持终端填入")
            if selectedCategory == .recent && !stateStore.recents.isEmpty {
                Button("清空最近") { stateStore.clearRecents() }
                    .buttonStyle(.plain)
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.accent)
            }
            Text("\(filteredItems.count) 项")
                .font(.system(size: 9))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .font(.system(size: 9))
        .foregroundStyle(TermFlowPalette.textTertiary)
        .padding(.horizontal, 16)
        .frame(height: 28)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .top) { Rectangle().fill(TermFlowPalette.divider).frame(height: 1) }
    }

    // MARK: - 键盘

    private func move(_ delta: Int) {
        let count = filteredItems.count
        guard count > 0 else { return }
        let next = min(max(selectedIndex + delta, 0), count - 1)
        guard next != selectedIndex else { return }
        autoScrollOnSelection = true
        selectedIndex = next
    }

    private func switchFocus() {
        focusArea = (focusArea == .search) ? .categories : .search
    }

    private func insertSelected() {
        guard canFill else {
            fillDenied = true
            return
        }
        guard let item = filteredItems[safe: selectedIndex] else { return }
        insert(item)
    }

    private func close() {
        isPresented = false
        // 关闭后把第一响应者交还终端 NSView（SSH / Telnet / 串口统一）；不破坏既有焦点管理
        Task { @MainActor in
            guard let id = focusSessionID else { return }
            let view = TerminalSurfaceRegistry.shared.surfaceViews(for: id).first
                ?? RawSurfaceRegistry.shared.surfaceViews(for: id).first
            if let window = view?.window { window.makeFirstResponder(view!) }
        }
    }

    // MARK: - 插入语义（只插入不执行）

    private func insert(_ item: QuickCommandItem) {
        // 带参数命令走已有的参数面板，不塞进简单命令的普通选择流程
        if item.requiresParameters, let preset = presetFor(item) {
            parameterPreset = preset
            return
        }
        guard let command = renderCommand(for: item) else { return }
        requestInsert(item: item, command: command, fallbackID: item.id, fallbackName: item.name)
    }

    private func requestInsert(item: QuickCommandItem?,
                               command: String,
                               fallbackID: String,
                               fallbackName: String) {
        // 冲突检测：当前终端已有未完成输入时不静默覆盖，交给用户明确选择
        let existing = currentInputLine()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !existing.isEmpty {
            let resolved = item ?? QuickCommandItem(
                id: fallbackID, name: fallbackName, detail: "", content: command,
                category: .all, tags: [], source: .system, platformLabel: nil,
                vendorLabel: nil, riskLabel: nil, isSensitive: false,
                requiresParameters: false, verified: true
            )
            pendingInsert = (resolved, command)
            showConflictAlert = true
            return
        }
        commit(QuickCommandItem(
            id: fallbackID, name: fallbackName, detail: "", content: command,
            category: .all, tags: [], source: .system, platformLabel: nil,
            vendorLabel: nil, riskLabel: nil, isSensitive: false,
            requiresParameters: false, verified: true
        ), command: command)
    }

    private func commit(_ item: QuickCommandItem, command: String) {
        // 统一走主工作台填入调度（按当前标签分派 SSH / Telnet / 串口；无目标返回 false）
        // 只发字节、不追加换行；返回 false 时保留面板并给出明确提示，绝不静默失败。
        guard fillCommand(item.name, command) else {
            fillDenied = true
            pendingInsert = nil
            return
        }
        stateStore.recordUse(item.id)
        pendingInsert = nil
        close()
    }

    private func sendDirect(_ command: String) {
        guard fillCommand("", command + "\n") else {
            fillDenied = true
            return
        }
        close()
    }

    // MARK: - 数据辅助

    private func renderCommand(for item: QuickCommandItem) -> String? {
        if let snippetID = item.snippetID,
           let snippet = store.snippets.first(where: { $0.id.uuidString == snippetID }),
           CommandSanitizer.isSafeToSend(snippet.content) {
            return snippet.content
        }
        if let preset = presetFor(item) { return preset.render(arguments: [:]) }
        // B2：厂商知识库条目按**命令路径**插入（知识库不含 {PARAM} 占位符，参数由用户在终端补全）。
        // 仍走同一道控制字符校验：知识库来自 bundle，但"只插入不执行"的路径不因来源而放松。
        // B3-B：Shell 知识库同法（插入 `insert_text`，不带换行、不执行）。
        if item.isKnowledgeEntry, !item.content.isEmpty,
           CommandSanitizer.isSafeToSend(item.content) {
            return item.content
        }
        return nil
    }

    private func presetFor(_ item: QuickCommandItem) -> PresetCommand? {
        guard let id = item.presetID else { return nil }
        return PresetCommandLibrary.byID(id)
    }

    /// 厂商可读名（`vendorScope` 存的是 rawValue；展示层给中文/规范名）
    static func vendorDisplayName(_ raw: String) -> String {
        DeviceVendor(rawValue: raw)?.label ?? raw
    }

    private func presetID(for preset: PresetCommand) -> String? {
        allItems.first { $0.presetID == preset.id }?.id
    }

    private func copyAsCustom(_ preset: PresetCommand) {
        let snippet = Snippet(
            name: preset.name,
            content: preset.commandTemplate,
            note: preset.description,
            category: preset.category,
            showInQuickBar: true,
            protocolsRaw: preset.protocols.map(\.rawValue).sorted().joined(separator: ","),
            environmentsRaw: preset.environments.map(\.rawValue).sorted().joined(separator: ","),
            vendorsRaw: preset.vendors.map(\.rawValue).sorted().joined(separator: ","),
            riskRaw: preset.risk.rawValue,
            outputSensitivityRaw: preset.outputSensitivity.rawValue
        )
        _ = store.upsert(snippet)
    }
}

private extension View {
    func hiddenShortcut() -> some View {
        self.opacity(0).frame(width: 0, height: 0).accessibilityHidden(true)
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
