//! FFI 配置解析与校验（纯逻辑，可单测）。

use std::ffi::CStr;
use std::os::raw::c_char;
use std::path::{Path, PathBuf};

use crate::error::{RdpError, Result};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Rect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

#[derive(Debug)]
pub struct Config {
    pub host: String,
    pub port: u16,
    pub username: String,
    pub domain: Option<String>,
    pub password: String,
    pub fingerprint: Option<[u8; 32]>,
    pub width: u16,
    pub height: u16,
    pub desktop_scale_percent: u32,
    pub credssp: bool,
    pub tls: bool,
    pub allow_unverified_cert: bool,
    /// RDPSND 音频输出（远端声音本机播放）。
    pub enable_audio: bool,
    /// CLIPRDR 文本剪贴板。
    pub enable_clipboard: bool,
    /// CLIPRDR 文件剪贴板（小文件直传）。
    pub enable_file_clipboard: bool,
    /// 文件剪贴板落盘根目录；None = `~/Library/Caches/TermFlow/RDPClipboard`。
    pub clipboard_temp_dir: Option<PathBuf>,
    /// RDPDR 映射盘根目录；None = 不映射。
    pub drive_path: Option<PathBuf>,
    /// 远程盘符显示名（默认 TermFlow）。
    pub drive_name: String,
    /// 映射盘只读（在 Rust 层拦截写/删/改/锁）。
    pub drive_read_only: bool,
}

/// 可选的扩展能力（v2 ABI）；默认全部关闭，保持旧行为。
#[derive(Debug, Clone, Default)]
pub struct Extensions {
    pub enable_audio: bool,
    pub enable_clipboard: bool,
    pub enable_file_clipboard: bool,
    pub clipboard_temp_dir: Option<String>,
    pub drive_path: Option<String>,
    pub drive_name: Option<String>,
    pub drive_read_only: bool,
}

/// 文件剪贴板安全上限（默认策略）。
pub const MAX_CLIPBOARD_FILE_BYTES: u64 = 100 * 1024 * 1024;
pub const MAX_CLIPBOARD_BATCH_BYTES: u64 = 500 * 1024 * 1024;
pub const MAX_CLIPBOARD_FILES: usize = 100;
pub const MAX_CLIPBOARD_TEXT_BYTES: usize = 1024 * 1024;
pub const MAX_UPLOAD_FILE_BYTES: u64 = 1024 * 1024 * 1024;
pub const MAX_UPLOAD_BATCH_BYTES: u64 = 2 * 1024 * 1024 * 1024;

/// 敏感目录：既不能作为映射根，也不能作为剪贴板上传来源。
pub fn is_sensitive_path(path: &Path) -> bool {
    let Some(home) = std::env::var_os("HOME").map(PathBuf::from) else {
        return false;
    };
    let sensitive = [
        home.join(".ssh"),
        home.join(".aws"),
        home.join(".gnupg"),
        home.join(".config/gh"),
        home.join("Library/Keychains"),
    ];
    sensitive.iter().any(|dir| path == dir || path.starts_with(dir))
}

/// 映射根校验：必须是已存在的目录，且不能是系统根/用户主目录根/敏感目录。
pub fn validate_drive_root(raw: &str) -> Result<PathBuf> {
    let path = PathBuf::from(raw);
    let canonical = std::fs::canonicalize(&path)
        .map_err(|e| RdpError::invalid(format!("drive_path is not accessible: {e}")))?;
    if !canonical.is_dir() {
        return Err(RdpError::invalid("drive_path must be a directory"));
    }
    let forbidden: [&str; 5] = ["/", "/System", "/Library", "/Users", "/Volumes"];
    if forbidden.iter().any(|dir| canonical == Path::new(dir)) {
        return Err(RdpError::invalid(
            "drive_path must not be a system or top-level directory",
        ));
    }
    if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
        if canonical == home {
            return Err(RdpError::invalid(
                "drive_path must not be the user home directory itself",
            ));
        }
    }
    if is_sensitive_path(&canonical) {
        return Err(RdpError::invalid(
            "drive_path must not be a credentials or keychain directory",
        ));
    }
    Ok(canonical)
}

/// 盘符显示名：去掉 NUL/控制字符并限长，空值回退 TermFlow。
fn sanitize_drive_name(raw: &str) -> String {
    let cleaned: String = raw
        .chars()
        .filter(|ch| !ch.is_control() && *ch != '\0')
        .take(32)
        .collect();
    let trimmed = cleaned.trim();
    if trimmed.is_empty() {
        "TermFlow".to_owned()
    } else {
        trimmed.to_owned()
    }
}

