import Foundation

/// 钥匙串业务错误（UI 直接展示）
enum WorkbenchKeychainError: LocalizedError {
    case invalidKey(String)
    case keyInUse(count: Int)
    case credentialInUse(count: Int)
    case identityInUse(count: Int)
    case proxyInUse(count: Int)
    case certificateInUse(count: Int)
    case invalidCertificate(String)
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
        case .certificateInUse(let count):
            return "该证书仍被 \(count) 个身份引用，请先解除引用"
        case .invalidCertificate(let reason):
            return "证书不可用：\(reason)"
        case .keyFileMissing:
            return "受管私钥文件不存在，请重新导入"
        case .generationFailed(let reason):
            return "密钥生成失败：\(reason)"
        }
    }
}

/// Identity 凭据解析结果。
/// 连接流必须区分「没有身份引用」和「引用了身份但用不了」——
/// 后者只能明确报错，不能静默回退到会话密码。
enum IdentityCredentialResolution: Sendable {
    case resolved(TerminalSession.Credentials)
    /// 身份记录不存在（强制删除后残留的引用）。
    case identityMissing
    /// 身份存在但无法用于认证（原因可直接展示给用户）。
    case unavailable(String)
}

/// 钥匙串读写服务：Identity / SSH Key / Credential 的本地持久化与安全存储。
/// 私钥文件落 Application Support（0600），口令与密码落 SecretVault（AES-GCM），
/// SQLite 只保存元数据与稳定 ID。
@MainActor
final class WorkbenchKeyStore: ObservableObject {

