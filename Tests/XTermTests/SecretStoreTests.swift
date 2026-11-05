import Testing
import Foundation
import Security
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
    let file = FileManager.default.temporaryDirectory
        .appendingPathComponent("master-\(UUID().uuidString).key", isDirectory: false)
    if let authenticator {
        return SecretVault(defaults: defaults, keychainService: service,
                           masterKeyFileURL: file, authenticator: authenticator)
    }
    return SecretVault(defaults: defaults, keychainService: service, masterKeyFileURL: file)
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
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("master-\(UUID().uuidString).key", isDirectory: false)
        let v = SecretVault(defaults: defaults,
                            keychainService: "com.xterm.mac.tests.\(UUID().uuidString)",
                            masterKeyFileURL: file)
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

    /// v0.19.1：拒绝即终局——置标记避免"每次连接重弹 Touch ID + 系统授权框"的连环弹；
    /// 旧条目原样保留（绝不删），用户需要时对该服务器重录一次
    @Test func migrationDeniedSetsFlagAndNeverRetries() async throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        vault.defaults.set(true, forKey: SecretStore.touchIDDefaultsKey)
        let id = UUID()
        vault.overrideAuthenticatorForTesting { .denied }

        let reads = Locked(0)
        await vault.migrateIfNeeded(sessionIDs: [id]) { _, _ in
            reads.withLock { $0 += 1 }
            return "should-not-be-read"
        }
        #expect(vault.isMigrated, "被拒应置标记（终局），不再每次连接重弹")
        #expect(reads.withLock { $0 } == 0, "验证被拒时不应触碰旧钥匙串")

        // 之后即使能通过验证也不再重试（标记已置）
        vault.overrideAuthenticatorForTesting { .bypassed }
        await vault.migrateIfNeeded(sessionIDs: [id]) { _, _ in
            reads.withLock { $0 += 1 }
            return "should-not-be-read"
        }
        #expect(reads.withLock { $0 } == 0)
        #expect(!vault.has(account: SecretStore.sessionAccount(id)))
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

    // MARK: - 主密钥条目升级（v1 默认 ACL → v2 宽松授权，根治换版本授权弹窗）

    /// 在隔离钥匙串 service 下手工放置一条 v1 旧主密钥条目（普通 ACL）
    private func plantLegacyMasterItem(vault: SecretVault, data: Data) -> OSStatus {
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: vault.keychainServiceForTesting,
            kSecAttrAccount as String: SecretVault.legacyMasterAccount,
            kSecValueData as String: data,
        ]
        return SecItemAdd(add as CFDictionary, nil)
    }

    @Test func adoptsLegacyMasterKeyAndKeepsVaultReadable() throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let account = "session:\(UUID().uuidString)"

        // 旧版本状态：vault 数据 + v1 主密钥条目（无 v2）
        try vault.save("legacy-era", account: account)
        guard let keyData = vault.masterKeyRawForTesting() else {
            Issue.record("应能取出主密钥字节")
            return
        }
        vault.deleteMasterKeyForTesting()   // 删除 v2 条目与缓存，保留 vault 数据
        #expect(plantLegacyMasterItem(vault: vault, data: keyData) == errSecSuccess)

        // 新实例（模拟重启）：应从 v1 条目迁移到密钥文件 → 旧密码无需重录
        let second = SecretVault(defaults: vault.defaultsForTesting,
                                 keychainService: vault.keychainServiceForTesting,
                                 masterKeyFileURL: vault.masterKeyFileURL)
        #expect(second.read(account: account) == "legacy-era")

        // 密钥文件应已存在：删掉 v1 后（不再依赖钥匙串条目）第三个实例仍可解
        #expect(FileManager.default.fileExists(atPath: vault.masterKeyFileURL.path))
        vault.deleteMasterItemForTesting(account: SecretVault.legacyMasterAccount)
        let third = SecretVault(defaults: vault.defaultsForTesting,
                                keychainService: vault.keychainServiceForTesting,
                                masterKeyFileURL: vault.masterKeyFileURL)
        #expect(third.read(account: account) == "legacy-era")
    }

    @Test func unusableLegacyMasterFallsBackToFreshKey() throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let account = "session:\(UUID().uuidString)"

        // 旧 v1 条目损坏（非 32 字节）→ 应换新密钥而非死循环
        #expect(plantLegacyMasterItem(vault: vault, data: Data([0x01, 0x02])) == errSecSuccess)
        let second = SecretVault(defaults: vault.defaultsForTesting,
                                 keychainService: vault.keychainServiceForTesting,
                                 masterKeyFileURL: vault.masterKeyFileURL)
        // 新密钥与旧库不匹配 → 空库（用户重录一次）
        #expect(second.read(account: account) == nil)
        try second.save("re-entered", account: account)
        #expect(second.read(account: account) == "re-entered")
        // 新实例验证：重录后持久稳定（密钥文件生效）
        let third = SecretVault(defaults: vault.defaultsForTesting,
                                keychainService: vault.keychainServiceForTesting,
                                masterKeyFileURL: vault.masterKeyFileURL)
        #expect(third.read(account: account) == "re-entered")
    }

    // MARK: - 主密钥文件（v0.20.0）

    @Test func masterKeyFilePersistsWithRestrictivePermissions() throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let account = "session:\(UUID().uuidString)"
        try vault.save("persist-me", account: account)

        // 密钥文件存在且权限 0600
        #expect(FileManager.default.fileExists(atPath: vault.masterKeyFileURL.path),
                "主密钥应写入文件")
        let attrs = try FileManager.default.attributesOfItem(atPath: vault.masterKeyFileURL.path)
        let mode = (attrs[.posixPermissions] as? NSNumber)?.uint16Value ?? 0
        #expect(mode == 0o600, "主密钥文件权限应为 0600，实际 0\(String(mode, radix: 8))")

        // 新实例（模拟重启）从同一文件恢复 → 旧密码无缝；文件字节与缓存密钥一致
        let second = SecretVault(defaults: vault.defaultsForTesting,
                                 keychainService: vault.keychainServiceForTesting,
                                 masterKeyFileURL: vault.masterKeyFileURL)
        #expect(second.read(account: account) == "persist-me")
        let fileData = try Data(contentsOf: vault.masterKeyFileURL)
        #expect(fileData.count == 32)
        #expect(fileData == vault.masterKeyRawForTesting())
    }

    @Test func corruptMasterKeyFileRebuildsFreshKey() throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let account = "session:\(UUID().uuidString)"
        try vault.save("old", account: account)

        // 模拟密钥文件损坏（非 32 字节）→ 删除重建，旧库按空库自愈
        try Data([0x01, 0x02]).write(to: vault.masterKeyFileURL)
        let second = SecretVault(defaults: vault.defaultsForTesting,
                                 keychainService: vault.keychainServiceForTesting,
                                 masterKeyFileURL: vault.masterKeyFileURL)
        #expect(second.read(account: account) == nil, "损坏密钥解不开旧库（如实空库）")
        try second.save("new", account: account)
        #expect(second.read(account: account) == "new")
        // 损坏文件应已被重建为 32 字节
        let rebuilt = try Data(contentsOf: vault.masterKeyFileURL)
        #expect(rebuilt.count == 32)
    }
}
