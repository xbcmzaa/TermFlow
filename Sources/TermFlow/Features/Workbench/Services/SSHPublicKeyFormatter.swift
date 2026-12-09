import Foundation
import CryptoKit

/// OpenSSH 公钥文本与 SHA256 指纹（不依赖 ssh-keygen 输出格式）
enum SSHPublicKeyFormatter {

    /// 生成 `ssh-ed25519 AAAA...` / `ecdsa-sha2-nistp256 AAAA...` 形式的公钥文本
    static func publicKeyString(for key: ParsedSSHKey, comment: String? = nil) -> String {
        let type: String
        switch key {
        case .ed25519: type = "ssh-ed25519"
        case .ecdsa(let curve, _, _): type = curve.rawValue
        }
        let base64 = blob(for: key).base64EncodedString()
        if let comment, !comment.isEmpty {
            return "\(type) \(base64) \(comment)"
        }
        return "\(type) \(base64)"
    }

    /// OpenSSH SHA256 指纹（`SHA256:` + base64 无填充）
    static func fingerprintSHA256(for key: ParsedSSHKey) -> String {
        fingerprintSHA256(forPublicKeyBlob: blob(for: key))
    }

    /// 直接对公钥 wire blob 计算指纹（导入 `.pub` 时使用）
    static func fingerprintSHA256(forPublicKeyBlob blob: Data) -> String {
        let digest = SHA256.hash(data: blob)
        let base64 = Data(digest).base64EncodedString()
            .replacingOccurrences(of: "=", with: "")
        return "SHA256:\(base64)"
    }

    /// 从 `ssh-ed25519 AAAA... comment` 文本中提取公钥 blob
    static func publicKeyBlob(fromOpenSSHText text: String) -> Data? {
        let parts = text.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        return Data(base64Encoded: String(parts[1]))
    }

    private static func blob(for key: ParsedSSHKey) -> Data {
        var out = Data()
        switch key {
        case .ed25519(_, let publicKey):
            appendString("ssh-ed25519", to: &out)
            appendString(publicKey, to: &out)
        case .ecdsa(let curve, _, let publicPoint):
            appendString(curve.rawValue, to: &out)
            appendString(Data(curve.curveName.utf8), to: &out)
            appendString(publicPoint, to: &out)
        }
        return out
    }

    private static func appendString(_ text: String, to data: inout Data) {
        appendString(Data(text.utf8), to: &data)
    }

    private static func appendString(_ value: Data, to data: inout Data) {
        var length = UInt32(value.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(value)
    }
}
