import Foundation
import Citadel
import Crypto

/// 认证方式构造器（TerminalSession / SFTPSession / MonitorSession / TunnelSession 共用）
enum AuthFactory {

    /// 按会话配置与凭据构造 Citadel 的 SSHAuthenticationMethod
    /// 支持：密码 / ed25519 / ECDSA P256·P384·P521（RSA 见 OpenSSHKeyError.unsupportedKeyType 说明）
    nonisolated static func make(config: SessionConfig, credentials: TerminalSession.Credentials) throws -> SSHAuthenticationMethod {
        switch credentials {
        case .password(let password):
            return .passwordBased(username: config.username, password: password)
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
        }
    }
}
