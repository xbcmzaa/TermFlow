import Foundation
import Crypto
import CommonCrypto
import TermFlowCBcrypt

/// SSH 二进制 wire 格式读取器（uint32 / string 按 RFC 4251）
struct SSHBuffer {
    let data: Data
    private(set) var offset: Int = 0

    init(_ data: Data) {
        self.data = data
    }

    var remaining: Int { data.count - offset }

    var isAtEnd: Bool { offset >= data.count }

    mutating func readUInt32() throws -> UInt32 {
        guard remaining >= 4 else { throw OpenSSHKeyError.truncated }
        let v = data.subdata(in: offset..<(offset + 4)).reduce(0) { ($0 << 8) | UInt32($1) }
        offset += 4
        return v
    }

    /// 读取 length-prefixed string（RFC 4251 "string"）
    mutating func readString() throws -> Data {
        let len = Int(try readUInt32())
        guard len <= 512 * 1024, remaining >= len else { throw OpenSSHKeyError.truncated }
        let v = data.subdata(in: offset..<(offset + len))
        offset += len
        return v
    }

    mutating func readBytes(_ count: Int) throws -> Data {
        guard remaining >= count else { throw OpenSSHKeyError.truncated }
        let v = data.subdata(in: offset..<(offset + count))
        offset += count
        return v
    }
}

enum OpenSSHKeyError: LocalizedError, Equatable {
    case notOpenSSHFormat
    case passphraseRequired
    case wrongPassphrase
    case unsupportedCipher(String)
    case unsupportedKeyType(String)
    case invalidKey
    case truncated

    var errorDescription: String? {
        switch self {
        case .notOpenSSHFormat:
            return "不是有效的 OpenSSH 私钥文件"
        case .passphraseRequired:
            return "该私钥带有口令（passphrase），请提供口令"
        case .wrongPassphrase:
            return "私钥口令不正确"
        case .unsupportedCipher(let c):
            return "暂不支持的私钥加密方式：\(c)（当前支持 aes128/256-ctr + bcrypt）"
        case .unsupportedKeyType(let t):
            return "暂不支持的密钥类型：\(t)（当前支持 ssh-ed25519 与 ecdsa-sha2-nistp256/384/521；"
                + "RSA 见文档说明：Citadel 0.12 的 RSA 仅支持 SHA-1 签名，现代服务器默认拒绝）"
        case .invalidKey:
            return "密钥内容校验失败"
        case .truncated:
            return "密钥数据不完整"
        }
    }
}

/// ECDSA 曲线（OpenSSH 私钥类型标识）
enum ECDSACurve: String, Equatable, Sendable {
    case p256 = "ecdsa-sha2-nistp256"
    case p384 = "ecdsa-sha2-nistp384"
    case p521 = "ecdsa-sha2-nistp521"

    /// 私钥段内的曲线名标识（如 "nistp256"）
    var curveName: String {
        switch self {
        case .p256: return "nistp256"
        case .p384: return "nistp384"
        case .p521: return "nistp521"
        }
    }

    /// 私钥标量字节长度（swift-crypto rawRepresentation 要求固定长度）
    var scalarLength: Int {
        switch self {
        case .p256: return 32
        case .p384: return 48
        case .p521: return 66
        }
    }
}

/// 解析后的 SSH 私钥（按密钥类型分载）
enum ParsedSSHKey: Sendable {
    /// seed：32 字节 Curve25519 种子；publicKey：32 字节公钥
    case ed25519(seed: Data, publicKey: Data)
    /// scalar：已规范化的固定长度标量；publicPoint：SEC1 未压缩点（0x04||X||Y）
    case ecdsa(curve: ECDSACurve, scalar: Data, publicPoint: Data)
}

/// OpenSSH 私钥文件解析（ed25519 + ECDSA P256/384/521；支持无口令与 bcrypt/aes-ctr 加密口令两种）
enum OpenSSHKeyParser {

    /// 解析 PEM 文本，返回结构化私钥 + 注释
    /// - Parameter passphrase: 加密私钥的口令；未加密私钥忽略该参数
    static func parseKey(pem: String, passphrase: String? = nil) throws -> (key: ParsedSSHKey, comment: String?) {
        let body = extractBase64Body(pem)
        guard let body, let blob = Data(base64Encoded: body) else {
            throw OpenSSHKeyError.notOpenSSHFormat
        }
        return try parseBlob(blob, passphrase: passphrase)
    }

    /// 便捷：读文件（支持 ~ 路径）
    static func parseKey(fileAtPath path: String, passphrase: String? = nil) throws -> (key: ParsedSSHKey, comment: String?) {
        let expanded = (path as NSString).expandingTildeInPath
        let pem = try String(contentsOfFile: expanded, encoding: .utf8)
        return try parseKey(pem: pem, passphrase: passphrase)
    }

