import Foundation
import Citadel
import Crypto
import NIOCore
import NIOSSH

/// 认证凭据不可用（连接前即可判定，不是服务器拒绝）。
/// 单独成型是为了让会话层「不重试」并展示可操作原因，而不是退回密码。
enum SSHCredentialError: LocalizedError, Sendable {
    /// Identity 已配置但解析不出可用凭据（原因来自钥匙串解析）。
    case identityUnavailable(String)
    /// 认证方式构造失败：私钥/口令/证书解析错误。
    case authenticationUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .identityUnavailable(let reason):
            return reason
        case .authenticationUnavailable(let reason):
            return "认证凭据不可用：\(reason)"
        }
    }
}

/// 构造认证方式失败时投入握手的 Delegate：直接以真实原因失败。
/// NIO SSH 的 `authenticationMethod` 闭包不能抛错，若在这里降级成
/// `.passwordBased(password: "")`，服务器只会回「认证失败」，用户会被误导去改密码。
struct SSHUnavailableAuthDelegate: NIOSSHClientUserAuthenticationDelegate {
    let error: SSHCredentialError

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        nextChallengePromise.fail(error)
    }
}

/// 认证方式构造器（TerminalSession / SFTPSession / MonitorSession / TunnelSession 共用）
enum AuthFactory {

    /// 按会话配置与凭据构造 Citadel 的 SSHAuthenticationMethod。
    ///
    /// 支持：密码 / ed25519 / ECDSA P256·P384·P521 / OpenSSH 证书 / ssh-agent。
    /// RSA 见 `OpenSSHKeyError.unsupportedKeyType`：Citadel 0.12 的 RSA 实现只做
    /// `ssh-rsa` + SHA-1（`Insecure.RSA.PrivateKey.signature` 固定 NID_sha1），
    /// 而 OpenSSH 8.8+ 默认禁用 SHA-1；`rsa-sha2-256/512` 需要 pkalg 与公钥 blob
    /// 首段使用不同算法名，NIO SSH 0.3.7 的 `.custom` 扩展点只有一个
    /// `publicKeyPrefix`，无法同时表达两者 —— 因此 RSA SHA-2 是底层限制，
    /// 不是遗漏（详见 TF_OPS_WORKBENCH_02_SECURITY_AUDIT.md）。
    nonisolated static func make(config: SessionConfig, credentials: TerminalSession.Credentials) throws -> SSHAuthenticationMethod {
        switch credentials {
        case .password(let password):
            return .passwordBased(username: config.username, password: password)

        case .unresolvedIdentity(let reason):
            throw SSHCredentialError.identityUnavailable(reason)

        case .keyFile(let path, let passphrase):
            let parsed = try OpenSSHKeyParser.parseKey(fileAtPath: path, passphrase: passphrase)
            switch parsed.key {
            case .ed25519(let seed, _):
                return .ed25519(
                    username: config.username,
                    privateKey: try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
                )
            case .ecdsa(let curve, let scalar, _):
                switch curve {
                case .p256:
                    return .p256(username: config.username, privateKey: try P256.Signing.PrivateKey(rawRepresentation: scalar))
                case .p384:
                    return .p384(username: config.username, privateKey: try P384.Signing.PrivateKey(rawRepresentation: scalar))
                case .p521:
                    return .p521(username: config.username, privateKey: try P521.Signing.PrivateKey(rawRepresentation: scalar))
                }
            }

        case .certificate(let path, let passphrase, let certificateText):
            let parsed = try OpenSSHKeyParser.parseKey(fileAtPath: path, passphrase: passphrase)
            let privateKey = try nioPrivateKey(for: parsed.key)
            let info = try OpenSSHCertificate.parse(text: certificateText)
            // 三件事必须在建连前失败而不是让服务器回「认证失败」：
            // 证书类型、有效期、证书公钥与私钥是否匹配。
            try info.validate(privateKey: privateKey)
            return .custom(SSHCustomKeyAuthDelegate(username: config.username,
                                                    privateKey: privateKey,
                                                    certificate: info.certificate))

        case .agent(let identityBlob):
            guard let blob = Data(base64Encoded: identityBlob) else {
                throw SSHAgentError.protocolError("agent 身份 blob 不是合法 base64")
            }
            let identity = SSHAgentIdentity(blob: blob)
            guard !identity.algorithm.isEmpty else {
                throw SSHAgentError.protocolError("agent 身份 blob 缺少算法标识")
            }
            let resolved = try SSHAgentKeyFactory.make(identity: identity)
            return .custom(SSHCustomKeyAuthDelegate(username: config.username,
                                                    privateKey: resolved.key,
                                                    certificate: resolved.certificate))
        }
    }

    /// 已解析的私钥 → NIO 私钥（证书认证需要先比对公司钥）。
    private nonisolated static func nioPrivateKey(for key: ParsedSSHKey) throws -> NIOSSHPrivateKey {
        switch key {
        case .ed25519(let seed, _):
            return NIOSSHPrivateKey(ed25519Key: try Curve25519.Signing.PrivateKey(rawRepresentation: seed))
        case .ecdsa(let curve, let scalar, _):
            switch curve {
            case .p256:
                return NIOSSHPrivateKey(p256Key: try P256.Signing.PrivateKey(rawRepresentation: scalar))
            case .p384:
                return NIOSSHPrivateKey(p384Key: try P384.Signing.PrivateKey(rawRepresentation: scalar))
            case .p521:
                return NIOSSHPrivateKey(p521Key: try P521.Signing.PrivateKey(rawRepresentation: scalar))
            }
        }
    }
}
