import AppKit
import SwiftUI

// MARK: - 应用级可录制快捷键（v0.28.66 / v0.37.0 全局统一整改）
//
// 作用域：仅应用级动作（快捷命令面板 / 完整命令面板 / 打开设置 / 隐藏 / 退出）。
// 面板内部 ↑↓/⏎/Esc/Tab 由 PanelNavigationShortcut 统一定义；终端输入层快捷键由
// ShortcutRegistry.reservedTerminalCombos 审计对照，二者均不在此处注册。
// 生效方式：
//  1. AppDelegate 安装 NSEvent 本地监听，按下组合键立即执行并吞掉事件；
//  2. SwiftUI `.commands` 同步读取组合键，菜单栏显示的快捷键随录制结果更新。
// 终端复制/粘贴、⌘W、⌘M 属于系统标准行为，不在此处录制（设置页标注为默认）。

enum ShortcutAction: String, CaseIterable, Identifiable {
    /// v0.37.0：⌘K 全局唯一语义 = 快捷命令面板（所有工作区一致）
    case quickCommandPanel
    /// v0.37.0：原完整命令面板改绑 ⌘⇧P，消除与 ⌘K 的冲突
    case legacyCommandPalette
    case openSettings
    case hideApp
    case hideOthers
    case quit

    var id: String { rawValue }
    var scope: ShortcutScope { .application }

    var title: String {
        switch self {
        case .quickCommandPanel: return "快捷命令面板"
        case .legacyCommandPalette: return "完整命令面板"
        case .openSettings: return "打开设置"
        case .hideApp: return "隐藏 TermFlow"
        case .hideOthers: return "隐藏其他应用"
        case .quit: return "退出 TermFlow"
        }
    }

    var defaultCombo: KeyCombo {
        switch self {
        case .quickCommandPanel: return KeyCombo(key: "k", command: true)
        case .legacyCommandPalette: return KeyCombo(key: "p", command: true, shift: true)
        case .openSettings: return KeyCombo(key: ",", command: true)
        case .hideApp: return KeyCombo(key: "h", command: true)
        case .hideOthers: return KeyCombo(key: "h", command: true, option: true)
        case .quit: return KeyCombo(key: "q", command: true)
        }
    }

    /// 终端/系统标准行为，无法在应用内改写（设置页只做展示）
    static let fixedRows: [(String, String)] = [
        ("关闭窗口", "⌘W"),
        ("最小化", "⌘M"),
        ("复制 / 粘贴 / 全选", "⌘C / ⌘V / ⌘A"),
        // TF-SSH-MULTIVIEW：只在终端工作区内由视图承载（按视图位置聚焦），
        // 不进入应用级注册表，也不跨连接类型生效
        ("聚焦终端第 N 个视图", "⌘1 ～ ⌘9"),
        ("切换补全候选", "↑ ↓"),
        ("填入候选（不执行）", "Return"),
        ("关闭候选弹窗", "Esc"),
    ]
}

// MARK: - 组合键

struct KeyCombo: Hashable, Codable, Sendable {
    var key: String
    var command: Bool = false
    var option: Bool = false
    var shift: Bool = false
    var control: Bool = false

    /// 序列化："cmd+opt+shift+ctrl+key"
    init(key: String, command: Bool = false, option: Bool = false,
         shift: Bool = false, control: Bool = false) {
        self.key = key
        self.command = command
        self.option = option
        self.shift = shift
        self.control = control
    }

    init?(raw: String) {
        let parts = raw.split(separator: "+").map(String.init)
        guard let key = parts.last, !key.isEmpty else { return nil }
        self.key = key
        self.command = parts.contains("cmd")
        self.option = parts.contains("opt")
        self.shift = parts.contains("shift")
        self.control = parts.contains("ctrl")
    }

    var rawValue: String {
        var parts: [String] = []
        if control { parts.append("ctrl") }
        if option { parts.append("opt") }
        if shift { parts.append("shift") }
        if command { parts.append("cmd") }
        parts.append(key)
        return parts.joined(separator: "+")
    }

    /// 展示：⌃⌥⇧⌘K
    var display: String {
        var text = ""
        if control { text += "⌃" }
        if option { text += "⌥" }
        if shift { text += "⇧" }
        if command { text += "⌘" }
        return text + Self.keyDisplay(key)
    }

    var keyEquivalent: KeyEquivalent {
        switch key {
        case "return": return .return
        case "space": return .space
        case "tab": return .tab
        case "escape": return .escape
        case "delete": return .delete
        case "left": return .leftArrow
        case "right": return .rightArrow
        case "up": return .upArrow
        case "down": return .downArrow
        default: return KeyEquivalent(Character(key))
        }
    }

    var eventModifiers: EventModifiers {
        var modifiers: EventModifiers = []
        if command { modifiers.insert(.command) }
        if option { modifiers.insert(.option) }
        if shift { modifiers.insert(.shift) }
        if control { modifiers.insert(.control) }
        return modifiers
    }

