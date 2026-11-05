import Foundation
import CryptoKit
import Security
import LocalAuthentication

// MARK: - 自管加密凭据存储（v0.18.0）
//
// 设计背景（替代"每条密码一个钥匙串条目"）：
// TermFlow 是 ad-hoc 签名，每次重新打包签名指纹都变；macOS 钥匙串条目的访问授权（ACL）
// 绑定签名——旧条目对新构建不再受信：Touch ID 条目（userPresence ACL）读取退化成
// "输 Mac 登录密码"的系统授权框，读取失败又被连接流程当成"没存密码"弹凭据输入框，
// 造成 Touch ID + 系统密码框 + 凭据重录的连环弹。
//
// 新结构：
// - 主密钥：32 字节随机，legacy 钥匙串**单一条目**（无 Touch ID ACL）。
//   同一构建内零弹窗（内存缓存）；换新版本后首次读取最多弹一次"始终允许"，
//   之后整个版本周期静默——把"N 条密码 × 每版本 N 次授权"收敛为"1 把密钥 × 1 次"。
// - 密码库：[账号: 明文] JSON 经 AES-GCM（CryptoKit）加密后存 UserDefaults；
//   账号名单（非机密）明文随库存放——hasCredential 判断零钥匙串访问、零弹窗。
// - Touch ID：读取前的显式 LAContext 验证（不依赖钥匙串 ACL，签名变化完全不影响）；
//   验证通过后 5 分钟内免重复（分屏/重连/多跳板不连环弹）；无生物识别硬件不阻断。
// - 迁移：首次连接前一次性把旧钥匙串条目搬入加密库；读不到的保留原条目，绝不删数据。
//
// v0.19.1（弹窗战役终章）：**任何路径都不触发系统钥匙串授权框**——
// 旧条目（legacy ACL / v1 主密钥）读取一律 kSecUseAuthenticationUISkip 静默尝试，
// 读不了就按“该密码需重录一次”处理（远好于吓人的系统授权框）；迁移被用户拒绝
// 即置标记终局（不再每次连接重弹 Touch ID）。连接一台服务器的弹窗上限：
// Touch ID 开=一次 Touch ID；关=零；库缺密码时再加一次服务器密码输入框。

/// Touch ID 开关的 UserDefaults 键（TerminalSettings 的 UI 绑定与此处共用，避免两处字符串漂移）
enum SecretStore {
    static let touchIDDefaultsKey = "security.useTouchID"

    /// App 全局实例（主密钥在 com.xterm.mac 服务下；库与迁移标记在 UserDefaults.standard）
    static let shared = SecretVault(defaults: .standard, keychainService: KeychainStore.service)

