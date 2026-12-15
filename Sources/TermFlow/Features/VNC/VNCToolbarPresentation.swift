import SwiftUI

// MARK: - VNC 工具栏展示状态与密度规则（TF-VNC-UI-01）
//
// 纯数据 + 纯函数：不发起连接、不发送按键、不读写协议状态。
// 目的是让「工具栏长什么样、哪些入口在宽/紧凑/窄屏可见」可以脱离真实 VNC 服务端被单测与离屏渲染。

/// VNC 会话工具栏的展示状态（由 `VNCWindowModel` 派生，或测试直接构造）。
struct VNCToolbarPresentation: Equatable {

    enum Status: Equatable {
        case connecting(stage: String)
        case connected
        case failed(String)
        case disconnected
    }

    /// 文件传输（SFTP 备用连接）的关联状态
    enum FileLink: Equatable {
        case linked(name: String, endpoint: String)
        /// 配置已被删除：关联失效
        case broken
        case none
    }

    var status: Status = .connecting(stage: "")
    var endpoint: String = ""
    var resolutionText: String = "—"
    var platformSymbol: String = "display"
    var platformHelp: String = ""
    var environmentTitle: String = "未识别"
    var environmentHelp: String = ""
    var autoReconnectNotice: String? = nil
    var actionNotice: String? = nil
    var fileLink: FileLink = .none
    var isPerformancePanelVisible: Bool = false
    var canTakeScreenshot: Bool = false

    var isConnected: Bool { status == .connected }

    /// 正在建连（或等待首帧）
    var isConnecting: Bool {
        if case .connecting = status { return true }
        return false
    }

    /// 工具栏左侧状态文案：已连接不重复显示「已连接」（连接点 + 主机信息已表达），
    /// 其他阶段必须让用户看清当前在做什么。
    var statusText: String {
        switch status {
        case .connected:
            return "已连接"
        case .connecting(let stage):
            return stage.isEmpty ? "连接中…" : "连接中 · \(stage)"
        case .failed:
            return "连接失败"
        case .disconnected:
            return "已断开"
        }
    }

    /// 连接失败的具体原因（tooltip 用；工具栏本身只放状态词，避免挤占入口）
    var failureDetail: String? {
        if case .failed(let message) = status { return message }
        return nil
    }

    var fileLinkTitle: String {
        switch fileLink {
        case .linked: return "文件传输"
        case .broken: return "文件传输（关联失效）"
        case .none: return "文件传输（未关联）"
        }
    }

    var fileLinkHelp: String {
        switch fileLink {
        case .linked(let name, _):
            return "经关联的 SSH/SFTP「\(name)」传输文件；VNC（RFB）协议本身没有文件通道"
        case .broken:
            return "已关联的 SSH/SFTP 配置不存在（可能已被删除），请重新选择"
        case .none:
            return "VNC（RFB）没有标准文件传输通道；选择一台已有 SSH/SFTP 配置即可传输文件"
        }
    }

    var hasFileLink: Bool {
        if case .linked = fileLink { return true }
        return false
    }
}

extension VNCToolbarPresentation {

    /// 从会话模型派生展示状态（只读；不触发任何副作用）。
    @MainActor
    init(model: VNCWindowModel) {
        let port = model.config.port == 0 ? 5900 : model.config.port
        self.endpoint = "\(model.config.host):\(String(port))"
        self.resolutionText = model.resolutionText
        self.environmentTitle = model.desktopEnvironment == .unknownDesktop
            ? "未识别" : model.desktopEnvironment.label
        self.autoReconnectNotice = model.autoReconnectNotice
        self.actionNotice = model.actionNotice
        self.isPerformancePanelVisible = model.isPerformancePanelVisible
        self.canTakeScreenshot = model.canTakeScreenshot

        switch model.phase {
        case .connecting:
            self.status = .connecting(stage: VNCToolbarLayout.stageText(model.connectStage))
        case .connected:
            self.status = .connected
        case .failed(let message):
            self.status = .failed(message)
        case .disconnected:
            self.status = .disconnected
        }

        switch model.desktopEnvironment {
        case .macosDesktop: self.platformSymbol = "apple.logo"
        case .windowsDesktop: self.platformSymbol = "pc"
        case .linuxDesktop: self.platformSymbol = "terminal"
        default: self.platformSymbol = model.config.targetPlatform.symbol
        }
        self.platformHelp = VNCToolbarLayout.platformHelp(environment: model.desktopEnvironment)

        let fallback = model.fileFallbackResolution
        if let session = fallback.session {
            self.fileLink = .linked(
                name: session.displayName,
                endpoint: session.port == 0
                    ? session.host : "\(session.host):\(String(session.port))")
        } else {
            self.fileLink = fallback.brokenLink ? .broken : .none
        }

        var help = "桌面环境决定可见动作集合；未识别只显示跨平台通用动作"
        if let name = model.detectedDesktopName, !name.isEmpty {
            help += "。服务器桌面名：\(name)"
        }
        if model.desktopEnvironment != .unknownDesktop {
            help += model.environmentIsManual ? "（手动选择）" : "（自动识别）"
        }
        self.environmentHelp = help
    }
}

