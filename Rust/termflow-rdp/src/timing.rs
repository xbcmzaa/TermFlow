//! 连接阶段与流水线耗时采样（只读诊断；不改变协议行为）。
//!
//! 口径：
//! - 阶段时间戳从会话线程启动开始，单调时钟，单位毫秒；
//! - 输入延迟 = 事件进入 Rust 队列 → 写入 socket 前（不含网络与远端处理）；
//! - 拷贝耗时 = 脏区 BGRA 从解码缓冲拷入暂存缓冲（含等锁）；
//! - process 耗时 = ActiveStage::process 解一个 PDU；
//! - 帧通知间隔 = 相邻两次“有新帧”通知的间隔。

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

const RING_CAP: usize = 512;

#[derive(Default)]
struct Ring {
    samples: Vec<u32>,
    next: usize,
}

impl Ring {
    fn push(&mut self, value_us: u32) {
        if self.samples.len() < RING_CAP {
            self.samples.push(value_us);
        } else {
            self.samples[self.next] = value_us;
            self.next = (self.next + 1) % RING_CAP;
        }
    }

    fn snapshot(&self) -> RingStats {
        if self.samples.is_empty() {
            return RingStats::default();
        }
        let mut sorted = self.samples.clone();
        sorted.sort_unstable();
        let pick = |p: f64| {
            let index = ((sorted.len() - 1) as f64 * p).round() as usize;
            sorted[index]
        };
        RingStats {
            count: sorted.len() as u32,
            p50: pick(0.5),
            p90: pick(0.9),
            p99: pick(0.99),
            max: *sorted.last().unwrap_or(&0),
        }
    }
}

#[derive(Clone, Copy, Default)]
pub struct RingStats {
    pub count: u32,
    pub p50: u32,
    pub p90: u32,
    pub p99: u32,
    pub max: u32,
}

#[derive(Clone, Copy, Default)]
pub struct TimingSnapshot {
    pub channels_ready_ms: u64,
    pub first_pdu_ms: u64,
    pub graphics_ready_ms: u64,
    pub first_graphics_ms: u64,
    pub first_decode_ms: u64,
    pub first_notify_ms: u64,
    pub notify_count: u64,
    pub copy_bytes: u64,
    pub copy_rects: u64,
    pub egfx_updates: u64,
    pub input: RingStats,
    pub copy: RingStats,
    pub process: RingStats,
    pub notify_interval: RingStats,
}

pub struct Timing {
    t0: Instant,
    channels_ready_ms: AtomicU64,
    first_pdu_ms: AtomicU64,
    graphics_ready_ms: AtomicU64,
    first_graphics_ms: AtomicU64,
    first_decode_ms: AtomicU64,
    first_notify_ms: AtomicU64,
    notify_count: AtomicU64,
    copy_bytes: AtomicU64,
    copy_rects: AtomicU64,
    egfx_updates: AtomicU64,
    input: Mutex<Ring>,
    copy: Mutex<Ring>,
    process: Mutex<Ring>,
    notify_interval: Mutex<Ring>,
    last_notify: Mutex<Option<Instant>>,
}

impl Timing {
    pub fn new() -> Self {
        Self {
            t0: Instant::now(),
            channels_ready_ms: AtomicU64::new(0),
            first_pdu_ms: AtomicU64::new(0),
            graphics_ready_ms: AtomicU64::new(0),
            first_graphics_ms: AtomicU64::new(0),
            first_decode_ms: AtomicU64::new(0),
            first_notify_ms: AtomicU64::new(0),
            notify_count: AtomicU64::new(0),
            copy_bytes: AtomicU64::new(0),
            copy_rects: AtomicU64::new(0),
            egfx_updates: AtomicU64::new(0),
            input: Mutex::new(Ring::default()),
            copy: Mutex::new(Ring::default()),
            process: Mutex::new(Ring::default()),
            notify_interval: Mutex::new(Ring::default()),
            last_notify: Mutex::new(None),
        }
    }

