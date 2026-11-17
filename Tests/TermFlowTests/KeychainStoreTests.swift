import Testing
import Foundation
@testable import TermFlow

/// ⚠️ .serialized：钥匙串/UserDefaults 是进程级全局状态，套件内并行会互踩
@Suite(.serialized)
struct KeychainStoreTests {

    private var account: String { "test-\(UUID().uuidString)" }

    @Test func 保存读取覆盖删除全流程() throws {
        let acc = account
        defer { KeychainStore.delete(account: acc) }

        try KeychainStore.save("第一个密码", account: acc)
        #expect(KeychainStore.read(account: acc) == "第一个密码")

        // 覆盖保存（v0.6.1 起为"先删后建"，ACL 条目不可 SecItemUpdate）
        try KeychainStore.save("第二个密码", account: acc)
        #expect(KeychainStore.read(account: acc) == "第二个密码")

        // 删除（legacy + DP 两套存储都清）
        KeychainStore.delete(account: acc)
        #expect(KeychainStore.read(account: acc) == nil)

        // 重复删除不崩
        KeychainStore.delete(account: acc)
    }

    @Test func 读取不存在的账号返回nil且状态为NotFound() throws {
        let result = KeychainStore.readDetailed(account: account)
        #expect(result.secret == nil)
        #expect(result.status == errSecItemNotFound)  // 真实状态可见，不吞错误
    }

    @Test func 会话密码快捷方法() throws {
        let id = UUID()
        defer { KeychainStore.deleteSessionPassword(sessionID: id) }

        #expect(KeychainStore.sessionPassword(sessionID: id) == nil)
        #expect(KeychainStore.hasSessionCredential(sessionID: id) == false)
        try KeychainStore.saveSessionPassword("p@ss", sessionID: id)
        #expect(KeychainStore.sessionPassword(sessionID: id) == "p@ss")
        #expect(KeychainStore.hasSessionCredential(sessionID: id) == true)
    }

    // v0.21.0：Touch ID 开关与 TerminalSettings 绑定已随验证体系整体退役，
    // 对应用例（touchID设置写入共享键并可回读）一并移除
}

struct TerminalThemeTests {

    @Test func 内置主题齐全() {
        #expect(TerminalTheme.builtins.count >= 5)
        #expect(TerminalTheme.builtin(id: "不存在") == TerminalTheme.builtin(id: TerminalTheme.defaultDark.id))
    }

    @Test func 主题ID唯一且每套16色() {
        let ids = TerminalTheme.builtins.map(\.id)
        #expect(Set(ids).count == ids.count)
        for theme in TerminalTheme.builtins {
            #expect(theme.ansi.count == 16, "主题 \(theme.name) ANSI 色数不为 16")
        }
    }

    @Test @MainActor func 默认主题ID有效() {
        let settings = TerminalSettings.shared
        #expect(TerminalTheme.builtins.contains { $0.id == settings.themeID })
    }
}
