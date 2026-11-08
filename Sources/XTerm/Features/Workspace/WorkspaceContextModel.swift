import SwiftUI
import Combine

// MARK: - 工作台布局状态（V2.0 §9.1 WorkspaceContext 的 UI Phase 1 实现）
// 三栏共享同一上下文：activeServer 决定左树/中终端/右监控联动；布局偏好持久化到 UserDefaults
// Phase 2 起由真实 Session 层接管 activeServer 等业务字段，布局字段保持在此

struct WorkspaceLayoutState: Codable, Equatable {
    var leftPanelVisible: Bool = true
    var rightPanelVisible: Bool = true
    var leftPanelWidth: Double = Double(TermFlowPalette.leftPanelIdeal)
    var rightPanelWidth: Double = Double(TermFlowPalette.rightPanelIdeal)
}

@MainActor
final class WorkspaceContextModel: ObservableObject {

    // MARK: 服务器上下文（v0.12.0 起演示引擎已删除：activeServerID 仅承载真实会话 UUID）

    @Published var activeServerID: UUID?
    @Published var activeTerminalID: UUID?

    // MARK: 面板布局（持久化）

    @Published private(set) var layout = WorkspaceLayoutState() {
        didSet { persist() }
    }

    /// v0.28.4：右栏监控面板展开权限——有已连接的终端会话才允许展开，默认不展示。
    /// 由 MainWorkspaceView 根据连接状态同步；展开动作（工具栏/菜单/命令面板）全部经
    /// toggleRightPanel / setRightPanel 守卫；断开不自动收起（保留面板等待重连，避免闪烁）。
    @Published var rightPanelExpandAllowed = false

    private static let storageKey = "termflow.workspace.layout.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let state = try? JSONDecoder().decode(WorkspaceLayoutState.self, from: data) {
            layout = state
        }
    }

    // MARK: 面板操作（命令面板 / 工具条按钮共用）

    func toggleLeftPanel() {
        withAnimation(.easeInOut(duration: 0.2)) { layout.leftPanelVisible.toggle() }
    }

    /// 右栏监控开关（守卫）：收起总是允许；展开需 rightPanelExpandAllowed
    func toggleRightPanel() {
        withAnimation(.easeInOut(duration: 0.2)) {
            guard layout.rightPanelVisible || rightPanelExpandAllowed else { return }
            layout.rightPanelVisible.toggle()
        }
    }

    /// 显式设置右栏可见性（守卫规则同上）；MainWorkspaceView 启动收敛/连接自动展开用
    func setRightPanel(visible: Bool) {
        withAnimation(.easeInOut(duration: 0.2)) {
            guard !visible || rightPanelExpandAllowed else { return }
            layout.rightPanelVisible = visible
        }
    }

    func setLeftPanelWidth(_ width: Double) {
        let clamped = min(max(width, Double(TermFlowPalette.leftPanelMin)), Double(TermFlowPalette.leftPanelMax))
        if abs(layout.leftPanelWidth - clamped) > 0.5 { layout.leftPanelWidth = clamped }
    }

    func setRightPanelWidth(_ width: Double) {
        let clamped = min(max(width, Double(TermFlowPalette.rightPanelMin)), Double(TermFlowPalette.rightPanelMax))
        if abs(layout.rightPanelWidth - clamped) > 0.5 { layout.rightPanelWidth = clamped }
    }

    /// 重置布局（设置/命令面板入口）
    func resetLayout() {
        withAnimation(.easeInOut(duration: 0.2)) {
            layout = WorkspaceLayoutState()
            // v0.28.4：重置出的默认「右栏可见」无连接时不成立——收敛为不展示
            if !rightPanelExpandAllowed { layout.rightPanelVisible = false }
        }
    }

    // MARK: 持久化

    private func persist() {
        if let data = try? JSONEncoder().encode(layout) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }
}
