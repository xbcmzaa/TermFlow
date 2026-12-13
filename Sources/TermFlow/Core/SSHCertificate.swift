import Foundation
import NIOCore
import NIOSSH
import Crypto

// MARK: - TF-OPS-WORKBENCH-02 §5.3：OpenSSH 证书解析
//
// OpenSSH 证书（`id_ed25519-cert.pub`）本质上是「公钥 + CA 用 CA 私钥做的签名」，
// 线上格式见 PROTOCOL.certkeys。NIO SSH 0.3.7 已内置解析能力
// （`NIOSSHCertifiedPublicKey`），本文件只做：
//
// 1. 把证书文本 / wire blob 解析成可展示的元数据（CA、KeyID、主体、有效期）；
// 2. 校验使用前提：类型必须是 user 证书、未过期、证书内公钥与所选私钥匹配；
// 3. 计算 CA 与证书公钥的 SHA256 指纹（与 ssh-keygen -Lf 展示一致）。
//
// 这里 **不做** CA 信任判断：客户端不需要验证服务器信任哪些 CA —— 那是服务器
// 的策略。客户端的责任是「不要把过期或与私钥不匹配的证书发出去」。

enum OpenSSHCertificateError: LocalizedError, Equatable {
    case invalidCertificate(String)
    case notAUserCertificate
    case expired(String)
    case notYetValid(String)
    case keyMismatch

    var errorDescription: String? {
        switch self {
        case .invalidCertificate(let reason):
            return "证书解析失败：\(reason)"
        case .notAUserCertificate:
            return "该证书不是用户证书（user certificate），不能用于登录"
        case .expired(let detail):
            return "证书已过期（\(detail)）"
        case .notYetValid(let detail):
            return "证书尚未生效（\(detail)）"
        case .keyMismatch:
            return "证书中的公钥与所选私钥不匹配，无法用该私钥签出有效签名"
        }
    }
}

/// 证书的只读元数据。
/// - Note: 不声明 `Sendable` —— 内含的 `NIOSSHCertifiedPublicKey` 是 class-backed
///   引用类型且未标注 Sendable。该类型只在建连线程内构造并使用，不跨 actor 传递。
struct OpenSSHCertificateInfo {
    /// 证书类型名，如 `ssh-ed25519-cert-v01@openssh.com`。
    let algorithm: String
    /// 内层公钥算法，如 `ssh-ed25519`。
    let baseAlgorithm: String
    let keyID: String
    let principals: [String]
    let validAfter: Date
    let validBefore: Date
    let caFingerprintSHA256: String
    let caPublicKeyText: String
    let publicKeyFingerprintSHA256: String
    let serial: UInt64
    /// 证书内公钥的完整 wire blob（用于与私钥公钥比较、展示）。
    let publicKeyText: String

    /// 解析出的 NIO 证书对象（构造认证 offer 时使用）。
    let certificate: NIOSSHCertifiedPublicKey

    // MARK: 展示

    var validityLabel: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.timeZone = .current
        return "\(formatter.string(from: validAfter)) → \(formatter.string(from: validBefore))"
    }

    var principalsLabel: String {
        principals.isEmpty ? "（不限主体）" : principals.joined(separator: ", ")
    }

    func isExpired(now: Date = Date()) -> Bool {
        validBefore <= now
    }

    func isNotYetValid(now: Date = Date()) -> Bool {
        validAfter > now
    }

    /// 使用前校验：类型、有效期、与私钥匹配。
    func validate(privateKey: NIOSSHPrivateKey, now: Date = Date()) throws {
        guard certificate.type == .user else {
            throw OpenSSHCertificateError.notAUserCertificate
        }
        if isNotYetValid(now: now) {
            throw OpenSSHCertificateError.notYetValid(validityLabel)
        }
        if isExpired(now: now) {
            throw OpenSSHCertificateError.expired(validityLabel)
        }
        guard certificate.key == privateKey.publicKey else {
            throw OpenSSHCertificateError.keyMismatch
        }
    }
}

