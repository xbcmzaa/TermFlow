import Foundation

// MARK: - AppState · 命令上下文（B4 抽出）
//
// 原来这段判定写在 `MainWorkspaceView` 的私有计算属性里，只能在主工作台内用。
// B4 的命令中心是**独立窗口场景**，需要同一套「当前激活标签的命令上下文」判定 ——
// 抽到这里，保证主工作台与命令中心看到的会话上下文**完全一致**（含 CLI 模式观察值）。
//
// 语义不变（B3-C）：
//   - 取当前激活标签的会话配置；
//   - `CommandCenterContext.resolve(for:isConnected:)` 解析环境 / 厂商 / Shell；
//   - 叠加 `ObservedCLIModeStore` 里**已确认**的 CLI 模式；
//   - RDP / 文件页没有命令上下文（返回 nil）。

extension AppState {

    /// 当前激活标签的命令上下文（nil = 无可用会话上下文）
    @MainActor
    var activeCommandContext: CommandCenterContext? {
        guard let tab = openTabs.first(where: { $0.id == activeTabID }) else { return nil }
        switch tab {
        case .terminal(let session):
            return observedCommandContext(for: session.config,
                                          isConnected: session.phase == .connected)
        case .vnc(let model):
            return observedCommandContext(for: model.config,
                                          isConnected: model.phase == .connected)
        case .telnet(let session):
            return observedCommandContext(for: session.config,
                                          isConnected: session.phase == .connected)
        case .serial(let session):
            return observedCommandContext(for: session.config,
                                          isConnected: session.phase == .connected)
        case .rdp, .files:
            return nil
        }
    }

    /// 解析上下文 + 叠加 CLI 模式观察值（唯一入口，避免各分支各写一遍）
    @MainActor
    func observedCommandContext(for config: SessionConfig,
                                isConnected: Bool) -> CommandCenterContext? {
        ObservedCLIModeStore.shared.apply(
            to: CommandCenterContext.resolve(for: config, isConnected: isConnected),
            sessionID: config.id
        )
    }
}
