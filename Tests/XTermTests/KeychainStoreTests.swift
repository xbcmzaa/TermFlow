import Testing
import Foundation
@testable import XTerm

/// ⚠️ .serialized：钥匙串/UserDefaults 是进程级全局状态，套件内并行会互踩
@Suite(.serialized)
struct KeychainStoreTests {

    private var account: String { "test-\(UUID().uuidString)" }

    /// 测试期间强制走 legacy 路径（关闭 Touch ID 路由），结束后还原
    /// （避免开发者机器上真实开启的 Touch ID 设置影响测试行为）
    private func withTouchIDOff<T>(_ body: () throws -> T) rethrows -> T {
        let original = KeychainStore.touchIDEnabled
        KeychainStore.touchIDEnabled = false
        defer { KeychainStore.touchIDEnabled = original }
        return try body()
    }

    private func withTouchIDOffAsync<T>(_ body: () async throws -> T) async rethrows -> T {
        let original = KeychainStore.touchIDEnabled
        KeychainStore.touchIDEnabled = false
        defer { KeychainStore.touchIDEnabled = original }
        return try await body()
    }

    @Test func 保存读取覆盖删除全流程() throws {
        try withTouchIDOff {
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
    }

    @Test func 读取不存在的账号返回nil且状态为NotFound() throws {
        try withTouchIDOff {
            let result = KeychainStore.readDetailed(account: account)
            #expect(result.secret == nil)
            #expect(result.status == errSecItemNotFound)  // 真实状态可见，不吞错误
        }
    }

    @Test func 会话密码快捷方法() throws {
        try withTouchIDOff {
            let id = UUID()
            defer { KeychainStore.deleteSessionPassword(sessionID: id) }

            #expect(KeychainStore.sessionPassword(sessionID: id) == nil)
            #expect(KeychainStore.hasSessionCredential(sessionID: id) == false)
            try KeychainStore.saveSessionPassword("p@ss", sessionID: id)
            #expect(KeychainStore.sessionPassword(sessionID: id) == "p@ss")
            #expect(KeychainStore.hasSessionCredential(sessionID: id) == true)
        }
    }

    @Test func 异步读取在TouchID关闭时走legacy路径() async throws {
        try await withTouchIDOffAsync {
            let id = UUID()
            defer { KeychainStore.deleteSessionPassword(sessionID: id) }
            try KeychainStore.saveSessionPassword("async-pw", sessionID: id)
            let secret = await KeychainStore.readSessionSecret(sessionID: id)
            #expect(secret == "async-pw")
        }
    }

    // 注：touchID 开关的 UserDefaults 落盘由 TerminalSettingsTests 用独立 suite 验证
    // （键常量 KeychainStore.touchIDDefaultsKey 为双方编译期共享，不存在字符串漂移；
    //  此处不再断言 .standard——多套件并行时共享键的读写有竞态，断言 inherently 不稳定）
}

/// TerminalSettings 的 Touch ID 绑定（与 KeychainStore 共用同一 UserDefaults 键，避免两处漂移）
struct TerminalSettingsTests {

    @Test @MainActor func touchID设置写入共享键并可回读() throws {
        let suiteName = "xt-settings-test-\(UUID().uuidString)"
        let suite = try #require(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }

        let settings = TerminalSettings(defaults: suite)
        #expect(settings.useTouchID == false)

        settings.useTouchID = true
        #expect(suite.bool(forKey: KeychainStore.touchIDDefaultsKey) == true)

        // 同一 suite 重建 → 读回持久化值
        let reloaded = TerminalSettings(defaults: suite)
        #expect(reloaded.useTouchID == true)
    }
}

struct TerminalThemeTests {

    @Test func 内置主题齐全() {
        #expect(TerminalTheme.builtins.count >= 5)
        #expect(TerminalTheme.builtin(id: "不存在") == TerminalTheme.builtin(id: TerminalTheme.xtermDark.id))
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