// MARK: - 工具栏布局（纯函数，可单测）

/// 工具栏可收纳的入口：宽屏平铺，紧凑/窄屏按需收进「更多」。
enum VNCToolbarEntry: String, CaseIterable {
    case environment
    case systemKeys
    case virtualTerminal
    case desktopActions
    case refresh
    case screenshot
    case fileTransfer
    case displaySettings
    case performance
    case detachWindow
    case reconnect
    case disconnect
    case fullscreen
}

enum VNCToolbarLayout {

    /// 建连阶段文案（与连接覆盖层共用同一份，避免两处措辞漂移）
    static let connectStages = ["建立 TCP 连接", "RFB 握手与认证", "首帧画面"]

    static func stageText(_ stage: Int) -> String {
        guard stage >= 0, stage < connectStages.count else {
            return stage > 0 ? connectStages[connectStages.count - 1] : connectStages[0]
        }
        return connectStages[stage]
    }

    static func platformHelp(environment: TargetEnvironment) -> String {
        switch environment {
        case .macosDesktop: return "目标系统：macOS 桌面"
        case .windowsDesktop: return "目标系统：Windows 桌面"
        case .linuxDesktop: return "目标系统：Linux 桌面"
        default: return "目标系统未识别：可在会话编辑器中指定，或在「更多 › 桌面环境」中选择"
        }
    }

    static func density(for width: CGFloat) -> RemoteDesktopToolbarDensity {
        RemoteDesktopToolbarDensity.resolve(for: width)
    }

    /// 直接显示在工具栏上的入口（与会话状态无关，只由宽度决定）。
    static func inlineEntries(for density: RemoteDesktopToolbarDensity) -> Set<VNCToolbarEntry> {
        switch density {
        case .wide:
            return Set(VNCToolbarEntry.allCases)
        case .compact:
            return [.environment, .refresh, .screenshot, .fileTransfer, .displaySettings,
                    .performance, .disconnect, .fullscreen]
        case .narrow:
            return [.fullscreen]
        }
    }

    /// 「更多」菜单必须提供的入口：凡是当前密度没有直接显示的，都能在菜单里找到。
    /// 该集合与 `inlineEntries` 严格互补，保证不因收纳而丢失任何功能入口。
    static func overflowEntries(for density: RemoteDesktopToolbarDensity) -> Set<VNCToolbarEntry> {
        Set(VNCToolbarEntry.allCases).subtracting(inlineEntries(for: density))
    }

    /// 宽屏没有需要收纳的入口（与 RDP 一致：宽屏不显示「更多」按钮）。
    static func showsOverflowButton(for density: RemoteDesktopToolbarDensity) -> Bool {
        !overflowEntries(for: density).isEmpty
    }

    /// 会话操作按钮（断开 / 取消 / 重连 / 全屏）在当前阶段与密度下是否直接显示。
    /// 被收入「更多」的操作由 `overflowEntries` 保证仍可达。
    static func showsSessionAction(_ entry: VNCToolbarEntry,
                                   density: RemoteDesktopToolbarDensity,
                                   status: VNCToolbarPresentation.Status) -> Bool {
        guard inlineEntries(for: density).contains(entry) else { return false }
        switch entry {
        case .disconnect:
            switch status {
            case .connected, .connecting: return true
            case .failed, .disconnected: return false
            }
        case .reconnect:
            switch status {
            case .failed, .disconnected: return true
            case .connected, .connecting: return false
            }
        default:
            return true
        }
    }
}