    pub fn elapsed_ms(&self) -> f64 {
        self.t0.elapsed().as_secs_f64() * 1000.0
    }

    /// 只记录第一次（用于“首帧/首个 PDU”等一次性里程碑）。
    fn mark_once(&self, slot: &AtomicU64) {
        let ms = self.elapsed_ms().round() as u64;
        let _ = slot.compare_exchange(0, ms.max(1), Ordering::AcqRel, Ordering::Acquire);
    }

    pub fn mark_channels_ready(&self) {
        self.mark_once(&self.channels_ready_ms);
    }

    pub fn mark_first_pdu(&self) {
        self.mark_once(&self.first_pdu_ms);
    }

    pub fn first_pdu_ms(&self) -> u64 {
        self.first_pdu_ms.load(Ordering::Acquire)
    }

    pub fn mark_first_graphics(&self) {
        self.mark_once(&self.first_graphics_ms);
    }

    /// EGFX 能力协商完成（Graphics DVC 真正可用）。
    pub fn mark_graphics_ready(&self) {
        self.mark_once(&self.graphics_ready_ms);
    }

    /// 第一条 EGFX 输出完成解码/合成（进入 staging 前）。
    pub fn mark_first_decode(&self) {
        self.mark_once(&self.first_decode_ms);
    }

    pub fn add_egfx_update(&self) {
        self.egfx_updates.fetch_add(1, Ordering::Relaxed);
    }

    pub fn push_input(&self, elapsed: Duration) {
        self.input
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(elapsed.as_micros().min(u32::MAX as u128) as u32);
    }

    pub fn push_copy(&self, elapsed: Duration) {
        self.copy
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(elapsed.as_micros().min(u32::MAX as u128) as u32);
    }

    pub fn push_process(&self, elapsed: Duration) {
        self.process
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(elapsed.as_micros().min(u32::MAX as u128) as u32);
    }

    pub fn add_copy(&self, pixels: u64, rects: u64) {
        self.copy_bytes.fetch_add(pixels * 4, Ordering::Relaxed);
        self.copy_rects.fetch_add(rects, Ordering::Relaxed);
    }

    /// 记录一次真实帧通知，返回是否为首次。
    pub fn note_notify(&self) -> bool {
        let mut last = self.last_notify.lock().unwrap_or_else(|e| e.into_inner());
        let now = Instant::now();
        if let Some(previous) = *last {
            self.notify_interval
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .push(now.duration_since(previous).as_micros().min(u32::MAX as u128) as u32);
        }
        let first = last.is_none();
        *last = Some(now);
        drop(last);
        self.notify_count.fetch_add(1, Ordering::Relaxed);
        if first {
            self.mark_once(&self.first_notify_ms);
        }
        first
    }

    pub fn snapshot(&self) -> TimingSnapshot {
        TimingSnapshot {
            channels_ready_ms: self.channels_ready_ms.load(Ordering::Acquire),
            first_pdu_ms: self.first_pdu_ms.load(Ordering::Acquire),
            graphics_ready_ms: self.graphics_ready_ms.load(Ordering::Acquire),
            first_graphics_ms: self.first_graphics_ms.load(Ordering::Acquire),
            first_decode_ms: self.first_decode_ms.load(Ordering::Acquire),
            first_notify_ms: self.first_notify_ms.load(Ordering::Acquire),
            notify_count: self.notify_count.load(Ordering::Relaxed),
            copy_bytes: self.copy_bytes.load(Ordering::Relaxed),
            copy_rects: self.copy_rects.load(Ordering::Relaxed),
            egfx_updates: self.egfx_updates.load(Ordering::Relaxed),
            input: self.input.lock().unwrap_or_else(|e| e.into_inner()).snapshot(),
            copy: self.copy.lock().unwrap_or_else(|e| e.into_inner()).snapshot(),
            process: self.process.lock().unwrap_or_else(|e| e.into_inner()).snapshot(),
            notify_interval: self
                .notify_interval
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .snapshot(),
        }
    }
}

impl Default for Timing {
    fn default() -> Self {
        Self::new()
    }
}
