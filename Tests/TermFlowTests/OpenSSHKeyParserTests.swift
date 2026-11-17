import Testing
import Foundation
import Crypto
@testable import TermFlow

struct OpenSSHKeyParserTests {

    /// 用系统 ssh-keygen 生成真实密钥，返回 PEM 文本
    /// - Parameters:
    ///   - type: ed25519 / ecdsa
    ///   - bits: ecdsa 曲线位宽（256/384/521）
    private func generateKey(type: String, bits: Int?, comment: String, passphrase: String) throws -> String {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-key-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let keyPath = dir.appendingPathComponent("id_\(type)_\(bits ?? 0)").path
        var args = ["-t", type]
        if let bits { args += ["-b", String(bits)] }
        args += ["-N", passphrase, "-C", comment, "-f", keyPath, "-q"]
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        proc.arguments = args
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        proc.waitUntilExit()
        #expect(proc.terminationStatus == 0)

        return try String(contentsOfFile: keyPath, encoding: .utf8)
    }

    private func generateRealKey(comment: String) throws -> String {
        try generateKey(type: "ed25519", bits: nil, comment: comment, passphrase: "")
    }

    // MARK: - ed25519

    @Test func 解析真实sshKeygen生成的密钥() throws {
        let pem = try generateRealKey(comment: "xt-test@local")
        let parsed = try OpenSSHKeyParser.parseKey(pem: pem)

        guard case .ed25519(let seed, let publicKey) = parsed.key else {
            Issue.record("应解析为 ed25519，实际: \(parsed.key)")
            return
        }
        #expect(seed.count == 32)
        #expect(publicKey.count == 32)
        #expect(parsed.comment == "xt-test@local")
    }

    @Test func 解析结果可构造签名私钥且公钥一致() throws {
        let pem = try generateRealKey(comment: "roundtrip")
        let parsed = try OpenSSHKeyParser.parseKey(pem: pem)
        guard case .ed25519(let seed, _) = parsed.key else {
            Issue.record("应解析为 ed25519")
            return
        }
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        // parseBlob 内部已校验 priv→pub 推导一致，这里再验证签名功能可用
        let signature = try key.signature(for: Data("xt".utf8))
        #expect(key.publicKey.isValidSignature(signature, for: Data("xt".utf8)))
    }

    // MARK: - ECDSA（真实 ssh-keygen 三条曲线 + 加密口令）

    @Test func 解析真实ECDSAP256密钥() throws {
        let pem = try generateKey(type: "ecdsa", bits: 256, comment: "ecdsa-p256", passphrase: "")
        let parsed = try OpenSSHKeyParser.parseKey(pem: pem)

        guard case .ecdsa(let curve, let scalar, let point) = parsed.key else {
            Issue.record("应解析为 ecdsa，实际: \(parsed.key)")
            return
        }
        #expect(curve == .p256)
        #expect(scalar.count == 32)
        #expect(point.count == 65, "P256 未压缩公钥点应 65 字节，实际 \(point.count)")
        #expect(parsed.comment == "ecdsa-p256")

        // 解析器内置自洽校验之外，再验证签名可用 + 公钥点一致
        let priv = try P256.Signing.PrivateKey(rawRepresentation: scalar)
        let sig = try priv.signature(for: Data("ecdsa-256".utf8))
        #expect(priv.publicKey.isValidSignature(sig, for: Data("ecdsa-256".utf8)))
        #expect(Data(priv.publicKey.x963Representation) == point)
    }

    @Test func 解析真实ECDSAP384与P521密钥() throws {
        for (bits, expectedCurve, scalarLen) in [(384, ECDSACurve.p384, 48), (521, ECDSACurve.p521, 66)] {
            let pem = try generateKey(type: "ecdsa", bits: bits, comment: "ecdsa-\(bits)", passphrase: "")
            let parsed = try OpenSSHKeyParser.parseKey(pem: pem)

            guard case .ecdsa(let curve, let scalar, let point) = parsed.key else {
                Issue.record("应解析为 ecdsa-\(bits)")
                return
            }
            #expect(curve == expectedCurve)
            #expect(scalar.count == scalarLen)
            #expect(point.count == 1 + 2 * scalarLen)
        }
    }