impl Drop for Config {
    fn drop(&mut self) {
        // 销毁时清零内存中的密码副本。
        // SAFETY: `as_mut_vec` 仅在本结构独占拥有该字符串时调用；清零后内容不再是
        // 有效 UTF-8，但对象随即析构，不会再被读取。
        unsafe {
            let bytes = self.password.as_mut_vec();
            for byte in bytes.iter_mut() {
                *byte = 0;
            }
        }
    }
}

fn cstr_opt(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    // SAFETY: 调用方保证非 NULL 指针指向 NUL 结尾字符串（C ABI 契约）。
    unsafe { CStr::from_ptr(ptr) }.to_str().ok().map(str::to_owned)
}

fn cstr_required(ptr: *const c_char, field: &str) -> Result<String> {
    let value = cstr_opt(ptr)
        .ok_or_else(|| RdpError::invalid(format!("{field} must be a valid UTF-8 C string")))?;
    if value.is_empty() {
        return Err(RdpError::invalid(format!("{field} must not be empty")));
    }
    Ok(value)
}

/// 解析 "sha256:<64 hex>" 或裸 64 位 hex。
pub fn parse_fingerprint(raw: &str) -> Result<[u8; 32]> {
    let hex = raw
        .strip_prefix("sha256:")
        .or_else(|| raw.strip_prefix("SHA256:"))
        .unwrap_or(raw)
        .trim();
    if hex.len() != 64 {
        return Err(RdpError::invalid(format!(
            "fingerprint must be 32 bytes (64 hex chars), got {} chars",
            hex.len()
        )));
    }
    let mut out = [0u8; 32];
    for (i, pair) in hex.as_bytes().chunks_exact(2).enumerate() {
        let hi = (pair[0] as char)
            .to_digit(16)
            .ok_or_else(|| RdpError::invalid("fingerprint contains a non-hex character"))?;
        let lo = (pair[1] as char)
            .to_digit(16)
            .ok_or_else(|| RdpError::invalid("fingerprint contains a non-hex character"))?;
        out[i] = ((hi << 4) | lo) as u8;
    }
    Ok(out)
}

