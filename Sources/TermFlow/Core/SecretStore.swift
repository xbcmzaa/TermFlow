import Foundation
import CryptoKit
import Security
import LocalAuthentication

// MARK: - 自管加密凭据存储（v0.18.0；v0.20.0 主密钥改文件存储）
//
// 弹窗战役史（供后人不再踩坑）：
// 1. v0.18.0 前每条密码一个钥匙串条目，ad-hoc 换签名后逐条弹系统授权框；
// 2. v0.18.0 改单条主密钥 + AES-GCM 自管库，每版本最多弹一次；
// 3. v0.18.2 用 SecAccess 信任任意应用（SecTrustedApplicationCreateFromPath(nil)）想零弹窗
//    ——**macOS 26/27 实测已不认这种信任**，换构建读取仍弹系统授权框（用户三次反馈）；
// 4. v0.19.1 把所有钥匙串读取静默化（Skip UI），但读不了旧条目时主密钥反复重建。
//
// v0.20.0 终章：主密钥不再依赖钥匙串条目——存 Application Support/TermFlow/master.key
//（目录 0700 / 文件 0600 / 原子写）。文件没有 ACL 概念，任何构建零授权直读，
// 签名绑定问题从根上消失；旧 v2/v1 条目仅作一次性静默迁移源（迁移成功即清理）。
//
// v0.21.0（用户决定）：Touch ID 验证体系整体退役——保存的密码直接加密存储，
// 连接时零验证直读；不再有 Touch ID / Mac 密码验证环节，也不碰任何系统钥匙串授权。
// 连接一台服务器的全部弹窗：库缺密码时一次性密码输入框（勾选保存后以后零弹窗）。
//
// 安全性权衡（如实）：钥匙串条目可防“同机同用户其他进程”读取（代价是授权弹窗）；
// 0600 文件防其他用户/物理访问，不防同用户进程。个人开发工具下可接受，
// 换来的是任何构建零授权、跨版本无缝。
//
// 密码库：[账号: 明文] JSON 经 AES-GCM（CryptoKit）加密后存 UserDefaults；
// 账号名单（非机密）明文随库存放——hasCredential 判断零 IO、零弹窗。
// 迁移：首次连接前一次性把旧 KeychainStore 条目搬入加密库；读不到的保留原条目，绝不删数据。

/// 密码加密存储入口（v0.21.0：不再有 Touch ID 开关）
enum SecretStore {

    /// App 全局实例（主密钥在 App Support 密钥文件；库与迁移标记在 UserDefaults.standard）
    static let shared = SecretVault(
        defaults: .standard,
        keychainService: KeychainStore.service,
        masterKeyFileURL: defaultMasterKeyFileURL
    )

    /// 主密钥文件：Application Support/TermFlow/master.key（0600）
    static var defaultMasterKeyFileURL: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("TermFlow/master.key", isDirectory: false)
    }

    static func sessionAccount(_ sessionID: UUID) -> String {
        "session:\(sessionID.uuidString)"
    }

    /// AI Provider 的 API Key 账号命名空间（与服务器凭据分离）
    static func aiProviderAccount(_ providerID: UUID) -> String {
        "ai.provider:\(providerID.uuidString)"
    }

    // MARK: 会话快捷 API（转发 shared；主流程建议用 AppState.secretVault 保持同源）

    static func hasSessionCredential(sessionID: UUID) -> Bool {
        shared.has(account: sessionAccount(sessionID))
    }

    static func readSessionSecret(sessionID: UUID) async -> String? {
        await shared.readSecretAsync(account: sessionAccount(sessionID))
    }

    /// 同步读取（快速路径：只用内存缓存的主密钥，绝不访问钥匙串 → 主线程安全）。
    /// 缓存未预热时返回 nil（异步连接路径会正确读取）。
    static func sessionPassword(sessionID: UUID) -> String? {
        shared.read(account: sessionAccount(sessionID), allowKeychainLoad: false)
    }

    static func saveSessionSecret(_ secret: String, sessionID: UUID) throws {
        try shared.save(secret, account: sessionAccount(sessionID))
    }

    static func deleteSessionPassword(sessionID: UUID) {
        shared.delete(account: sessionAccount(sessionID))
    }

    /// 预热主密钥（后台调用；冷启动后首次连接/保存前用，避免主线程碰钥匙串）
    static func prewarmAsync() async {
        _ = try? await shared.loadMasterKeyOffMainAsync()
    }
}

