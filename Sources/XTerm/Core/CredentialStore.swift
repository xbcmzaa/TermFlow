import Foundation

// MARK: - 凭据存储统一抽象（RDP 认证改造 P0 引入）
//
// 产品决策（2026-11-09 确认）：维持现有 SecretStore（自管 AES-GCM 加密库）作为
// 实现，**不迁移 macOS Keychain**——ad-hoc 签名环境下钥匙串条目 ACL 会反复触发
// 系统授权弹窗（演进史见 SecretStore.swift 头注释），无必要为统一技术形式重新
// 引入已解决的用户体验问题。
//
// 本协议存在的意义：RDP 等业务代码面向抽象编程（sessionID 语义：凭据与服务器
// 连接配置的稳定 UUID 关联，非 IP）——未来更换存储后端（如正式签名后回 Keychain）
// 时仅需提供新的实现，不动业务逻辑。

protocol CredentialStoring: AnyObject, Sendable {
    /// 该会话是否已保存凭据（静默探测，零 IO 弹窗）
    func hasCredential(sessionID: UUID) -> Bool
    /// 读取凭据（异步；主密钥加载与解密不占主线程）
    func readCredential(sessionID: UUID) async -> String?
    /// 保存凭据（P0 沿用"输入即保存"；P1 原生认证卡提供"记住凭据"开关）
    func saveCredential(_ secret: String, sessionID: UUID) async throws
    /// 删除该会话凭据
    func deleteCredential(sessionID: UUID)
}

// MARK: - 当前实现：SecretVault（SecretStore.swift）

extension SecretVault: CredentialStoring {
    func hasCredential(sessionID: UUID) -> Bool {
        has(account: SecretStore.sessionAccount(sessionID))
    }

    func readCredential(sessionID: UUID) async -> String? {
        await readSecretAsync(account: SecretStore.sessionAccount(sessionID))
    }

    func saveCredential(_ secret: String, sessionID: UUID) async throws {
        try await saveAsync(secret, account: SecretStore.sessionAccount(sessionID))
    }

    func deleteCredential(sessionID: UUID) {
        delete(account: SecretStore.sessionAccount(sessionID))
    }
}