    /// 至少一个 ⌘/⌥/⌃，避免与普通输入冲突
    var isUsable: Bool { command || option || control }

    static func keyDisplay(_ key: String) -> String {
        switch key {
        case "return": return "↩"
        case "space": return "Space"
        case "tab": return "⇥"
        case "escape": return "⎋"
        case "delete": return "⌫"
        case "left": return "←"
        case "right": return "→"
        case "up": return "↑"
        case "down": return "↓"
        default: return key.count == 1 ? key.uppercased() : key
        }
    }

    /// KeyStroke → KeyCombo（录制与监听共用）
    static func from(stroke: KeyStroke) -> KeyCombo? {
        guard !stroke.key.isEmpty else { return nil }
        return KeyCombo(
            key: stroke.key,
            command: stroke.command,
            option: stroke.option,
            shift: stroke.shift,
            control: stroke.control
        )
    }

    func matches(_ stroke: KeyStroke) -> Bool {
        guard stroke.command == command,
              stroke.option == option,
              stroke.shift == shift,
              stroke.control == control else { return false }
        return stroke.key == key
    }
}

// MARK: - 键盘事件快照
//
// NSEvent 非 Sendable；跨隔离只传这个纯值快照（本地监听回调 → 主线程处理）。

struct KeyStroke: Sendable {
    let key: String
    let keyCode: UInt16
    let command: Bool
    let option: Bool
    let shift: Bool
    let control: Bool
    let isRepeat: Bool

    init(event: NSEvent) {
        switch event.keyCode {
        case 36: self.key = "return"
        case 48: self.key = "tab"
        case 49: self.key = "space"
        case 51: self.key = "delete"
        case 53: self.key = "escape"
        case 123: self.key = "left"
        case 124: self.key = "right"
        case 125: self.key = "down"
        case 126: self.key = "up"
        default: self.key = (event.charactersIgnoringModifiers ?? "").lowercased()
        }
        self.keyCode = event.keyCode
        let flags = event.modifierFlags
        self.command = flags.contains(.command)
        self.option = flags.contains(.option)
        self.shift = flags.contains(.shift)
        self.control = flags.contains(.control)
        self.isRepeat = event.isARepeat
    }
}

// MARK: - 存储与执行

@MainActor
final class ShortcutStore: ObservableObject {
    static let shared = ShortcutStore()

    private static let storageKey = "app.shortcuts.v1"

    @Published private(set) var combos: [ShortcutAction: KeyCombo] {
        didSet { Self.updateSnapshot(combos) }
    }
    /// 录制期间暂停全局监听（宿主设置页写入；本地监听在主线程读取，用静态标记避免跨隔离）
    static nonisolated(unsafe) var isCapturing = false

    private var monitor: Any?

    /// 本地监听在主线程回调，但闭包为 @Sendable；匹配用加锁快照完成，
    /// 仅把命中的动作（Sendable）投递回主线程执行。
    nonisolated(unsafe) private static var snapshot: [ShortcutAction: KeyCombo] = [:]
    private static let snapshotLock = NSLock()

    private init() {
        let stored = UserDefaults.standard.dictionary(forKey: Self.storageKey) as? [String: String] ?? [:]
        let resolved = Self.migrateAndResolve(stored: stored)
        self.combos = resolved
        Self.updateSnapshot(resolved)
    }

    /// 从持久化字典迁移并消歧出最终组合（纯函数，便于单测）。
    ///
    /// - v0.37.0 迁移：旧 `commandPalette`（⌘K）语义改为 `quickCommandPanel`；
    ///   `legacyCommandPalette` 为新增动作，无历史值则取默认 ⌘⇧P。
    /// - 唯一性兜底：历史脏数据若出现重复组合，按 allCases 顺序保留前者，
    ///   后者依次尝试 默认 → +Shift → +Option → +Control，保证应用级组合永不重复。
    static func migrateAndResolve(stored: [String: String]) -> [ShortcutAction: KeyCombo] {
        var loaded: [ShortcutAction: KeyCombo] = [:]
        for action in ShortcutAction.allCases {
            let storageKey = action == .quickCommandPanel ? "commandPalette" : action.rawValue
            loaded[action] = stored[storageKey].flatMap(KeyCombo.init(raw:)) ?? action.defaultCombo
        }
        var resolved: [ShortcutAction: KeyCombo] = [:]
        for action in ShortcutAction.allCases {
            let preferred = loaded[action] ?? action.defaultCombo
            if resolved.values.contains(preferred) {
                resolved[action] = Self.freeCombo(for: action, in: resolved) ?? preferred
            } else {
                resolved[action] = preferred
            }
        }
        return resolved
    }