// MARK: - 凭据库

/// 线程安全（NSLock 全量保护可变状态；CryptoKit/Sec 调用无共享可变状态）。
/// `@unchecked Sendable`：所有可变属性都在 lock 内访问；envelope/密钥均为不可变值。
final class SecretVault: @unchecked Sendable {

    enum VaultError: LocalizedError {
        case keychain(OSStatus)
        case corruptedVault
        case writeFailed

        var errorDescription: String? {
            switch self {
            case .keychain(let status):
                return "钥匙串操作失败（OSStatus \(status)）"
            case .corruptedVault:
                return "凭据库密文已损坏或主密钥不匹配，已拒绝覆盖原数据"
            case .writeFailed:
                return "凭据库写入失败"
            }
        }
    }

    /// 旧版主密钥钥匙串条目（v0.18.0–0.19.3）：仅作 v0.20.0 的一次性静默迁移源；
    /// 迁移成功即清理，此后不再触碰（macOS 26/27 不认宽松 ACL，读取会弹系统授权框）
    static let masterAccount = "termflow.master-key.v2"
    static let legacyMasterAccount = "termflow.master-key.v1"
    private static let vaultDefaultsKey = "termflow.secrets.v2"
    private static let migratedDefaultsKey = "termflow.secrets.migrated.v1"

    let defaults: UserDefaults
    private let keychainService: String
    /// 主密钥文件位置（v0.20.0：测试注入临时路径，生产为 App Support 标准路径）
    let masterKeyFileURL: URL

    private let lock = NSLock()
    private var cachedKey: SymmetricKey?
    nonisolated(unsafe) private var migrationTask: Task<Void, Never>?

    /// 密码库信封：账号名单（明文，判断"是否已存"用）+ AES-GCM 封装数据
    private struct Envelope: Codable {
        var accounts: [String]
        var sealed: Data
    }

    init(defaults: UserDefaults,
         keychainService: String,
         masterKeyFileURL: URL) {
        self.defaults = defaults
        self.keychainService = keychainService
        self.masterKeyFileURL = masterKeyFileURL
    }

    // MARK: 锁封装（Swift 6 禁止 async 上下文直接调用 NSLock，统一走同步包装）

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    // MARK: 查询

    /// 账号是否已存（只读名单，零钥匙串访问、零弹窗，主线程安全）
    func has(account: String) -> Bool {
        envelope()?.accounts.contains(account) ?? false
    }

    var allAccounts: [String] {
        envelope()?.accounts ?? []
    }

    var isMigrated: Bool {
        defaults.bool(forKey: Self.migratedDefaultsKey)
    }

    // MARK: 读 / 写 / 删

    /// 凭据状态（不返回密钥内容；用于 UI 区分未配置 / 可用 / 异常）
    enum SecretStatus: Equatable {
        case notConfigured
        case available
        case corruptedCiphertext
        case masterKeyMissing
        case decryptionFailed
    }

    /// 状态检查：绝不创建主密钥、绝不解密失败后覆盖数据
    func secretStatus(account: String) -> SecretStatus {
        withLock {
            guard let raw = defaults.data(forKey: Self.vaultDefaultsKey) else {
                return .notConfigured
            }
            guard let env = try? JSONDecoder().decode(Envelope.self, from: raw) else {
                return .corruptedCiphertext
            }
            guard env.accounts.contains(account) else { return .notConfigured }
            let key: SymmetricKey
            if let cachedKey {
                key = cachedKey
            } else {
                guard FileManager.default.fileExists(atPath: masterKeyFileURL.path),
                      let data = try? Data(contentsOf: masterKeyFileURL),
                      data.count == 32 else {
                    return .masterKeyMissing
                }
                key = SymmetricKey(data: data)
            }
            guard !env.sealed.isEmpty else { return .corruptedCiphertext }
            do {
                let box = try AES.GCM.SealedBox(combined: env.sealed)
                _ = try AES.GCM.open(box, using: key)
                return .available
            } catch {
                return .decryptionFailed
            }
        }
    }

