//! TLS 升级 + 证书 SHA-256 指纹钉死。
//!
//! 使用 OpenSSL：它同时提供 AEAD（AES-GCM / CHACHA20）与 TLS 1.2 CBC 套件，
//! 可兼容仅开放 CBC 的 Windows Server / 网关；套件顺序优先 AEAD，服务端不提供
//! 时才落到 CBC。安全底线：TLS >= 1.2、叶子证书 SHA-256 必须与信任库一致、
//! 不提供“忽略证书错误”选项（`allow_unverified_cert` 仅用于本机测试）。

use std::io::{Read, Write};
use std::net::{IpAddr, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::Duration;

use openssl::hash::MessageDigest;
use openssl::ssl::{
    SslConnector, SslMethod, SslSessionCacheMode, SslStream, SslVerifyMode, SslVersion,
};
use x509_cert::der::Decode as _;

use crate::error::{RdpError, Result, ERR_CERT_UNTRUSTED, ERR_DNS, ERR_TCP, ERR_TLS};
use crate::net::CountingStream;

pub type TlsStream = SslStream<CountingStream<TcpStream>>;

/// 实际协商到的 TLS 参数（仅写入诊断日志，不进入 UI）。
#[derive(Debug, Clone)]
pub struct TlsInfo {
    pub version: String,
    pub cipher: String,
    pub cert_sha256: String,
}

fn hex(bytes: &[u8]) -> String {
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        use std::fmt::Write as _;
        let _ = write!(out, "{byte:02x}");
    }
    out
}

/// TLS 升级；返回 (TLS 流, 服务器公钥字节——CredSSP 需要, 协商参数)。
pub fn upgrade(
    stream: CountingStream<TcpStream>,
    server_name: &str,
    fingerprint: Option<[u8; 32]>,
    allow_unverified: bool,
) -> Result<(TlsStream, Vec<u8>, TlsInfo)> {
    let mut builder = SslConnector::builder(SslMethod::tls_client())
        .map_err(|e| RdpError::new(ERR_TLS, format!("TLS context init failed: {e}")))?;

    builder
        .set_min_proto_version(Some(SslVersion::TLS1_2))
        .map_err(|e| RdpError::new(ERR_TLS, format!("TLS min version: {e}")))?;
    // TLS 1.2：优先 AEAD；仅当服务端不支持 GCM/CHACHA20 时才使用 CBC(SHA256/384)。
    builder
        .set_cipher_list(
            "ECDHE+AESGCM:ECDHE+CHACHA20:ECDHE-RSA-AES128-SHA256:ECDHE-RSA-AES256-SHA384:ECDHE-ECDSA-AES128-SHA256:ECDHE-ECDSA-AES256-SHA384",
        )
        .map_err(|e| RdpError::new(ERR_TLS, format!("TLS cipher list: {e}")))?;
    // TLS 1.3（OpenSSL 3 默认即 AEAD，这里显式固定顺序）。
    builder
        .set_ciphersuites(
            "TLS_AES_256_GCM_SHA384:TLS_CHACHA20_POLY1305_SHA256:TLS_AES_128_GCM_SHA256",
        )
        .map_err(|e| RdpError::new(ERR_TLS, format!("TLS 1.3 suites: {e}")))?;
    // CredSSP 不支持 TLS 会话恢复（MS-CSSP）。
    builder.set_session_cache_mode(SslSessionCacheMode::OFF);

    let mismatch = Arc::new(AtomicBool::new(false));
    let flag = mismatch.clone();
    builder.set_verify_callback(SslVerifyMode::PEER, move |_preverify_ok, ctx| {
        if allow_unverified {
            return true;
        }
        // 只钉叶子证书；链上其它证书不参与信任判断。
        if ctx.error_depth() != 0 {
            return true;
        }
        let Some(cert) = ctx.current_cert() else {
            flag.store(true, Ordering::SeqCst);
            return false;
        };
        let Ok(digest) = cert.digest(MessageDigest::sha256()) else {
            flag.store(true, Ordering::SeqCst);
            return false;
        };
        match fingerprint {
            Some(expected) if digest.as_ref() == expected => true,
            _ => {
                flag.store(true, Ordering::SeqCst);
                false
            }
        }
    });

    let connector = builder.build();
    let mut config = connector
        .configure()
        .map_err(|e| RdpError::new(ERR_TLS, format!("TLS configure: {e}")))?;
    // 信任由指纹钉死完成，不做主机名校验（RDP 常用 IP 直连）。
    config.set_verify_hostname(false);
    let is_ip = server_name.parse::<IpAddr>().is_ok();
    config.set_use_server_name_indication(!is_ip);

    let ssl = config
        .into_ssl(server_name)
        .map_err(|e| RdpError::new(ERR_TLS, format!("TLS client init failed: {e}")))?;
    let mut tls_stream = SslStream::new(ssl, stream)
        .map_err(|e| RdpError::new(ERR_TLS, format!("TLS stream init failed: {e}")))?;
    tls_stream
        .connect()
        .map_err(|e| map_handshake_error("TLS handshake", e, mismatch.load(Ordering::SeqCst)))?;

    let cert = tls_stream
        .ssl()
        .peer_certificate()
        .ok_or_else(|| RdpError::new(ERR_TLS, "peer certificate is missing"))?;
    let der = cert
        .to_der()
        .map_err(|e| RdpError::new(ERR_TLS, format!("encode peer certificate: {e}")))?;
    let public_key = extract_server_public_key(&der)?;
    let cert_sha256 = cert
        .digest(MessageDigest::sha256())
        .map(|d| hex(d.as_ref()))
        .unwrap_or_else(|_| "unknown".to_string());
    let version = tls_stream.ssl().version_str().to_string();
    let cipher = tls_stream
        .ssl()
        .current_cipher()
        .map(|c| c.name().to_string())
        .unwrap_or_else(|| "unknown".to_string());

    Ok((tls_stream, public_key, TlsInfo { version, cipher, cert_sha256 }))
}

