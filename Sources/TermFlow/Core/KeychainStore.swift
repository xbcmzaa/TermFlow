import Foundation
import Security
import LocalAuthentication

/// 钥匙串封装：v0.18.0 起仅作为**旧条目的迁移数据源**保留（读取/清理）；
/// 新的会话密码统一走 `SecretStore`（AES-GCM 自管加密存储，见 SecretStore.swift 头注释
/// 关于 ad-hoc 签名与钥匙串 ACL 冲突的说明）。
///
/// 账号规则："session:<uuid>" 存会话凭据（密码认证=密码，密钥认证=私钥口令）。
///
/// v0.21.0：Touch ID（DP + userPresence ACL）读写路径整体退役——生产连接流程
/// 不再触碰这些条目；本文件只保留迁移读取与测试所需的 legacy 读写/删除。
enum KeychainStore {
    static let service = "com.termflow.mac"
    /// v0.28.90：工程更名前（XTerm）的钥匙串 service——仅作旧条目迁移读取源，绝不写入
    static let legacyService = "com.xterm.mac"
    /// 查询顺序：新 → 旧（老用户升级后仍能搬走未迁移的旧条目）
    private static let services = [service, legacyService]

    enum KeychainError: Error {
        case unexpectedStatus(OSStatus)
        case aclCreationFailed(CFError?)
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
        var last = ReadResult(secret: nil, status: errSecItemNotFound)
        for service in services {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecReturnData as String: true,
                kSecMatchLimit as String: kSecMatchLimitOne,
            ]
            var out: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &out)
            if status == errSecSuccess, let data = out as? Data {
                return ReadResult(secret: String(data: data, encoding: .utf8), status: status)
            }
            last = ReadResult(secret: nil, status: status)
        }
        return last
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
            NSLog("TermFlow 钥匙串：读取 %@ 被拒（OSStatus=%d，多为重打包后签名变化），已删除失效条目，请重新录入一次",
                  account, result.status)
            delete(account: account)
            return nil
        default:
            NSLog("TermFlow 钥匙串：读取 %@ 失败 OSStatus=%d", account, result.status)
            return nil
        }
    }

    /// 条目是否存在（静默探测：跳过一切授权 UI，不触发 Touch ID / 授权弹窗，可安全在主线程调用）
    /// 「存在但静默读不了」（ACL 拒绝 / 需交互）也算存在——让连接流程继续走读取路径
    static func hasCredential(account: String) -> Bool {
        for service in services {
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
        }
        return false
    }

    // MARK: - 迁移专用读取（SecretStore 旧条目搬迁；绝不删数据）

    /// 迁移专用读取（SecretStore 旧条目搬迁；绝不删数据）。
    /// v0.21.0：不再有 Touch ID context 场景，legacy 静默读取（kSecUseAuthenticationUISkip），
    /// 旧 ACL 条目读不了就返回 nil，**绝不触发系统钥匙串授权弹窗**——搬不动就让用户
    /// 对该服务器重录一次，远好于吓人的系统授权框。保留 LAContext 参数兼容注入签名。
    static func readForMigration(account: String, context: LAContext?) -> String? {
        _ = context   // v0.21.0 起恒为 nil（Touch ID 体系退役）

        for service in services {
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
            guard status == errSecSuccess, let data = out as? Data else { continue }
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    // MARK: - 写入 / 删除

    /// 保存（先删后建，legacy 条目；v0.21.0 起仅测试/迁移自检用——
    /// 生产路径密码统一走 SecretStore 加密库）
    static func save(_ secret: String, account: String) throws {
        delete(account: account)   // legacy + DP 两套存储都清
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

    /// 删除（两套存储都清）
    static func delete(account: String) {
        deleteLegacy(account: account)
        deleteDataProtection(account: account)
    }

    private static func deleteLegacy(account: String) {
        for service in services {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
            ]
            SecItemDelete(query as CFDictionary)
        }
    }

    private static func deleteDataProtection(account: String) {
        for service in services {
            let query: [String: Any] = [
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: service,
                kSecAttrAccount as String: account,
                kSecUseDataProtectionKeychain as String: true,
            ]
            SecItemDelete(query as CFDictionary)
        }
    }

    // MARK: - 会话快捷存取

    /// 会话凭据是否存在（静默探测，不触发授权 UI）
    static func hasSessionCredential(sessionID: UUID) -> Bool {
        hasCredential(account: "session:\(sessionID.uuidString)")
    }

    /// 同步读取会话凭据（legacy；测试与诊断用）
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
