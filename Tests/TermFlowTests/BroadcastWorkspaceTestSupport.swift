import Foundation
@testable import TermFlow

// MARK: - 广播 Workspace 隔离测试支撑（TF-CODE-QUALITY Phase 1）
//
// 模拟 MainWorkspaceView 的真实接线：注册 Workspace 级 BroadcastManager + 占用 Shell。
// 真实路径：MainWorkspaceView.onAppear → appState.registerWorkspaceBroadcast(manager, for: workspaceID)；
// Shell 进入画布（ensureSessionVisible / assign / adding）时 acquire 占用。
extension AppState {

    /// 注册一个测试 Workspace 并把给定 Shell 占用进该 Workspace（模拟画布绑定）。
    /// 先显式 sync 一次索引（手动 append pane 等操作不触发 openTabs didSet）。
    @discardableResult
    func registerTestWorkspace(shells: [TerminalSession]) -> (workspaceID: UUID, broadcast: BroadcastManager) {
        shellRegistry.sync(from: terminalSessions)
        let workspaceID = UUID()
        let manager = BroadcastManager()
        registerWorkspaceBroadcast(manager, for: workspaceID)
        for shell in shells {
            shellRegistry.acquire(shell.id, by: workspaceID)
        }
        return (workspaceID, manager)
    }
}
