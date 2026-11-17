import Testing
import Foundation
import Security
import LocalAuthentication
@testable import TermFlow
@testable import SwiftTerm

/// 测试模块共用的隔离凭据库工厂：独立 UserDefaults suite + 独立钥匙串 service，
/// 不污染真实加密库与用户钥匙串。
@MainActor
func makeIsolatedSecretVault() -> SecretVault {
    let suite = "termflow.tests.vault.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    defaults.removePersistentDomain(forName: suite)
    let service = "com.termflow.mac.tests.\(UUID().uuidString)"
    let file = FileManager.default.temporaryDirectory
        .appendingPathComponent("master-\(UUID().uuidString).key", isDirectory: false)
    return SecretVault(defaults: defaults, keychainService: service, masterKeyFileURL: file)
}

/// 自管加密凭据库（SecretVault / SecretStore）：
/// 加解密往返、账号名单、主密钥文件、迁移与单飞（v0.21.0：Touch ID 门控已退役）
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
                            keychainService: "com.termflow.mac.tests.\(UUID().uuidString)",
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

    @Test func readAsyncReturnsDirectlyWithoutAnyGate() async throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        // v0.21.0：读取直通，零验证零弹窗
        let account = "session:\(UUID().uuidString)"
        try await vault.saveAsync("direct", account: account)
        let secret = await vault.readSecretAsync(account: account)
        #expect(secret == "direct")
    }

    @Test func syncReadUsesOnlyCachedMasterKey() async throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let account = "session:\(UUID().uuidString)"
        try await vault.saveAsync("cached-key-可见", account: account)

        // 保存后主密钥已在内存缓存 → 同步快速路径可读（resolveCredentialsSync 语义）
        #expect(vault.read(account: account, allowKeychainLoad: false) == "cached-key-可见")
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

    @Test func corruptVaultRejectsSaveAndKeepsCiphertext() throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let account = "session:\(UUID().uuidString)"
        try vault.save("old", account: account)

        // 模拟主密钥更换（外部篡改密文或换密钥）
        vault.corruptSealedDataForTesting()
        #expect(vault.read(account: account) == nil)
        #expect(vault.secretStatus(account: account) == .decryptionFailed)

        let before = vault.defaultsForTesting.data(forKey: "termflow.secrets.v2")
        #expect(throws: Error.self) {
            try vault.save("new", account: account)
        }
        let after = vault.defaultsForTesting.data(forKey: "termflow.secrets.v2")
        #expect(before == after, "解密失败时不得覆盖原密文")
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

    @Test func corruptMasterKeyFileRebuildsFreshKeyButKeepsVault() throws {
        let (vault, suite) = vaultWithSuite()
        defer { cleanup(vault, suite: suite) }
        let account = "session:\(UUID().uuidString)"
        try vault.save("old", account: account)

        // 模拟密钥文件损坏（非 32 字节）→ 新实例重建密钥；旧库不可解，但绝不覆盖
        try Data([0x01, 0x02]).write(to: vault.masterKeyFileURL)
        let second = SecretVault(defaults: vault.defaultsForTesting,
                                 keychainService: vault.keychainServiceForTesting,
                                 masterKeyFileURL: vault.masterKeyFileURL)
        #expect(second.read(account: account) == nil, "损坏密钥解不开旧库（如实空库）")
        #expect(throws: Error.self) {
            try second.save("new", account: account)
        }
        // 损坏文件应已被重建为 32 字节
        let rebuilt = try Data(contentsOf: vault.masterKeyFileURL)
        #expect(rebuilt.count == 32)
        #expect(second.read(account: account) == nil, "旧密文仍不可解，未被新数据覆盖")
    }
}