    /// 同步读取并解密。
    /// - `allowKeychainLoad == false`：只用内存缓存的主密钥（快速路径，主线程安全；
    ///   冷缓存返回 nil——真实连接流程应走 `readSecretAsync`）
    /// - `allowKeychainLoad == true`：缓存未命中时同步访问钥匙串（可能触发系统授权，
    ///   只应在后台线程调用）
    func read(account: String, allowKeychainLoad: Bool = true) -> String? {
        do {
            return try withLock {
                guard allowKeychainLoad || cachedKey != nil else { return nil }
                let key = try loadOrCreateMasterKeyLocked()
                return try secretsDictLocked(key: key)[account]
            }
        } catch {
            NSLog("TermFlow 凭据库：读取 %@ 失败（主密钥不可用）：%@",
                  account, String(describing: error))
            DiagnosticLog.error(.secretStore, event: "secret_store_read_failed",
                                message: "Credential read failed",
                                errorCode: "read_failed")
            return nil
        }
    }

    /// 保存（加密整库重写；主密钥缓存未命中时会同步访问钥匙串）
    func save(_ secret: String, account: String) throws {
        do {
            try withLock {
                let key = try loadOrCreateMasterKeyLocked()
                var dict = try secretsDictLocked(key: key)
                dict[account] = secret
                try writeSecretsLocked(dict, key: key)
            }
            DiagnosticLog.info(.secretStore, event: "secret_store_save_succeeded",
                               message: "Credential save succeeded")
        } catch {
            DiagnosticLog.error(.secretStore, event: "secret_store_save_failed",
                                message: "Credential save failed",
                                errorCode: "save_failed")
            throw error
        }
    }

    /// 异步保存（nonisolated async → 全局执行器上运行，主密钥加载不占主线程）
    nonisolated func saveAsync(_ secret: String, account: String) async throws {
        try save(secret, account: account)
    }

    func delete(account: String) {
        do {
            try withLock {
                let key = try loadOrCreateMasterKeyLocked()
                var dict = try secretsDictLocked(key: key)
                guard dict.removeValue(forKey: account) != nil else { return }
                try writeSecretsLocked(dict, key: key)
            }
            DiagnosticLog.info(.secretStore, event: "secret_store_delete_succeeded",
                               message: "Credential delete succeeded")
        } catch {
            NSLog("TermFlow 凭据库：删除 %@ 失败：%@", account, String(describing: error))
            DiagnosticLog.error(.secretStore, event: "secret_store_delete_failed",
                                message: "Credential delete failed",
                                errorCode: "delete_failed")
        }
    }

    /// 连接流程唯一读取入口：直接解密（v0.21.0：零验证零弹窗）。
    /// nonisolated async → 全局执行器运行，密钥加载与解密不占主线程。
    nonisolated func readSecretAsync(account: String) async -> String? {
        read(account: account)
    }

    /// 后台加载/创建主密钥（预热用）
    nonisolated func loadMasterKeyOffMainAsync() async throws {
        try withLock {
            _ = try loadOrCreateMasterKeyLocked()
        }
    }

    // MARK: 旧钥匙串迁移（一次性）

    /// 把旧 KeychainStore 条目搬入加密库（幂等；`legacyReader` 可注入以便测试）。
    /// v0.21.0：不再有验证环节——纯静默尝试（读不了就跳过，用户按需重录）。
    /// 读取失败的条目**原样保留**（绝不删数据）；迁移成功后尽力清理旧条目。
    func migrateIfNeeded(sessionIDs: [UUID],
                         legacyReader: @escaping @Sendable (String, LAContext?) -> String? = KeychainStore.readForMigration) async {
        if isMigrated { return }
        let candidates = sessionIDs
            .map { SecretStore.sessionAccount($0) }
            .filter { !has(account: $0) }
        guard !candidates.isEmpty else {
            defaults.set(true, forKey: Self.migratedDefaultsKey)
            return
        }
        var moved: [String: String] = [:]
        for account in candidates {
            if let secret = legacyReader(account, nil), !secret.isEmpty {
                moved[account] = secret
            }
        }
        if !moved.isEmpty {
            do {
                try mergeIntoVault(moved)
                NSLog("TermFlow 凭据库：已迁移 %d 条旧钥匙串密码", moved.count)
                DiagnosticLog.info(.secretStore, event: "secret_store_migration_succeeded",
                                   message: "Legacy credentials migrated",
                                   fields: [.count("migrated", moved.count)])
            } catch {
                NSLog("TermFlow 凭据库：迁移写入失败（旧条目保留）：%@",
                      String(describing: error))
                DiagnosticLog.error(.secretStore, event: "secret_store_migration_failed",
                                    message: "Legacy credential migration failed",
                                    errorCode: "migration_failed")
            }
        }
        defaults.set(true, forKey: Self.migratedDefaultsKey)
        // 尽力清理已迁移的旧条目（删不掉就留着，此后不再使用）
        for account in moved.keys {
            KeychainStore.delete(account: account)
        }
    }