    /// 快速判断私钥文件是否带口令加密（nil = 无法判断，调用方按未加密处理）
    static func isEncryptedFile(at path: String) -> Bool? {
        let expanded = (path as NSString).expandingTildeInPath
        guard let pem = try? String(contentsOfFile: expanded, encoding: .utf8) else { return nil }
        return isEncrypted(pem: pem)
    }

    static func isEncrypted(pem: String) -> Bool? {
        guard let body = extractBase64Body(pem), let blob = Data(base64Encoded: body) else { return nil }
        var r = SSHBuffer(blob)
        guard (try? r.readBytes(15)) == Data("openssh-key-v1\0".utf8) else { return nil }
        guard let cipherName = try? String(data: r.readString(), encoding: .utf8) else { return nil }
        return cipherName != "none"
    }

    static func parseBlob(_ blob: Data, passphrase: String? = nil) throws -> (key: ParsedSSHKey, comment: String?) {
        var r = SSHBuffer(blob)

        // magic: "openssh-key-v1\0"
        let magic = try r.readBytes(15)
        guard magic == Data("openssh-key-v1\0".utf8) else {
            throw OpenSSHKeyError.notOpenSSHFormat
        }

        let cipherName = String(data: try r.readString(), encoding: .utf8) ?? ""
        let kdfName = String(data: try r.readString(), encoding: .utf8) ?? ""
        let kdfOptions = try r.readString()

        let wasEncrypted = cipherName != "none" || kdfName != "none"

        let keyCount = try r.readUInt32()
        guard keyCount == 1 else { throw OpenSSHKeyError.invalidKey }

        _ = try r.readString() // 公钥 blob（在私钥段里还会出现，跳过外层这份）

        var privSection = try r.readString()
        if wasEncrypted {
            privSection = try decryptSection(
                encrypted: privSection,
                cipherName: cipherName,
                kdfName: kdfName,
                kdfOptions: kdfOptions,
                passphrase: passphrase
            )
        }

        var p = SSHBuffer(privSection)

        let check1 = try p.readUInt32()
        let check2 = try p.readUInt32()
        // 解密后校验串不一致 = 口令错误；明文段不一致 = 文件损坏
        guard check1 == check2 else {
            throw wasEncrypted ? OpenSSHKeyError.wrongPassphrase : OpenSSHKeyError.invalidKey
        }

        let keyType = String(data: try p.readString(), encoding: .utf8) ?? ""

        let key: ParsedSSHKey
        switch keyType {
        case "ssh-ed25519":
            // RFC 8709 / PROTOCOL.key：ed25519 私钥段结构为
            //   checkint ×2 → keytype → pub(32) → priv(64 = seed 32 + pub 32) → comment
            let pub = try p.readString()
            guard pub.count == 32 else { throw OpenSSHKeyError.invalidKey }

            let privBlob = try p.readString()
            guard privBlob.count == 64 else { throw OpenSSHKeyError.invalidKey }

            let seed = Data(privBlob.prefix(32))
            let embeddedPub = Data(privBlob.suffix(32))
            guard embeddedPub == pub else { throw OpenSSHKeyError.invalidKey }

            // 自洽校验：seed 推导的公钥应与文件中的公钥一致
            let privKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
            guard Data(privKey.publicKey.rawRepresentation) == pub else {
                throw OpenSSHKeyError.invalidKey
            }
            key = .ed25519(seed: seed, publicKey: pub)

        case "ecdsa-sha2-nistp256", "ecdsa-sha2-nistp384", "ecdsa-sha2-nistp521":
            // RFC 5656：私钥段为 checkint ×2 → keytype → curve name → Q(公钥点) → 私钥标量 → comment
            let curve = ECDSACurve(rawValue: keyType)!
            let curveName = String(data: try p.readString(), encoding: .utf8) ?? ""
            guard curveName == curve.curveName else { throw OpenSSHKeyError.invalidKey }

            let q = try p.readString()
            // SEC1 未压缩点：0x04 || X || Y
            guard q.count == 1 + 2 * curve.scalarLength, q.first == 0x04 else {
                throw OpenSSHKeyError.invalidKey
            }

            // 私钥标量按 mpint 存（可能带高位补零/被去前导零）→ 规范化为固定长度
            let scalar = normalizeScalar(try p.readString(), length: curve.scalarLength)

            // 自洽校验：标量推导的公钥点应与文件中一致
            switch curve {
            case .p256:
                let priv = try P256.Signing.PrivateKey(rawRepresentation: scalar)
                guard Data(priv.publicKey.x963Representation) == q else { throw OpenSSHKeyError.invalidKey }
            case .p384:
                let priv = try P384.Signing.PrivateKey(rawRepresentation: scalar)
                guard Data(priv.publicKey.x963Representation) == q else { throw OpenSSHKeyError.invalidKey }
            case .p521:
                let priv = try P521.Signing.PrivateKey(rawRepresentation: scalar)
                guard Data(priv.publicKey.x963Representation) == q else { throw OpenSSHKeyError.invalidKey }
            }
            key = .ecdsa(curve: curve, scalar: scalar, publicPoint: q)

        default:
            throw OpenSSHKeyError.unsupportedKeyType(keyType)
        }

        var comment: String?
        if !p.isAtEnd, let c = try? p.readString() {
            comment = String(data: c, encoding: .utf8)
        }

        return (key, comment)
    }

