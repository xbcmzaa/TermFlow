//! 带字节计数的传输包装（遥测用，不改变读写语义）。

use std::io::{self, Read, Write};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

#[derive(Clone, Default)]
pub struct ByteCounters {
    pub rx: Arc<AtomicU64>,
    pub tx: Arc<AtomicU64>,
}

impl ByteCounters {
    pub fn rx_bytes(&self) -> u64 {
        self.rx.load(Ordering::Relaxed)
    }

    pub fn tx_bytes(&self) -> u64 {
        self.tx.load(Ordering::Relaxed)
    }
}

pub struct CountingStream<S> {
    inner: S,
    counters: ByteCounters,
}

impl<S> CountingStream<S> {
    pub fn new(inner: S, counters: ByteCounters) -> Self {
        Self { inner, counters }
    }
}

impl<S: Read> Read for CountingStream<S> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        self.counters.rx.fetch_add(n as u64, Ordering::Relaxed);
        Ok(n)
    }
}

impl<S: Write> Write for CountingStream<S> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        let n = self.inner.write(buf)?;
        self.counters.tx.fetch_add(n as u64, Ordering::Relaxed);
        Ok(n)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

impl CountingStream<std::net::TcpStream> {
    /// 取底层 TcpStream（设置 socket 超时用）。
    pub fn tcp(&self) -> &std::net::TcpStream {
        &self.inner
    }
}

/// 明文 PDU 记录包装：只包在 TLS 之上，记录客户端实际发出的 RDP PDU
/// （长度 + 前 16 字节十六进制），用于和 Netcatty/mstsc 的激活序列逐项对照。
/// 只记录前 64 次写，避免长会话产生大量日志。
pub struct LoggingStream<S> {
    inner: S,
    log: Box<dyn FnMut(&str)>,
    writes: usize,
}

impl<S> LoggingStream<S> {
    pub fn new(inner: S, log: Box<dyn FnMut(&str)>) -> Self {
        Self {
            inner,
            log,
            writes: 0,
        }
    }

    pub fn inner(&self) -> &S {
        &self.inner
    }

    pub fn into_inner(self) -> S {
        self.inner
    }
}

impl LoggingStream<crate::tls::TlsStream> {
    /// 取底层 TcpStream（活跃阶段设置读超时用）。
    pub fn tcp(&self) -> &std::net::TcpStream {
        self.inner.get_ref().tcp()
    }
}

impl<S: Read> Read for LoggingStream<S> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.inner.read(buf)
    }
}

impl<S: Write> Write for LoggingStream<S> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if self.writes < 64 {
            self.writes += 1;
            let hex: String = buf
                .iter()
                .take(16)
                .map(|byte| format!("{byte:02x}"))
                .collect();
            let line = format!(
                "client_pdu seq={} bytes={} hex={}",
                self.writes,
                buf.len(),
                hex
            );
            (self.log)(&line);
        }
        self.inner.write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counters_track_reads_and_writes() {
        struct Sink;
        impl Read for Sink {
            fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
                buf[..3].fill(7);
                Ok(3)
            }
        }
        impl Write for Sink {
            fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
                Ok(buf.len())
            }

            fn flush(&mut self) -> io::Result<()> {
                Ok(())
            }
        }

        let counters = ByteCounters::default();
        let mut stream = CountingStream::new(Sink, counters.clone());
        let mut buf = [0u8; 8];
        assert_eq!(stream.read(&mut buf).unwrap(), 3);
        assert_eq!(stream.write(b"hello").unwrap(), 5);
        assert_eq!(counters.rx_bytes(), 3);
        assert_eq!(counters.tx_bytes(), 5);
    }
}