/// 轻量证书探针：TCP + RDP 安全协商 + TLS 握手，只返回服务器叶子证书 SHA-256。
///
/// 约束：协商请求仅声明安全协议（SSL/HYBRID/HYBRID_EX），**不发送任何 RDP
/// 凭据或会话数据**；TLS 握手完成后立即关闭连接。用于首次信任与证书变更判定。
pub fn probe_certificate(host: &str, port: u16, timeout: Duration) -> Result<String> {
    let address = (host, port)
        .to_socket_addrs()
        .map_err(|e| RdpError::new(ERR_DNS, format!("resolve {host}:{port}: {e}")))?
        .next()
        .ok_or_else(|| RdpError::new(ERR_DNS, format!("no address for {host}:{port}")))?;

    let mut tcp = TcpStream::connect_timeout(&address, timeout)
        .map_err(|e| RdpError::new(ERR_TCP, format!("connect {address}: {e}")))?;
    tcp.set_nodelay(true).ok();
    tcp.set_read_timeout(Some(timeout))
        .map_err(|e| RdpError::new(ERR_TCP, format!("set read timeout: {e}")))?;
    tcp.set_write_timeout(Some(timeout))
        .map_err(|e| RdpError::new(ERR_TCP, format!("set write timeout: {e}")))?;

    request_security_negotiation(&mut tcp)?;

    let stream = CountingStream::new(tcp, crate::net::ByteCounters::default());
    let (_, _, info) = upgrade(stream, host, None, true)?;
    Ok(info.cert_sha256)
}

/// 只做 RDP 安全协商（TPKT + X.224 + RDP_NEG_REQ），不进入任何认证/会话阶段。
fn request_security_negotiation(tcp: &mut TcpStream) -> Result<()> {
    // RDP_NEG_REQ：requestedProtocols = SSL | HYBRID | HYBRID_EX。
    let body: [u8; 8] = [0x01, 0x00, 0x08, 0x00, 0x0b, 0x00, 0x00, 0x00];
    let mut pdu = vec![0x0e, 0xe0, 0x00, 0x00, 0x00, 0x00, 0x00];
    pdu.extend_from_slice(&body);
    let mut packet = vec![0x03, 0x00];
    packet.extend_from_slice(&((pdu.len() + 4) as u16).to_be_bytes());
    packet.extend_from_slice(&pdu);
    tcp.write_all(&packet)
        .and_then(|_| tcp.flush())
        .map_err(|e| RdpError::new(ERR_TCP, format!("send security negotiation: {e}")))?;

    let mut header = [0u8; 4];
    tcp.read_exact(&mut header)
        .map_err(|e| RdpError::new(ERR_TCP, format!("read negotiation header: {e}")))?;
    let total = u16::from_be_bytes([header[2], header[3]]) as usize;
    if !(7..=4096).contains(&total) {
        return Err(RdpError::new(
            ERR_TLS,
            format!("invalid negotiation response length {total}"),
        ));
    }
    let mut rest = vec![0u8; total - 4];
    tcp.read_exact(&mut rest)
        .map_err(|e| RdpError::new(ERR_TCP, format!("read negotiation response: {e}")))?;
    // X.224 连接确认后的 RDP_NEG_RSP 类型位于偏移 7：0x02 成功、0x03 失败。
    match rest.get(7) {
        Some(0x02) => Ok(()),
        Some(0x03) => Err(RdpError::new(
            ERR_TLS,
            "server rejected requested security protocols",
        )),
        _ => Err(RdpError::new(ERR_TLS, "unexpected security negotiation response")),
    }
}

