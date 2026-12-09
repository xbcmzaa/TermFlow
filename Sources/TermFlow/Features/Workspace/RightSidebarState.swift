import SwiftUI

// MARK: - 右侧功能面板三层状态机（Phase 1 / D9、D10）
// 第 1 层：userIntent —— 只由用户操作改变
// 第 2 层：autoMonitorExpanded / spaceCollapsed —— 自动行为，不写用户意图
// 第 3 层：activePage —— 唯一持久化项（页面记忆）
// renderedPage 为派生结果，禁止直接写。
// 导航栏恒显，不参与状态机。

enum RightSidebarPage: String, CaseIterable, Identifiable {
    case monitor
    case assistant
    /// 右侧终端：镜像当前 SSH 会话（复用既有 TerminalSession 内核），排在 AI 下方。
    case terminal
    // TF-OPS-PARK：运维模块已从主产品撤下，代码与数据保留在 feature/ops-module-parked。
    // 旧的持久化值 "ops" 会因无法匹配而回落到默认页（见 loadPersisted）。

    var id: String { rawValue }

    /// 导航栏文字（50pt 宽度，保持 2 字以内）
    var railLabel: String {
        switch self {
        case .monitor: return "监控"
        case .assistant: return "AI"
        case .terminal: return "终端"
        }
    }

    var railIcon: String {
        switch self {
        case .monitor: return "waveform.path.ecg"
        case .assistant: return "sparkles"
        case .terminal: return "terminal"
        }
    }

    var helpText: String {
        switch self {
        case .monitor: return "实时监控"
        case .assistant: return "AI 助手"
        case .terminal: return "当前 SSH 会话终端镜像"
        }
    }

    /// 页面选择与服务器配置分离：只记录用户偏好，不随连接切换
    static let storageKey = "termflow.rightSidebar.page.v1"

    static func loadPersisted() -> RightSidebarPage {
#if DEBUG
        // 调试：TERMFLOW_RIGHT_PANEL_PAGE=monitor|assistant 指定初始页面（截图核对用）
        if let raw = ProcessInfo.processInfo.environment["TERMFLOW_RIGHT_PANEL_PAGE"],
           let page = RightSidebarPage(rawValue: raw) {
            return page
        }
#endif
        guard let raw = UserDefaults.standard.string(forKey: storageKey),
              let page = RightSidebarPage(rawValue: raw) else {
            return .monitor
        }
        return page
    }

    func persist() {
        UserDefaults.standard.set(rawValue, forKey: Self.storageKey)
    }
}

@MainActor
final class RightSidebarState: ObservableObject {

    enum UserIntent: Equatable {
        case none
        case collapsed
        case expanded(RightSidebarPage)
    }

    // 第 1 层：用户意图
    @Published private(set) var userIntent: UserIntent = .none
    // 第 2 层：自动状态
    @Published private(set) var autoMonitorExpanded: RightSidebarPage?
    @Published private(set) var autoExpandedAttemptID: UUID?
    @Published private(set) var spaceCollapsed = false
    // 第 3 层：页面记忆（持久化）
    @Published private(set) var activePage: RightSidebarPage

    /// 内容区展开时中央可获得宽度；由 MainWorkspaceView 的窗口几何下发
    private var availableCenterWithContent: CGFloat = .greatestFiniteMagnitude
    private var hasMeasuredSpace = false
    /// 已消费的连接尝试（避免同一尝试重复展开）
    private var consumedAttempts: Set<UUID> = []
    /// 尝试 ID → 运行时会话 ID（连接结束清理）
    private var attemptRuntime: [UUID: UUID] = [:]

    init() {
        activePage = RightSidebarPage.loadPersisted()
#if DEBUG
        // 调试：TERMFLOW_RIGHT_PANEL_FORCE=1 强制展开内容区（截图核对用）
        if ProcessInfo.processInfo.environment["TERMFLOW_RIGHT_PANEL_FORCE"] == "1" {
            userIntent = .expanded(activePage)
        }
#endif
    }

    // MARK: 派生渲染状态

    var renderedPage: RightSidebarPage? {
        if spaceCollapsed { return nil }
        switch userIntent {
        case .collapsed:
            return nil
        case .expanded(let page):
            return page
        case .none:
            return autoMonitorExpanded
        }
    }

