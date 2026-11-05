import Foundation
import Security
import LocalAuthentication

/// 钥匙串封装：v0.18.0 起仅作为**旧条目的迁移数据源**保留（读取/清理）；
/// 新的会话密码统一走 `SecretStore`（AES-GCM 自管加密存储，见 SecretStore.swift 头注释
/// 关于 ad-hoc 签名与钥匙串 ACL 冲突的说明）。
///
/// 账号规则："session:<uuid>" 存会话凭据（密码认证=密码，密钥认证=私钥口令）。
///
/// 历史实现（legacy 文件钥匙串 / DP + userPresence ACL 两套存储）保留供迁移与测试使用。
enum KeychainStore {
    static let service = "com.xterm.mac"

    /// Touch ID 开关的 UserDefaults 键
    /// （TerminalSettings 的 UI 绑定与本处路由共用同一常量，避免两处字符串漂移）
    static let touchIDDefaultsKey = "security.useTouchID"

    enum KeychainError: Error {
        case unexpectedStatus(OSStatus)
        case aclCreationFailed(CFError?)
    }

    /// 是否启用 Touch ID 保护（UserDefaults 持久化；写入路由到 DP+ACL，读取走 LAContext 异步验证）
    static var touchIDEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: touchIDDefaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: touchIDDefaultsKey) }
    }

    // MARK: - 基础查询

    /// 读取结果 + SecItemCopyMatching 的真实状态（诊断用，不吞错误）
    struct ReadResult {
        let secret: String?
        let status: OSStatus
    }

    /// legacy 同步读取（原始状态版）
    /// 注意：条目 ACL 拒绝时可能触发系统授权弹窗，勿在主线程调用
    static func readDetailed(account: String) -> ReadResult {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else {
            return ReadResult(secret: nil, status: status)
        }
        return ReadResult(secret: String(data: data, encoding: .utf8), status: status)
    }

    /// legacy 读取（兼容旧调用/测试）：真实状态打日志；ACL 拒绝的自愈删除
    static func read(account: String) -> String? {
        let result = readDetailed(account: account)
        if let secret = result.secret { return secret }
        switch result.status {
        case errSecItemNotFound:
            return nil
        case errSecAuthFailed, errSecInteractionNotAllowed:
            // 多为应用重新打包后代码签名变化、条目 ACL 拒绝当前构建 → 该条目读不了也改不了，
            // 删除自愈（下次保存走全新 SecItemAdd），避免"反复要求输入密码"死循环
            NSLog("XTerm 钥匙串：读取 %@ 被拒（OSStatus=%d，多为重打包后签名变化），已删除失效条目，请重新录入一次",
                  account, result.status)
            delete(account: account)
            return nil
        default:
            NSLog("XTerm 钥匙串：读取 %@ 失败 OSStatus=%d", account, result.status)
            return nil
        }
    }

    /// 条目是否存在（静默探测：跳过一切授权 UI，不触发 Touch ID / 授权弹窗，可安全在主线程调用）
    /// 「存在但静默读不了」（ACL 拒绝 / 需交互）也算存在——让连接流程继续走读取路径
    static func hasCredential(account: String) -> Bool {
        for useDP in [false, true] {
            var query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
            ]
            if useDP { query[kSecUseDataProtectionKeychain as String] = true }
            var out: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &out)
            if status == errSecSuccess { return true }
            if status == errSecAuthFailed          // -25293 ACL 拒绝
                || status == errSecInteractionNotAllowed  // -25308 需交互（Skip UI 时返回）
                || status == errSecUserCanceled {  // -128 用户取消授权
                return true
            }
        }
        return false
    }

    // MARK: - 连接流程读取（异步：Touch ID 验证在后台线程，不阻塞 UI）

    /// 按当前设置路由的异步读取（连接流程唯一入口）：
    /// - Touch ID 开 → LAContext 异步验证 + DP 条目读取
    /// - Touch ID 关 → legacy 读取（含 ACL 自愈）
    /// 本函数为 nonisolated async：方法体运行在全局并发执行器，SecItem 调用不占主线程
    static func readSecretAsync(account: String) async -> String? {
        if touchIDEnabled {
            return await readAuthenticating(account: account)
        }
        return read(account: account)
    }

    /// Touch ID 条目读取：先 LAContext 验证，再用已验证上下文查 DP 条目（不二次弹窗）
    /// DP 条目不存在时回退 legacy（开关切换前保存的旧条目 / ACL 创建失败的回退条目），
    /// 并自动迁移为 Touch ID 条目（迁移失败不丢数据，保留 legacy）
    static func readAuthenticating(account: String) async -> String? {
        let context = LAContext()
        var evaluated = false
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) {
            do {
                guard try await context.evaluatePolicy(
                    .deviceOwnerAuthentication,
                    localizedReason: "验证以读取 XTerm 保存的服务器密码"
                ) else {
                    return nil   // 验证未通过 → 上层转手动输入
                }
                evaluated = true
            } catch {
                // 用户取消 / 多次失败锁定等 → 上层转手动输入，不视为钥匙串故障
                return nil
            }
        }
        if let secret = queryDataProtection(account: account, context: evaluated ? context : nil) {
            return secret
        }
        // 旧条目在 legacy store：读取 + 自动迁移
        guard let secret = read(account: account) else { return nil }
        migrateToTouchID(secret: secret, account: account)
        return secret
    }

    /// DP 钥匙串查询（context 已验证则不再弹验证）
    private static func queryDataProtection(account: String, context: LAContext?) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseDataProtectionKeychain as String: true,
        ]
        if let context { query[kSecUseAuthenticationContext as String] = context }
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else {
            if status != errSecItemNotFound {
                NSLog("XTerm 钥匙串：DP 条目 %@ 读取失败 OSStatus=%d", account, status)
            }
            return nil
        }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - 迁移专用读取（SecretStore 旧条目搬迁；绝不删数据）

    /// 迁移专用读取（SecretStore 旧条目搬迁；绝不删数据）。
    /// v0.19.1：全部路径【静默】——DP 用已验证 context（本就静默）；legacy 读取加
    /// kSecUseAuthenticationUISkip，旧 ACL 条目读不了就返回 nil，
    /// **绝不触发系统钥匙串授权弹窗**：迁移值得搬就静默搬，搬不动就让用户
    /// 对该服务器重录一次，远好于吓人的系统授权框。
    static func readForMigration(account: String, context: LAContext?) -> String? {
        if let context, let secret = queryDataProtection(account: account, context: context) {
            return secret
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUISkip,
        ]
        var out: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        guard status == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: - 写入 / 删除

    /// 保存（先删后建）：
    /// - Touch ID 开 → DP + userPresence ACL；创建失败自动回退 legacy（不丢密码）
    /// - Touch ID 关 → legacy 条目
    static func save(_ secret: String, account: String) throws {
        delete(account: account)   // 两套存储都清，避免开关切换后两处不同步
        if touchIDEnabled {
            do {
                try addTouchIDItem(secret, account: account)
            } catch {
                NSLog("XTerm 钥匙串：创建 Touch ID 条目失败（%@），已回退为普通条目", String(describing: error))
                try addLegacyItem(secret, account: account)
            }
            return
        }
        try addLegacyItem(secret, account: account)
    }

    private static func addLegacyItem(_ secret: String, account: String) throws {
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(secret.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock,
        ]
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    /// DP 条目 + userPresence（Touch ID / 开机密码）访问控制
    private static func addTouchIDItem(_ secret: String, account: String) throws {
        var creationError: Unmanaged<CFError>?
        guard let acl = SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            [.userPresence],
            &creationError
        ) else {
            throw KeychainError.aclCreationFailed(creationError?.takeRetainedValue())
        }
        let add: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(secret.utf8),
            kSecAttrAccessControl as String: acl,
            kSecUseDataProtectionKeychain as String: true,
        ]
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
    }

    /// legacy 条目 → Touch ID 条目自动迁移；迁移失败保留 legacy（不丢密码）
    private static func migrateToTouchID(secret: String, account: String) {
        do {
            try addTouchIDItem(secret, account: account)
            deleteLegacy(account: account)
            NSLog("XTerm 钥匙串：已把 %@ 迁移为 Touch ID 条目", account)
        } catch {
            NSLog("XTerm 钥匙串：迁移 Touch ID 条目失败（%@），保留普通条目", String(describing: error))
        }
    }

    /// 删除（两套存储都清）
    static func delete(account: String) {
        deleteLegacy(account: account)
        deleteDataProtection(account: account)
    }

    private static func deleteLegacy(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    private static func deleteDataProtection(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
        ]
        SecItemDelete(query as CFDictionary)
    }

    // MARK: - 会话快捷存取

    /// 会话凭据是否存在（静默探测，不触发授权 UI）
    static func hasSessionCredential(sessionID: UUID) -> Bool {
        hasCredential(account: "session:\(sessionID.uuidString)")
    }

    /// 异步读取会话凭据（连接流程用；Touch ID 开启时先验证）
    static func readSessionSecret(sessionID: UUID) async -> String? {
        await readSecretAsync(account: "session:\(sessionID.uuidString)")
    }

    /// 同步读取会话凭据（legacy；测试与诊断用，不触发 Touch ID）
    static func sessionPassword(sessionID: UUID) -> String? {
        read(account: "session:\(sessionID.uuidString)")
    }

    static func saveSessionPassword(_ secret: String, sessionID: UUID) throws {
        try save(secret, account: "session:\(sessionID.uuidString)")
    }

    static func deleteSessionPassword(sessionID: UUID) {
        delete(account: "session:\(sessionID.uuidString)")
    }
}