    static func sessionAccount(_ sessionID: UUID) -> String {
        "session:\(sessionID.uuidString)"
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

    enum VaultError: Error {
        case keychain(OSStatus)
    }

    /// Touch ID 门控结果（注入式，测试可替换）
    enum AuthOutcome {
        /// 验证通过（携带可复用的已验证 LAContext，用于旧 DP 条目迁移）
        case authenticated(LAContext)
        /// 无法验证（无生物识别硬件 / 策略不可用）→ 放行，与旧版行为一致
        case bypassed
        /// 用户取消 / 验证失败 → 拒绝（上层转手动输入）
        case denied
    }

    typealias Authenticator = @Sendable () async -> AuthOutcome

    /// 默认门控：Touch ID / 开机密码（biometry 不可用时放行）
    static let systemAuthenticator: Authenticator = {
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else {
            return .bypassed
        }
        do {
            guard try await context.evaluatePolicy(
                .deviceOwnerAuthentication,
                localizedReason: "验证以读取 TermFlow 保存的服务器密码") else {
                return .denied
            }
            return .authenticated(context)
        } catch {
            return .denied
        }
    }

    /// 主密钥条目（v2）：创建时带「任何应用可读」的宽松授权（SecAccess 信任任意应用），
    /// 彻底与代码签名脱钩——任何构建、任何版本直接可读，**零授权弹窗**。
    /// （v0.18.0–0.18.2 之前的条目绑定签名，ad-hoc 重新打包后每次都要“始终允许”，已被本方案替代）
    static let masterAccount = "termflow.master-key.v2"
    /// 旧版主密钥条目（默认 ACL）：仅用于一次性采纳旧密钥；采纳后新条目写回 v2
    static let legacyMasterAccount = "termflow.master-key.v1"
    private static let vaultDefaultsKey = "termflow.secrets.v2"
    private static let migratedDefaultsKey = "termflow.secrets.migrated.v1"
    /// Touch ID 验证有效期（窗口内分屏/重连免重复验证）
    private static let biometricWindow: TimeInterval = 300

    let defaults: UserDefaults
    private let keychainService: String
    private var authenticator: Authenticator

    private let lock = NSLock()
    private var cachedKey: SymmetricKey?
    private var biometricValidUntil: Date?
    nonisolated(unsafe) private var migrationTask: Task<Void, Never>?

    /// 密码库信封：账号名单（明文，判断"是否已存"用）+ AES-GCM 封装数据
    private struct Envelope: Codable {
        var accounts: [String]
        var sealed: Data
    }

    init(defaults: UserDefaults,
         keychainService: String,
         authenticator: @escaping Authenticator = SecretVault.systemAuthenticator) {
        self.defaults = defaults
        self.keychainService = keychainService
        self.authenticator = authenticator
    }

    // MARK: 锁封装（Swift 6 禁止 async 上下文直接调用 NSLock，统一走同步包装）

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func lockedAuthenticatorAndValidity() -> (authenticator: Authenticator, validUntil: Date?) {
        withLock { (authenticator, biometricValidUntil) }
    }

    private func lockedMarkBiometricValidated() {
        withLock { biometricValidUntil = Date().addingTimeInterval(Self.biometricWindow) }
    }

    // MARK: Touch ID 开关

    var touchIDEnabled: Bool {
        defaults.bool(forKey: SecretStore.touchIDDefaultsKey)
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
                return secretsDictLocked(key: key)[account]
            }
        } catch {
            NSLog("TermFlow 凭据库：读取 %@ 失败（主密钥不可用）：%@",
                  account, String(describing: error))
            return nil
        }
    }

    /// 保存（加密整库重写；主密钥缓存未命中时会同步访问钥匙串）
    func save(_ secret: String, account: String) throws {
        try withLock {
            let key = try loadOrCreateMasterKeyLocked()
            var dict = secretsDictLocked(key: key)
            dict[account] = secret
            writeSecretsLocked(dict, key: key)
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
                var dict = secretsDictLocked(key: key)
                guard dict.removeValue(forKey: account) != nil else { return }
                writeSecretsLocked(dict, key: key)
            }
        } catch {
            NSLog("TermFlow 凭据库：删除 %@ 失败：%@", account, String(describing: error))
        }
    }

    /// 连接流程唯一读取入口：Touch ID 开启时先验证（5 分钟窗口），再解密。
    /// nonisolated async → 全局执行器运行，钥匙串与解密不占主线程。
    nonisolated func readSecretAsync(account: String) async -> String? {
        if touchIDEnabled {
            let authenticated = await authenticateIfNeeded()
            if !authenticated { return nil }
        }
        return read(account: account)
    }

    /// 后台加载/创建主密钥（预热用）
    nonisolated func loadMasterKeyOffMainAsync() async throws {
        try withLock {
            _ = try loadOrCreateMasterKeyLocked()
        }
    }

    // MARK: Touch ID 门控

    private func authenticateIfNeeded() async -> Bool {
        let (authenticator, validUntil) = lockedAuthenticatorAndValidity()
        if let validUntil, Date() < validUntil { return true }
        switch await authenticator() {
        case .authenticated:
            lockedMarkBiometricValidated()
            return true
        case .bypassed:
            return true
        case .denied:
            return false
        }
    }

    // MARK: 旧钥匙串迁移（一次性）

    /// 把旧 KeychainStore 条目搬入加密库（幂等；`legacyReader` 可注入以便测试）。
    /// - Touch ID 开启且有待迁移条目：先验证一次，用已验证 context 读旧 DP 条目（不逐条弹）；
    ///   用户取消验证 → 本次跳过（条目保留），下次连接再试
    /// - 读取失败的条目**原样保留**（绝不删数据）；迁移成功后尽力清理旧条目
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
        var context: LAContext? = nil
        if touchIDEnabled {
            let (authenticator, _) = lockedAuthenticatorAndValidity()
            switch await authenticator() {
            case .authenticated(let ctx):
                context = ctx
                lockedMarkBiometricValidated()
            case .bypassed:
                break
            case .denied:
                // v0.19.1：拒绝即终局——置迁移标记，不再每次连接重弹 Touch ID。
                // 旧条目原样保留（绝不删）；用户需要时对该服务器重录一次即可
                defaults.set(true, forKey: Self.migratedDefaultsKey)
                return
            }
        }
        var moved: [String: String] = [:]
        for account in candidates {
            if let secret = legacyReader(account, context), !secret.isEmpty {
                moved[account] = secret
            }
        }
        if !moved.isEmpty {
            do {
                try mergeIntoVault(moved)
                NSLog("TermFlow 凭据库：已迁移 %d 条旧钥匙串密码", moved.count)
            } catch {
                NSLog("TermFlow 凭据库：迁移写入失败（旧条目保留）：%@",
                      String(describing: error))
            }
        }
        defaults.set(true, forKey: Self.migratedDefaultsKey)
        // 尽力清理已迁移的旧条目（删不掉就留着，此后不再使用）
        for account in moved.keys {
            KeychainStore.delete(account: account)
        }
    }

    /// 单飞迁移（并发连接只跑一次；被拒绝时清空任务，下次连接重试）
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
        // 完成后清空单飞任务。被拒绝（标记未置位）时下次连接会重建任务重试；
        // 清空/重建的窄窗内极端并发只会造成重复读源（幂等、写库有锁），无副作用
        withLock { migrationTask = nil }
    }

    private func mergeIntoVault(_ items: [String: String]) throws {
        try withLock {
            let key = try loadOrCreateMasterKeyLocked()
            var dict = secretsDictLocked(key: key)
            for (account, secret) in items {
                dict[account] = secret
            }
            writeSecretsLocked(dict, key: key)
        }
    }

    // MARK: - 内部（调用方持锁）

    private func loadOrCreateMasterKeyLocked() throws -> SymmetricKey {
        if let cachedKey { return cachedKey }
        // 1) v2 条目（宽松 ACL）：任何构建直接可读，零弹窗
        if let v2 = readMasterItemLocked(account: Self.masterAccount) {
            guard v2.count == 32 else {
                // v2 损坏：宽松 ACL 条目可直接删除重建（旧库数据本就解不开，按空库自愈）
                NSLog("TermFlow 凭据库：主密钥条目长度异常（%d 字节），已重建", v2.count)
                deleteMasterItemLocked(account: Self.masterAccount)
                let key = SymmetricKey(size: .bits256)
                try addMasterItemLocked(data: key.withUnsafeBytes { Data($0) },
                                        account: Self.masterAccount)
                cachedKey = key
                return key
            }
            let key = SymmetricKey(data: v2)
            cachedKey = key
            return key
        }
        // 2) 旧 v1 条目：一次性采纳（v0.19.1 起静默尝试——默认 ACL 条目换签名后
        //    读不了也不弹系统授权框，直接走全新密钥，旧密码重录一次即可）；
        //    读得到则用同一把密钥字节写入 v2 宽松条目，旧密码无需重录
        if let v1 = readMasterItemLocked(account: Self.legacyMasterAccount) {
            if v1.count == 32 {
                do {
                    try addMasterItemLocked(data: v1, account: Self.masterAccount)
                    NSLog("TermFlow 凭据库：已把旧主密钥升级为宽松授权条目，今后换版本不再弹钥匙串授权")
                } catch {
                    NSLog("TermFlow 凭据库：主密钥 v2 写入失败（本次沿用旧条目）：%@",
                          String(describing: error))
                }
                let key = SymmetricKey(data: v1)
                cachedKey = key
                return key
            }
            NSLog("TermFlow 凭据库：旧主密钥条目异常（%d 字节），已换用新密钥，旧密码需重新录入一次", v1.count)
        }
        // 3) 全新密钥（首次使用 / 旧条目不可读时的自愈重建）
        let key = SymmetricKey(size: .bits256)
        try addMasterItemLocked(data: key.withUnsafeBytes { Data($0) },
                                account: Self.masterAccount)
        cachedKey = key
        return key
    }

    /// 读取主密钥条目原始字节（未找到 / 需授权时返回 nil，**绝不弹系统授权框**：
    /// v0.19.1 起 v1 采纳读取静默化——默认 ACL 条目换签名后读不了就走全新密钥路径）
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

    /// 写入主密钥条目：优先「任何应用可读」的宽松授权（与签名脱钩，任何构建零弹窗）。
    /// v0.19.1：宽松条目创建失败时【真正回退】普通条目（此前只打日志仍 throw，
    /// 导致 v2 永远写不进去 → 每次启动重读 v1 → 反复弹系统授权框）
    private func addMasterItemLocked(data: Data, account: String) throws {
        if let access = Self.anyApplicationAccess() {
            let add: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: keychainService,
                kSecAttrAccount as String: account,
                kSecValueData as String: data,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                kSecAttrAccess as String: access,
            ]
            let status = SecItemAdd(add as CFDictionary, nil)
            if status == errSecSuccess { return }
            NSLog("TermFlow 凭据库：宽松授权条目创建失败 OSStatus=%d，改用普通条目", status)
        } else {
            NSLog("TermFlow 凭据库：无法构造宽松授权（SecAccess），使用普通条目")
        }
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw VaultError.keychain(status) }
    }

    /// 构造「信任任何应用」的钥匙串授权（SecTrustedApplication path=nil 即任意应用）
    private static func anyApplicationAccess() -> SecAccess? {
        var app: SecTrustedApplication?
        guard SecTrustedApplicationCreateFromPath(nil, &app) == errSecSuccess, let app else {
            return nil
        }
        var accessRef: SecAccess?
        let status = SecAccessCreate("TermFlow 主密钥" as CFString,
                                     [app] as CFArray,
                                     &accessRef)
        guard status == errSecSuccess, let access = accessRef else {
            return nil
        }
        return access
    }

    private func envelope() -> Envelope? {
        guard let data = defaults.data(forKey: Self.vaultDefaultsKey) else { return nil }
        return try? JSONDecoder().decode(Envelope.self, from: data)
    }

    private func secretsDictLocked(key: SymmetricKey) -> [String: String] {
        guard let env = envelope(), !env.sealed.isEmpty else { return [:] }
        do {
            let box = try AES.GCM.SealedBox(combined: env.sealed)
            let plain = try AES.GCM.open(box, using: key)
            return (try? JSONDecoder().decode([String: String].self, from: plain)) ?? [:]
        } catch {
            NSLog("TermFlow 凭据库：解密失败（主密钥更换或数据损坏）——按空库处理，请重新录入一次密码")
            return [:]
        }
    }

    private func writeSecretsLocked(_ dict: [String: String], key: SymmetricKey) {
        guard !dict.isEmpty else {
            defaults.removeObject(forKey: Self.vaultDefaultsKey)
            return
        }
        guard let plain = try? JSONEncoder().encode(dict),
              let sealed = try? AES.GCM.seal(plain, using: key).combined else {
            NSLog("TermFlow 凭据库：加密写入失败")
            return
        }
        let env = Envelope(accounts: dict.keys.sorted(), sealed: sealed)
        guard let data = try? JSONEncoder().encode(env) else {
            NSLog("TermFlow 凭据库：信封编码失败")
            return
        }
        defaults.set(data, forKey: Self.vaultDefaultsKey)
    }

    // MARK: 测试支持

    /// 替换 Touch ID 门控验证器（测试注入，不碰真实硬件）
    func overrideAuthenticatorForTesting(_ replacement: @escaping Authenticator) {
        withLock { authenticator = replacement }
    }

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

    /// 删除主密钥条目（测试清理用，新旧账号都清）
    func deleteMasterKeyForTesting() {
        deleteMasterItemLocked(account: Self.masterAccount)
        deleteMasterItemLocked(account: Self.legacyMasterAccount)
        withLock {
            cachedKey = nil
            biometricValidUntil = nil
            migrationTask = nil
        }
    }
}