enum OpenSSHCertificate {

    /// 从 base64 wire blob 解析（ssh-agent 身份使用）。
    static func parse(blob: Data) throws -> NIOSSHCertifiedPublicKey {
        guard let algorithm = SSHWireString.readString(from: blob).value,
              let algorithmName = String(data: algorithm, encoding: .utf8),
              algorithmName.hasSuffix("-cert-v01@openssh.com") else {
            throw OpenSSHCertificateError.invalidCertificate("缺少证书类型标识")
        }
        let text = "\(algorithmName) \(blob.base64EncodedString())"
        return try parse(text: text).certificate
    }

    /// 从 `ssh-ed25519-cert-v01@openssh.com AAAA... comment` 文本解析。
    static func parse(text: String) throws -> OpenSSHCertificateInfo {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw OpenSSHCertificateError.invalidCertificate("内容为空")
        }
        let parts = trimmed.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            throw OpenSSHCertificateError.invalidCertificate("不是合法的 OpenSSH 证书行")
        }
        let algorithm = String(parts[0])
        guard algorithm.hasSuffix("-cert-v01@openssh.com") else {
            throw OpenSSHCertificateError.invalidCertificate("类型 \(algorithm) 不是证书")
        }
        let encoded = String(parts[1])
        guard let blob = Data(base64Encoded: encoded) else {
            throw OpenSSHCertificateError.invalidCertificate("base64 解码失败")
        }

        let publicKey: NIOSSHPublicKey
        do {
            publicKey = try NIOSSHPublicKey(openSSHPublicKey: trimmed)
        } catch {
            throw OpenSSHCertificateError.invalidCertificate(error.localizedDescription)
        }
        guard let certificate = NIOSSHCertifiedPublicKey(publicKey) else {
            throw OpenSSHCertificateError.invalidCertificate("不是可识别的证书结构")
        }

        let caBlob = wireBlob(for: certificate.signatureKey)
        let caAlgorithm = SSHWireString.readString(from: caBlob).value
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let keyBlob = wireBlob(for: certificate.key)
        let baseAlgorithm = SSHWireString.readString(from: keyBlob).value
            .flatMap { String(data: $0, encoding: .utf8) } ?? ""

        return OpenSSHCertificateInfo(
            algorithm: algorithm,
            baseAlgorithm: baseAlgorithm,
            keyID: certificate.keyID,
            principals: certificate.validPrincipals,
            validAfter: Date(timeIntervalSince1970: TimeInterval(certificate.validAfter)),
            validBefore: Date(timeIntervalSince1970: TimeInterval(certificate.validBefore)),
            caFingerprintSHA256: SSHPublicKeyFormatter.fingerprintSHA256(forPublicKeyBlob: caBlob),
            caPublicKeyText: caAlgorithm.isEmpty
                ? caBlob.base64EncodedString()
                : "\(caAlgorithm) \(caBlob.base64EncodedString())",
            publicKeyFingerprintSHA256: SSHPublicKeyFormatter.fingerprintSHA256(forPublicKeyBlob: keyBlob),
            serial: certificate.serial,
            publicKeyText: baseAlgorithm.isEmpty
                ? keyBlob.base64EncodedString()
                : "\(baseAlgorithm) \(keyBlob.base64EncodedString())",
            certificate: certificate
        )
    }

    /// 公钥的完整 wire blob（`string(type) || key material`）。
    static func wireBlob(for key: NIOSSHPublicKey) -> Data {
        var buffer = ByteBufferAllocator().buffer(capacity: 512)
        key.write(to: &buffer)
        return Data(buffer.readableBytesView)
    }

    /// 证书是否可用于当前主体名（仅用于界面提示；最终由服务器裁决）。
    static func isUsableBy(principal: String, info: OpenSSHCertificateInfo) -> Bool {
        info.principals.isEmpty || info.principals.contains(principal)
    }
}