    /// ECDSA 标量规范化：mpint 可能带高位补零（count = 期望+1 且首字节 0）或被去前导零（count < 期望）
    static func normalizeScalar(_ data: Data, length: Int) -> Data {
        var d = data
        if d.count == length + 1, d.first == 0 {
            d = Data(d.dropFirst())
        }
        if d.count < length {
            d = Data(repeating: 0, count: length - d.count) + d
        }
        return d
    }

    // MARK: - 加密私钥解密（bcrypt_pbkdf + AES-CTR）

    /// 解密私钥段：bcrypt_kdf 派生 48 字节（key + iv），AES-CTR 解密
    private static func decryptSection(encrypted: Data, cipherName: String, kdfName: String,
                                       kdfOptions: Data, passphrase: String?) throws -> Data {
        guard let passphrase, !passphrase.isEmpty else {
            throw OpenSSHKeyError.passphraseRequired
        }
        guard kdfName == "bcrypt" else {
            throw OpenSSHKeyError.unsupportedCipher("\(cipherName)/\(kdfName)")
        }
        let keyLength: Int
        switch cipherName {
        case "aes256-ctr": keyLength = 32
        case "aes128-ctr": keyLength = 16
        default: throw OpenSSHKeyError.unsupportedCipher(cipherName)
        }

        var ko = SSHBuffer(kdfOptions)
        let salt = try ko.readString()
        let rounds = try ko.readUInt32()
        guard !salt.isEmpty, rounds > 0, rounds <= 1_000_000 else { throw OpenSSHKeyError.invalidKey }

        // bcrypt_pbkdf 派生：key(32/16) + iv(16)
        var derived = [UInt8](repeating: 0, count: 48)
        let passBytes = Array(passphrase.utf8)
        let saltBytes = Array(salt)
        let rc = passBytes.withUnsafeBufferPointer { passBuf in
            saltBytes.withUnsafeBufferPointer { saltBuf in
                derived.withUnsafeMutableBufferPointer { keyBuf in
                    tf_bcrypt_pbkdf_shim(
                        passBuf.baseAddress, passBuf.count,
                        saltBuf.baseAddress, saltBuf.count,
                        keyBuf.baseAddress, 48, UInt32(rounds)
                    )
                }
            }
        }
        guard rc == 0 else { throw OpenSSHKeyError.invalidKey }

        let key = Array(derived[0..<keyLength])
        let iv = Array(derived[keyLength..<(keyLength + 16)])
        return try aesCTR(encrypted, key: key, iv: iv)
    }

    /// CommonCrypto AES-CTR（大端计数器，与 OpenSSH/OpenSSL 同口径）
    private static func aesCTR(_ data: Data, key: [UInt8], iv: [UInt8]) throws -> Data {
        var cryptor: CCCryptorRef?
        let createStatus = CCCryptorCreateWithMode(
            CCOperation(kCCDecrypt), CCMode(kCCModeCTR), CCAlgorithm(kCCAlgorithmAES),
            CCPadding(ccNoPadding),
            iv, key, key.count,
            nil, 0, 0,
            CCModeOptions(kCCModeOptionCTR_BE),  // 大端计数器：与 OpenSSH/OpenSSL 同口径
            &cryptor
        )
        guard createStatus == kCCSuccess, let cryptor else { throw OpenSSHKeyError.invalidKey }
        defer { CCCryptorRelease(cryptor) }

        let inBytes = Array(data)
        var outBytes = [UInt8](repeating: 0, count: inBytes.count + kCCBlockSizeAES128)
        var moved = 0
        let updateStatus = CCCryptorUpdate(cryptor, inBytes, inBytes.count, &outBytes, outBytes.count, &moved)
        guard updateStatus == kCCSuccess else { throw OpenSSHKeyError.invalidKey }
        return Data(outBytes[0..<moved])
    }

    /// 从 PEM 文本中抽取 BEGIN/END 之间的 base64 主体
    static func extractBase64Body(_ pem: String) -> String? {
        let lines = pem.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        var inBody = false
        var body: [String] = []
        for line in lines {
            if line.hasPrefix("-----BEGIN") { inBody = true; continue }
            if line.hasPrefix("-----END") { break }
            if inBody { body.append(line) }
        }
        guard !body.isEmpty else { return nil }
        return body.joined()
    }
}