    /// 单飞迁移（并发连接只跑一次）
    func ensureMigrated(sessionIDs: [UUID],
                        legacyReader: @escaping @Sendable (String, LAContext?) -> String? = KeychainStore.readForMigration) async {
        if isMigrated { return }
        let task: Task<Void, Never> = withLock {
            if let existing = migrationTask { return existing }
            let task = Task { await migrateIfNeeded(sessionIDs: sessionIDs, legacyReader: legacyReader) }
            migrationTask = task
            return task
        }
        await task.value
        // 完成后清空单飞任务；清空/重建的窄窗内极端并发只会造成重复读源（幂等、写库有锁），无副作用
        withLock { migrationTask = nil }
    }

    private func mergeIntoVault(_ items: [String: String]) throws {
        try withLock {
            let key = try loadOrCreateMasterKeyLocked()
            var dict = try secretsDictLocked(key: key)
            for (account, secret) in items {
                dict[account] = secret
            }
            try writeSecretsLocked(dict, key: key)
        }
    }

    // MARK: - 内部（调用方持锁）

    private func loadOrCreateMasterKeyLocked() throws -> SymmetricKey {
        if let cachedKey { return cachedKey }
        // 1) 主密钥文件（v0.20.0）：任何构建零授权直读——文件无 ACL 概念，
        //    签名绑定问题从根上消失（钥匙串方案在 macOS 26/27 已不可行）
        if FileManager.default.fileExists(atPath: masterKeyFileURL.path) {
            let data = try Data(contentsOf: masterKeyFileURL)
            if data.count == 32 {
                let key = SymmetricKey(data: data)
                cachedKey = key
                return key
            }
            NSLog("TermFlow 凭据库：主密钥文件长度异常（%d 字节），已重建", data.count)
            try? FileManager.default.removeItem(at: masterKeyFileURL)
        }
        // 2) 旧钥匙串条目一次性迁移到文件（v2/v1，Skip UI 静默读；读不到→跳过）。
        //    读不到多为旧签名绑定需授权——绝不弹系统框，直接走全新密钥，旧密码重录一次
        for account in [Self.masterAccount, Self.legacyMasterAccount] {
            guard let data = readMasterItemLocked(account: account), data.count == 32 else { continue }
            try writeMasterKeyFileLocked(data)
            // 迁移成功尽力清理旧条目（删不掉无害——此后只读文件）
            deleteMasterItemLocked(account: Self.masterAccount)
            deleteMasterItemLocked(account: Self.legacyMasterAccount)
            NSLog("TermFlow 凭据库：已把旧主密钥条目迁移到密钥文件，旧密码无缝沿用")
            let key = SymmetricKey(data: data)
            cachedKey = key
            return key
        }
        // 3) 全新生成 → 写文件
        let key = SymmetricKey(size: .bits256)
        try writeMasterKeyFileLocked(key.withUnsafeBytes { Data($0) })
        cachedKey = key
        return key
    }