impl Config {
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        host: String,
        port: u16,
        username: String,
        domain: Option<String>,
        password: String,
        fingerprint: Option<[u8; 32]>,
        width: u32,
        height: u32,
        desktop_scale_percent: u32,
        security_flags: u32,
        allow_unverified_cert: bool,
    ) -> Result<Self> {
        if host.trim().is_empty() {
            return Err(RdpError::invalid("host must not be empty"));
        }
        if username.trim().is_empty() {
            return Err(RdpError::invalid("username must not be empty"));
        }
        if !(200..=8192).contains(&width) {
            return Err(RdpError::invalid("width must be within 200..=8192"));
        }
        if !(150..=8192).contains(&height) {
            return Err(RdpError::invalid("height must be within 150..=8192"));
        }
        if fingerprint.is_none() && !allow_unverified_cert {
            return Err(RdpError::invalid(
                "fingerprint is required unless allow_unverified_cert is set",
            ));
        }
        // flags = 0 视为默认 CredSSP + TLS；显式位则按位解释。
        let (credssp, tls) = if security_flags == 0 {
            (true, true)
        } else {
            (
                security_flags & 0x1 != 0,
                security_flags & 0x2 != 0,
            )
        };
        if !credssp && !tls {
            return Err(RdpError::invalid("at least one security protocol is required"));
        }
        let scale = if desktop_scale_percent == 0 {
            100
        } else {
            desktop_scale_percent.clamp(100, 500)
        };
        Ok(Self {
            host,
            port: if port == 0 { 3389 } else { port },
            username,
            domain,
            password,
            fingerprint,
            width: width as u16,
            height: height as u16,
            desktop_scale_percent: scale,
            credssp,
            tls,
            allow_unverified_cert,
            enable_audio: false,
            enable_clipboard: false,
            enable_file_clipboard: false,
            clipboard_temp_dir: None,
            drive_path: None,
            drive_name: "TermFlow".to_owned(),
            drive_read_only: false,
        })
    }

    /// 应用 v2 扩展配置；映射根在这里完成安全校验。
    pub fn apply_extensions(&mut self, ext: Extensions) -> Result<()> {
        self.enable_audio = ext.enable_audio;
        self.enable_clipboard = ext.enable_clipboard || ext.enable_file_clipboard;
        self.enable_file_clipboard = ext.enable_file_clipboard;
        self.clipboard_temp_dir = ext
            .clipboard_temp_dir
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty())
            .map(PathBuf::from);
        self.drive_read_only = ext.drive_read_only;
        let name = ext
            .drive_name
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty())
            .unwrap_or_else(|| "TermFlow".to_owned());
        self.drive_name = sanitize_drive_name(&name);
        self.drive_path = match ext.drive_path.map(|value| value.trim().to_owned()) {
            Some(value) if !value.is_empty() => Some(validate_drive_root(&value)?),
            _ => None,
        };
        Ok(())
    }

    /// 从 C 侧字段解析；`raw` 为按值读取的指针集合。
    pub fn from_raw(
        host: *const c_char,
        port: u16,
        username: *const c_char,
        domain: *const c_char,
        password: *const c_char,
        fingerprint: *const c_char,
        width: u32,
        height: u32,
        desktop_scale_percent: u32,
        security_flags: u32,
        allow_unverified_cert: bool,
    ) -> Result<Self> {
        let host = cstr_required(host, "host")?;
        let username = cstr_required(username, "username")?;
        let domain = cstr_opt(domain).filter(|s| !s.is_empty());
        let password = cstr_opt(password).unwrap_or_default();
        let fingerprint = match cstr_opt(fingerprint) {
            Some(raw) if !raw.trim().is_empty() => Some(parse_fingerprint(&raw)?),
            _ => None,
        };
        Self::new(
            host,
            port,
            username,
            domain,
            password,
            fingerprint,
            width,
            height,
            desktop_scale_percent,
            security_flags,
            allow_unverified_cert,
        )
    }

    pub fn security_description(&self) -> &'static str {
        match (self.credssp, self.tls) {
            (true, _) => "NLA (CredSSP) · TLS",
            (false, true) => "TLS",
            (false, false) => "unknown",
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fingerprint_accepts_prefixed_and_bare_hex() {
        let hex = "0f".repeat(32);
        let parsed = parse_fingerprint(&hex).expect("bare hex");
        assert_eq!(parsed, [0x0f; 32]);
        let parsed = parse_fingerprint(&format!("sha256:{hex}")).expect("prefixed");
        assert_eq!(parsed, [0x0f; 32]);
    }

    #[test]
    fn fingerprint_rejects_wrong_length_and_non_hex() {
        assert!(parse_fingerprint("abcd").is_err());
        let bad = "zz".repeat(32);
        assert!(parse_fingerprint(&bad).is_err());
    }

    #[test]
    fn config_defaults_and_clamps() {
        let cfg = Config::new(
            "example".into(),
            0,
            "user".into(),
            None,
            "secret".into(),
            Some([0u8; 32]),
            0,
            0,
            0,
            0,
            false,
        );
        assert!(cfg.is_err(), "invalid sizes must be rejected");

        let cfg = Config::new(
            "example".into(),
            0,
            "user".into(),
            None,
            "secret".into(),
            Some([0u8; 32]),
            1280,
            720,
            0,
            0,
            false,
        )
        .expect("valid config");
        assert_eq!(cfg.port, 3389);
        assert_eq!(cfg.desktop_scale_percent, 100);
        assert!(cfg.credssp && cfg.tls);
    }

    #[test]
    fn untrusted_certificate_requires_explicit_opt_in() {
        let err = Config::new(
            "example".into(),
            3389,
            "user".into(),
            None,
            "secret".into(),
            None,
            1280,
            720,
            100,
            0,
            false,
        )
        .expect_err("missing fingerprint must fail");
        assert_eq!(err.code, crate::error::ERR_INVALID_ARGUMENT);

        assert!(Config::new(
            "example".into(),
            3389,
            "user".into(),
            None,
            "secret".into(),
            None,
            1280,
            720,
            100,
            0,
            true,
        )
        .is_ok());
    }

    #[test]
    fn drive_root_rejects_system_and_home_directories() {
        for raw in ["/", "/System", "/Library", "/Users", "/Volumes"] {
            assert!(
                validate_drive_root(raw).is_err(),
                "{raw} must be rejected as a drive root"
            );
        }
        if let Some(home) = std::env::var_os("HOME") {
            assert!(
                validate_drive_root(&home.to_string_lossy()).is_err(),
                "the home directory itself must be rejected"
            );
        }
        let tmp = std::env::temp_dir();
        assert!(validate_drive_root(&tmp.to_string_lossy()).is_ok());
    }

    #[test]
    fn drive_name_is_sanitized_and_extensions_default_off() {
        assert_eq!(sanitize_drive_name("   "), "TermFlow");
        assert_eq!(sanitize_drive_name("My\0Drive\t"), "MyDrive");
        let cfg = Config::new(
            "example".into(),
            3389,
            "user".into(),
            None,
            "secret".into(),
            Some([0u8; 32]),
            1280,
            720,
            100,
            0,
            false,
        )
        .expect("valid config");
        assert!(!cfg.enable_audio);
        assert!(!cfg.enable_clipboard);
        assert!(!cfg.enable_file_clipboard);
        assert!(cfg.drive_path.is_none());
        assert!(!cfg.drive_read_only);
    }
}
