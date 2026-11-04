import Foundation
import Crypto
import Citadel
import NIO
import NIOSSH

// MARK: - 主机密钥挑战载荷

/// validateHostKey 阶段下发给决策层的载荷：
/// blob 为标准 OpenSSH wire 格式字节（算法名 + 密钥体），存储与比对均以 blob 全量精确匹配为准
struct HostKeyChallenge: Sendable {
    let keyType: String
    let blob: Data
    /// 展示用指纹（SHA256:xxx，base64 无 padding）——与 ssh-keygen -lf 同口径
    let fingerprint: String
}

// MARK: - 指纹规范化

enum HostKeyFingerprint {

    /// 从 NIOSSHPublicKey 提取 wire 格式载荷与指纹
    static func challenge(for key: NIOSSHPublicKey) -> HostKeyChallenge? {
        var buffer = ByteBuffer()
        key.write(to: &buffer)
        let blob = Data(buffer.readableBytesView)

        // wire 第一个字段 = 长度前缀算法名（如 ssh-ed25519）
        var parser = ByteBuffer(bytes: blob)
        guard let nameLen = parser.readInteger(as: UInt32.self),
              nameLen > 0, nameLen < 64,
              let nameBytes = parser.readSlice(length: Int(nameLen)) else {
            return nil
        }
        let keyType = String(decoding: nameBytes.readableBytesView, as: UTF8.self)

        let digest = SHA256.hash(data: blob)
        let fingerprint = Data(digest)
            .base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        return HostKeyChallenge(keyType: keyType, blob: blob, fingerprint: "SHA256:\(fingerprint)")
    }
}

// MARK: - TOFU 校验委托

/// 主机密钥被拒（用户拒绝信任 / 无法规范化）——fail-closed
struct HostKeyRejected: Error, Sendable, Equatable {}

/// Trust-On-First-Use 校验器：
/// - NIO 线程收到服务器公钥后，把挑战抛给决策闭包（UI 层查 known_hosts / 弹确认框）
/// - promise 异步完成（NIO EventLoopPromise 线程安全），不阻塞 NIO 线程
/// - 无法规范化或被拒绝均以 InvalidHostKey 失败 → 连接中止（fail-closed）
final class TOFUHostKeyValidator: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {

    /// 决策闭包：返回 true = 信任本次主机密钥（连接继续）；false = 拒绝（连接中止）
    private let decide: @Sendable (HostKeyChallenge) async -> Bool

    init(decide: @Sendable @escaping (HostKeyChallenge) async -> Bool) {
        self.decide = decide
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        guard let challenge = HostKeyFingerprint.challenge(for: hostKey) else {
            validationCompletePromise.fail(HostKeyRejected())
            return
        }
        Task {
            let trusted = await self.decide(challenge)
            if trusted {
                validationCompletePromise.succeed(())
            } else {
                validationCompletePromise.fail(HostKeyRejected())
            }
        }
    }
}