    /// 主密钥写文件：目录 0700 / 文件 0600
    ///
    /// v0.28.10（P0 安全审计加固）：改用 POSIX open(O_CREAT|O_EXCL, 0600) + write + fsync
    /// ——原实现 `Data.write(.atomic)` 先写同目录临时文件（新文件默认 0644）再 rename、
    /// 之后才 chmod 0600，存在短暂全局可读窗口；密钥文件只在"首次生成/迁移"时写入一次
    /// （存在即读路径不重写），O_EXCL 单次小写入（32 字节）崩溃时只会留下 0 字节文件，
    /// 次次启动的长度校验（!=32 重建）会自愈，无部分写残留风险。
    private func writeMasterKeyFileLocked(_ data: Data) throws {
        let dir = masterKeyFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) throws in
            let fd = open(masterKeyFileURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            guard fd >= 0 else {
                throw CocoaError(.fileWriteUnknown, userInfo: [
                    NSFilePathErrorKey: masterKeyFileURL.path,
                ])
            }
            defer { close(fd) }
            var offset = 0
            while offset < raw.count {
                let written = write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                guard written > 0 else {
                    throw CocoaError(.fileWriteUnknown)
                }
                offset += written
            }
            guard fsync(fd) == 0 else {
                throw CocoaError(.fileWriteUnknown)
            }
        }
        // 幂等兜底（O_EXCL 已保证新建即 0600；对极旧版本遗留的可写位做一次收口）
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                ofItemAtPath: masterKeyFileURL.path)
    }

    /// 读取旧主密钥条目原始字节（仅迁移用；未找到 / 需授权时返回 nil，绝不弹系统授权框）
    private func readMasterItemLocked(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else {
            if status != errSecItemNotFound {
                // 授权被拒/取消等：诊断日志（正常业务路径，自愈机制会接手）
                NSLog("TermFlow 凭据库：主密钥条目 %@ 读取失败 OSStatus=%d", account, status)
            }
            return nil
        }
        return data
    }

    private func deleteMasterItemLocked(account: String) {
        let delete: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(delete as CFDictionary)
    }


    private func envelope() -> Envelope? {
        guard let data = defaults.data(forKey: Self.vaultDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(Envelope.self, from: data)
    }

    private func secretsDictLocked(key: SymmetricKey) throws -> [String: String] {
        guard let raw = defaults.data(forKey: Self.vaultDefaultsKey) else { return [:] }
        guard let env = try? JSONDecoder().decode(Envelope.self, from: raw) else {
            NSLog("TermFlow 凭据库：信封解析失败，已保留原数据")
            throw VaultError.corruptedVault
        }
        guard !env.sealed.isEmpty else { return [:] }
        do {
            let box = try AES.GCM.SealedBox(combined: env.sealed)
            let plain = try AES.GCM.open(box, using: key)
            return (try? JSONDecoder().decode([String: String].self, from: plain)) ?? [:]
        } catch {
            // 绝不返回空字典让上层重写——否则会静默丢弃原密文
            NSLog("TermFlow 凭据库：解密失败（主密钥不匹配或数据损坏），已保留原密文")
            throw VaultError.corruptedVault
        }
    }

    private func writeSecretsLocked(_ dict: [String: String], key: SymmetricKey) throws {
        guard !dict.isEmpty else {
            defaults.removeObject(forKey: Self.vaultDefaultsKey)
            return
        }
        guard let plain = try? JSONEncoder().encode(dict),
              let sealed = try? AES.GCM.seal(plain, using: key).combined else {
            NSLog("TermFlow 凭据库：加密写入失败")
            throw VaultError.writeFailed
        }
        let env = Envelope(accounts: dict.keys.sorted(), sealed: sealed)
        guard let data = try? JSONEncoder().encode(env) else {
            NSLog("TermFlow 凭据库：信封编码失败")
            throw VaultError.writeFailed
        }
        defaults.set(data, forKey: Self.vaultDefaultsKey)
    }

    // MARK: 测试支持

    /// 模拟密文被外部篡改 / 主密钥更换（验证解密失败自愈）
    func corruptSealedDataForTesting() {
        guard var env = envelope() else { return }
        env.sealed = Data([0xDE, 0xAD, 0xBE, 0xEF])
        guard let data = try? JSONEncoder().encode(env) else { return }
        defaults.set(data, forKey: Self.vaultDefaultsKey)
    }

    /// 当前主密钥原始字节（测试用：构造 v1 旧条目等）
    func masterKeyRawForTesting() -> Data? {
        withLock {
            cachedKey?.withUnsafeBytes { Data($0) }
        }
    }

    var defaultsForTesting: UserDefaults { defaults }
    var keychainServiceForTesting: String { keychainService }

    /// 删除指定主密钥条目（测试用）
    func deleteMasterItemForTesting(account: String) {
        deleteMasterItemLocked(account: account)
    }

    /// 删除主密钥（测试清理用：条目 + 密钥文件 + 缓存）
    func deleteMasterKeyForTesting() {
        deleteMasterItemLocked(account: Self.masterAccount)
        deleteMasterItemLocked(account: Self.legacyMasterAccount)
        try? FileManager.default.removeItem(at: masterKeyFileURL)
        withLock {
            cachedKey = nil
            migrationTask = nil
        }
    }
}
