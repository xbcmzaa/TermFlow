import Foundation
import TermFlowIronRDP

/// 轻量证书探针：TCP + RDP 安全协商 + TLS 握手，只取服务器叶子证书 SHA-256。
///
/// 不发送任何 RDP 凭据或会话数据、不建立会话；握手完成后立即关闭连接。
/// 仅用于首次信任 / 证书变更判定，凭据校验交给真实会话的 NLA。
public enum RDPIronCertificateProbe {
    /// 返回小写十六进制 SHA-256（64 字符）；握手失败或超时返回 nil。
    public static func certificateSHA256(host: String,
                                         port: UInt16,
                                         timeout: TimeInterval = 5) -> String? {
        var out = [CChar](repeating: 0, count: 65)
        let timeoutMs = UInt32(max(timeout, 0.1) * 1000)
        let status = host.withCString { hostPointer in
            out.withUnsafeMutableBufferPointer { buffer in
                tfiron_probe_certificate(hostPointer, port, timeoutMs,
                                         buffer.baseAddress, buffer.count)
            }
        }
        guard status == 0 else { return nil }
        return String(cString: out)
    }
}
