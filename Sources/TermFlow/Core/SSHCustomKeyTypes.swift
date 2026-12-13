import Foundation
import NIOCore
// NIOSSH 0.3.7 / Citadel 0.12 尚未标注 Swift 6 并发（`NIOSSHUserAuthenticationOffer`
// 等类型不是 Sendable）。用 `@preconcurrency` 把这类诊断降级为警告，
// 而不是在本进程里伪造 Sendable 一致性。
@preconcurrency import NIOSSH
@preconcurrency import Citadel

// MARK: - TF-OPS-WORKBENCH-02 §5.2：NIO SSH 自定义密钥实现
//
// NIO SSH 0.3.7 的 `NIOSSHPrivateKey` 只内置 ed25519 / ECDSA / SecureEnclave，
// 没有 ssh-agent。但它公开了三个扩展点：
//
//   `NIOSSHPrivateKeyProtocol` / `NIOSSHPublicKeyProtocol` / `NIOSSHSignatureProtocol`
//
// 因此可以把「签名交给 agent 完成」表达成一颗正常的私钥。关键约束：
//
// - `publicKeyPrefix` 与 `signaturePrefix` 都是 **静态** 属性，所以每种算法
//   必须对应一个独立类型 —— 用 phantom tag 参数化，避免出现第二套密钥系统。
// - NIO 写用户认证请求时是 `string(keyPrefix) + key.write(to:)`，因此
//   `write(to:)` 里必须自己写「长度前缀 + 密钥材料」，与 OpenSSH wire 格式一致。
// - 证书身份的 pkalg 是 `*-cert-v01@openssh.com`，但签名算法是内层算法，
//   所以 tag 把 `publicKeyPrefix` 和 `signaturePrefix` 分开。

/// 一种 SSH 公钥/签名算法在 NIO 侧需要的两个名字。
protocol SSHKnownKeyTag {
    /// 用户认证请求里的 `public key algorithm name`（`ssh-ed25519` / `*-cert-v01@openssh.com`）。
    static var publicKeyPrefix: String { get }
    /// 签名 blob 首段的算法名（证书身份时为内层算法）。
    static var signaturePrefix: String { get }
}

/// agent 支持的全部算法标签。
enum SSHAgentKeyTags {

    struct Ed25519: SSHKnownKeyTag {
        static let publicKeyPrefix = "ssh-ed25519"
        static let signaturePrefix = "ssh-ed25519"
    }

    struct EcdsaP256: SSHKnownKeyTag {
        static let publicKeyPrefix = "ecdsa-sha2-nistp256"
        static let signaturePrefix = "ecdsa-sha2-nistp256"
    }

    struct EcdsaP384: SSHKnownKeyTag {
        static let publicKeyPrefix = "ecdsa-sha2-nistp384"
        static let signaturePrefix = "ecdsa-sha2-nistp384"
    }

    struct EcdsaP521: SSHKnownKeyTag {
        static let publicKeyPrefix = "ecdsa-sha2-nistp521"
        static let signaturePrefix = "ecdsa-sha2-nistp521"
    }

    struct Ed25519Certificate: SSHKnownKeyTag {
        static let publicKeyPrefix = "ssh-ed25519-cert-v01@openssh.com"
        static let signaturePrefix = "ssh-ed25519"
    }

    struct EcdsaP256Certificate: SSHKnownKeyTag {
        static let publicKeyPrefix = "ecdsa-sha2-nistp256-cert-v01@openssh.com"
        static let signaturePrefix = "ecdsa-sha2-nistp256"
    }

    struct EcdsaP384Certificate: SSHKnownKeyTag {
        static let publicKeyPrefix = "ecdsa-sha2-nistp384-cert-v01@openssh.com"
        static let signaturePrefix = "ecdsa-sha2-nistp384"
    }

    struct EcdsaP521Certificate: SSHKnownKeyTag {
        static let publicKeyPrefix = "ecdsa-sha2-nistp521-cert-v01@openssh.com"
        static let signaturePrefix = "ecdsa-sha2-nistp521"
    }

    /// 算法名 → 标签类型（仅用于「是否支持」判断，实例化在工厂里按类型展开）。
    static func tag(for algorithm: String) -> SSHKnownKeyTag.Type? {
        switch algorithm {
        case Ed25519.publicKeyPrefix: return Ed25519.self
        case EcdsaP256.publicKeyPrefix: return EcdsaP256.self
        case EcdsaP384.publicKeyPrefix: return EcdsaP384.self
        case EcdsaP521.publicKeyPrefix: return EcdsaP521.self
        case Ed25519Certificate.publicKeyPrefix: return Ed25519Certificate.self
        case EcdsaP256Certificate.publicKeyPrefix: return EcdsaP256Certificate.self
        case EcdsaP384Certificate.publicKeyPrefix: return EcdsaP384Certificate.self
        case EcdsaP521Certificate.publicKeyPrefix: return EcdsaP521Certificate.self
        default: return nil
        }
    }

