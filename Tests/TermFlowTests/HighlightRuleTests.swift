import Testing
import Foundation
@testable import TermFlow

@MainActor
struct HighlightRuleTests {

    @Test("推荐规则全部可编译，且优先级唯一")
    func defaultRulesAreValid() {
        let rules = HighlightRuleDefaults.terminalRules()
        #expect(rules.count >= 10)
        for rule in rules {
            #expect(rule.isValid, "规则「\(rule.name)」正则无效：\(rule.pattern)")
            #expect(!rule.name.isEmpty)
        }
        let priorities = rules.map(\.priority)
        #expect(Set(priorities).count == priorities.count, "优先级应唯一，避免匹配顺序不确定")
    }

    @Test("规则增删改与恢复默认会持久化")
    func storeMutatesAndPersists() throws {
        let suiteName = "HighlightRuleTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = HighlightRulesStore(defaults: defaults)
        let originalCount = store.rules.count
        // 极简方案默认关闭，启用数少于总数
        let originalEnabled = store.enabledCount
        #expect(originalEnabled > 0)
        #expect(originalEnabled <= originalCount)

        let rule = HighlightRule(name: "自定义", pattern: #"\bTODO\b"#, priority: 99, color: "#FF0000")
        store.add(rule)
        #expect(store.rules.count == originalCount + 1)

        store.toggle(id: rule.id)
        #expect(store.enabledCount == originalEnabled)

        var edited = store.rules.first { $0.id == rule.id }!
        edited.pattern = #"\bFIXME\b"#
        store.update(edited)
        #expect(store.rules.first { $0.id == rule.id }?.pattern == #"\bFIXME\b"#)

        // 新实例读取同一 domain，规则应已落盘
        let reloaded = HighlightRulesStore(defaults: defaults)
        #expect(reloaded.rules.contains { $0.id == rule.id })

        store.remove(id: rule.id)
        #expect(!store.rules.contains { $0.id == rule.id })

        store.restoreDefaults()
        #expect(store.rules.count == originalCount)
    }

    @Test("预设保存 / 覆盖 / 应用")
    func presetLifecycle() throws {
        let suiteName = "HighlightRuleTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = HighlightRulesStore(defaults: defaults)
        let preset = store.savePreset(named: "运维")
        #expect(store.presets.count == 1)
        #expect(store.activePresetID == preset.id)

        store.restoreDefaults()
        #expect(store.activePresetID == nil)

        store.applyPreset(id: preset.id)
        #expect(store.activePresetID == preset.id)

        store.add(HighlightRule(name: "临时", pattern: #"x"#, priority: 500, color: "ansi:2"))
        store.overwritePreset(id: preset.id)
        #expect(store.presets.first?.rules.contains { $0.name == "临时" } == true)

        store.deletePreset(id: preset.id)
        #expect(store.presets.isEmpty)
        #expect(store.activePresetID == nil)
    }

    @Test("组合键解析、展示与匹配")
    func keyComboParsing() {
        #expect(KeyCombo(raw: "cmd+shift+k")?.display == "⇧⌘K")
        #expect(KeyCombo(raw: "opt+cmd+h")?.display == "⌥⌘H")
        #expect(KeyCombo(raw: "cmd+,")?.display == "⌘,")
        #expect(KeyCombo(raw: "cmd+shift+k")?.rawValue == "shift+cmd+k")

        let combo = KeyCombo(key: "k", command: true, shift: true)
        #expect(combo.isUsable)
        #expect(!KeyCombo(key: "a").isUsable)
    }
}
