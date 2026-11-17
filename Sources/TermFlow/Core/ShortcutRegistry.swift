import AppKit
import SwiftUI

// MARK: - 全局快捷键统一规范（v0.37.0）
//
// 三层职责，禁止跨层重复定义同一组合：
//  1. 应用级（application）：ShortcutStore 注册，NSEvent 本地监听统一分发到通知 / NSApp；
//  2. 面板级（panel）：只在面板呈现期间由隐藏按钮承载，不进入应用级注册表；
//  3. 终端输入级（terminalInput）：SwiftTerm / RDP / VNC 的 keyDown 透传或远程转发，
//     应用级注册表不得占用（⌘W / ⌘M / ⌘C / ⌘V / ⌘A / ⌘↩ / ⌃⌘F 等）。
//
// 新功能接入前必须：
//  - 用 ShortcutRegistry.conflict(for:excluding:) 检查应用级组合；
//  - 面板内部导航键统一使用 PanelNavigationShortcut，禁止各视图自定义同名键；
//  - UI 提示统一用 ShortcutRegistry.help(_:) / combo(for:).display，禁止硬编码字面量。

enum ShortcutScope: String, CaseIterable, Sendable {
    case application = "应用级"
    case panel = "面板级"
    case terminalInput = "终端输入级"
}

/// 面板级导航键：仅面板呈现时有效；不进入 ShortcutStore，不与终端输入层争用。
enum PanelNavigationShortcut: String, CaseIterable, Sendable {
    case next
    case previous
    case confirm
    case cancel
    case switchFocus

    var scope: ShortcutScope { .panel }

    var keyEquivalent: KeyEquivalent {
        switch self {
        case .next: return .downArrow
        case .previous: return .upArrow
        case .confirm: return .return
        case .cancel: return .escape
        case .switchFocus: return KeyEquivalent("\t")
        }
    }

    var modifiers: EventModifiers { [] }

    var label: String {
        switch self {
        case .next: return "↓ 下一项"
        case .previous: return "↑ 上一项"
        case .confirm: return "⏎ 确认"
        case .cancel: return "Esc 关闭"
        case .switchFocus: return "Tab 切换焦点"
        }
    }
}

/// 应用级快捷键唯一性校验与统一文案。
enum ShortcutRegistry {
    /// 终端 / 系统层保留组合（仅作审计对照，不由应用分发）
    static let reservedTerminalCombos: [String] = [
        "⌘W", "⌘M", "⌘C / ⌘V / ⌘A", "⌘↩", "⌃⌘F",
        "↑ ↓", "Return", "Esc", "Tab",
    ]

    @MainActor
    static func conflict(for combo: KeyCombo, excluding action: ShortcutAction? = nil) -> ShortcutAction? {
        ShortcutAction.allCases.first {
            $0 != action && ShortcutStore.shared.combo(for: $0) == combo
        }
    }

    @MainActor
    static func conflicts(in combos: [ShortcutAction: KeyCombo]) -> [ShortcutAction] {
        var seen: [KeyCombo: ShortcutAction] = [:]
        var duplicates: [ShortcutAction] = []
        for action in ShortcutAction.allCases {
            let combo = combos[action] ?? action.defaultCombo
            if let owner = seen[combo], owner != action {
                duplicates.append(action)
            } else {
                seen[combo] = action
            }
        }
        return duplicates
    }

    /// UI 提示唯一入口：快捷键改绑后所有提示自动同步
    @MainActor
    static func display(_ action: ShortcutAction) -> String {
        ShortcutStore.shared.combo(for: action).display
    }

    @MainActor
    static func help(_ action: ShortcutAction) -> String {
        "\(action.title)（\(display(action))）"
    }
}
