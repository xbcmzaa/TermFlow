import Testing
import Foundation
@testable import TermFlow

// MARK: - 全局快捷键统一规范测试（v0.37.0）
//
// 覆盖：⌘K 全局唯一语义、⌘⇧P 完整命令面板、组合唯一性、作用域分层、
// 录制冲突拒绝、工作区无关的分发通知。

@MainActor
@Suite("全局快捷键规范 v0.37.0")
struct ShortcutRegistryTests {

    @Test("⌘K 唯一映射到快捷命令面板；⌘⇧P 映射到完整命令面板")
    func defaultMapping() {
        #expect(ShortcutAction.quickCommandPanel.defaultCombo == KeyCombo(key: "k", command: true))
        #expect(ShortcutAction.legacyCommandPalette.defaultCombo ==
                KeyCombo(key: "p", command: true, shift: true))
        #expect(ShortcutRegistry.display(.quickCommandPanel) == "⌘K")
        #expect(ShortcutRegistry.display(.legacyCommandPalette) == "⇧⌘P")
    }

    @Test("应用级默认组合零冲突")
    func noDefaultConflicts() {
        let combos = Dictionary(uniqueKeysWithValues:
            ShortcutAction.allCases.map { ($0, $0.defaultCombo) })
        #expect(ShortcutRegistry.conflicts(in: combos).isEmpty)
    }

    @Test("作用域分层：应用级 / 面板级 / 终端输入级互不重叠")
    func scopeSeparation() {
        #expect(ShortcutAction.allCases.allSatisfy { $0.scope == .application })
        #expect(PanelNavigationShortcut.allCases.allSatisfy { $0.scope == .panel })
        #expect(PanelNavigationShortcut.allCases.count == 5)
        #expect(Set(PanelNavigationShortcut.allCases.map(\.keyEquivalent)).count == 5)
        // 面板导航键无修饰键，不会被 AppKit 本地监听拦截
        #expect(PanelNavigationShortcut.allCases.allSatisfy { $0.modifiers.isEmpty })
        #expect(!ShortcutRegistry.reservedTerminalCombos.isEmpty)
    }

    @Test("两个面板分发通知互相独立")
    func distinctNotifications() {
        #expect(Notification.Name.termFlowToggleQuickCommandPanel !=
                Notification.Name.termFlowToggleLegacyCommandPalette)
        let quick = Notification.Name("termFlowToggleQuickCommandPanel")
        let legacy = Notification.Name("termFlowToggleLegacyCommandPalette")
        #expect(Notification.Name.termFlowToggleQuickCommandPanel == quick)
        #expect(Notification.Name.termFlowToggleLegacyCommandPalette == legacy)
    }

    @Test("录制冲突：重复组合被拒绝，不抢占他人快捷键")
    func recordingConflictRejected() {
        let quick = KeyCombo(key: "k", command: true)
        let taken = [ShortcutAction.quickCommandPanel: quick]
        // 唯一性检查把冲突动作精确识别出来（生产 set(_:for:) 据此拒绝写入）
        #expect(ShortcutRegistry.conflict(for: quick, excluding: .openSettings) == .quickCommandPanel)
        #expect(ShortcutRegistry.conflict(for: quick, excluding: .quickCommandPanel) == nil)
        #expect(ShortcutRegistry.conflicts(in: taken).isEmpty)
        let duplicate = KeyCombo(key: "k", command: true, shift: true)
        var dirty = taken
        dirty[.legacyCommandPalette] = quick
        dirty[.openSettings] = quick
        #expect(ShortcutRegistry.conflicts(in: dirty).count == 2,
                "三动作共用一组合应报告两个重复项")
        // ⌘⇧K 是空闲组合，可安全录制
        #expect(ShortcutRegistry.conflict(for: duplicate, excluding: .openSettings) == nil)
    }

    // MARK: - 旧配置迁移（v0.37.0 验收修复）

    @Test("旧配置迁移：老 commandPalette（⌘K）落到快捷命令面板")
    func legacyStorageKeyMigratesToQuickCommandPanel() {
        let resolved = ShortcutStore.migrateAndResolve(stored: ["commandPalette": "cmd+k"])
        #expect(resolved[.quickCommandPanel] == KeyCombo(key: "k", command: true),
                "旧 commandPalette 的组合必须继承给 quickCommandPanel")
        #expect(resolved[.legacyCommandPalette] == ShortcutAction.legacyCommandPalette.defaultCombo,
                "新增动作无历史值时取默认 ⌘⇧P")
    }

    @Test("旧配置迁移：历史重复组合被消歧，应用级组合永不重复")
    func legacyDuplicateCombosAreDisambiguated() {
        // 脏数据：两个动作共用 ⌘K
        let resolved = ShortcutStore.migrateAndResolve(stored: [
            "commandPalette": "cmd+k",
            "openSettings": "cmd+k",
        ])
        #expect(resolved[.quickCommandPanel] == KeyCombo(key: "k", command: true),
                "先出现者保留原组合")
        #expect(resolved[.openSettings] != resolved[.quickCommandPanel],
                "后者必须被改派到其它组合")
        #expect(ShortcutRegistry.conflicts(in: resolved).isEmpty,
                "迁移后应用级组合必须零重复")
    }

    @Test("旧配置迁移：空存储时全部取默认组合")
    func emptyStorageUsesDefaults() {
        let resolved = ShortcutStore.migrateAndResolve(stored: [:])
        for action in ShortcutAction.allCases {
            #expect(resolved[action] == action.defaultCombo)
        }
        #expect(ShortcutRegistry.conflicts(in: resolved).isEmpty)
    }

    @Test("旧配置迁移：改绑后的组合被正确保留（不被默认值覆盖）")
    func migratedCustomComboPreserved() {
        let custom = KeyCombo(key: "j", command: true, shift: true)
        let resolved = ShortcutStore.migrateAndResolve(stored: [
            "commandPalette": custom.rawValue,
        ])
        #expect(resolved[.quickCommandPanel] == custom,
                "用户改绑过的组合必须在重启后保留")
    }
}