    private static func freeCombo(for action: ShortcutAction, in taken: [ShortcutAction: KeyCombo]) -> KeyCombo? {
        let base = action.defaultCombo
        let candidates = [
            base,
            KeyCombo(key: base.key, command: base.command, option: base.option,
                     shift: true, control: base.control),
            KeyCombo(key: base.key, command: base.command, option: true,
                     shift: base.shift, control: base.control),
            KeyCombo(key: base.key, command: base.command, option: base.option,
                     shift: base.shift, control: true),
        ]
        return candidates.first { combo in !taken.values.contains(combo) }
    }

    private static func updateSnapshot(_ combos: [ShortcutAction: KeyCombo]) {
        snapshotLock.lock()
        snapshot = combos
        snapshotLock.unlock()
    }

    private static func matchAction(for stroke: KeyStroke) -> ShortcutAction? {
        guard !isCapturing, !stroke.isRepeat else { return nil }
        snapshotLock.lock()
        let copy = snapshot
        snapshotLock.unlock()
        return ShortcutAction.allCases.first { copy[$0]?.matches(stroke) == true }
    }

    func combo(for action: ShortcutAction) -> KeyCombo {
        combos[action] ?? action.defaultCombo
    }

    func isDefault(_ action: ShortcutAction) -> Bool {
        combo(for: action) == action.defaultCombo
    }

    func set(_ combo: KeyCombo, for action: ShortcutAction) {
        // 统一入口唯一性校验：任何录制/程序化修改都不得产生重复组合
        guard ShortcutRegistry.conflict(for: combo, excluding: action) == nil else { return }
        combos[action] = combo
        persist()
    }

    func reset(_ action: ShortcutAction) {
        let fallback = Self.freeCombo(for: action, in: combos.filter { $0.key != action }) ?? action.defaultCombo
        combos[action] = fallback
        persist()
    }

    func resetAll() {
        var resolved: [ShortcutAction: KeyCombo] = [:]
        for action in ShortcutAction.allCases {
            resolved[action] = resolved.values.contains(action.defaultCombo)
                ? (Self.freeCombo(for: action, in: resolved) ?? action.defaultCombo)
                : action.defaultCombo
        }
        combos = resolved
        persist()
    }

    private func persist() {
        let encoded = combos.mapValues(\.rawValue)
        UserDefaults.standard.set(encoded, forKey: Self.storageKey)
        // 菜单栏随 SwiftUI commands 重建，清掉 Settings 场景注入的英文重复项
        Task { @MainActor in TermFlowAppDelegate.removeLegacySettingsMenuItem() }
    }

    // MARK: 事件监听

    func installEventMonitor() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let stroke = KeyStroke(event: event)
            guard let action = Self.matchAction(for: stroke) else { return event }
            Task { @MainActor in ShortcutStore.shared.perform(action) }
            return nil
        }
    }

    func removeEventMonitor() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    func perform(_ action: ShortcutAction) {
        switch action {
        case .quickCommandPanel:
            NotificationCenter.default.post(name: .termFlowToggleQuickCommandPanel, object: nil)
        case .legacyCommandPalette:
            NotificationCenter.default.post(name: .termFlowToggleLegacyCommandPalette, object: nil)
        case .openSettings:
            openSettingsWindow()
        case .hideApp:
            NSApp.hide(nil)
        case .hideOthers:
            NSApp.hideOtherApplications(nil)
        case .quit:
            NSApp.terminate(nil)
        }
    }

    private func openSettingsWindow() {
        // macOS 26 起 SwiftUI 不再注册 showSettingsWindow:/showPreferencesWindow:（sendAction 恒失败），
        // 唯一可靠入口是 SwiftUI 的 openSettings 环境动作；由主工作台代收执行。
        NotificationCenter.default.post(name: .termFlowOpenSettings, object: nil)
    }
}

extension Notification.Name {
    /// ⌘K 全局唯一语义：快捷命令面板（所有工作区一致，无工作区判断）
    static let termFlowToggleQuickCommandPanel = Notification.Name("termFlowToggleQuickCommandPanel")
    /// ⌘⇧P：原完整命令面板（与 ⌘K 彻底分离）
    static let termFlowToggleLegacyCommandPalette = Notification.Name("termFlowToggleLegacyCommandPalette")
    /// 打开设置窗口（菜单 ⌘, / 可录制快捷键的统一分发通道）
    static let termFlowOpenSettings = Notification.Name("termFlowOpenSettings")
    /// 打开命令管理（现统一为：打开设置并定位到命令分区；object = SettingsSection.key）
    static let termFlowOpenCommandManager = Notification.Name("termFlowOpenCommandManager")
    /// 导航到设置的指定分区（object = SettingsSection.key；设置窗已开时直接切页）
    static let termFlowNavigateSettings = Notification.Name("termFlowNavigateSettings")
    /// 右侧面板因窗口过窄无法展开（由 MainWorkspaceView 弹出提示，不再静默失败）
    static let termFlowRightSidebarBlocked = Notification.Name("termFlowRightSidebarBlocked")
}
