import Foundation

/// 钥匙串业务错误（UI 直接展示）
enum WorkbenchKeychainError: LocalizedError {
    case invalidKey(String)
    case keyInUse(count: Int)
    case credentialInUse(count: Int)
    case identityInUse(count: Int)
    case proxyInUse(count: Int)
    case keyFileMissing
    case generationFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidKey(let reason):
            return "密钥不可用：\(reason)"
        case .keyInUse(let count):
            return "该 SSH Key 仍被 \(count) 个身份引用，请先解除引用"
        case .credentialInUse(let count):
            return "该凭据仍被 \(count) 个资源引用，请先解除引用"
        case .identityInUse(let count):
            return "该身份仍被 \(count) 个会话引用，请先解除引用"
        case .proxyInUse(let count):
            return "该代理仍被 \(count) 个会话引用，请先解除引用"
        case .keyFileMissing:
            return "受管私钥文件不存在，请重新导入"
        case .generationFailed(let reason):
            return "密钥生成失败：\(reason)"
        }
    }
}

/// 钥匙串读写服务：Identity / SSH Key / Credential 的本地持久化与安全存储。
/// 私钥文件落 Application Support（0600），口令与密码落 SecretVault（AES-GCM），
/// SQLite 只保存元数据与稳定 ID。
@MainActor
final class WorkbenchKeyStore: ObservableObject {

    @Published private(set) var identities: [OpsIdentity] = []
    @Published private(set) var sshKeys: [OpsSSHKey] = []
    @Published private(set) var credentials: [OpsCredential] = []
    /// TF-OPS-01 Phase 3：代理配置
    @Published private(set) var proxyProfiles: [OpsProxyProfile] = []

    let repository: WorkbenchRepository
    private let vault: SecretVault
    /// 受管私钥目录（测试注入临时目录，避免污染用户 App Support）
    private let keyDirectory: URL

    init(repository: WorkbenchRepository,
         vault: SecretVault = SecretStore.shared,
         keyDirectory: URL = ManagedSSHKeyStore.directory) {
        self.repository = repository
        self.vault = vault
        self.keyDirectory = keyDirectory
        reload()
    }

    func reload() {
        do {
            identities = try repository.identities()
            sshKeys = try repository.sshKeys()
            credentials = try repository.credentials()
            proxyProfiles = try repository.proxyProfiles()
        } catch {
            NSLog("TermFlow 钥匙串：加载失败 %@", String(describing: error))
        }
    }

    // MARK: - 账号命名

    static func keyPassphraseAccount(_ keyID: UUID) -> String {
        "workbench.sshkey:\(keyID.uuidString)"
    }

    static func credentialAccount(_ credentialID: UUID) -> String {
        "workbench.credential:\(credentialID.uuidString)"
    }

    static func rdpCredentialAccount(_ credentialID: UUID) -> String {
        "workbench.rdp:\(credentialID.uuidString)"
    }

    // MARK: - Identity

    @discardableResult
    func saveIdentity(_ identity: OpsIdentity) throws -> OpsIdentity {
        var value = identity
        value.updatedAt = Date()
        try repository.upsert(value)
        reload()
        return value
    }

    func deleteIdentity(id: UUID, force: Bool = false) throws {
        let refs = try repository.sessionsReferencing(identityID: id)
        if !refs.isEmpty && !force {
            throw WorkbenchKeychainError.identityInUse(count: refs.count)
        }
        try repository.deleteIdentity(id: id)
        reload()
    }

    func identityReferenceCount(id: UUID) -> Int {
        (try? repository.sessionsReferencing(identityID: id).count) ?? 0
    }

    // MARK: - SSH Key

    func keyReferenceCount(id: UUID) -> Int {
        (try? repository.identitiesReferencing(keyID: id).count) ?? 0
    }

