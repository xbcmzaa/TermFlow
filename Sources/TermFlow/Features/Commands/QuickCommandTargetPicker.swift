import Foundation

// MARK: - 快捷命令填入目标选择（v0.37.0 验收修复）
//
// 目标会话必须与中央区**实际渲染**的会话一致。
//
// 背景：一级标签的单击（onSelect）只更新 `context.activeServerID`，
// 不更新 `appState.activeTabID`；两者是「显示态」与「激活态」两条独立链。
// v0.37.0 之前快捷命令面板挂载在 SSH 工作区内部，直接读工作区状态，没有偏差；
// 面板上移到主工作台后改用 `appState.activeTab`，于是多会话场景下
// 命令会被填进**未显示的另一个会话**——这是必须消除的回归。
//
// 本文件只做纯选择：不持有会话对象、不做 IO、不认识 SwiftUI，便于单测覆盖。
// 会话对象与 pane 的解析留在视图侧，职责单一。

/// 选中的填入目标
struct QuickCommandTargetSelection: Equatable, Sendable {
    /// 目标会话 ID（SSH 会话本身，或 Telnet / 串口会话）
    let sessionID: UUID
    /// 是否为 SSH（SSH 有分屏 pane，Telnet / 串口没有）
    let isSSH: Bool
}

/// 填入目标选择器
enum QuickCommandTargetPicker {
    /// 会话类型（决定该会话是否具备终端填入能力）
    enum SessionKind: String, Sendable {
        /// SSH：具备分屏 pane
        case ssh
        /// Telnet / 串口：单一输入区
        case raw
        /// 文件 / RDP / VNC / 其它：不具备终端填入能力
        case other
    }

    /// 选择填入目标会话。
    ///
    /// 规则（优先级从高到低）：
    /// 1. 工作区**当前显示**的会话（displayed）：显示的是 SSH / Telnet / 串口且已连接 → 选中；
    /// 2. 工作区显示的是文件 / RDP / VNC / 其它，或显示的终端已断开 → **无目标**（不回落，
    ///    避免把命令填进未显示的会话）；
    /// 3. 工作区尚未选中任何会话（displayedSessionID == nil）→ 回落到 App 激活标签，
    ///    用于「连接完成后自动聚焦」的瞬时窗口。
    ///
    /// - Parameters:
    ///   - displayedSessionID: 工作区当前显示的会话 ID（`context.activeServerID`）
    ///   - displayedKind: 该会话的类型；查不到会话时传 nil
    ///   - displayedConnected: 该会话此刻是否已连接
    ///   - fallbackSessionID: App 激活标签对应的会话 ID（`appState.activeTab`）
    ///   - fallbackKind: 激活标签的类型
    ///   - fallbackConnected: 激活标签对应会话是否已连接
    /// - Returns: 目标会话；无终端目标时返回 nil
    static func select(displayedSessionID: UUID?,
                       displayedKind: SessionKind?,
                       displayedConnected: Bool,
                       fallbackSessionID: UUID?,
                       fallbackKind: SessionKind?,
                       fallbackConnected: Bool) -> QuickCommandTargetSelection? {
        // ① 工作区当前显示的会话优先（与中央区渲染同一口径）
        if let displayedSessionID {
            guard let displayedKind else { return nil }
            switch displayedKind {
            case .ssh:
                return displayedConnected
                    ? QuickCommandTargetSelection(sessionID: displayedSessionID, isSSH: true)
                    : nil
            case .raw:
                return displayedConnected
                    ? QuickCommandTargetSelection(sessionID: displayedSessionID, isSSH: false)
                    : nil
            case .other:
                // 文件 / RDP / VNC：明确无终端目标，绝不回落
                return nil
            }
        }
        // ② 尚未选中任何会话时才回落到 App 激活标签
        guard let fallbackSessionID, let fallbackKind else { return nil }
        switch fallbackKind {
        case .ssh:
            return fallbackConnected
                ? QuickCommandTargetSelection(sessionID: fallbackSessionID, isSSH: true)
                : nil
        case .raw:
            return fallbackConnected
                ? QuickCommandTargetSelection(sessionID: fallbackSessionID, isSSH: false)
                : nil
        case .other:
            return nil
        }
    }
}
