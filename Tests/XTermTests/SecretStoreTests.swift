import Testing
import Foundation
import LocalAuthentication
@testable import XTerm
@testable import SwiftTerm

/// 测试模块共用的隔离凭据库工厂：独立 UserDefaults suite + 独立钥匙串 service，
/// 不污染真实加密库与用户钥匙串。
@MainActor
func makeIsolatedSecretVault(
    authenticator: SecretVault.Authenticator? = nil
) -> SecretVault {
    let suite = "termflow.tests.vault.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let service = "com.xterm.mac.tests.\(UUID().uuidString)"
    if let authenticator {
        return SecretVault(defaults: defaults, keychainService: service, authenticator: authenticator)
    }
    return SecretVault(defaults: defaults, keychainService: service)
}

/// 自管加密凭据库（SecretVault / SecretStore）：
/// 加解密往返、账号名单、开关语义、Touch ID 门控、迁移与单飞
@MainActor
struct SecretStoreTests {

    private func cleanup(_ vault: SecretVault, suite: String) {
        vault.deleteMasterKeyForTesting()
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func vaultWithSuite() -> (vault: SecretVault, suite: String) {
        let suite = "termflow.tests.vault.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let v = SecretVault(defaults: defaults,
                            keychainService: "com.xterm.mac.tests.\(UUID().uuidString)")
        return (v, suite)
    }

    // MARK: - 基本往返

    @Test func saveReadDeleteRoundtrip() throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let account = "session:\(UUID().uuidString)"

        #expect(!vault.has(account: account))
        #expect(vault.read(account: account) == nil)

        try vault.save("p@ss-测试", account: account)
        #expect(vault.has(account: account))
        #expect(vault.read(account: account) == "p@ss-测试")
        #expect(vault.allAccounts == [account])

        // 多条共存
        let account2 = "session:\(UUID().uuidString)"
        try vault.save("another", account: account2)
        #expect(vault.allAccounts == [account, account2].sorted())
        #expect(vault.read(account: account) == "p@ss-测试")
        #expect(vault.read(account: account2) == "another")

        // 覆盖保存
        try vault.save("updated", account: account)
        #expect(vault.read(account: account) == "updated")

        // 删除
        vault.delete(account: account)
        #expect(!vault.has(account: account))
        #expect(vault.read(account: account) == nil)
        #expect(vault.read(account: account2) == "another")

