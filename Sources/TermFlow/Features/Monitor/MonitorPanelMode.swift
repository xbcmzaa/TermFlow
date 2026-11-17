import Foundation

/// 右栏监控面板应展示的内容模式（V2.0 阶段 3：协议隔离）。
///
/// 只依据「当前活动标签」解析，绝不跨连接回退查找监控条目：
/// - `.ssh`：唯一支持设备监控的协议（独立 SSH 监控连接）
/// - `.remoteDesktop`：RDP / VNC 等远程桌面协议，不创建 Provider、不读取 SSH 数据
/// - `.files`：SFTP 文件会话，不采集设备监控
/// - `.none`：没有活动标签（或活动 id 已失效）→ 空态，不残留上一连接数据
enum MonitorPanelMode: Equatable {
    case ssh(runtimeSessionID: UUID, configID: UUID)
    case remoteDesktop(SessionProtocol)
    case files(configID: UUID)
    case none

    /// 远程桌面协议（RDP/VNC）不提供设备监控：右栏监控整体不展示，
    /// 连占位说明和展开入口都不保留（避免用户还要手动收起）。
    var hidesMonitorPanel: Bool {
        if case .remoteDesktop = self { return true }
        return false
    }

    /// - Parameters:
    ///   - activeID: 当前活动标签的运行时 id
    ///     （`WorkspaceContextModel.activeServerID`，缺失时退回 `AppState.activeTabID`）
    ///   - tabs: 当前打开的全部标签
    @MainActor
    static func resolve(activeID: UUID?, tabs: [OpenTab]) -> MonitorPanelMode {
        guard let activeID, let tab = tabs.first(where: { $0.id == activeID }) else {
            return .none
        }
        switch tab {
        case .terminal(let session):
            return .ssh(runtimeSessionID: session.id, configID: session.config.id)
        case .rdp(let session):
            return .remoteDesktop(session.config.proto)
        case .vnc(let model):
            return .remoteDesktop(model.config.proto)
        case .telnet(let session):
            return .remoteDesktop(session.config.proto)
        case .serial(let session):
            return .remoteDesktop(session.config.proto)
        case .files(let session):
            return .files(configID: session.config.id)
        }
    }
}
