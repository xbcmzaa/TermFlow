import SwiftUI

// MARK: - 工作区多视图容器（TF-WORKSPACE-MULTISESSION Phase 1/3）
//
// 职责边界：
// - 本视图只决定「哪些 Shell 显示在什么几何位置」，不创建、不销毁、不重连 Shell。
// - 布局由 `WorkspaceView`（ViewID 稳定）组成，可绑定任意 SSH Session 的 Shell
//   （ShellID 稳定）；空 View 渲染为「添加 Shell」占位。
// - 每个 Shell 的终端状态由 TerminalSession + TerminalSurfaceRegistry 持有，
//   布局切换只是把同一个 NSView 挂到新的位置（或挂进 detached 池）。
// - 「移除 View」（onRemoveView）与「关闭 Shell」（onCloseShell）是两条不同的路径：
//   前者只解绑，后者才走 appState.closePane / closeTab。
//
// 焦点：同一时刻只有一个 Shell 接收键盘——由 AppKit first responder 天然保证，
// 这里只负责把「用户点了哪一格」同步给 WorkspaceContextModel，用于高亮与 ⌘1..⌘9。

struct TerminalPaneGridView: View {

    /// Workspace 可见的全部 Shell（跨 Session；主会话在前，按一级标签顺序）
    let shells: [TerminalSession]
    /// 全部终端 Session（用于分组展示与归属查询）
    let sessions: [TerminalSession]
    @ObservedObject var appState: AppState
    @Binding var layout: SSHWorkspaceLayout
    /// 当前激活 Session（决定「新建 Shell」的默认归属）
    var activeSessionID: UUID?
    /// 被其他 Workspace 占用的 Shell（选择器不列出——独占原则，任务书 §2.4）
    var occupiedByOtherShells: Set<UUID> = []

    /// 点击某一格：设为焦点 View
    var onFocusView: (UUID) -> Void
    /// 新建 Shell（归属激活 Session）
    var onAddShell: () -> Void
    /// 指定 Session 新建 Shell
    var onCreateShell: (UUID) -> Void
    /// 把 Shell 绑定到指定 View（替换 / 空位填充）
    var onAssignShell: (_ viewID: UUID, _ shellID: UUID) -> Void
    /// 关闭 Shell（真断开连接）
    var onCloseShell: (UUID) -> Void
    /// 只移除 View（Shell 保留连接）
    var onRemoveView: (UUID) -> Void
    /// 只显示这一格（其余 View 解绑，Shell 保留）
    var onShowSingle: (UUID) -> Void
    /// 交换两个 View 的位置
    var onSwapViews: (_ viewA: UUID, _ viewB: UUID) -> Void
    /// 把布局外的已有 Shell 放进网格尾部的「添加」占位（虚拟空位，非真实 View）
    var onAddShellToLayout: (UUID) -> Void = { _ in }
    /// 恢复态 Shell 点击「连接」（按 Shell 判定，不再是主会话专属）
    var onConnectRestored: ((UUID) -> Void)?

    private func shell(byID id: UUID) -> TerminalSession? {
        shells.first { $0.id == id }
    }

    /// Shell 归属的 Session（主会话或 pane 所属主会话）
    private func owningSession(of shell: TerminalSession) -> TerminalSession? {
        if let direct = sessions.first(where: { $0.id == shell.id }) { return direct }
        return sessions.first { $0.panes.contains(where: { $0.id == shell.id }) }
    }

    /// 会话内序号（1 基，主会话 = shell1）
    private func shellIndex(in session: TerminalSession?, shell: TerminalSession) -> Int {
        guard let session else { return 1 }
        let list = [session] + session.panes
        return (list.firstIndex { $0.id == shell.id } ?? 0) + 1
    }

    private var safeLayout: SSHWorkspaceLayout {
        layout.normalized(liveShells: Set(shells.map(\.id)))
    }

    // MARK: 渲染（单容器 + 稳定身份）

