import Foundation
import CryptoKit
import Security

// MARK: - 审批完整性密钥（Phase 9A）
//
// 审批摘要不能再用普通 SHA-256：低熵密码可被离线枚举反推。
// 这里使用「本地随机密钥 + HMAC-SHA256」，密钥经现有 SecretStore（AES-GCM + 0600 主密钥文件）
// 加密保存，不写入 SQLite，也不使用任何 API Key 作为密钥。
//
// 密钥不可用时（凭据库损坏/主密钥缺失）返回 nil：调用方必须拒绝需要审批的操作，
// 不允许静默降级为普通摘要。

final class AIApprovalKeyStore: @unchecked Sendable {

    static let shared = AIApprovalKeyStore()

    /// 凭据库中的账号名（与服务器密码、Provider Key 命名空间隔离）
    static let account = "ai.approval.hmac.v1"

    private let vault: SecretVault
    private let lock = NSLock()
    nonisolated(unsafe) private var cachedKey: SymmetricKey?
    nonisolated(unsafe) private var lastFailure: String?

    init(vault: SecretVault = SecretStore.shared) {
        self.vault = vault
    }

    /// 读取或首次生成审批密钥。返回 nil 表示密钥不可用。
    func signingKey() -> SymmetricKey? {
        lock.lock()
        defer { lock.unlock() }
        if let cachedKey { return cachedKey }
        if let encoded = vault.read(account: Self.account),
           let data = Data(base64Encoded: encoded),
           data.count == 32 {
            let key = SymmetricKey(data: data)
            cachedKey = key
            return key
        }
        // 全新生成 32 字节随机密钥
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            lastFailure = "密钥生成失败"
            return nil
        }
        let data = Data(bytes)
        do {
            try vault.save(data.base64EncodedString(), account: Self.account)
        } catch {
            // 不打印密钥内容；只记录失败事实
            lastFailure = "审批密钥无法保存到本地凭据库"
            NSLog("TermFlow: AI 审批密钥保存失败（不降级为普通摘要）")
            return nil
        }
        let key = SymmetricKey(data: data)
        cachedKey = key
        lastFailure = nil
        return key
    }

    var failureDescription: String? {
        lock.lock()
        defer { lock.unlock() }
        return lastFailure
    }

    // MARK: 测试支持

    func resetCacheForTesting() {
        lock.lock()
        cachedKey = nil
        lastFailure = nil
        lock.unlock()
    }

    func deleteKeyForTesting() {
        vault.delete(account: Self.account)
        resetCacheForTesting()
    }
}

enum AIApprovalDigest {

    /// 测试可注入密钥；nil 时使用生产凭据库。
    nonisolated(unsafe) static var keyProviderOverride: (() -> SymmetricKey?)?

    /// 摘要格式：16 位密钥标识 + 48 位 HMAC 十六进制（共 64 字符）。
    /// 密钥轮换后首段变化，旧审批摘要自动失效；不足 64 字符（空串）表示密钥不可用。
    static func make(toolName: String,
                     commandText: String,
                     targetConfigID: UUID,
                     connectionInstanceID: UUID?,
                     taskID: UUID,
                     stepID: UUID,
                     contextFingerprint: String = "") -> String {
        guard let key = currentKey() else { return "" }
        let payload = [
            "v2",
            toolName,
            commandText,
            targetConfigID.uuidString,
            connectionInstanceID?.uuidString ?? "-",
            taskID.uuidString,
            stepID.uuidString,
            contextFingerprint
        ].joined(separator: "\u{1F}")
        let mac = HMAC<SHA256>.authenticationCode(for: Data(payload.utf8), using: key)
        let hex = mac.map { String(format: "%02x", $0) }.joined()
        return keyIdentifier(key) + String(hex.prefix(48))
    }

    /// 当前密钥是否可用（用于网关在进入审批前快速失败）。
    static func isKeyAvailable() -> Bool {
        currentKey() != nil
    }

    static func keyIdentifier(_ key: SymmetricKey) -> String {
        let raw = key.withUnsafeBytes { Data($0) }
        let digest = SHA256.hash(data: raw)
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    private static func currentKey() -> SymmetricKey? {
        if let keyProviderOverride { return keyProviderOverride() }
        return AIApprovalKeyStore.shared.signingKey()
    }
}
