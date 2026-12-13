import Foundation
import Testing
@testable import TermFlow

// MARK: - Phase 2：钥匙串

@MainActor
struct WorkbenchPhase2Tests {

    private struct Fixture {
        let dir: URL
        let dbPath: String
        let keysDir: URL
        let defaults: UserDefaults
        let defaultsSuite: String
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-keychain-\(UUID().uuidString)", isDirectory: true)
        let keysDir = dir.appendingPathComponent("Keys", isDirectory: true)
        try FileManager.default.createDirectory(at: keysDir, withIntermediateDirectories: true)
        let suite = "xt.keychain.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return Fixture(dir: dir,
                       dbPath: dir.appendingPathComponent("test.sqlite").path,
                       keysDir: keysDir,
                       defaults: defaults,
                       defaultsSuite: suite)
    }

    private func teardown(_ f: Fixture) {
        try? FileManager.default.removeItem(at: f.dir)
        f.defaults.removePersistentDomain(forName: f.defaultsSuite)
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: f.dbPath + suffix)
        }
    }

    private func makeStore(_ f: Fixture) throws -> (WorkbenchKeyStore, WorkbenchRepository, SessionStore) {
        let db = try AppDatabase.openDatabase(at: f.dbPath)
        let repository = WorkbenchRepository(db: db)
        let vault = SecretVault(defaults: f.defaults,
                                keychainService: f.defaultsSuite,
                                masterKeyFileURL: f.dir.appendingPathComponent("master.key"))
        let store = WorkbenchKeyStore(repository: repository, vault: vault, keyDirectory: f.keysDir)
        return (store, repository, SessionStore(database: db))
    }

    @Test func 生成Ed25519密钥并保存口令() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, _, _) = try makeStore(f)

        let key = try store.generateSSHKey(name: "生产密钥", algorithm: .ed25519,
                                           passphrase: "pw-123", comment: "ops")
        #expect(key.publicKey.hasPrefix("ssh-ed25519 "))
        #expect(key.fingerprintSHA256.hasPrefix("SHA256:"))
        #expect(key.algorithm == .ed25519)
        #expect(key.hasPassphrase)
        let path = try #require(key.managedFilePath)
        #expect(FileManager.default.fileExists(atPath: path))
        let attrs = try FileManager.default.attributesOfItem(atPath: path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        #expect(store.keyPassphrase(id: key.id) == "pw-123")
        // 生成的公钥可被解析回一致指纹
        #expect(SSHPublicKeyFormatter.publicKeyBlob(fromOpenSSHText: key.publicKey) != nil)
    }

    @Test func 生成ECDSA与RSA并标记能力边界() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, _, _) = try makeStore(f)

        let ecdsa = try store.generateSSHKey(name: "ECDSA", algorithm: .ecdsaP256, passphrase: nil)
        #expect(ecdsa.algorithm == .ecdsaP256)
        #expect(ecdsa.publicKey.hasPrefix("ecdsa-sha2-nistp256 "))
        #expect(ecdsa.algorithm.isSupportedBySSHEngine)

        let rsa = try store.generateSSHKey(name: "RSA", algorithm: .rsa2048, passphrase: nil)
        #expect(rsa.algorithm == .rsa2048)
        #expect(rsa.publicKey.hasPrefix("ssh-rsa "))
        #expect(!rsa.algorithm.isSupportedBySSHEngine)
    }

    @Test func 导入已有私钥() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, _, _) = try makeStore(f)

        let generated = try store.generateSSHKey(name: "源密钥", algorithm: .ed25519,
                                                 passphrase: "pw")
        let source = URL(fileURLWithPath: try #require(generated.managedFilePath))
        let imported = try store.importSSHKey(from: source, name: "导入密钥", passphrase: "pw")
        #expect(imported.fingerprintSHA256 == generated.fingerprintSHA256)
        #expect(imported.publicKey == generated.publicKey)
        #expect(imported.algorithm == .ed25519)
        #expect(imported.hasPassphrase)
    }

    @Test func 删除密钥清理受管文件与口令() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, repository, _) = try makeStore(f)

        let key = try store.generateSSHKey(name: "临时", algorithm: .ed25519, passphrase: "pw")
        let path = try #require(key.managedFilePath)
        try store.deleteSSHKey(id: key.id)
        #expect(!FileManager.default.fileExists(atPath: path))
        #expect(try repository.sshKey(id: key.id) == nil)
        #expect(store.keyPassphrase(id: key.id) == nil)
    }

    @Test func 身份删除受会话引用保护() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, _, sessions) = try makeStore(f)

        let credential = try store.saveCredential(name: "密码", kind: .sshPassword, secret: "pw")
        var identity = OpsIdentity(name: "身份", username: "root", authType: .password)
        identity.credentialID = credential.id
        _ = try store.saveIdentity(identity)

        var config = SessionConfig()
        config.host = "192.0.2.30"
        config.identityID = identity.id
        sessions.upsert(config)

        #expect(throws: WorkbenchKeychainError.self) {
            try store.deleteIdentity(id: identity.id)
        }
        try store.deleteIdentity(id: identity.id, force: true)
        #expect(try store.repository.identity(id: identity.id) == nil)
    }

    @Test func 身份解析密码与密钥凭据() async throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, _, _) = try makeStore(f)

        let credential = try store.saveCredential(name: "密码", kind: .sshPassword, secret: "pw-abc")
        var passwordIdentity = OpsIdentity(name: "密码身份", username: "root", authType: .password)
        passwordIdentity.credentialID = credential.id
        _ = try store.saveIdentity(passwordIdentity)

        let passwordCredentials = await store.resolveIdentity(identityID: passwordIdentity.id)
        if case .resolved(.password(let password)) = passwordCredentials {
            #expect(password == "pw-abc")
        } else {
            Issue.record("密码身份应解析为 .password")
        }

        let key = try store.generateSSHKey(name: "密钥", algorithm: .ed25519, passphrase: "kp")
        var keyIdentity = OpsIdentity(name: "密钥身份", username: "root", authType: .key)
        keyIdentity.keyID = key.id
        _ = try store.saveIdentity(keyIdentity)
        let keyCredentials = await store.resolveIdentity(identityID: keyIdentity.id)
        if case .resolved(.keyFile(let path, let passphrase)) = keyCredentials {
            #expect(path == key.managedFilePath)
            #expect(passphrase == "kp")
        } else {
            Issue.record("密钥身份应解析为 .keyFile")
        }
    }

    @Test func 身份内联密码自动创建并复用专属凭据() async throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, _, _) = try makeStore(f)

        // 新建：不向用户索取凭据名，凭据名默认跟随身份
        let firstID = try #require(try store.upsertIdentityPasswordCredential(
            identityName: "生产 Root", username: "root", existingCredentialID: nil,
            password: "pw-1"))
        let credential = try #require(try store.repository.credential(id: firstID))
        #expect(credential.kind == .sshPassword)
        #expect(credential.name == "生产 Root")
        #expect(store.credentialHasSecret(id: firstID))

        var identity = OpsIdentity(name: "生产 Root", username: "root", authType: .password)
        identity.credentialID = firstID
        _ = try store.saveIdentity(identity)

        // 再次编辑：同一条凭据原地更新，不产生第二条
        let secondID = try #require(try store.upsertIdentityPasswordCredential(
            identityName: "生产 Root", username: "root",
            existingCredentialID: firstID, previousIdentityName: "生产 Root",
            password: "pw-2"))
        #expect(secondID == firstID)
        #expect(store.credentials.count == 1)

        // 留空 = 保持不变
        _ = try store.upsertIdentityPasswordCredential(
            identityName: "生产 Root", username: "root",
            existingCredentialID: firstID, previousIdentityName: "生产 Root",
            password: "")
        let resolved = await store.resolveIdentity(identityID: identity.id)
        if case .resolved(.password(let password)) = resolved {
            #expect(password == "pw-2")
        } else {
            Issue.record("内联密码应直接解析成可用凭据")
        }
    }

    @Test func 身份内联密码不覆盖共享凭据() async throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, _, _) = try makeStore(f)

        let shared = try store.saveCredential(name: "共享密码", kind: .sshPassword, secret: "shared-pw")
        var first = OpsIdentity(name: "A", username: "u", authType: .password)
        first.credentialID = shared.id
        _ = try store.saveIdentity(first)
        var second = OpsIdentity(name: "B", username: "u", authType: .password)
        second.credentialID = shared.id
        _ = try store.saveIdentity(second)
        #expect(store.credentialReferenceCount(id: shared.id) == 2)

        // 身份 B 内联输入新密码：另建专属凭据，不动共享凭据
        let dedicatedID = try #require(try store.upsertIdentityPasswordCredential(
            identityName: "B", username: "u", existingCredentialID: shared.id,
            previousIdentityName: "B", password: "b-pw"))
        #expect(dedicatedID != shared.id)
        #expect(store.credentials.count == 2)

        let sharedStill = await store.resolveIdentity(identityID: first.id)
        if case .resolved(.password(let password)) = sharedStill {
            #expect(password == "shared-pw")
        } else {
            Issue.record("共享凭据不应被身份内联密码改动")
        }
    }

    @Test func 凭据引用数包含RDP会话() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, _, sessions) = try makeStore(f)

        let credential = try store.saveCredential(name: "RDP", kind: .rdpPassword, secret: "rdp-pw")
        var config = SessionConfig()
        config.proto = .rdp
        config.host = "192.0.2.51"
        config.rdpCredentialID = credential.id
        sessions.upsert(config)

        #expect(store.credentialReferenceCount(id: credential.id) == 1)
    }

    @Test func 身份内联密码校验不要求预先引用凭据() {
        let identity = OpsIdentity(name: "身份", username: "root", authType: .password)
        #expect(identity.validationIssues().contains("密码认证缺少凭据引用"))
        #expect(identity.validationIssues(requiringCredentialReference: false).isEmpty)
    }

    @Test func RDP凭据独立于SSH会话账号() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (store, repository, _) = try makeStore(f)

        let credential = try store.saveCredential(name: "RDP", kind: .rdpPassword, secret: "rdp-pw")
        #expect(store.credentialHasSecret(id: credential.id))
        let stored = try #require(try repository.credential(id: credential.id))
        #expect(stored.secretAccount == WorkbenchKeyStore.credentialAccount(credential.id))
        #expect(stored.secretAccount != SecretStore.sessionAccount(UUID()))
    }

    @Test func 旧会话无身份引用仍可工作() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let (_, _, sessions) = try makeStore(f)

        var config = SessionConfig()
        config.host = "192.0.2.40"
        config.auth = .password
        config.identityID = nil
        sessions.upsert(config)
        let loaded = try #require(SessionStore(database: sessions.database).sessions.first)
        #expect(loaded.identityID == nil)
        #expect(loaded.proxyMode == .direct)
    }
}