    var contentVisible: Bool { renderedPage != nil }

    // MARK: 用户操作（最高优先级）

    func userShow(_ page: RightSidebarPage) {
        // 硬下限：中央 <360 时不允许手动展开，避免重叠/裁切。
        // 同时广播一次原因，由界面给出提示——否则用户只会看到「点了没反应」。
        if hasMeasuredSpace, availableCenterWithContent < 360 {
            NotificationCenter.default.post(
                name: .termFlowRightSidebarBlocked,
                object: nil,
                userInfo: ["available": availableCenterWithContent]
            )
            return
        }
        userIntent = .expanded(page)
        activePage = page
        page.persist()
        autoMonitorExpanded = nil
        autoExpandedAttemptID = nil
        spaceCollapsed = false
    }

    func userCollapse() {
        userIntent = .collapsed
        autoMonitorExpanded = nil
        autoExpandedAttemptID = nil
        spaceCollapsed = false
    }

    func toggleContent() {
        if contentVisible {
            userCollapse()
        } else {
            userShow(activePage)
        }
    }

    // MARK: 监控自动展开（连接事件）

    /// 连接尝试 ID 存在时才可能展开；每个尝试只消费一次。
    func monitorConnected(attemptID: UUID?, runtimeSessionID: UUID) {
        guard let attemptID else { return }
        guard !consumedAttempts.contains(attemptID) else { return }
        consumedAttempts.insert(attemptID)
        attemptRuntime[attemptID] = runtimeSessionID
#if DEBUG
        NSLog("SIDEBAR_AUTO connected attempt=%@ intent=%@ available=%.1f spaceCollapsed=%@",
              attemptID.uuidString, debugIntent, availableCenterWithContent,
              spaceCollapsed ? "yes" : "no")
#endif

        // 用户已收起 / 正在看 AI / 空间不足 → 消费但不展开
        guard userIntent == .none else { return }
        guard !spaceCollapsed else { return }
        guard !hasMeasuredSpace || availableCenterWithContent >= 520 else { return }

        autoMonitorExpanded = .monitor
        autoExpandedAttemptID = attemptID
    }

    /// 连接生命周期结束：清理尝试记录，避免无界增长
    func connectionEnded(runtimeSessionID: UUID) {
        let ended = attemptRuntime.filter { $0.value == runtimeSessionID }.map(\.key)
        for attemptID in ended {
            attemptRuntime.removeValue(forKey: attemptID)
            consumedAttempts.remove(attemptID)
        }
    }

    // MARK: 空间保护（只影响渲染）

#if DEBUG
    var debugAvailableCenter: CGFloat { availableCenterWithContent }
    var debugSpaceCollapsed: Bool { spaceCollapsed }
    var debugIntent: String {
        switch userIntent {
        case .none: return "none"
        case .collapsed: return "collapsed"
        case .expanded(let page): return "expanded(\(page.rawValue))"
        }
    }
#endif

    /// - Parameters:
    ///   - available: 当前布局下内容区展开时中央可用宽度
    ///   - maximum: 当前布局下左面板收起时可达到的最大中央宽度（决定动态恢复阈值）
    func updateAvailableCenter(_ available: CGFloat, maximum: CGFloat? = nil) {
#if DEBUG
        // 调试：截图时禁用空间保护，便于在受限屏幕上核对展开态
        if ProcessInfo.processInfo.environment["TERMFLOW_DISABLE_SPACE_PROTECTION"] == "1" {
            hasMeasuredSpace = true
            return
        }
#endif
        availableCenterWithContent = available
        hasMeasuredSpace = true
        if contentVisible, available < 520 {
            spaceCollapsed = true
        } else if spaceCollapsed {
            // 动态恢复阈值：正常情况下 560（保留 40pt 迟滞）；
            // 若当前布局的最大可达宽度不足 560（如 900pt 窗口 + 300 内容区 ≈ 496），
            // 以最大可达宽度为阈值，避免合法布局下永远无法恢复。
            let ceiling = maximum ?? available
            let restoreThreshold = max(520, min(560, ceiling))
            if available >= restoreThreshold {
                spaceCollapsed = false
            }
        }
    }
}