    /// 导入外部私钥（复制进受管目录，原文不落普通配置）
    @discardableResult
    func importSSHKey(from source: URL,
                      name: String,
                      passphrase: String?,
                      comment: String? = nil) throws -> OpsSSHKey {
        let id = UUID()
        let target = try ManagedSSHKeyStore.importFile(from: source, keyID: id, in: keyDirectory)
        do {
            let metadata = try Self.metadata(privateKeyPath: target.path,
                                             publicKeyText: Self.siblingPublicKeyText(for: source),
                                             passphrase: passphrase)
            let key = OpsSSHKey(
                id: id,
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                algorithm: metadata.algorithm,
                publicKey: metadata.publicKey,
                fingerprintSHA256: metadata.fingerprint,
                comment: comment ?? metadata.comment ?? "",
                secretAccount: Self.keyPassphraseAccount(id),
                hasPassphrase: !(passphrase ?? "").isEmpty || OpenSSHKeyParser.isEncryptedFile(at: target.path) == true,
                managedFilePath: target.path,
                source: .importedFile
            )
            // 先写口令再落库：Vault 写入失败时不留下无口令的密钥记录。
            if let passphrase, !passphrase.isEmpty {
                try vault.save(passphrase, account: key.secretAccount)
            }
            do {
                try repository.upsert(key)
            } catch {
                vault.delete(account: key.secretAccount)
                throw error
            }
            reload()
            return key
        } catch {
            ManagedSSHKeyStore.delete(keyID: id, in: keyDirectory)
            throw error
        }
    }