    /// 算法名的友好展示。
    static func label(for algorithm: String) -> String {
        switch algorithm {
        case Ed25519.publicKeyPrefix: return "Ed25519"
        case EcdsaP256.publicKeyPrefix: return "ECDSA P-256"
        case EcdsaP384.publicKeyPrefix: return "ECDSA P-384"
        case EcdsaP521.publicKeyPrefix: return "ECDSA P-521"
        case Ed25519Certificate.publicKeyPrefix: return "Ed25519 证书"
        case EcdsaP256Certificate.publicKeyPrefix: return "ECDSA P-256 证书"
        case EcdsaP384Certificate.publicKeyPrefix: return "ECDSA P-384 证书"
        case EcdsaP521Certificate.publicKeyPrefix: return "ECDSA P-521 证书"
        default: return algorithm.isEmpty ? "未知算法" : algorithm
        }
    }
}

// MARK: - 公钥

/// 只携带 wire 公钥材料（不含算法名）的 NIO 公钥。
struct SSHAgentPublicKey<Tag: SSHKnownKeyTag>: NIOSSHPublicKeyProtocol {
    static var publicKeyPrefix: String { Tag.publicKeyPrefix }

    /// 完整 OpenSSH blob 去掉首段算法名之后的字节。
    let keyMaterial: Data

    var rawRepresentation: Data { keyMaterial }

    func isValidSignature<D: DataProtocol>(_ signature: NIOSSHSignatureProtocol, for data: D) -> Bool {
        // 客户端只负责用私钥签名；验证由服务器完成。这里不做本地验签，
        // 避免用「永远返回 true」伪装成验证通过。
        false
    }

    func write(to buffer: inout ByteBuffer) -> Int {
        // `keyMaterial` 是「完整 blob 去掉首段算法名」的字节，内部已包含各字段自己的
        // 长度前缀；NIO 的 `writeSSHHostKey` 只负责写 `string(publicKeyPrefix)`，
        // 所以这里必须原样追加，不能再包一层长度。
        buffer.writeBytes(keyMaterial)
    }

    static func read(from buffer: inout ByteBuffer) throws -> SSHAgentPublicKey<Tag> {
        guard let bytes = buffer.readBytes(length: buffer.readableBytes) else {
            throw SSHAgentError.protocolError("公钥材料编码非法")
        }
        return SSHAgentPublicKey<Tag>(keyMaterial: Data(bytes))
    }
}

// MARK: - 签名

/// agent 产出的签名在 NIO 侧的表示。
struct SSHAgentSignatureBlob<Tag: SSHKnownKeyTag>: NIOSSHSignatureProtocol {
    static var signaturePrefix: String { Tag.signaturePrefix }

    /// agent 返回的签名字节，已去掉首段算法名；内部保留自己的长度前缀。
    let rawRepresentation: Data

    func write(to buffer: inout ByteBuffer) -> Int {
        // 与公钥同理：NIO 的 `writeSSHSignature` 只写 `string(signaturePrefix)`，
        // 因此这里原样追加 `rawRepresentation`（其中已含 `string(innerSignature)` 的长度）。
        buffer.writeBytes(rawRepresentation)
    }

    static func read(from buffer: inout ByteBuffer) throws -> SSHAgentSignatureBlob<Tag> {
        guard let bytes = buffer.readBytes(length: buffer.readableBytes) else {
            throw SSHAgentError.protocolError("签名字节编码非法")
        }
        return SSHAgentSignatureBlob<Tag>(rawRepresentation: Data(bytes))
    }
}

// MARK: - 私钥（签名转发到 agent）

/// 把签名请求转发给 ssh-agent 的私钥实现；进程内不持有任何私钥材料。
struct SSHAgentPrivateKey<Tag: SSHKnownKeyTag>: NIOSSHPrivateKeyProtocol {
    static var keyPrefix: String { Tag.publicKeyPrefix }

    let publicKey: NIOSSHPublicKeyProtocol
    /// 输入是待签名的完整 payload，输出 agent 返回的算法名与内层签名。
    let signer: @Sendable (Data) throws -> SSHAgentSignature

    func signature<D: DataProtocol>(for data: D) throws -> NIOSSHSignatureProtocol {
        let payload = Data(data)
        let result = try signer(payload)
        // agent 可能返回与预期不同的算法（例如 RSA 身份返回 rsa-sha2-256）。
        // 这种不一致必须在握手前就报出来，而不是让服务器以「签名无效」拒绝。
        guard result.algorithm == Tag.signaturePrefix else {
            throw SSHAgentError.protocolError(
                "agent 返回的签名算法为 \(result.algorithm)，与预期的 \(Tag.signaturePrefix) 不一致"
            )
        }
        return SSHAgentSignatureBlob<Tag>(rawRepresentation: result.bytes)
    }
}

// MARK: - 工厂

enum SSHAgentKeyFactory {