fn map_handshake_error(
    context: &str,
    error: openssl::ssl::Error,
    pinned_mismatch: bool,
) -> RdpError {
    let text = error.to_string();
    let lower = text.to_lowercase();
    let code = if pinned_mismatch
        || text.contains("certificate fingerprint mismatch")
        || text.contains("certificate verify failed")
        || text.contains("self-signed certificate")
        || text.contains("unknown ca")
    {
        ERR_CERT_UNTRUSTED
    } else {
        ERR_TLS
    };
    // 仅用于诊断日志：对端在握手期直接断开时，最常见原因是双方没有共同
    // 的 TLS 版本/密码套件。
    let hint = if lower.contains("unexpected eof") || lower.contains("unexpected eof while reading")
    {
        " [server closed during TLS handshake; possible no shared TLS version/cipher suite]"
    } else {
        ""
    };
    RdpError::new(code, format!("{context}: {error}{hint}"))
}

#[cfg(test)]
mod diagnostic {
    use super::*;
    use crate::net::ByteCounters;
    use std::io::{Read as _, Write as _};
    use std::time::Duration;

    fn hex32(text: &str) -> Option<[u8; 32]> {
        let bytes = (0..text.len())
            .step_by(2)
            .map(|i| u8::from_str_radix(&text[i..i + 2], 16).ok())
            .collect::<Option<Vec<_>>>()?;
        bytes.try_into().ok()
    }

    /// 手动完成 RDP 协商（HYBRID|HYBRID_EX），供 TLS 诊断测试使用。
    fn negotiate_rdp(tcp: &mut TcpStream) {
        let body = [0x01, 0x00, 0x08, 0x00, 0x0a, 0x00, 0x00, 0x00];
        let mut pdu = vec![0x0e, 0xe0, 0x00, 0x00, 0x00, 0x00, 0x00];
        pdu.extend_from_slice(&body);
        let mut packet = vec![0x03, 0x00];
        packet.extend_from_slice(&((pdu.len() + 4) as u16).to_be_bytes());
        packet.extend_from_slice(&pdu);
        tcp.write_all(&packet).expect("send negotiation");
        let mut header = [0u8; 4];
        tcp.read_exact(&mut header).expect("read TPKT header");
        let total = u16::from_be_bytes([header[2], header[3]]) as usize;
        let mut rest = vec![0u8; total.saturating_sub(4)];
        tcp.read_exact(&mut rest).expect("read negotiation response");
        assert_eq!(rest.get(7), Some(&0x02), "server did not accept negotiation");
    }

    /// 手动诊断：`TF_TLS_PROBE_HOST=... cargo test --release -- --ignored diagnostic_handshake`
    /// 可选 `TF_TLS_PROBE_PORT`、`TF_TLS_PROBE_FP`（sha256 hex，用于验证钉死）、
    /// `TF_TLS_PROBE_NEGOTIATE=0`（本地纯 TLS 服务器）。
    #[test]
    #[ignore = "manual TLS handshake diagnostic against a real/local endpoint"]
    fn diagnostic_handshake() {
        let Ok(host) = std::env::var("TF_TLS_PROBE_HOST") else {
            return;
        };
        let port = std::env::var("TF_TLS_PROBE_PORT").unwrap_or_else(|_| "3389".into());
        let fingerprint = std::env::var("TF_TLS_PROBE_FP").ok().and_then(|v| hex32(&v));
        let negotiate = std::env::var("TF_TLS_PROBE_NEGOTIATE")
            .map(|v| v != "0")
            .unwrap_or(true);

        let mut tcp = TcpStream::connect(format!("{host}:{port}")).expect("tcp connect");
        tcp.set_read_timeout(Some(Duration::from_secs(10))).ok();
        if negotiate {
            negotiate_rdp(&mut tcp);
        }
        let stream = CountingStream::new(tcp, ByteCounters::default());
        match upgrade(stream, &host, fingerprint, fingerprint.is_none()) {
            Ok((_, _, info)) => {
                println!(
                    "TLS_OK version={} cipher={} cert_sha256={}",
                    info.version, info.cipher, info.cert_sha256
                );
                assert!(info.version.starts_with("TLSv1."));
            }
            Err(error) => panic!("TLS_FAIL code={} message={}", error.code, error.message),
        }
    }
}

fn extract_server_public_key(der: &[u8]) -> Result<Vec<u8>> {
    let cert = x509_cert::Certificate::from_der(der)
        .map_err(|e| RdpError::new(ERR_TLS, format!("parse server certificate: {e}")))?;
    let key = cert
        .tbs_certificate
        .subject_public_key_info
        .subject_public_key
        .as_bytes()
        .ok_or_else(|| RdpError::new(ERR_TLS, "server public key bit string is not aligned"))?;
    Ok(key.to_vec())
}