    /// 用系统 ssh-keygen 生成密钥（Ed25519 / ECDSA / RSA），再解析公钥与指纹
    @discardableResult
    func generateSSHKey(name: String,
                        algorithm: OpsSSHKeyAlgorithm,
                        passphrase: String?,
                        comment: String? = nil) throws -> OpsSSHKey {
        let id = UUID()
        let target = ManagedSSHKeyStore.url(for: id, in: keyDirectory)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try? FileManager.default.removeItem(at: target)
        try? FileManager.default.removeItem(at: ManagedSSHKeyStore.publicKeyURL(for: id, in: keyDirectory))

        var args = ["-q", "-t", algorithm.keygenType]
        if let bits = algorithm.keygenBits {
            args += ["-b", String(bits)]
        }
        args += ["-N", passphrase ?? "", "-C", comment ?? "TermFlow", "-f", target.path]
        do {
            _ = try Self.run("/usr/bin/ssh-keygen", args)
        } catch {
            ManagedSSHKeyStore.delete(keyID: id, in: keyDirectory)
            throw WorkbenchKeychainError.generationFailed(
                (error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: target.path)

        do {
            let metadata = try Self.metadata(privateKeyPath: target.path,
                                             publicKeyText: Self.readPublicKeyText(
                                                ManagedSSHKeyStore.publicKeyURL(for: id, in: keyDirectory)),
                                             passphrase: passphrase)
            let key = OpsSSHKey(
                id: id,
                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                algorithm: metadata.algorithm,
                publicKey: metadata.publicKey,
                fingerprintSHA256: metadata.fingerprint,
                comment: comment ?? metadata.comment ?? "",
                secretAccount: Self.keyPassphraseAccount(id),
                hasPassphrase: !(passphrase ?? "").isEmpty,
                managedFilePath: target.path,
                source: .generated
            )
            // 先写口令再落库：Vault 写入失败时不留下无口令的密钥记录。
            if let passphrase, !passphrase.isEmpty {
                try vault.save(passphrase, account: key.secretAccount)
            }
            do {
                try repository.upsert(key)
            } catch {
                vault.delete(account: key.secretAccount)
                throw error
            }
            reload()
            return key
        } catch {
            ManagedSSHKeyStore.delete(keyID: id, in: keyDirectory)
            throw error
        }
    }

    func deleteSSHKey(id: UUID, force: Bool = false) throws {
        let refs = try repository.identitiesReferencing(keyID: id)
        if !refs.isEmpty && !force {
            throw WorkbenchKeychainError.keyInUse(count: refs.count)
        }
        let key = try repository.sshKey(id: id)
        // 先删数据库记录：失败时保留口令与私钥文件，避免“记录还在但秘密已丢”。
        try repository.deleteSSHKey(id: id)
        if let key {
            vault.delete(account: key.secretAccount)
        }
        ManagedSSHKeyStore.delete(keyID: id, in: keyDirectory)
        reload()
    }

    /// 读取私钥口令（编辑/测试用；不返回私钥内容）
    func keyPassphrase(id: UUID) -> String? {
        guard let key = try? repository.sshKey(id: id) else { return nil }
        return vault.read(account: key.secretAccount)
    }

    func setKeyPassphrase(_ passphrase: String, id: UUID) throws {
        guard let key = try? repository.sshKey(id: id) else { return }
        var updated = key
        if passphrase.isEmpty {
            vault.delete(account: key.secretAccount)
            updated.hasPassphrase = OpenSSHKeyParser.isEncryptedFile(at: key.managedFilePath ?? "") == true
        } else {
            try vault.save(passphrase, account: key.secretAccount)
            updated.hasPassphrase = true
        }
        updated.updatedAt = Date()
        try repository.upsert(updated)
        reload()
    }

    // MARK: - Credential

    func credentialReferenceCount(id: UUID) -> Int {
        let identities = (try? repository.identitiesReferencing(credentialID: id).count) ?? 0
        let proxies = (try? repository.proxyProfilesReferencing(credentialID: id).count) ?? 0
        return identities + proxies
    }

    @discardableResult
    func saveCredential(id: UUID? = nil,
                        name: String,
                        kind: OpsCredentialKind,
                        username: String? = nil,
                        secret: String?) throws -> OpsCredential {
        let credentialID = id ?? UUID()
        var credential: OpsCredential
        if let id, let existing = try repository.credential(id: id) {
            credential = existing
        } else {
            credential = OpsCredential(id: credentialID,
                                       name: name,
                                       kind: kind,
                                       username: username,
                                       secretAccount: Self.credentialAccount(credentialID))
        }
        credential.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        credential.kind = kind
        credential.username = username
        credential.updatedAt = Date()
        if credential.secretAccount.isEmpty {
            credential.secretAccount = Self.credentialAccount(credentialID)
        }
        if id == nil {
            // 新建：先写秘密再落库，Vault 失败时不留空凭据记录。
            if let secret, !secret.isEmpty {
                try vault.save(secret, account: credential.secretAccount)
            }
            do {
                try repository.upsert(credential)
            } catch {
                vault.delete(account: credential.secretAccount)
                throw error
            }
        } else {
            try repository.upsert(credential)
            if let secret {
                if secret.isEmpty {
                    vault.delete(account: credential.secretAccount)
                } else {
                    try vault.save(secret, account: credential.secretAccount)
                }
            }
        }
        reload()
        return credential
    }

    func deleteCredential(id: UUID, force: Bool = false) throws {
        let count = credentialReferenceCount(id: id)
        if count > 0 && !force {
            throw WorkbenchKeychainError.credentialInUse(count: count)
        }
        let credential = try repository.credential(id: id)
        // 先删数据库记录：失败时保留 Vault 中的秘密，避免记录还在但密码已丢。
        try repository.deleteCredential(id: id)
        if let credential {
            vault.delete(account: credential.secretAccount)
        }
        reload()
    }

    func credentialHasSecret(id: UUID) -> Bool {
        guard let credential = try? repository.credential(id: id) else { return false }
        return vault.has(account: credential.secretAccount)
    }

    /// 写入指定 Credential 的秘密（会话编辑器保存密码时使用，不复制到 SessionConfig）
    func setCredentialSecret(id: UUID, secret: String) throws {
        guard let credential = try? repository.credential(id: id) else { return }
        if secret.isEmpty {
            vault.delete(account: credential.secretAccount)
        } else {
            try vault.save(secret, account: credential.secretAccount)
        }
    }

    // MARK: - Proxy Profile（TF-OPS-01 Phase 3）

    func proxyReferenceCount(id: UUID) -> Int {
        (try? repository.sessionsReferencing(proxyProfileID: id).count) ?? 0
    }

    @discardableResult
    func saveProxyProfile(_ profile: OpsProxyProfile) throws -> OpsProxyProfile {
        var value = profile
        value.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        value.host = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        value.username = profile.username.trimmingCharacters(in: .whitespacesAndNewlines)
        value.updatedAt = Date()
        try repository.upsert(value)
        reload()
        return value
    }

    /// 删除代理配置；仍被会话引用时阻止（引用删除保护）。
    func deleteProxyProfile(id: UUID, force: Bool = false) throws {
        let refs = proxyReferenceCount(id: id)
        if refs > 0 && !force {
            throw WorkbenchKeychainError.proxyInUse(count: refs)
        }
        try repository.deleteProxyProfile(id: id)
        reload()
    }

    /// 读取代理密码（编辑/测试用；不返回代理配置的其他秘密）
    func proxyPassword(id: UUID) -> String? {
        guard let profile = try? repository.proxyProfile(id: id),
              let credentialID = profile.credentialID,
              let credential = try? repository.credential(id: credentialID) else { return nil }
        return vault.read(account: credential.secretAccount)
    }

    // MARK: - 解析（供连接流程）

    /// 按 Identity 解析 SSH 凭据；身份缺失或类型不支持时返回 nil（调用方回退旧逻辑）
    func resolveIdentityCredentials(identityID: UUID) async -> TerminalSession.Credentials? {
        guard let identity = try? repository.identity(id: identityID) else { return nil }
        switch identity.authType {
        case .password:
            guard let credentialID = identity.credentialID,
                  let credential = try? repository.credential(id: credentialID) else { return nil }
            let secret = await vault.readSecretAsync(account: credential.secretAccount)
            return .password(secret ?? "")
        case .key, .certificate:
            guard let keyID = identity.keyID,
                  let key = try? repository.sshKey(id: keyID),
                  let path = key.managedFilePath,
                  FileManager.default.fileExists(atPath: path) else { return nil }
            let passphrase = await vault.readSecretAsync(account: key.secretAccount)
            return .keyFile(path, passphrase: passphrase)
        case .agent:
            // Citadel 0.12 无 ssh-agent 签名通道：不伪造支持
            return nil
        }
    }

    // MARK: - 元数据

    private struct KeyMetadata {
        let algorithm: OpsSSHKeyAlgorithm
        let publicKey: String
        let fingerprint: String
        let comment: String?
    }

    private static func metadata(privateKeyPath: String,
                                 publicKeyText: String?,
                                 passphrase: String?) throws -> KeyMetadata {
        if let parsed = try? OpenSSHKeyParser.parseKey(fileAtPath: privateKeyPath,
                                                       passphrase: passphrase) {
            let algorithm: OpsSSHKeyAlgorithm
            switch parsed.key {
            case .ed25519: algorithm = .ed25519
            case .ecdsa(let curve, _, _):
                switch curve {
                case .p256: algorithm = .ecdsaP256
                case .p384: algorithm = .ecdsaP384
                case .p521: algorithm = .ecdsaP521
                }
            }
            return KeyMetadata(algorithm: algorithm,
                               publicKey: SSHPublicKeyFormatter.publicKeyString(for: parsed.key,
                                                                                comment: parsed.comment),
                               fingerprint: SSHPublicKeyFormatter.fingerprintSHA256(for: parsed.key),
                               comment: parsed.comment)
        }

        // RSA / 非常规格式：优先用 .pub；无口令时回退 ssh-keygen -y
        var text = publicKeyText
        if text == nil, (passphrase ?? "").isEmpty {
            text = try? run("/usr/bin/ssh-keygen", ["-y", "-f", privateKeyPath])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard let text, let blob = SSHPublicKeyFormatter.publicKeyBlob(fromOpenSSHText: text) else {
            throw WorkbenchKeychainError.invalidKey("无法读取公钥；RSA/加密私钥请同时提供 .pub 文件")
        }
        let type = text.split(separator: " ").first.map(String.init) ?? ""
        let algorithm: OpsSSHKeyAlgorithm
        switch type {
        case "ssh-ed25519": algorithm = .ed25519
        case "ecdsa-sha2-nistp256": algorithm = .ecdsaP256
        case "ecdsa-sha2-nistp384": algorithm = .ecdsaP384
        case "ecdsa-sha2-nistp521": algorithm = .ecdsaP521
        case "ssh-rsa": algorithm = .rsa2048
        default: algorithm = .rsa2048
        }
        return KeyMetadata(algorithm: algorithm,
                           publicKey: text,
                           fingerprint: SSHPublicKeyFormatter.fingerprintSHA256(forPublicKeyBlob: blob),
                           comment: nil)
    }

    private static func siblingPublicKeyText(for source: URL) -> String? {
        readPublicKeyText(source.appendingPathExtension("pub"))
    }

    private static func readPublicKeyText(_ url: URL) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private struct ProcessFailure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    @discardableResult
    private static func run(_ executable: String, _ args: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        try process.run()
        process.waitUntilExit()
        let output = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            let message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            throw ProcessFailure(message: message.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return output
    }
}