    /// 由 agent 身份构造 NIO 私钥；证书身份额外返回解析出的证书。
    /// - Throws: `SSHAgentError`（算法不支持 / 证书无法解析）。
    static func make(identity: SSHAgentIdentity) throws -> (key: NIOSSHPrivateKey, certificate: NIOSSHCertifiedPublicKey?) {
        let algorithm = identity.algorithm
        guard SSHAgentKeyTags.tag(for: algorithm) != nil else {
            throw SSHAgentError.protocolError("ssh-agent 身份算法 \(algorithm) 不受支持（RSA 暂不支持）")
        }

        let blob = identity.blob
        let signer: @Sendable (Data) throws -> SSHAgentSignature = { data in
            try SSHAgentClient.sign(identityBlob: blob, data: data)
        }
        let material = identity.keyMaterial

        switch algorithm {
        case SSHAgentKeyTags.Ed25519.publicKeyPrefix:
            return (NIOSSHPrivateKey(custom: SSHAgentPrivateKey<SSHAgentKeyTags.Ed25519>(
                publicKey: SSHAgentPublicKey<SSHAgentKeyTags.Ed25519>(keyMaterial: material),
                signer: signer
            )), nil)

        case SSHAgentKeyTags.EcdsaP256.publicKeyPrefix:
            return (NIOSSHPrivateKey(custom: SSHAgentPrivateKey<SSHAgentKeyTags.EcdsaP256>(
                publicKey: SSHAgentPublicKey<SSHAgentKeyTags.EcdsaP256>(keyMaterial: material),
                signer: signer
            )), nil)

        case SSHAgentKeyTags.EcdsaP384.publicKeyPrefix:
            return (NIOSSHPrivateKey(custom: SSHAgentPrivateKey<SSHAgentKeyTags.EcdsaP384>(
                publicKey: SSHAgentPublicKey<SSHAgentKeyTags.EcdsaP384>(keyMaterial: material),
                signer: signer
            )), nil)

        case SSHAgentKeyTags.EcdsaP521.publicKeyPrefix:
            return (NIOSSHPrivateKey(custom: SSHAgentPrivateKey<SSHAgentKeyTags.EcdsaP521>(
                publicKey: SSHAgentPublicKey<SSHAgentKeyTags.EcdsaP521>(keyMaterial: material),
                signer: signer
            )), nil)

        case SSHAgentKeyTags.Ed25519Certificate.publicKeyPrefix:
            let certificate = try OpenSSHCertificate.parse(blob: blob)
            return (NIOSSHPrivateKey(custom: SSHAgentPrivateKey<SSHAgentKeyTags.Ed25519Certificate>(
                publicKey: SSHAgentPublicKey<SSHAgentKeyTags.Ed25519Certificate>(keyMaterial: material),
                signer: signer
            )), certificate)

        case SSHAgentKeyTags.EcdsaP256Certificate.publicKeyPrefix:
            let certificate = try OpenSSHCertificate.parse(blob: blob)
            return (NIOSSHPrivateKey(custom: SSHAgentPrivateKey<SSHAgentKeyTags.EcdsaP256Certificate>(
                publicKey: SSHAgentPublicKey<SSHAgentKeyTags.EcdsaP256Certificate>(keyMaterial: material),
                signer: signer
            )), certificate)

        case SSHAgentKeyTags.EcdsaP384Certificate.publicKeyPrefix:
            let certificate = try OpenSSHCertificate.parse(blob: blob)
            return (NIOSSHPrivateKey(custom: SSHAgentPrivateKey<SSHAgentKeyTags.EcdsaP384Certificate>(
                publicKey: SSHAgentPublicKey<SSHAgentKeyTags.EcdsaP384Certificate>(keyMaterial: material),
                signer: signer
            )), certificate)

        case SSHAgentKeyTags.EcdsaP521Certificate.publicKeyPrefix:
            let certificate = try OpenSSHCertificate.parse(blob: blob)
            return (NIOSSHPrivateKey(custom: SSHAgentPrivateKey<SSHAgentKeyTags.EcdsaP521Certificate>(
                publicKey: SSHAgentPublicKey<SSHAgentKeyTags.EcdsaP521Certificate>(keyMaterial: material),
                signer: signer
            )), certificate)

        default:
            throw SSHAgentError.protocolError("ssh-agent 身份算法 \(algorithm) 不受支持")
        }
    }
}

// MARK: - 自定义认证 delegate

/// 用自带 `NIOSSHPrivateKey` 完成 publickey 认证。
/// Citadel 只暴露了 `.custom(delegate)`，因此这里实现最小 delegate。
struct SSHCustomKeyAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
    let username: String
    let privateKey: NIOSSHPrivateKey
    /// 证书认证（OpenSSH cert）时非空；此时公钥字段用证书，签名仍由私钥完成。
    let certificate: NIOSSHCertifiedPublicKey?

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard availableMethods.contains(.publicKey) else {
            nextChallengePromise.fail(SSHClientError.unsupportedPrivateKeyAuthentication)
            return
        }
        let offer: NIOSSHUserAuthenticationOffer
        if let certificate {
            offer = NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "",
                offer: .privateKey(.init(privateKey: privateKey, certifiedKey: certificate))
            )
        } else {
            offer = NIOSSHUserAuthenticationOffer(
                username: username,
                serviceName: "",
                offer: .privateKey(.init(privateKey: privateKey))
            )
        }
        nextChallengePromise.succeed(offer)
    }
}