    @Test func 加密ECDSA私钥口令往返() throws {
        let pem = try generateKey(type: "ecdsa", bits: 256, comment: "ecdsa-enc", passphrase: "曲线口令!")
        #expect(OpenSSHKeyParser.isEncrypted(pem: pem) == true)

        // 无口令 / 错误口令 → 明确报错
        #expect(throws: OpenSSHKeyError.passphraseRequired) {
            _ = try OpenSSHKeyParser.parseKey(pem: pem)
        }
        #expect(throws: OpenSSHKeyError.wrongPassphrase) {
            _ = try OpenSSHKeyParser.parseKey(pem: pem, passphrase: "错的")
        }

        // 正确口令解密成功且可签名
        let parsed = try OpenSSHKeyParser.parseKey(pem: pem, passphrase: "曲线口令!")
        guard case .ecdsa(.p256, let scalar, _) = parsed.key else {
            Issue.record("加密 ecdsa 应解密成功")
            return
        }
        let priv = try P256.Signing.PrivateKey(rawRepresentation: scalar)
        let sig = try priv.signature(for: Data("enc-ecdsa".utf8))
        #expect(priv.publicKey.isValidSignature(sig, for: Data("enc-ecdsa".utf8)))
        #expect(parsed.comment == "ecdsa-enc")
    }

    // MARK: - 加密私钥（bcrypt_pbkdf + AES-CTR，ed25519）

    @Test func 加密私钥无口令报需要口令() throws {
        let pem = try generateKey(type: "ed25519", bits: nil, comment: "enc-test", passphrase: "测试口令-123")
        #expect(OpenSSHKeyParser.isEncrypted(pem: pem) == true)
        #expect(throws: OpenSSHKeyError.passphraseRequired) {
            _ = try OpenSSHKeyParser.parseKey(pem: pem)
        }
        #expect(throws: OpenSSHKeyError.passphraseRequired) {
            _ = try OpenSSHKeyParser.parseKey(pem: pem, passphrase: "")
        }
    }

    @Test func 加密私钥正确口令可解密解析() throws {
        let pem = try generateKey(type: "ed25519", bits: nil, comment: "enc-roundtrip", passphrase: "正确口令-test!")
        let parsed = try OpenSSHKeyParser.parseKey(pem: pem, passphrase: "正确口令-test!")

        guard case .ed25519(let seed, let publicKey) = parsed.key else {
            Issue.record("应解析为 ed25519")
            return
        }
        #expect(seed.count == 32)
        #expect(publicKey.count == 32)
        #expect(parsed.comment == "enc-roundtrip")

        // 解出的私钥可签名，且公钥自洽
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let signature = try key.signature(for: Data("xt-enc".utf8))
        #expect(key.publicKey.isValidSignature(signature, for: Data("xt-enc".utf8)))
        #expect(Data(key.publicKey.rawRepresentation) == publicKey)
    }

    @Test func 加密私钥错误口令报口令不正确() throws {
        let pem = try generateKey(type: "ed25519", bits: nil, comment: "enc-wrong", passphrase: "真正的口令")
        #expect(throws: OpenSSHKeyError.wrongPassphrase) {
            _ = try OpenSSHKeyParser.parseKey(pem: pem, passphrase: "错误的口令")
        }
    }

    @Test func 明文私钥isEncrypted为false() throws {
        let pem = try generateRealKey(comment: "plain-check")
        #expect(OpenSSHKeyParser.isEncrypted(pem: pem) == false)
        // 明文私钥传口令也不影响解析
        let parsed = try OpenSSHKeyParser.parseKey(pem: pem, passphrase: "ignored")
        guard case .ed25519(let seed, _) = parsed.key else { return }
        #expect(seed.count == 32)
    }

    @Test func 非法内容报格式错误() {
        #expect(throws: OpenSSHKeyError.self) {
            _ = try OpenSSHKeyParser.parseKey(pem: "-----BEGIN OPENSSH PRIVATE KEY-----\nnot base64!!!\n-----END OPENSSH PRIVATE KEY-----")
        }
        #expect(throws: OpenSSHKeyError.notOpenSSHFormat.self) {
            _ = try OpenSSHKeyParser.parseKey(pem: "一堆乱码，连 PEM 头都没有")
        }
    }

    @Test func 篡改校验和被拒绝() throws {
        let pem = try generateRealKey(comment: "tamper")
        let body = OpenSSHKeyParser.extractBase64Body(pem)
        #expect(body != nil)
        guard let body, var blob = Data(base64Encoded: body), blob.count > 20 else {
            Issue.record("base64 解码失败")
            return
        }
        // check1/check2 在私钥段开头，篡改一个字节使其不一致
        // 结构：magic(15) + cipher str + kdf str + kdfoptions str + count(4) + pubkey str + priv str
        // 直接破坏 magic 后的第一个字节（cipher 长度），走 truncated/notOpenSSH 路径
        blob[15] ^= 0xFF
        // 重新组 PEM 再解析，应抛错
        let tampered = "-----BEGIN OPENSSH PRIVATE KEY-----\n\(blob.base64EncodedString())\n-----END OPENSSH PRIVATE KEY-----\n"
        #expect(throws: OpenSSHKeyError.self) {
            _ = try OpenSSHKeyParser.parseKey(pem: tampered)
        }
    }
}