    /// 所有模式共用**同一棵视图树**：每一格始终以 ViewID 为身份挂载，模式变化只改几何。
    ///
    /// 为什么不能按模式切分支（HStack / VStack / 单格）：SwiftUI 会按结构位置判定身份，
    /// 分支切换 = 旧格拆卸 + 新格挂载。而 `TerminalSurfaceRegistry.acquire` 只能复用
    /// 「已拆卸（window == nil）」的 Surface —— 新格若在旧格拆卸之前构造，就复用不到，
    /// 只能新建一块空白 TerminalView：屏幕与回滚历史全部消失（用户实测「切单视图内容没了」）。
    /// 统一容器后，切模式不再触发任何 Surface 重建，格子内容天然连续。
    var body: some View {
        let safe = safeLayout
        GeometryReader { proxy in
            let plan = makePlan(layout: safe, size: proxy.size)
            ZStack(alignment: .topLeading) {
                ForEach(plan.cells) { cell in
                    viewCell(cell.view, layout: safe)
                        .frame(width: cell.rect.width, height: cell.rect.height, alignment: .topLeading)
                        .offset(x: cell.rect.minX, y: cell.rect.minY)
                        .opacity(cell.visible ? 1 : 0)
                        .allowsHitTesting(cell.visible)
                        .accessibilityHidden(!cell.visible)
                        .zIndex(cell.visible ? 1 : 0)
                }
                ForEach(plan.dividers) { divider in
                    dividerView(divider)
                }
                if let rect = plan.fillerRect {
                    fillerCell(layout: safe)
                        .frame(width: rect.width, height: rect.height, alignment: .topLeading)
                        .offset(x: rect.minX, y: rect.minY)
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .topLeading)
        }
        // 布局被外部数据改脏（Shell 被关、绑定失效）时把收敛结果写回
        .onChange(of: shells.map(\.id)) { _, ids in
            let normalized = layout.normalized(liveShells: Set(ids))
            if normalized != layout { layout = normalized }
        }
    }

    // MARK: 几何计算（纯函数：模式 → 每格 rect / 分割线 / 补位）

    /// 一格的位置与可见性
    private struct PaneCellPlan: Identifiable {
        let view: WorkspaceView
        let rect: CGRect
        let visible: Bool
        var id: UUID { view.id }
    }

    /// 一条分割线：双视图可拖动（axis + 比例），网格为静态线
    private struct PaneDividerPlan: Identifiable {
        let id: Int
        let rect: CGRect
        let axis: PaneSplitHandle.Axis
        /// false = 静态线（网格均分，不可拖）
        let draggable: Bool
        let usable: CGFloat
        let ratio: Double
    }

    private struct PanePlan {
        var cells: [PaneCellPlan] = []
        var dividers: [PaneDividerPlan] = []
        /// 网格尾部「添加 Shell」占位
        var fillerRect: CGRect?
    }

    private func makePlan(layout: SSHWorkspaceLayout, size: CGSize) -> PanePlan {
        var plan = PanePlan()
        let full = CGRect(origin: .zero, size: size)
        switch layout.mode {
        case .single:
            let focusedID = layout.resolvedFocusedView?.id
            plan.cells = layout.views.map {
                PaneCellPlan(view: $0, rect: full, visible: $0.id == focusedID)
            }

        case .splitHorizontal:
            let handle: CGFloat = PaneSplitHandle.thickness
            let usable = max(0, size.width - handle)
            let ratio = Self.usableRatio(layout.splitRatio)
            // 最小宽度保护：两侧都不小于 240pt；窗口不够时退化为均分
            let minSide: CGFloat = 240
            let left = usable * ratio >= minSide && usable * (1 - ratio) >= minSide
                ? usable * ratio
                : usable / 2
            plan.cells = layout.views.enumerated().map { index, view in
                switch index {
                case 0:
                    return PaneCellPlan(view: view,
                                        rect: CGRect(x: 0, y: 0, width: left, height: size.height),
                                        visible: true)
                case 1:
                    return PaneCellPlan(view: view,
                                        rect: CGRect(x: left + handle, y: 0,
                                                     width: max(0, size.width - left - handle),
                                                     height: size.height),
                                        visible: true)
                default:
                    // 双视图模式理论上只有 2 格；多出的（脏数据）保持挂载但不可见
                    return PaneCellPlan(view: view, rect: full, visible: false)
                }
            }
            if layout.views.count >= 2 {
                plan.dividers = [PaneDividerPlan(id: 0,
                                                 rect: CGRect(x: left, y: 0, width: handle, height: size.height),
                                                 axis: .horizontal, draggable: true,
                                                 usable: usable, ratio: layout.splitRatio)]
            }

        case .splitVertical:
            let handle: CGFloat = PaneSplitHandle.thickness
            let usable = max(0, size.height - handle)
            let ratio = Self.usableRatio(layout.splitRatio)
            let minSide: CGFloat = 160
            let top = usable * ratio >= minSide && usable * (1 - ratio) >= minSide
                ? usable * ratio
                : usable / 2
            plan.cells = layout.views.enumerated().map { index, view in
                switch index {
                case 0:
                    return PaneCellPlan(view: view,
                                        rect: CGRect(x: 0, y: 0, width: size.width, height: top),
                                        visible: true)
                case 1:
                    return PaneCellPlan(view: view,
                                        rect: CGRect(x: 0, y: top + handle,
                                                     width: size.width,
                                                     height: max(0, size.height - top - handle)),
                                        visible: true)
                default:
                    return PaneCellPlan(view: view, rect: full, visible: false)
                }
            }
            if layout.views.count >= 2 {
                plan.dividers = [PaneDividerPlan(id: 0,
                                                 rect: CGRect(x: 0, y: top, width: size.width, height: handle),
                                                 axis: .vertical, draggable: true,
                                                 usable: usable, ratio: layout.splitRatio)]
            }

        case .grid:
            // 布局外还有 Shell、但当前矩形恰好被填满时（如 2 格 / 4 格），补一个「添加」占位；
            // 否则被移除 View 的 Shell 在网格里没有任何回来的入口。
            let available = layout.availableShells(allShells: shells.map(\.id))
            let baseColumns = SSHWorkspaceLayout.gridColumns(for: max(layout.views.count, 1))
            let extra = (!available.isEmpty
                         && layout.views.count % baseColumns == 0
                         && layout.views.count < SSHWorkspaceLayout.maxPanes) ? 1 : 0
            let total = layout.views.count + extra
            let columns = SSHWorkspaceLayout.gridColumns(for: max(total, 1))
            let rows = SSHWorkspaceLayout.gridRows(for: total)
            let line: CGFloat = 1
            let cellWidth = max(0, (size.width - CGFloat(columns - 1) * line) / CGFloat(columns))
            let cellHeight = max(0, (size.height - CGFloat(rows - 1) * line) / CGFloat(rows))
            func rect(at index: Int) -> CGRect {
                let row = index / columns
                let column = index % columns
                return CGRect(x: CGFloat(column) * (cellWidth + line),
                              y: CGFloat(row) * (cellHeight + line),
                              width: cellWidth,
                              height: cellHeight)
            }
            plan.cells = layout.views.enumerated().map { index, view in
                PaneCellPlan(view: view, rect: rect(at: index), visible: true)
            }
            if extra > 0 { plan.fillerRect = rect(at: layout.views.count) }
            // 网格用均分：只画静态分隔线。不做「拖了但不生效」的假交互——
            // 可拖比例只在双视图提供（那里比例真正参与布局）
            var dividers: [PaneDividerPlan] = []
            if columns > 1 {
                for column in 1..<columns {
                    dividers.append(PaneDividerPlan(
                        id: column,
                        rect: CGRect(x: CGFloat(column) * cellWidth + CGFloat(column - 1) * line,
                                     y: 0, width: line, height: size.height),
                        axis: .horizontal, draggable: false, usable: 0, ratio: 0.5))
                }
            }
            if rows > 1 {
                for row in 1..<rows {
                    dividers.append(PaneDividerPlan(
                        id: 100 + row,
                        rect: CGRect(x: 0,
                                     y: CGFloat(row) * cellHeight + CGFloat(row - 1) * line,
                                     width: size.width, height: line),
                        axis: .vertical, draggable: false, usable: 0, ratio: 0.5))
                }
            }
            plan.dividers = dividers
        }
        return plan
    }

    @ViewBuilder
    private func dividerView(_ divider: PaneDividerPlan) -> some View {
        if divider.draggable {
            let binding = $layout
            PaneSplitHandle(axis: divider.axis) { delta in
                guard divider.usable > 0 else { return }
                binding.wrappedValue.splitRatio = SSHWorkspaceLayout.clampRatio(
                    divider.ratio + Double(delta / divider.usable))
            }
            .frame(width: divider.rect.width, height: divider.rect.height)
            .offset(x: divider.rect.minX, y: divider.rect.minY)
        } else {
            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(width: divider.rect.width, height: divider.rect.height)
                .offset(x: divider.rect.minX, y: divider.rect.minY)
                .allowsHitTesting(false)
        }
    }

    /// 网格尾部「添加」占位：选 Shell → adding（追加 View），不占用真实 ViewID
    private func fillerCell(layout: SSHWorkspaceLayout) -> some View {
        EmptySlotPickerCell(
            candidates: pickerCandidates(),
            canCreateDefault: canCreate(in: activeSessionID),
            maxPanes: SSHWorkspaceLayout.maxPanes,
            onPick: { onAddShellToLayout($0) },
            onCreate: onAddShell,
            onCreateFor: onCreateShell
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TermFlowPalette.panelBackground)
        .overlay {
            Rectangle().strokeBorder(TermFlowPalette.divider, lineWidth: 0.5)
        }
    }

    // MARK: 单格（标题栏 + 终端；空 View = 添加占位）

    @ViewBuilder
    private func viewCell(_ view: WorkspaceView, layout: SSHWorkspaceLayout) -> some View {
        if let shellID = view.shellID, let shell = shell(byID: shellID) {
            boundCell(view: view, shell: shell, layout: layout)
                // 绑定换壳时必须重建这一格：NSViewRepresentable 不会自己换 session，
                // 而布局重排（切单视图把焦点 Shell 挪到首位）会让同一个 ViewID 改绑别的 Shell。
                // 重建走 Surface 池复用，屏幕内容由 Registry 保留，不会丢历史。
                .id(shell.id)
        } else {
            emptyCell(view: view, layout: layout)
        }
    }

    private func boundCell(view: WorkspaceView, shell: TerminalSession, layout: SSHWorkspaceLayout) -> some View {
        let owner = owningSession(of: shell)
        let isFocused = layout.focusedViewID == view.id
        let crossSession = sessions.count > 1
        return VStack(spacing: 0) {
            PaneTitleBar(
                shell: shell,
                shellIndex: shellIndex(in: owner, shell: shell),
                sessionName: crossSession ? (owner?.config.displayName ?? "") : "",
                isFocused: isFocused,
                isMain: owner?.id == shell.id,
                showChrome: layout.mode != .single,
                onFocus: { onFocusView(view.id) },
                onShowSingle: { onShowSingle(view.id) },
                onAddShell: onAddShell,
                onRemove: { onRemoveView(view.id) },
                onClose: { onCloseShell(shell.id) },
                swapTargets: layout.views
                    .filter { $0.id != view.id }
                    .map { (viewID: $0.id, label: swapLabel(for: $0)) },
                onSwap: { onSwapViews(view.id, $0) }
            )
            RealTerminalPane(session: shell,
                             appState: appState,
                             onConnectRestored: shell.isRestored
                                ? { onConnectRestored?(shell.id) } : nil,
                             // 点终端内容区即聚焦本 View（NSView 层回调；SwiftTerm 吞掉
                             // mouseDown 后祖先 SwiftUI TapGesture 收不到，标题栏同款语义）
                             onViewFocusGained: { onFocusView(view.id) })
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // 命中即聚焦：simultaneousGesture 不消费事件，终端自己的点选/拖选不受影响
        .simultaneousGesture(TapGesture().onEnded { onFocusView(view.id) })
        .background(TermFlowPalette.panelBackground)
        .overlay {
            if layout.mode != .single {
                Rectangle()
                    .strokeBorder(isFocused ? TermFlowPalette.accent.opacity(0.55) : TermFlowPalette.divider,
                                  lineWidth: isFocused ? 1 : 0.5)
            }
        }
    }

    /// 交换菜单里的目标描述：优先用绑定 Shell 的名字，空 View 显示「空位」
    private func swapLabel(for view: WorkspaceView) -> String {
        if let shellID = view.shellID, let shell = shell(byID: shellID) {
            let owner = owningSession(of: shell)
            return "\(owner?.config.displayName ?? "") · shell\(shellIndex(in: owner, shell: shell))"
        }
        return "空位"
    }

    /// 空 View：轻量添加器（选任意 Session 的已有 Shell / 新建）
    private func emptyCell(view: WorkspaceView, layout: SSHWorkspaceLayout) -> some View {
        EmptySlotPickerCell(
            candidates: pickerCandidates(),
            canCreateDefault: canCreate(in: activeSessionID),
            maxPanes: SSHWorkspaceLayout.maxPanes,
            viewIsFocused: layout.focusedViewID == view.id,
            onPick: { onAssignShell(view.id, $0) },
            onCreate: onAddShell,
            onCreateFor: onCreateShell
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .simultaneousGesture(TapGesture().onEnded { onFocusView(view.id) })
        .background(TermFlowPalette.panelBackground)
        .overlay {
            Rectangle().strokeBorder(layout.focusedViewID == view.id
                ? TermFlowPalette.accent.opacity(0.55) : TermFlowPalette.divider,
                lineWidth: layout.focusedViewID == view.id ? 1 : 0.5)
        }
    }

    /// 选择器候选：按 Session 分组，只列「未被本 Workspace 任何 View 绑定、
    /// 且未被其他 Workspace 占用」的 Shell
    private func pickerCandidates() -> [EmptySlotPickerCell.SessionGroup] {
        let bound = layout.boundShellIDs
        return sessions.map { session in
            let list = [session] + session.panes
            return EmptySlotPickerCell.SessionGroup(
                sessionID: session.id,
                sessionName: session.config.displayName,
                shells: list.enumerated()
                    .filter { !bound.contains($0.element.id)
                        && !occupiedByOtherShells.contains($0.element.id) }
                    .map { EmptySlotPickerCell.Candidate(shellID: $0.element.id,
                                                         label: "shell\($0.offset + 1)",
                                                         detail: $0.element.title,
                                                         isRestored: $0.element.isRestored) },
                canCreate: canCreate(in: session.id)
            )
        }
        .filter { !$0.shells.isEmpty || $0.canCreate }
    }

    private func canCreate(in sessionID: UUID?) -> Bool {
        guard let sessionID,
              let session = sessions.first(where: { $0.id == sessionID }) else { return false }
        return session.phase == .connected && session.panes.count < SSHWorkspaceLayout.maxPanes - 1
    }

    private static func usableRatio(_ raw: Double) -> CGFloat {
        CGFloat(SSHWorkspaceLayout.clampRatio(raw))
    }
}

// MARK: - 每格标题栏（状态点 + shellN + 服务器名 + 焦点标识）

private struct PaneTitleBar: View {
    @ObservedObject var shell: TerminalSession
    /// 会话内序号（1 基）
    let shellIndex: Int
    /// 跨 Session 布局下的服务器名（单 Session 时为空串，不重复展示）
    let sessionName: String
    let isFocused: Bool
    let isMain: Bool
    /// 单视图下不显示标题栏（保持原有终端体验，不额外占高度）
    let showChrome: Bool
    var onFocus: () -> Void
    var onShowSingle: () -> Void
    var onAddShell: () -> Void
    var onRemove: () -> Void
    var onClose: () -> Void
    /// 可交换的其他 View（viewID + 展示名）
    let swapTargets: [(viewID: UUID, label: String)]
    var onSwap: (UUID) -> Void

    private var statusColor: Color {
        switch shell.phase {
        case .connected: return TermFlowPalette.statusOK
        case .connecting, .reconnecting: return TermFlowPalette.statusWarn
        case .failed: return TermFlowPalette.statusError
        case .idle, .closed: return TermFlowPalette.textTertiary
        }
    }

    var body: some View {
        if !showChrome {
            EmptyView()
        } else {
            HStack(spacing: 5) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 5, height: 5)
                Text("shell\(shellIndex)")
                    .font(.system(size: 10, weight: isFocused ? .semibold : .regular))
                    .foregroundStyle(isFocused ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                if !sessionName.isEmpty {
                    Text(sessionName)
                        .font(.system(size: 9.5))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Text(shell.title)
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if isMain {
                    Text("主")
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(.horizontal, 3)
                        .padding(.vertical, 0.5)
                        .background(TermFlowPalette.panelSubBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isFocused ? TermFlowPalette.accent.opacity(0.10)
                                  : TermFlowPalette.panelSubBackground)
            .contentShape(Rectangle())
            .onTapGesture(perform: onFocus)
            .contextMenu {
                Button("仅显示这一格") { onShowSingle() }
                Button("添加 Shell") { onAddShell() }
                if !swapTargets.isEmpty {
                    Menu("交换视图") {
                        ForEach(swapTargets, id: \.viewID) { target in
                            Button(target.label) { onSwap(target.viewID) }
                        }
                    }
                }
                Divider()
                Button("从布局移除（保持连接）") { onRemove() }
                Button("关闭 Shell", role: .destructive) { onClose() }
            }
        }
    }
}

// MARK: - 可拖分割线（视觉 1pt 线居中在 9pt 命中区里，拖动产生增量 delta）

struct PaneSplitHandle: View {
    /// 布局占位宽度（命中区）；视觉线只有 1pt
    static let thickness: CGFloat = 9
    private static let lineWidth: CGFloat = 1

    enum Axis { case horizontal, vertical }
    let axis: Axis
    /// 每次回调传「本次增量」，由调用方累加到自己的比例上（不要传累计位移，否则会加速漂移）
    var onDrag: (CGFloat) -> Void

    @State private var hovering = false
    @State private var lastTranslation: CGFloat = 0

    var body: some View {
        ZStack {
            Rectangle()
                .fill(hovering ? TermFlowPalette.accent.opacity(0.6) : TermFlowPalette.divider)
                .frame(width: axis == .horizontal ? Self.lineWidth : nil,
                       height: axis == .vertical ? Self.lineWidth : nil)
            Color.clear.contentShape(Rectangle())
        }
        .frame(width: axis == .horizontal ? Self.thickness : nil,
               height: axis == .vertical ? Self.thickness : nil)
        .onHover { inside in
            hovering = inside
            if inside {
                (axis == .horizontal ? NSCursor.resizeLeftRight : NSCursor.resizeUpDown).push()
            } else {
                NSCursor.pop()
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let current = axis == .horizontal ? value.translation.width : value.translation.height
                    let delta = current - lastTranslation
                    lastTranslation = current
                    if delta != 0 { onDrag(delta) }
                }
                .onEnded { _ in lastTranslation = 0 }
        )
        .zIndex(1)
    }
}

// MARK: - 添加器（空 View / 空位：按 Session 分组选 Shell，或新建）

/// 「添加 Shell」选择器：按 Session / 服务器分组，选已有 Shell 或新建。
///
/// 为什么不用 `Menu`：Menu 的标签会被压成一行横向按钮（图标与文字并排、副标题被吞），
/// 在方形格子里看不出「这里能选已有 Shell」。自绘按钮 + popover 才能保持方格里的
/// 竖向轻量提示，也不引入新的管理面板。
struct EmptySlotPickerCell: View {

    struct Candidate: Identifiable {
        let shellID: UUID
        let label: String
        let detail: String
        let isRestored: Bool
        var id: UUID { shellID }
    }

    struct SessionGroup: Identifiable {
        let sessionID: UUID
        let sessionName: String
        let shells: [Candidate]
        let canCreate: Bool
        var id: UUID { sessionID }
    }

    let candidates: [SessionGroup]
    /// 激活 Session 能否新建（单分组时的主入口「新建 Shell」）
    let canCreateDefault: Bool
    let maxPanes: Int
    /// 该格是否为焦点格（决定占位描边）
    var viewIsFocused: Bool = false
    var onPick: (UUID) -> Void
    var onCreate: () -> Void
    var onCreateFor: (UUID) -> Void = { _ in }

    @State private var presented = false

    private var hasAnyCandidate: Bool {
        candidates.contains { !$0.shells.isEmpty }
    }

    var body: some View {
        Button { presented = true } label: {
            VStack(spacing: 5) {
                Image(systemName: "plus.circle")
                    .font(.system(size: 18, weight: .light))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text("添加 Shell")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                if hasAnyCandidate {
                    let count = candidates.reduce(0) { $0 + $1.shells.count }
                    Text("可用 \(count) 个已有 Shell")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .contentShape(Rectangle())
            .background(TermFlowPalette.panelBackground)
            .overlay {
                Rectangle().strokeBorder(TermFlowPalette.divider, lineWidth: 0.5)
            }
        }
        .buttonStyle(.plain)
        .help(hasAnyCandidate ? "选择一个已有 Shell，或新建 Shell" : "新建一个 Shell")
        .accessibilityLabel("添加 Shell")
        .popover(isPresented: $presented, arrowEdge: .bottom) { picker }
    }

    @ViewBuilder
    private var picker: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(candidates) { group in
                    Text(group.sessionName)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .padding(.horizontal, 10)
                        .padding(.top, 8)
                        .padding(.bottom, 4)
                    ForEach(group.shells) { item in
                        row(icon: item.isRestored ? "clock.arrow.circlepath" : "rectangle.on.rectangle",
                            title: item.label,
                            detail: item.detail,
                            hint: "放入空位") {
                            presented = false
                            onPick(item.shellID)
                        }
                    }
                    if group.canCreate {
                        row(icon: "plus",
                            title: "新建 Shell",
                            detail: "在 \(group.sessionName) 新开连接",
                            hint: nil) {
                            presented = false
                            onCreateFor(group.sessionID)
                        }
                    }
                }
            }
            .padding(.vertical, 4)
            .padding(.bottom, 6)
            .frame(width: 250, alignment: .leading)
        }
        .frame(maxHeight: 320)
        .background(TermFlowPalette.panelBackground)
    }

    private func row(icon: String,
                     title: String,
                     detail: String,
                     hint: String?,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(width: 14)
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(detail)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                if let hint {
                    Text(hint)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
