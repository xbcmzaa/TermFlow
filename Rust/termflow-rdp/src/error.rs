//! 稳定错误类型与错误码。

#![allow(dead_code)] // 完整错误码表是对外契约，部分码由后续 Phase 使用。

pub const ERR_OK: i32 = 0;
pub const ERR_INVALID_ARGUMENT: i32 = 1;
pub const ERR_DNS: i32 = 2;
pub const ERR_TCP: i32 = 3;
pub const ERR_TLS: i32 = 4;
pub const ERR_CERT_UNTRUSTED: i32 = 5;
pub const ERR_AUTH: i32 = 6;
pub const ERR_PROTOCOL: i32 = 7;
pub const ERR_ABORTED: i32 = 8;
pub const ERR_INTERNAL: i32 = 9;
/// 已建立会话后的服务端数据流错误（PDU 解码/图形通道），与连接期协商失败区分。
pub const ERR_PROTOCOL_STREAM: i32 = 10;

pub type Result<T> = std::result::Result<T, RdpError>;

#[derive(Debug, Clone)]
pub struct RdpError {
    pub code: i32,
    pub message: String,
}

impl RdpError {
    pub fn new(code: i32, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }

    pub fn invalid(message: impl Into<String>) -> Self {
        Self::new(ERR_INVALID_ARGUMENT, message)
    }

    pub fn internal(message: impl Into<String>) -> Self {
        Self::new(ERR_INTERNAL, message)
    }

    pub fn aborted() -> Self {
        Self::new(ERR_ABORTED, "session aborted")
    }
}

impl std::fmt::Display for RdpError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "[{}] {}", self.code, self.message)
    }
}

impl std::error::Error for RdpError {}