    @Published private(set) var identities: [OpsIdentity] = []
    @Published private(set) var sshKeys: [OpsSSHKey] = []
    @Published private(set) var credentials: [OpsCredential] = []
    /// TF-OPS-WORKBENCH-02 §5.3：OpenSSH 用户证书（公开信息）
    @Published private(set) var certificates: [OpsSSHCertificate] = []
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
            certificates = try repository.certificates()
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
        let rdpSessions = (try? repository.sessionsReferencing(rdpCredentialID: id).count) ?? 0
        return identities + proxies + rdpSessions
    }

    /// 身份编辑器「直接输入密码」的落库逻辑：为身份维护一条**专属**密码凭据。
    ///
    /// - 专属凭据（仅此身份引用、`kind == .sshPassword`）→ 原地更新秘密，
    ///   不产生重复凭据，也让「一对一场合不显示凭据名」成立；
    /// - 凭据被身份/代理/RDP 会话共享（引用数 > 1）→ 不覆盖共享秘密，另建一条专属凭据；
    /// - `password` 为空 → 不动秘密（编辑时表示「保持不变」）。
    /// - Parameter previousIdentityName: 编辑前的身份名；仅当凭据名仍跟随旧身份名
    ///   （即自动维护、未被用户改过）时才同步改名。
    /// - Returns: 赋给 `OpsIdentity.credentialID` 的凭据 ID；无密码且无既有凭据时为 nil。
    @discardableResult
    func upsertIdentityPasswordCredential(identityName: String,
                                          username: String,
                                          existingCredentialID: UUID?,
                                          previousIdentityName: String? = nil,
                                          password: String) throws -> UUID? {
        let trimmedName = identityName.trimmingCharacters(in: .whitespacesAndNewlines)
        let credentialName = trimmedName.isEmpty ? "身份密码" : trimmedName
        let mirroredUsername = username.isEmpty ? nil : username

        if let existingCredentialID,
           let existing = try? repository.credential(id: existingCredentialID),
           existing.kind == .sshPassword,
           credentialReferenceCount(id: existingCredentialID) <= 1 {
            // 专属凭据：秘密留空则不改；名称仅在仍跟随旧身份名时同步
            let previousName = (previousIdentityName ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let followsIdentityName = existing.name.isEmpty || existing.name == previousName
            if followsIdentityName || existing.username != mirroredUsername {
                try saveCredential(id: existingCredentialID,
                                   name: followsIdentityName ? credentialName : existing.name,
                                   kind: .sshPassword,
                                   username: mirroredUsername,
                                   secret: nil)
            }
            if !password.isEmpty {
                try setCredentialSecret(id: existingCredentialID, secret: password)
            }
            return existingCredentialID
        }

        if !password.isEmpty {
            let created = try saveCredential(name: credentialName,
                                             kind: .sshPassword,
                                             username: mirroredUsername,
                                             secret: password)
            return created.id
        }
        // 复用共享凭据且本次不输密码：保持原引用不变
        return existingCredentialID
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

    // MARK: - SSH Certificate（TF-OPS-WORKBENCH-02 §5.3）

    func certificateReferenceCount(id: UUID) -> Int {
        (try? repository.identitiesReferencing(certificateID: id).count) ?? 0
    }

    /// 保存（新建或更新）一张证书；证书文本必须能解析，否则拒绝入库。
    /// 证书是公开信息，因此直接存 SQLite 原文，不进 Vault。
    @discardableResult
    func saveCertificate(id: UUID?, name: String, certificateText: String,
                         sourcePath: String? = nil) throws -> OpsSSHCertificate {
        let info: OpenSSHCertificateInfo
        do {
            info = try OpenSSHCertificate.parse(text: certificateText)
        } catch {
            throw WorkbenchKeychainError.invalidCertificate(error.localizedDescription)
        }
        let existing = id.flatMap { try? repository.certificate(id: $0) }
        let value = OpsSSHCertificate(
            id: id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            certificateText: certificateText.trimmingCharacters(in: .whitespacesAndNewlines),
            publicCertPath: sourcePath ?? existing?.publicCertPath ?? "",
            keyType: info.algorithm,
            baseAlgorithm: info.baseAlgorithm,
            keyID: info.keyID,
            principals: info.principals,
            validAfter: info.validAfter,
            validBefore: info.validBefore,
            caFingerprintSHA256: info.caFingerprintSHA256,
            publicKeyFingerprintSHA256: info.publicKeyFingerprintSHA256,
            createdAt: existing?.createdAt ?? Date(),
            updatedAt: Date()
        )
        try repository.upsert(value)
        reload()
        return value
    }

    /// 从 `.pub` 证书文件导入。
    @discardableResult
    func importCertificate(from url: URL, name: String) throws -> OpsSSHCertificate {
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            throw WorkbenchKeychainError.invalidCertificate("无法读取文件：\(error.localizedDescription)")
        }
        return try saveCertificate(id: nil,
                                   name: name,
                                   certificateText: text,
                                   sourcePath: url.path)
    }

    /// 重新解析已存证书（有效期会随时间变化，导入时算出的过期状态需要刷新）。
    @discardableResult
    func refreshCertificate(id: UUID) throws -> OpsSSHCertificate {
        guard let existing = try repository.certificate(id: id) else {
            throw WorkbenchKeychainError.invalidCertificate("证书不存在")
        }
        return try saveCertificate(id: existing.id,
                                   name: existing.name,
                                   certificateText: existing.certificateText,
                                   sourcePath: existing.publicCertPath.isEmpty ? nil : existing.publicCertPath)
    }

    func deleteCertificate(id: UUID, force: Bool = false) throws {
        let refs = certificateReferenceCount(id: id)
        if refs > 0 && !force {
            throw WorkbenchKeychainError.certificateInUse(count: refs)
        }
        try repository.deleteCertificate(id: id)
        reload()
    }

    /// 当前 ssh-agent 中可见的身份（同步，本地 unix socket，开销极低）。
    func agentIdentities() throws -> [SSHAgentIdentity] {
        try SSHAgentClient.identities()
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

    /// 按 Identity 解析 SSH 凭据，并区分「引用失效」与「身份存在但不可用」。
    /// - Note: 每种失败都给出可操作原因（去哪补什么），由连接流直接展示；
    ///   调用方不得把失败当作「无凭据」去退回会话密码。
    func resolveIdentity(identityID: UUID) async -> IdentityCredentialResolution {
        guard let identity = try? repository.identity(id: identityID) else {
            return .identityMissing
        }
        switch identity.authType {
        case .password:
            guard let credentialID = identity.credentialID,
                  let credential = try? repository.credential(id: credentialID) else {
                return .unavailable("身份「\(identity.name)」未引用凭据，请在「钥匙串 → 身份」中补全")
            }
            guard let secret = await vault.readSecretAsync(account: credential.secretAccount),
                  !secret.isEmpty else {
                return .unavailable("凭据「\(credential.name)」读取不到密码（未保存或本地加密库不可用），请在「钥匙串 → 凭据」中补充")
            }
            return .resolved(.password(secret))
        case .key:
            guard let keyID = identity.keyID,
                  let key = try? repository.sshKey(id: keyID),
                  let path = key.managedFilePath,
                  FileManager.default.fileExists(atPath: path) else {
                return .unavailable("身份「\(identity.name)」的受管私钥文件不存在，请在「钥匙串 → SSH Key」中重新导入")
            }
            let passphrase = await vault.readSecretAsync(account: key.secretAccount)
            // 加密私钥没有口令时握手必然失败；在建连前给出精确原因，
            // 而不是让服务器回「认证失败」把用户引到密码上。
            if OpenSSHKeyParser.isEncryptedFile(at: path) == true, (passphrase ?? "").isEmpty {
                return .unavailable("私钥「\(key.name)」有口令保护，但本地没有保存口令，请在「钥匙串 → SSH Key」中设置")
            }
            return .resolved(.keyFile(path, passphrase: passphrase))
        case .certificate:
            // 证书认证 = 文件私钥（签名）+ 证书（公钥侧）
            guard let certificateID = identity.certificateID,
                  let certificate = try? repository.certificate(id: certificateID),
                  !certificate.certificateText.isEmpty else {
                return .unavailable("身份「\(identity.name)」未引用有效证书，请在「钥匙串 → 身份」中补全")
            }
            guard let keyID = identity.keyID,
                  let key = try? repository.sshKey(id: keyID),
                  let path = key.managedFilePath,
                  FileManager.default.fileExists(atPath: path) else {
                return .unavailable("身份「\(identity.name)」的证书私钥文件不存在，请在「钥匙串 → SSH Key」中重新导入")
            }
            let passphrase = await vault.readSecretAsync(account: key.secretAccount)
            if OpenSSHKeyParser.isEncryptedFile(at: path) == true, (passphrase ?? "").isEmpty {
                return .unavailable("私钥「\(key.name)」有口令保护，但本地没有保存口令，请在「钥匙串 → SSH Key」中设置")
            }
            return .resolved(.certificate(keyPath: path,
                                          passphrase: passphrase,
                                          certificateText: certificate.certificateText))
        case .agent:
            // TF-OPS-WORKBENCH-02 §5.2：签名转发到 ssh-agent，进程内不落私钥。
            let blob = identity.agentIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
            guard identity.agentMode == "agent", !blob.isEmpty else {
                return .unavailable("身份「\(identity.name)」未选择 ssh-agent 身份，请在「钥匙串 → 身份」中重新选择")
            }
            return .resolved(.agent(identityBlob: blob))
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