        // 删空后库清零
        vault.delete(account: account2)
        #expect(vault.allAccounts.isEmpty)
    }

    @Test func readAsyncWithoutTouchIDReturnsDirectly() async throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        // 默认开关关闭 → 不触发任何验证
        #expect(!vault.touchIDEnabled)
        let account = "session:\(UUID().uuidString)"
        try await vault.saveAsync("no-touch", account: account)
        let secret = await vault.readSecretAsync(account: account)
        #expect(secret == "no-touch")
    }

    @Test func syncReadUsesOnlyCachedMasterKey() async throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let account = "session:\(UUID().uuidString)"
        try await vault.saveAsync("cached-key-可见", account: account)

        // 保存后主密钥已在内存缓存 → 同步快速路径可读（resolveCredentialsSync 语义）
        #expect(vault.read(account: account, allowKeychainLoad: false) == "cached-key-可见")
    }

    // MARK: - Touch ID 门控（注入式验证器，不碰真实硬件）

    @Test func touchIDGateDeniedBlocksRead() async throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        vault.defaults.set(true, forKey: SecretStore.touchIDDefaultsKey)
        let account = "session:\(UUID().uuidString)"
        try vault.save("locked", account: account)

        // 验证被拒 → 读取返回 nil（上层应转手动输入）
        let denied: SecretVault.Authenticator = { .denied }
        vault.overrideAuthenticatorForTesting(denied)
        #expect(await vault.readSecretAsync(account: account) == nil)

        // 验证通过 → 读取成功，且 5 分钟窗口内不再调用验证器
        let calls = Locked(0)
        let granted: SecretVault.Authenticator = {
            calls.withLock { $0 += 1 }
            return .authenticated(LAContext())
        }
        vault.overrideAuthenticatorForTesting(granted)
        #expect(await vault.readSecretAsync(account: account) == "locked")
        #expect(await vault.readSecretAsync(account: account) == "locked")
        #expect(calls.withLock { $0 } == 1)
    }

    @Test func touchIDGateBypassedWithoutHardware() async throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        vault.defaults.set(true, forKey: SecretStore.touchIDDefaultsKey)
        let account = "session:\(UUID().uuidString)"
        try vault.save("bypass", account: account)

        // 无生物识别硬件 → 放行（与旧版行为一致）
        vault.overrideAuthenticatorForTesting { .bypassed }
        #expect(await vault.readSecretAsync(account: account) == "bypass")
    }

    // MARK: - 迁移

    @Test func migrationMovesLegacySecretsOnce() async throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let id = UUID()
        let account = SecretStore.sessionAccount(id)

        // 旧钥匙串读源（注入）：第一次返回密码，之后不该再被调用
        let reads = Locked(0)
        let legacy: @Sendable (String, LAContext?) -> String? = { account, _ in
            reads.withLock { $0 += 1 }
            return account == SecretStore.sessionAccount(id) ? "legacy-pw" : nil
        }

        await vault.migrateIfNeeded(sessionIDs: [id], legacyReader: legacy)
        #expect(reads.withLock { $0 } == 1)
        #expect(vault.read(account: account) == "legacy-pw")
        #expect(vault.isMigrated)

        // 幂等：第二次不再触碰旧读源
        await vault.migrateIfNeeded(sessionIDs: [id], legacyReader: legacy)
        #expect(reads.withLock { $0 } == 1)
    }

    @Test func migrationDeniedLeavesFlagUnsetAndRetries() async throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        vault.defaults.set(true, forKey: SecretStore.touchIDDefaultsKey)
        vault.overrideAuthenticatorForTesting { .denied }

        await vault.migrateIfNeeded(sessionIDs: [UUID()]) { _, _ in
            Issue.record("验证被拒时不应触碰旧钥匙串")
            return nil
        }
        #expect(!vault.isMigrated)

        // 下次验证通过 → 正常迁移
        vault.overrideAuthenticatorForTesting { .bypassed }
        let id = UUID()
        await vault.migrateIfNeeded(sessionIDs: [id]) { account, _ in
            account == SecretStore.sessionAccount(id) ? "after-retry" : nil
        }
        #expect(vault.read(account: SecretStore.sessionAccount(id)) == "after-retry")
        #expect(vault.isMigrated)
    }

    @Test func ensureMigratedSingleFlight() async throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let id = UUID()

        // 并发 5 个 ensureMigrated：旧读源只应被调用一次（单飞迁移）
        let reads = Locked(0)
        let legacy: @Sendable (String, LAContext?) -> String? = { account, _ in
            reads.withLock { $0 += 1 }
            return account == SecretStore.sessionAccount(id) ? "single" : nil
        }
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<5 {
                group.addTask {
                    await vault.ensureMigrated(sessionIDs: [id], legacyReader: legacy)
                }
            }
        }
        #expect(reads.withLock { $0 } == 1)
        #expect(vault.read(account: SecretStore.sessionAccount(id)) == "single")
        #expect(vault.isMigrated)
    }

    // MARK: - 解密失败自愈（主密钥更换场景）

    @Test func corruptVaultResetsOnSave() throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let account = "session:\(UUID().uuidString)"
        try vault.save("old", account: account)

        // 模拟主密钥更换（外部篡改密文或换密钥）
        vault.corruptSealedDataForTesting()
        #expect(vault.read(account: account) == nil)

        // 重新保存后自愈为新库
        try vault.save("new", account: account)
        #expect(vault.read(account: account) == "new")
    }
}
