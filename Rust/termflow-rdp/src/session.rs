//! 会话运行时：连接、认证、图形解码、输入队列、事件与帧暂存。
//!
//! 线程模型：一个会话一个专用阻塞线程；Swift 主线程只经共享状态/队列交互。
//! 不使用 tokio（Phase 2 的 Metal/VideoToolbox 也在 Swift 主线程与渲染队列完成）。

use std::ffi::CString;
use std::net::{TcpStream, ToSocketAddrs};
use std::os::raw::{c_char, c_void};
use std::os::unix::io::AsRawFd;
use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
use std::sync::mpsc::{self, Receiver, Sender};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use ironrdp::cliprdr::backend::ClipboardMessage;
use ironrdp::cliprdr::CliprdrClient;
use ironrdp::connector::connection_activation::{ConnectionActivationFactory, ConnectionActivationState};
use ironrdp::connector::{self, ClientConnector, ConnectionResult, Sequence as _};
use ironrdp::core::WriteBuf;
use ironrdp::displaycontrol::client::DisplayControlClient;
use ironrdp::displaycontrol::pdu::{
    DisplayControlMonitorLayout, MonitorLayoutEntry, MonitorOrientation,
};
use ironrdp::dvc::DrdynvcClient;
use ironrdp::graphics::image_processing::PixelFormat;
use ironrdp::pdu::gcc::KeyboardType;
use ironrdp::pdu::geometry::InclusiveRectangle;
use ironrdp_egfx::client::{
    BitmapUpdate, GraphicsPipelineClient, GraphicsPipelineHandler, Surface,
};
use ironrdp_egfx::pdu::{
    CapabilitiesV103Flags, CapabilitiesV104Flags, CapabilitiesV107Flags, CapabilitiesV10Flags,
    CapabilitiesV81Flags, CapabilitiesV8Flags, CapabilitySet, WireToSurface2Pdu,
};
use ironrdp::pdu::input::fast_path::{FastPathInputEvent, KeyboardFlags};
use ironrdp::pdu::input::mouse::{MousePdu, PointerFlags};
use ironrdp::pdu::mcs::decode_send_data_indication;
use ironrdp::pdu::rdp::capability_sets::MajorPlatformType;
use ironrdp::pdu::rdp::client_info::{PerformanceFlags, TimezoneInfo};
use ironrdp::pdu::rdp::headers::{decode_share_data, ShareDataPdu};
use ironrdp::pdu::rdp::refresh_rectangle::RefreshRectanglePdu;
use ironrdp::rdpdr::Rdpdr;
use ironrdp::rdpsnd::client::{NoopRdpsndBackend, Rdpsnd};
use ironrdp::session::image::DecodedImage;
use ironrdp::session::{ActiveStage, ActiveStageBuilder, ActiveStageOutput};
use ironrdp::svc::SvcProcessorMessages;
use ironrdp_blocking::Framed;

use crate::config::{Config, Rect};
use crate::error::{
    RdpError, Result, ERR_AUTH, ERR_DNS, ERR_PROTOCOL, ERR_PROTOCOL_STREAM, ERR_TCP, ERR_TLS,
};
use crate::frame::{clamp_rect, copy_rect_bgra, merge_rect, MAX_RECTS};
use crate::net::ByteCounters;
use crate::rdpdr::{DriveCommand, MultiDriveBackend};
use crate::timing::Timing;
use crate::tls::TlsStream;

/// 活跃会话使用的帧化流：TLS 之上带明文 PDU 记录（前 64 次写）。
type RdpFramed = Framed<crate::net::LoggingStream<TlsStream>>;

pub const STATE_CONNECTING: i32 = 0;
pub const STATE_CONNECTED: i32 = 1;
pub const STATE_DISCONNECTED: i32 = 2;
pub const STATE_FAILED: i32 = 3;
pub const STATE_CHANNELS_READY: i32 = 4;

const CONNECT_TIMEOUT: Duration = Duration::from_secs(10);
const HANDSHAKE_IO_TIMEOUT: Duration = Duration::from_secs(10);
/// 活跃阶段读超时：决定输入检查与 abort 响应的最大延迟。
/// 5ms 是输入延迟与空闲唤醒次数的折中（200 次/秒的空转仅做一次锁检查）。
const ACTIVE_READ_TIMEOUT: Duration = Duration::from_millis(5);

type StateFn = unsafe extern "C" fn(*mut c_void, i32, u32);type FrameFn = unsafe extern "C" fn(*mut c_void, u32);
type ResizeFn = unsafe extern "C" fn(*mut c_void, i32, i32);
type LogFn = unsafe extern "C" fn(*mut c_void, *const c_char);
type ErrorFn = unsafe extern "C" fn(*mut c_void, i32, *const c_char);
pub type AudioPcmFn = unsafe extern "C" fn(*mut c_void, i32, i32, *const u8, i32);
pub type AudioVolumeFn = unsafe extern "C" fn(*mut c_void, i32, i32);
pub type ClipboardTextFn = unsafe extern "C" fn(*mut c_void, *const c_char, i32);
pub type RemoteFilesFn = unsafe extern "C" fn(*mut c_void, *const FileInfo, i32, i32);
pub type FileProgressFn = unsafe extern "C" fn(*mut c_void, i32, i32, u64, u64);
pub type FileCompleteFn = unsafe extern "C" fn(*mut c_void, i32, *const c_char, i32);
pub type ClipboardErrorFn = unsafe extern "C" fn(*mut c_void, i32, *const c_char);
pub type DriveStateFn = unsafe extern "C" fn(*mut c_void, i32);

/// 文件剪贴板回调的元数据（C ABI）。
#[repr(C)]
#[derive(Clone, Copy)]
pub struct FileInfo {
    pub name: *const c_char,
    pub size: u64,
    pub is_dir: u32,
}

impl Default for FileInfo {
    fn default() -> Self {
        Self {
            name: std::ptr::null(),
            size: 0,
            is_dir: 0,
        }
    }
}

#[derive(Clone, Copy)]
pub struct Callbacks {
    pub user: usize,
    pub state: Option<StateFn>,
    pub frame: Option<FrameFn>,
    pub resize: Option<ResizeFn>,
    pub log: Option<LogFn>,
    pub error: Option<ErrorFn>,
    pub audio_pcm: Option<AudioPcmFn>,
    pub audio_volume: Option<AudioVolumeFn>,
    pub clipboard_text: Option<ClipboardTextFn>,
    pub remote_files: Option<RemoteFilesFn>,
    pub file_progress: Option<FileProgressFn>,
    pub file_complete: Option<FileCompleteFn>,
    pub clipboard_error: Option<ClipboardErrorFn>,
    pub drive_state: Option<DriveStateFn>,
}

impl Default for Callbacks {
    fn default() -> Self {
        Self {
            user: 0,
            state: None,
            frame: None,
            resize: None,
            log: None,
            error: None,
            audio_pcm: None,
            audio_volume: None,
            clipboard_text: None,
            remote_files: None,
            file_progress: None,
            file_complete: None,
            clipboard_error: None,
            drive_state: None,
        }
    }
}

// 回调仅是函数指针 + 不透明 user 指针；user 的生命周期由 Swift 侧保证。
unsafe impl Send for Callbacks {}
unsafe impl Sync for Callbacks {}

impl Callbacks {
    pub(crate) fn user_ptr(&self) -> *mut c_void {
        self.user as *mut c_void
    }
}

/// 主线程写入的本地剪贴板快照；会话线程按 generation 检测变化。
#[derive(Debug, Default)]
pub struct LocalClipboard {
    pub text: String,
    pub text_generation: u64,
    pub files: Vec<std::path::PathBuf>,
    pub files_generation: u64,
}

/// 远端剪贴板文件元数据（回调 Swift 用）。
#[derive(Debug, Clone)]
pub struct RemoteFileInfo {
    pub name: String,
    pub size: u64,
    pub is_dir: bool,
}

#[derive(Debug)]
pub enum InputEvent {
    Key {
        down: bool,
        scancode: u8,
        extended: bool,
    },
    Unicode {
        down: bool,
        code_unit: u16,
    },
    Mouse {
        flags: u32,
        x: u32,
        y: u32,
    },
}

/// 待发送的动态分辨率请求（主线程写入，会话线程按 500ms 静默窗口下发）。
#[derive(Debug, Clone, Copy)]
pub struct PendingResize {
    pub width: u32,
    pub height: u32,
    pub scale: u32,
    /// 目标最后一次变化的时间（重复上报同一目标不重置）。
    pub since: Instant,
    pub force: bool,
}

/// 单台远端显示器（像素坐标；主屏必须位于 (0,0)）。
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MonitorSpec {
    pub left: i32,
    pub top: i32,
    pub width: u32,
    pub height: u32,
    pub primary: bool,
    /// Windows UI 缩放（100..500）；< 100 视为不设置。
    pub desktop_scale_percent: u32,
}

/// 待发送的多显示器布局（主线程写入，会话线程去抖后下发）。
#[derive(Debug, Clone)]
pub struct PendingMonitorLayout {
    pub monitors: Vec<MonitorSpec>,
    pub since: Instant,
}

/// 服务端 DisplayControl 能力集镜像（主线程查询）。
#[derive(Debug, Clone, Copy, Default)]
pub struct DisplayCapsSnapshot {
    pub max_num_monitors: u32,
    pub max_monitor_area: u64,
}

#[derive(Debug)]
pub struct Runtime {
    pub phase: i32,
    pub staging: Vec<u8>,
    pub width: u32,
    pub height: u32,
    /// 最近一次成功下发（或连接建立时已协商）的尺寸与缩放，用于去重。
    pub last_sent_resize: Option<(u32, u32, u32)>,
    /// 已更新、尚未交给 Swift 的脏区。
    pub pending: Vec<Rect>,
    /// Swift 持锁期间的更新；解锁后从 image 补拷贝，保证不丢像素。
    pub deferred: Vec<Rect>,
    /// EGFX 在 Swift 持锁期间到达的像素（RGBA 已转 BGRA，按脏矩形紧凑暂存；
    /// 累计过大时才回退整帧）。EGFX 的 `OutputUpdate` 数据是瞬时的，
    /// 不能像 GDI 那样解锁后从 image 重拷。
    pub deferred_egfx: Option<DeferredEgfx>,
    /// 扩容/重置期间旧 staging 暂存：Swift 可能仍持有它的裸指针，
    /// 必须等 unlock_frame 后再释放（避免 use-after-free）。
    pub retired_staging: Vec<Vec<u8>>,
    pub locked: bool,
    pub has_frame: bool,
    pub frame_id: u64,
    pub notified_id: u64,
    pub frames_decoded: u64,
    pub frames_notified: u64,
    pub frames_coalesced: u64,
    /// staging 代际：每次尺寸/缓冲重置 +1；配合 Swift 的纹理尺寸检查，
    /// 旧代际的帧不会被当成新尺寸画面提交。
    pub generation: u64,
}

/// Swift 持锁期间的 EGFX 像素暂存。
///
/// 默认按脏矩形紧凑存储（只占实际更新面积）；仅当持锁期间累计更新超过阈值时，
/// 才回退为整帧缓冲。避免每次持锁都分配 15MB 级整帧延迟缓冲（峰值与碎片来源）。
#[derive(Debug)]
pub struct DeferredEgfx {
    pub width: u32,
    pub height: u32,
    /// 紧凑 BGRA32 补丁（rect.w × rect.h × 4）。
    pub patches: Vec<EgfxPatch>,
    pub total_bytes: usize,
    /// 溢出回退：整帧 BGRA32 快照（以回退时刻的 staging 为底，再叠加补丁）。
    pub full: Option<Vec<u8>>,
    /// `full` 模式下实际被补丁覆盖的脏矩形；解锁后只回写这些矩形。
    pub full_rects: Vec<Rect>,
}

#[derive(Debug)]
pub struct EgfxPatch {
    pub rect: Rect,
    /// BGRA32，按 rect 尺寸紧致排列。
    pub data: Vec<u8>,
}

/// 持锁期间 EGFX 补丁总字节上限；超过后回退整帧，避免极端情况下无界增长。
const MAX_DEFERRED_EGFX_BYTES: usize = 8 * 1024 * 1024;

/// 把紧凑补丁写回目标缓冲的 rect 位置。
fn blit_patch_bgra(dst: &mut [u8], dst_stride: usize, patch: &EgfxPatch) {
    let rect = patch.rect;
    let w = rect.w.max(0) as usize;
    let h = rect.h.max(0) as usize;
    if w == 0 || h == 0 {
        return;
    }
    let row_bytes = w * 4;
    for row in 0..h {
        let dst_off = (rect.y as usize + row) * dst_stride + rect.x as usize * 4;
        let src_off = row * row_bytes;
        if dst_off + row_bytes > dst.len() || src_off + row_bytes > patch.data.len() {
            return;
        }
        dst[dst_off..dst_off + row_bytes].copy_from_slice(&patch.data[src_off..src_off + row_bytes]);
    }
}

/// 补丁累计超过上限：合并为整帧缓冲（后续补丁直接写入整帧）。
///
/// `staging` 是回退时刻屏幕上已有的画面：整帧缓冲必须以它为底，否则未更新区域是
/// 零页，解锁后整帧回写会把画面刷黑。同时记录 `full_rects`，解锁后只回写脏矩形，
/// 既避免整帧上传，也避免覆盖同一持锁期内到达的 GDI 更新。
fn merge_deferred_to_full(deferred: &mut DeferredEgfx, extra: EgfxPatch, staging: &[u8]) {
    let w = deferred.width as usize;
    let h = deferred.height as usize;
    if w == 0 || h == 0 {
        return;
    }
    let stride = w * 4;
    let mut full = deferred.full.take().unwrap_or_else(|| {
        if staging.len() == w * h * 4 {
            staging.to_vec()
        } else {
            vec![0u8; w * h * 4]
        }
    });
    let mut rects = std::mem::take(&mut deferred.full_rects);
    for patch in deferred.patches.drain(..) {
        blit_patch_bgra(&mut full, stride, &patch);
        merge_rect(&mut rects, patch.rect, MAX_RECTS);
    }
    blit_patch_bgra(&mut full, stride, &extra);
    merge_rect(&mut rects, extra.rect, MAX_RECTS);
    deferred.total_bytes = 0;
    deferred.full = Some(full);
    deferred.full_rects = rects;
}

pub struct Shared {
    pub config: Config,
    pub callbacks: Callbacks,
    pub abort: AtomicBool,
    pub runtime: Mutex<Runtime>,
    pub input_tx: Mutex<Option<Sender<(InputEvent, Instant)>>>,
    /// 动态分辨率待发请求（低频；主线程写、会话线程消费）。
    pub pending_resize: Mutex<Option<PendingResize>>,
    /// 多显示器布局待发请求（低频；主线程写、会话线程消费）。
    pub pending_monitor_layout: Mutex<Option<PendingMonitorLayout>>,
    /// 多屏布局已生效：此期间拒绝单屏 resize，避免窗口测量把布局覆盖回单屏。
    pub monitor_layout_active: AtomicBool,
    /// DisplayControl 服务端能力集已到达（通道真正可下发）。
    pub display_control_ready: AtomicBool,
    /// 服务端能力集镜像（未到达为 None）。
    pub display_caps: Mutex<Option<DisplayCapsSnapshot>>,
    /// 当前 TCP socket fd；-1 = 无（用于 TCP_CONNECTION_INFO 读取真实 RTT）。
    pub socket_fd: AtomicI32,
    pub counters: ByteCounters,
    pub security: Mutex<Option<&'static str>>,
    pub timing: Timing,
    /// 本地剪贴板快照（文字/文件），由 C ABI 写入。
    pub local_clipboard: Mutex<LocalClipboard>,
    /// 请求取消的剪贴板传输 ID（0 = 无）。
    pub cancel_transfer: AtomicI32,
    /// 请求取消本机 → 远端的文件发送（下一次内容请求时回错误并收尾）。
    pub cancel_upload: AtomicBool,
    /// 运行期 RDPDR 驱动器增删命令（C ABI 入队，会话线程消费）。
    pub drive_commands: Mutex<Vec<crate::rdpdr::DriveCommand>>,
    /// 上次记录过的 EGFX 丢弃更新数（只用于诊断日志去重）。
    pub egfx_dropped_seen: std::sync::atomic::AtomicU64,
    /// EGFX 能力已确认：用于区分「通道还没就绪」与「通道就绪但取不到输出」。
    pub egfx_ready: AtomicBool,
    /// 是否已记录过 drain 的 accessor 状态（只记一次）。
    pub egfx_drain_logged: AtomicBool,
}

impl Shared {
    pub fn new(config: Config, callbacks: Callbacks) -> Arc<Self> {
        Arc::new(Self {
            config,
            callbacks,
            abort: AtomicBool::new(false),
            runtime: Mutex::new(Runtime {
                phase: STATE_CONNECTING,
                staging: Vec::new(),
                width: 0,
                height: 0,
                last_sent_resize: None,
                pending: Vec::new(),
                deferred: Vec::new(),
                deferred_egfx: None,
                retired_staging: Vec::new(),
                locked: false,
                has_frame: false,
                frame_id: 0,
                notified_id: 0,
                frames_decoded: 0,
                frames_notified: 0,
                frames_coalesced: 0,
                generation: 0,
            }),
            input_tx: Mutex::new(None),
            pending_resize: Mutex::new(None),
            pending_monitor_layout: Mutex::new(None),
            monitor_layout_active: AtomicBool::new(false),
            display_control_ready: AtomicBool::new(false),
            display_caps: Mutex::new(None),
            socket_fd: AtomicI32::new(-1),
            counters: ByteCounters::default(),
            security: Mutex::new(None),
            timing: Timing::new(),
            local_clipboard: Mutex::new(LocalClipboard::default()),
            cancel_transfer: AtomicI32::new(0),
            cancel_upload: AtomicBool::new(false),
            drive_commands: Mutex::new(Vec::new()),
            egfx_dropped_seen: std::sync::atomic::AtomicU64::new(0),
            egfx_ready: AtomicBool::new(false),
            egfx_drain_logged: AtomicBool::new(false),
        })
    }

    /// 阶段时间线：t+毫秒 + 标签，经既有的 log 回调交给 Swift 持久化。
    pub fn mark(&self, label: &str) {
        self.log(&format!("timeline t+{:.1}ms {label}", self.timing.elapsed_ms()));
    }

    pub fn is_aborted(&self) -> bool {
        self.abort.load(Ordering::Acquire)
    }

    pub fn emit_state(&self, state: i32, code: u32) {
        {
            let mut rt = self.runtime.lock().unwrap_or_else(|e| e.into_inner());
            rt.phase = state;
        }
        if let Some(cb) = self.callbacks.state {
            // SAFETY: 回调契约由 C ABI 文档定义；user 指针由调用方持有。
            unsafe { cb(self.callbacks.user_ptr(), state, code) };
        }
    }

    pub fn log(&self, message: &str) {
        if let Some(cb) = self.callbacks.log {
            if let Ok(cstring) = CString::new(message.replace('\0', " ")) {
                // SAFETY: 同上；字符串在回调返回前保持有效。
                unsafe { cb(self.callbacks.user_ptr(), cstring.as_ptr()) };
            }
        }
    }

    pub fn fail(&self, error: &RdpError) {
        self.log(&format!("error [{}]: {}", error.code, error.message));
        if let Some(cb) = self.callbacks.error {
            if let Ok(cstring) = CString::new(error.message.replace('\0', " ")) {
                // SAFETY: 同上。
                unsafe { cb(self.callbacks.user_ptr(), error.code, cstring.as_ptr()) };
            }
        }
        self.emit_state(STATE_FAILED, error.code as u32);
    }

    pub fn emit_resize(&self, width: u32, height: u32) {
        if let Some(cb) = self.callbacks.resize {
            // SAFETY: 同上。
            unsafe { cb(self.callbacks.user_ptr(), width as i32, height as i32) };
        }
    }

    // MARK: - 音频 / 剪贴板 / 映射盘回调

    /// 写入本地剪贴板文本；截断到 1 MB 并保证 UTF-8 边界。
    pub fn set_local_clipboard_text(&self, text: String) {
        let mut truncated = text;
        if truncated.len() > crate::config::MAX_CLIPBOARD_TEXT_BYTES {
            let mut cut = crate::config::MAX_CLIPBOARD_TEXT_BYTES;
            while cut > 0 && !truncated.is_char_boundary(cut) {
                cut -= 1;
            }
            truncated.truncate(cut);
        }
        let mut local = self
            .local_clipboard
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        if local.text == truncated {
            return;
        }
        local.text = truncated;
        local.text_generation = local.text_generation.wrapping_add(1);
    }

    /// 写入本地剪贴板文件（已由调用方做完基本校验）。
    pub fn set_local_clipboard_files(&self, files: Vec<std::path::PathBuf>) {
        let mut local = self
            .local_clipboard
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        local.files = files;
        local.files_generation = local.files_generation.wrapping_add(1);
    }

    /// 请求取消指定传输（0 = 无）；由会话线程在下次检查时中止。
    pub fn request_cancel_transfer(&self, transfer_id: i32) {
        if transfer_id > 0 {
            self.cancel_transfer.store(transfer_id, Ordering::Release);
        }
    }

    pub fn is_transfer_cancelled(&self, transfer_id: i32) -> bool {
        self.cancel_transfer.load(Ordering::Acquire) == transfer_id
    }

    /// 请求取消本机 → 远端的文件发送（上传没有本地传输 ID，用独立标志）。
    pub fn request_cancel_upload(&self) {
        self.cancel_upload.store(true, Ordering::Release);
    }

    pub fn clear_upload_cancel(&self) {
        self.cancel_upload.store(false, Ordering::Release);
    }

    pub fn is_upload_cancelled(&self) -> bool {
        self.cancel_upload.load(Ordering::Acquire)
    }

    /// 入队运行期挂载（会话线程在通道就绪后调用 Rdpdr::add_dynamic_drive）。
    pub fn queue_drive_add(
        &self,
        device_id: u32,
        path: std::path::PathBuf,
        name: String,
        read_only: bool,
    ) {
        self.drive_commands
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(crate::rdpdr::DriveCommand::Add {
                device_id,
                path,
                name,
                read_only,
            });
    }

    /// 入队运行期卸载（会话线程调用 Rdpdr::remove_drive）。
    pub fn queue_drive_remove(&self, device_id: u32) {
        self.drive_commands
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .push(crate::rdpdr::DriveCommand::Remove { device_id });
    }

    pub fn take_drive_commands(&self) -> Vec<crate::rdpdr::DriveCommand> {
        std::mem::take(
            &mut *self
                .drive_commands
                .lock()
                .unwrap_or_else(|e| e.into_inner()),
        )
    }

    /// 取出本地文本与 generation（会话线程轮询用）。
    pub fn local_clipboard_text(&self) -> (String, u64) {
        let local = self
            .local_clipboard
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        (local.text.clone(), local.text_generation)
    }

    /// 取出本地文件与 generation（会话线程轮询用）。
    pub fn local_clipboard_files(&self) -> (Vec<std::path::PathBuf>, u64) {
        let local = self
            .local_clipboard
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        (local.files.clone(), local.files_generation)
    }

    pub fn emit_audio_pcm(&self, sample_rate: u32, channels: u16, data: &[u8]) {
        if let Some(cb) = self.callbacks.audio_pcm {
            let len = i32::try_from(data.len()).unwrap_or(i32::MAX);
            // SAFETY: data 在回调返回前保持有效；Swift 侧必须立即复制。
            unsafe {
                cb(
                    self.callbacks.user_ptr(),
                    sample_rate as i32,
                    channels as i32,
                    data.as_ptr(),
                    len,
                )
            };
        }
    }

    pub fn emit_audio_volume(&self, left: u16, right: u16) {
        if let Some(cb) = self.callbacks.audio_volume {
            // SAFETY: 同上。
            unsafe { cb(self.callbacks.user_ptr(), left as i32, right as i32) };
        }
    }

    pub fn emit_clipboard_text(&self, text: &str) {
        if let Some(cb) = self.callbacks.clipboard_text {
            let bytes = text.as_bytes();
            let len = i32::try_from(bytes.len()).unwrap_or(i32::MAX);
            // SAFETY: 字符串在回调返回前保持有效。
            unsafe { cb(self.callbacks.user_ptr(), bytes.as_ptr() as *const c_char, len) };
        }
    }

    pub fn emit_remote_files(&self, files: &[RemoteFileInfo], transfer_id: i32) {
        let Some(cb) = self.callbacks.remote_files else {
            return;
        };
        let names: Vec<CString> = files
            .iter()
            .filter_map(|file| CString::new(file.name.replace('\0', " ")).ok())
            .collect();
        let infos: Vec<FileInfo> = names
            .iter()
            .zip(files.iter())
            .map(|(name, file)| FileInfo {
                name: name.as_ptr(),
                size: file.size,
                is_dir: u32::from(file.is_dir),
            })
            .collect();
        // SAFETY: names 与 infos 在回调返回前保持有效。
        unsafe { cb(self.callbacks.user_ptr(), infos.as_ptr(), infos.len() as i32, transfer_id) };
    }

    pub fn emit_file_progress(&self, transfer_id: i32, index: i32, transferred: u64, total: u64) {
        if let Some(cb) = self.callbacks.file_progress {
            // SAFETY: 同上。
            unsafe { cb(self.callbacks.user_ptr(), transfer_id, index, transferred, total) };
        }
    }

    pub fn emit_file_complete(&self, transfer_id: i32, dir: &str, ok: bool) {
        if let Some(cb) = self.callbacks.file_complete {
            if let Ok(cstring) = CString::new(dir.replace('\0', " ")) {
                // SAFETY: 同上。
                unsafe {
                    cb(
                        self.callbacks.user_ptr(),
                        transfer_id,
                        cstring.as_ptr(),
                        i32::from(ok),
                    )
                };
            }
        }
    }

    pub fn emit_clipboard_error(&self, code: i32, message: &str) {
        self.log(&format!("clipboard error [{code}]: {message}"));
        if let Some(cb) = self.callbacks.clipboard_error {
            if let Ok(cstring) = CString::new(message.replace('\0', " ")) {
                // SAFETY: 同上。
                unsafe { cb(self.callbacks.user_ptr(), code, cstring.as_ptr()) };
            }
        }
    }

    pub fn emit_drive_state(&self, state: i32) {
        if let Some(cb) = self.callbacks.drive_state {
            // SAFETY: 同上。
            unsafe { cb(self.callbacks.user_ptr(), state) };
        }
    }

    pub fn set_socket_fd(&self, fd: i32) {
        self.socket_fd.store(fd, Ordering::Release);
    }

    pub fn clear_socket_fd(&self) {
        self.socket_fd.store(-1, Ordering::Release);
    }

    /// 读取内核 TCP 平滑 RTT（tcpi_srtt，毫秒）。
    ///
    /// 只返回真实测量值：socket 已关闭、未建立、或 peer 端口与本次会话不符
    /// （fd 被复用）时返回 None，调用方显示 N/A，不估算、不填占位值。
    pub fn tcp_rtt_ms(&self) -> Option<f64> {
        let fd = self.socket_fd.load(Ordering::Acquire);
        if fd < 0 {
            return None;
        }
        // SAFETY: fd 由本会话的 TcpStream 持有；getsockopt/getpeername 只读内核状态。
        unsafe {
            let mut info: libc::tcp_connection_info = std::mem::zeroed();
            let mut info_len = std::mem::size_of::<libc::tcp_connection_info>() as libc::socklen_t;
            // 内核只回填它认识的字段：macOS 27 的 tcp_connection_info 实际为 112 字节，
            // 而 libc 0.2 的结构体（含 TFO 位域展开了多个 u32）更大。不能要求
            // info_len >= size_of::<...>()，否则永远拿不到 RTT（真机表现为「延迟 N/A」）。
            // 只需保证 tcpi_srtt 落在内核已写回的公共前缀内即可。
            const SRTT_END: usize =
                std::mem::offset_of!(libc::tcp_connection_info, tcpi_srtt) + 4;
            if libc::getsockopt(
                fd,
                libc::IPPROTO_TCP,
                libc::TCP_CONNECTION_INFO,
                &mut info as *mut _ as *mut c_void,
                &mut info_len,
            ) != 0
                || (info_len as usize) < SRTT_END
            {
                return None;
            }
            // TCPS_ESTABLISHED = 4；非连接态不提供 RTT。
            if info.tcpi_state != 4 {
                return None;
            }
            // 内核 RTT 精度为 1ms：srtt=0 表示「已建立且平均值 <1ms」（局域网常见），
            // 不是「无样本」。优先 srtt，其次最近一次 rttcur；两者都为 0 时如实返回
            // 0ms（UI 显示 <1ms），不再误判为 N/A。
            let rtt = if info.tcpi_srtt > 0 {
                info.tcpi_srtt
            } else {
                info.tcpi_rttcur
            };
            // 防止 fd 已关闭并被其它连接复用：核对 peer 端口与本会话一致。
            let mut addr: libc::sockaddr_in = std::mem::zeroed();
            let mut addr_len = std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t;
            if libc::getpeername(fd, &mut addr as *mut _ as *mut libc::sockaddr, &mut addr_len) != 0 {
                return None;
            }
            if u16::from_be(addr.sin_port) != self.config.port {
                return None;
            }
            Some(f64::from(rtt))
        }
    }

    /// 初始化暂存缓冲（连接建立时一次；之后尺寸变化走 DeactivateAll 终止路径）。
    ///
    /// 若 Swift 正持有旧 staging 的裸指针（`locked`），旧缓冲移入
    /// `retired_staging`，直到 `unlock_frame` 才释放，避免 use-after-free。
    fn init_staging(&self, width: u16, height: u16) {
        let mut rt = self.runtime.lock().unwrap_or_else(|e| e.into_inner());
        let new = vec![0u8; usize::from(width) * usize::from(height) * 4];
        let old = std::mem::replace(&mut rt.staging, new);
        if rt.locked {
            rt.retired_staging.push(old);
        }
        rt.width = width as u32;
        rt.height = height as u32;
        rt.pending.clear();
        rt.deferred.clear();
        rt.deferred_egfx = None;
        rt.has_frame = false;
        rt.generation = rt.generation.wrapping_add(1);
    }

    /// EGFX `ResetGraphics`：服务端给出新的输出尺寸。
    ///
    /// 不在这里伪造一帧：旧纹理保留在屏幕上，等第一条真实 EGFX 输出到达后
    /// 再由 `lock_frame` 触发 Swift 重建纹理并整帧上传，避免 resize 黑闪。
    fn reset_output(&self, width: u16, height: u16) {
        let (old_w, old_h) = {
            let rt = self.runtime.lock().unwrap_or_else(|e| e.into_inner());
            (rt.width, rt.height)
        };
        if old_w == u32::from(width) && old_h == u32::from(height) {
            return;
        }
        self.init_staging(width, height);
        self.mark(&format!(
            "egfx_output_reset {}x{} -> {}x{}",
            old_w, old_h, width, height
        ));
        self.emit_resize(width as u32, height as u32);
    }

    fn mark_rect(&self, image: &DecodedImage, rect: InclusiveRectangle) {
        let image_width = image.width();
        let image_height = image.height();
        // EGFX 的 ResetGraphics 由上游 ActiveStage 直接作用在 DecodedImage 上，
        // 本层 staging 不会收到该通知（上游会先 drain 掉 pending reset）。
        // 若不同步，随后 copy_rect_bgra 会以旧的 width*4 作为源 stride 读新缓冲，
        // 每行错开 (新宽-旧宽)*4 字节，整幅画面呈斜切。
        let (stale, old_w, old_h) = {
            let rt = self.runtime.lock().unwrap_or_else(|e| e.into_inner());
            (
                rt.width != u32::from(image_width) || rt.height != u32::from(image_height),
                rt.width,
                rt.height,
            )
        };
        if stale {
            self.init_staging(image_width, image_height);
            self.mark(&format!(
                "staging_sync {}x{} -> {}x{}",
                old_w, old_h, image_width, image_height
            ));
            self.emit_resize(u32::from(image_width), u32::from(image_height));
        }

        let width = i32::from(image_width);
        let height = i32::from(image_height);
        let raw = Rect {
            x: i32::from(rect.left),
            y: i32::from(rect.top),
            w: i32::from(rect.right) - i32::from(rect.left) + 1,
            h: i32::from(rect.bottom) - i32::from(rect.top) + 1,
        };
        let Some(rect) = clamp_rect(raw, width, height) else {
            return;
        };

        let mut rt = self.runtime.lock().unwrap_or_else(|e| e.into_inner());
        rt.frames_decoded += 1;
        rt.frame_id += 1;
        if rt.frame_id > rt.notified_id {
            // 上一帧尚未被消费（未 lock 或尚未通知），记为合并而非丢弃。
            if rt.has_frame {
                rt.frames_coalesced += 1;
            }
        }
        if rt.locked {
            merge_rect(&mut rt.deferred, rect, MAX_RECTS);
            return;
        }
        let stride = rt.width as usize * 4;
        let copy_start = Instant::now();
        copy_rect_bgra(&mut rt.staging, image.data(), stride, rect);
        self.timing.push_copy(copy_start.elapsed());
        self.timing
            .add_copy(rect.w.max(0) as u64 * rect.h.max(0) as u64, 1);
        merge_rect(&mut rt.pending, rect, MAX_RECTS);
        rt.has_frame = true;
    }

    /// EGFX 输出：RGBA8888 + ExclusiveRectangle → BGRA32 staging。
    ///
    /// `OutputUpdate::data` 是瞬时的，Swift 持锁时必须复制到延迟缓冲，
    /// 不能像 GDI 那样解锁后从 `DecodedImage` 重拷。
    fn apply_egfx_update(&self, update: &ironrdp_egfx::compositor::OutputUpdate) {
        let region = &update.region;
        let mut rt = self.runtime.lock().unwrap_or_else(|e| e.into_inner());
        if rt.staging.is_empty() {
            return;
        }
        if region.right > rt.width as u16 || region.bottom > rt.height as u16 {
            let (sw, sh) = (rt.width, rt.height);
            drop(rt);
            self.log(&format!(
                "egfx_out_of_bounds region={}x{}+{},{} staging={}x{}",
                region.right.saturating_sub(region.left),
                region.bottom.saturating_sub(region.top),
                region.left,
                region.top,
                sw,
                sh,
            ));
            return;
        }
        let src_width = usize::from(region.right.saturating_sub(region.left));
        let src_height = usize::from(region.bottom.saturating_sub(region.top));
        let src_stride = src_width.saturating_mul(4);
        if src_width == 0 || src_height == 0 || update.data.len() < src_stride * src_height {
            drop(rt);
            self.log(&format!(
                "egfx_short_data region={}x{} data_len={} expected={}",
                src_width,
                src_height,
                update.data.len(),
                src_stride * src_height
            ));
            return;
        }
        let rect = Rect {
            x: i32::from(region.left),
            y: i32::from(region.top),
            w: i32::from(region.right - region.left),
            h: i32::from(region.bottom - region.top),
        };
        let Some(rect) = clamp_rect(rect, rt.width as i32, rt.height as i32) else {
            return;
        };

        rt.frames_decoded += 1;
        rt.frame_id += 1;
        if rt.frame_id > rt.notified_id && rt.has_frame {
            rt.frames_coalesced += 1;
        }

        let copy_start = Instant::now();
        if rt.locked {
            let width = rt.width;
            let height = rt.height;
            let w = rect.w.max(0) as usize;
            let h = rect.h.max(0) as usize;
            let needed = w * h * 4;
            if needed > 0 {
                // 只转换/保存实际脏矩形，避免整帧延迟缓冲。
                let mut patch = vec![0u8; needed];
                write_bgra_from_rgba(
                    &mut patch,
                    w * 4,
                    Rect { x: 0, y: 0, w: rect.w, h: rect.h },
                    &update.data,
                    src_stride,
                );
                let mut deferred = rt.deferred_egfx.take().unwrap_or_else(|| DeferredEgfx {
                    width,
                    height,
                    patches: Vec::new(),
                    total_bytes: 0,
                    full: None,
                    full_rects: Vec::new(),
                });
                if deferred.width != width || deferred.height != height {
                    deferred.width = width;
                    deferred.height = height;
                    deferred.patches.clear();
                    deferred.total_bytes = 0;
                    deferred.full = None;
                    deferred.full_rects.clear();
                }
                let patch = EgfxPatch { rect, data: patch };
                if let Some(full) = deferred.full.as_mut() {
                    blit_patch_bgra(full, width as usize * 4, &patch);
                    merge_rect(&mut deferred.full_rects, rect, MAX_RECTS);
                } else if deferred.total_bytes + needed > MAX_DEFERRED_EGFX_BYTES {
                    merge_deferred_to_full(&mut deferred, patch, &rt.staging);
                } else {
                    deferred.total_bytes += needed;
                    deferred.patches.push(patch);
                }
                rt.deferred_egfx = Some(deferred);
            }
        } else {
            let stride = rt.width as usize * 4;
            write_bgra_from_rgba(
                &mut rt.staging,
                stride,
                rect,
                &update.data,
                src_stride,
            );
            merge_rect(&mut rt.pending, rect, MAX_RECTS);
            rt.has_frame = true;
            self.timing.push_copy(copy_start.elapsed());
        }
        self.timing
            .add_copy(rect.w.max(0) as u64 * rect.h.max(0) as u64, 1);
        self.timing.add_egfx_update();
    }

    /// Swift 解锁后，把持锁期间到达的更新补拷贝进暂存。
    fn flush_deferred(&self, image: &DecodedImage) {
        let mut rt = self.runtime.lock().unwrap_or_else(|e| e.into_inner());
        if rt.locked {
            return;
        }
        let deferred = std::mem::take(&mut rt.deferred);
        let stride = rt.width as usize * 4;
        for rect in deferred {
            let copy_start = Instant::now();
            copy_rect_bgra(&mut rt.staging, image.data(), stride, rect);
            self.timing.push_copy(copy_start.elapsed());
            self.timing
                .add_copy(rect.w.max(0) as u64 * rect.h.max(0) as u64, 1);
            merge_rect(&mut rt.pending, rect, MAX_RECTS);
        }
        if let Some(egfx) = rt.deferred_egfx.take() {
            if egfx.width == rt.width && egfx.height == rt.height {
                let copy_start = Instant::now();
                let stride = rt.width as usize * 4;
                let copied_pixels: u64;
                let copied_rects: u64;
                if let Some(full) = egfx.full {
                    // 溢出回退：只回写 full 覆盖的脏矩形（full 以回退时的 staging 为底）。
                    let mut copied = 0u64;
                    let mut rect_count = 0u64;
                    if rt.staging.len() == full.len() {
                        for rect in &egfx.full_rects {
                            copy_rect_bgra(&mut rt.staging, &full, stride, *rect);
                            merge_rect(&mut rt.pending, *rect, MAX_RECTS);
                            copied += rect.w.max(0) as u64 * rect.h.max(0) as u64;
                            rect_count += 1;
                        }
                        if !egfx.full_rects.is_empty() {
                            rt.has_frame = true;
                        }
                    }
                    copied_pixels = copied;
                    copied_rects = rect_count;
                } else {
                    for patch in &egfx.patches {
                        blit_patch_bgra(&mut rt.staging, stride, patch);
                        merge_rect(&mut rt.pending, patch.rect, MAX_RECTS);
                    }
                    if !egfx.patches.is_empty() {
                        rt.has_frame = true;
                    }
                    copied_pixels = egfx.patches
                        .iter()
                        .map(|p| p.rect.w.max(0) as u64 * p.rect.h.max(0) as u64)
                        .sum();
                    copied_rects = egfx.patches.len() as u64;
                }
                self.timing.push_copy(copy_start.elapsed());
                self.timing.add_copy(copied_pixels, copied_rects);
            } else {
                drop(rt);
                self.log("egfx_deferred_resize_mismatch; frame dropped");
                return;
            }
        }
    }

    /// 会话线程：有新帧且未被持锁时通知 Swift（每帧至多一次）。
    fn maybe_notify_frame(&self) {
        let (frame_id, cb) = {
            let mut rt = self.runtime.lock().unwrap_or_else(|e| e.into_inner());
            if rt.locked || !rt.has_frame || rt.frame_id <= rt.notified_id {
                return;
            }
            rt.notified_id = rt.frame_id;
            rt.frames_notified += 1;
            (rt.frame_id, self.callbacks.frame)
        };
        let first = self.timing.note_notify();
        if first {
            self.mark("first_frame_notify");
        }
        if let Some(cb) = cb {
            // SAFETY: 同上。
            unsafe { cb(self.callbacks.user_ptr(), frame_id as u32) };
        }
    }
}

impl Runtime {
    fn rects_for_lock(&mut self, capacity: usize) -> Vec<Rect> {
        let capacity = capacity.max(1);
        if self.pending.len() <= capacity {
            return std::mem::take(&mut self.pending);
        }
        let mut envelope = self.pending[0];
        for rect in &self.pending[1..] {
            let right = (envelope.x + envelope.w).max(rect.x + rect.w);
            let bottom = (envelope.y + envelope.h).max(rect.y + rect.h);
            let x = envelope.x.min(rect.x);
            let y = envelope.y.min(rect.y);
            envelope = Rect {
                x,
                y,
                w: right - x,
                h: bottom - y,
            };
        }
        self.pending.clear();
        vec![envelope]
    }
}

pub struct LockedFrame {
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub rects: Vec<Rect>,
    pub frame_id: u32,
    /// 暂存缓冲首地址；在 unlock_frame 之前保持有效（Rust 不会写入该区域）。
    pub data_ptr: *const u8,
}

/// Swift 侧 lock_frame 的实现核心。
pub fn lock_frame(shared: &Shared, rect_capacity: i32) -> Option<LockedFrame> {
    let mut rt = shared.runtime.lock().unwrap_or_else(|e| e.into_inner());
    if rt.locked || rt.staging.is_empty() {
        return None;
    }
    if rt.pending.is_empty() && !rt.has_frame {
        return None;
    }
    let rects = rt.rects_for_lock(rect_capacity.max(0) as usize);
    let consumed_id = rt.frame_id;
    rt.notified_id = consumed_id;
    rt.locked = true;
    Some(LockedFrame {
        width: rt.width,
        height: rt.height,
        stride: rt.width * 4,
        rects,
        frame_id: consumed_id as u32,
        data_ptr: rt.staging.as_ptr(),
    })
}

pub fn unlock_frame(shared: &Shared) {
    let mut rt = shared.runtime.lock().unwrap_or_else(|e| e.into_inner());
    rt.locked = false;
    // Swift 已经拷贝完并释放了旧指针，可以安全丢弃 resize 前的 staging。
    rt.retired_staging.clear();
}

/// EGFX 输出为 RGBA8888，现有 staging 为 BGRA32，逐像素转换（行跨度独立）。
fn write_bgra_from_rgba(
    dst: &mut [u8],
    dst_stride: usize,
    rect: Rect,
    src: &[u8],
    src_stride: usize,
) {
    let w = rect.w.max(0) as usize;
    let h = rect.h.max(0) as usize;
    if w == 0 || h == 0 {
        return;
    }
    for row in 0..h {
        let y = rect.y as usize + row;
        let dst_row = y.saturating_mul(dst_stride) + rect.x as usize * 4;
        let src_row = row * src_stride;
        for col in 0..w {
            let di = dst_row + col * 4;
            let si = src_row + col * 4;
            if di + 4 > dst.len() || si + 4 > src.len() {
                return;
            }
            // RGBA -> BGRA
            dst[di] = src[si + 2];
            dst[di + 1] = src[si + 1];
            dst[di + 2] = src[si];
            dst[di + 3] = src[si + 3];
        }
    }
}

pub fn push_input(shared: &Shared, event: InputEvent) {
    let guard = shared.input_tx.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(tx) = guard.as_ref() {
        if tx.send((event, Instant::now())).is_err() {
            shared.log("input queue closed; event dropped");
        }
    } else {
        shared.log("input ignored: session is not running");
    }
}

/// 动态分辨率静默去抖窗口（500ms 口径）：
/// 目标最后一次变化后 500ms 才下发，避免拖动窗口时反复 resize。
const RESIZE_DEBOUNCE: Duration = Duration::from_millis(500);

/// 主线程调用：登记一次远端分辨率目标。返回 false 仅表示参数非法。
pub fn request_resize(
    shared: &Shared,
    width: i32,
    height: i32,
    desktop_scale_percent: u32,
    force: bool,
) -> bool {
    if width <= 0 || height <= 0 {
        shared.log(&format!("resize ignored: invalid size {width}x{height}"));
        return false;
    }
    // 多屏布局生效期间不接受单屏尺寸：远端桌面由显示器布局决定，
    // 否则窗口测量会立刻把多屏覆盖回单屏。切回单屏走 set_monitor_layout（单屏布局）。
    if shared.monitor_layout_active.load(Ordering::Acquire) {
        shared.log("resize ignored: multi-monitor layout is active");
        return false;
    }
    // MS-RDPEDISP：宽 200..8192 且必须为偶数；高 200..8192；scale 100..500。
    let mut w = (width as u32).clamp(200, 8192);
    if w % 2 == 1 {
        w += 1;
    }
    let h = (height as u32).clamp(200, 8192);
    let scale = if desktop_scale_percent < 100 {
        100
    } else {
        desktop_scale_percent.min(500)
    };
    let now = Instant::now();
    let mut guard = shared
        .pending_resize
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    let target_changed = match guard.as_ref() {
        Some(pending) => pending.width != w || pending.height != h || pending.scale != scale,
        None => true,
    };
    if target_changed {
        *guard = Some(PendingResize {
            width: w,
            height: h,
            scale,
            since: now,
            force,
        });
    } else if let Some(pending) = guard.as_mut() {
        // 重复上报同一目标不重置静默计时；仅升级 force。
        if force {
            pending.force = true;
        }
    }
    true
}

fn clear_pending_resize(shared: &Shared, width: u32, height: u32, scale: u32) {
    let mut guard = shared
        .pending_resize
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if matches!(*guard, Some(p) if p.width == width && p.height == height && p.scale == scale) {
        *guard = None;
    }
}

/// 单次布局允许的最大显示器数（MS-RDPEDISP 上限远大于此；与 Swift 侧一致）。
const MAX_MONITORS_PER_LAYOUT: usize = 16;
/// 多显示器布局静默去抖窗口：比单屏 resize 短（用户是显式操作，不是拖动）。
const MONITOR_LAYOUT_DEBOUNCE: Duration = Duration::from_millis(300);

/// 主线程调用：登记一次多显示器布局。返回 false 仅表示参数非法。
///
/// 真正下发由会话线程完成（`process_pending_monitor_layout`）：布局必须在
/// DisplayControl 能力集到达之后才能编码，且服务端会走 Deactivation-Reactivation，
/// 新桌面尺寸通过 resize 回调回报。
pub fn set_monitor_layout(shared: &Shared, monitors: &[MonitorSpec]) -> bool {
    if monitors.is_empty() || monitors.len() > MAX_MONITORS_PER_LAYOUT {
        shared.log(&format!(
            "monitor layout ignored: {} monitors (allowed 1..={MAX_MONITORS_PER_LAYOUT})",
            monitors.len()
        ));
        return false;
    }
    if monitors.iter().filter(|m| m.primary).count() != 1 {
        shared.log("monitor layout ignored: exactly one primary monitor is required");
        return false;
    }
    let mut guard = shared
        .pending_monitor_layout
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    // 单屏布局 = 退回单屏：立刻解除"多屏生效"闸门，让后续 resize 可用。
    if monitors.len() == 1 {
        shared.monitor_layout_active.store(false, Ordering::Release);
    }
    *guard = Some(PendingMonitorLayout {
        monitors: monitors.to_vec(),
        since: Instant::now(),
    });
    true
}

fn clear_pending_monitor_layout(shared: &Shared, monitors: &[MonitorSpec]) {
    let mut guard = shared
        .pending_monitor_layout
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if matches!(guard.as_ref(), Some(p) if p.monitors.as_slice() == monitors) {
        *guard = None;
    }
}

/// 由纯值描述构造协议布局（主屏 (0,0)、尺寸取偶并钳位、方向按宽高推断）。
fn build_monitor_layout(
    monitors: &[MonitorSpec],
) -> std::result::Result<DisplayControlMonitorLayout, String> {
    let mut entries = Vec::with_capacity(monitors.len());
    for spec in monitors {
        let (width, height) = MonitorLayoutEntry::adjust_display_size(spec.width, spec.height);
        let orientation = if height > width {
            MonitorOrientation::Portrait
        } else {
            MonitorOrientation::Landscape
        };
        let created = if spec.primary {
            MonitorLayoutEntry::new_primary(width, height)
        } else {
            MonitorLayoutEntry::new_secondary(width, height)
        };
        let mut entry = created
            .map_err(|error| format!("monitor entry {width}x{height}: {error:?}"))?
            .with_orientation(orientation);
        entry = entry
            .with_position(spec.left, spec.top)
            .map_err(|error| format!("monitor position ({}, {}): {error:?}", spec.left, spec.top))?;
        if spec.desktop_scale_percent >= 100 {
            let scale = MonitorLayoutEntry::adjust_desktop_scale_factor(spec.desktop_scale_percent);
            entry = entry
                .with_desktop_scale_factor(scale)
                .map_err(|error| format!("monitor scale {scale}%: {error:?}"))?;
        }
        entries.push(entry);
    }
    DisplayControlMonitorLayout::new(&entries).map_err(|error| format!("monitor layout: {error:?}"))
}

/// 会话线程：去抖后把待发多屏布局经 DisplayControl 通道下发。
fn process_pending_monitor_layout(
    shared: &Shared,
    stage: &mut ActiveStage,
    framed: &mut RdpFramed,
) {
    let (monitors, debounce_elapsed) = {
        let guard = shared
            .pending_monitor_layout
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        match guard.as_ref() {
            Some(pending) => (
                pending.monitors.clone(),
                Instant::now().duration_since(pending.since) >= MONITOR_LAYOUT_DEBOUNCE,
            ),
            None => return,
        }
    };
    if !debounce_elapsed {
        return;
    }
    // 能力集到达代表通道可下发；未到达前保留待发请求（不做任何伪造）。
    if !shared.display_control_ready.load(Ordering::Acquire) {
        return;
    }
    let layout = match build_monitor_layout(&monitors) {
        Ok(layout) => layout,
        Err(error) => {
            shared.log(&format!("monitor layout rejected: {error}"));
            clear_pending_monitor_layout(shared, &monitors);
            return;
        }
    };
    let (desktop_width, desktop_height) = layout.desktop_size();
    match stage.encode_monitor_layout(&layout) {
        None => {
            // 通道已就绪但 DVC 尚未 attach：保留待发，下一轮再试。
        }
        Some(Err(error)) => {
            shared.log(&format!("monitor layout encode failed: {error}"));
            clear_pending_monitor_layout(shared, &monitors);
        }
        Some(Ok(frame)) => match framed.write_all(&frame) {
            Ok(()) => {
                shared
                    .monitor_layout_active
                    .store(monitors.len() > 1, Ordering::Release);
                if monitors.len() > 1 {
                    // 多屏布局生效后，之前排队的单屏 resize 不能再发出。
                    let mut pending = shared
                        .pending_resize
                        .lock()
                        .unwrap_or_else(|e| e.into_inner());
                    *pending = None;
                }
                shared.log(&format!(
                    "monitor layout sent: {} monitors desktop={}x{}",
                    monitors.len(),
                    desktop_width,
                    desktop_height
                ));
                clear_pending_monitor_layout(shared, &monitors);
            }
            Err(error) => {
                shared.log(&format!("monitor layout write failed: {error}"));
            }
        },
    }
}

/// 会话线程：按去抖窗口把待发分辨率经 DisplayControl 通道下发。
/// 处理运行期 RDPDR 驱动器增删（主线程入队 → 会话线程即时通告）。
///
/// 与 Netcatty 的 WasmDriveBackend 相同：`Rdpdr::add_dynamic_drive` 在
/// post-logon 后立即发送 DeviceListAnnounce；`remove_drive` 先让后端释放，
/// 再发送 DeviceListRemove。失败只记录日志，不影响图形会话。
fn process_drive_commands(shared: &Arc<Shared>, stage: &mut ActiveStage, framed: &mut RdpFramed) {
    let commands = shared.take_drive_commands();
    if commands.is_empty() {
        return;
    }
    for command in commands {
        let mut cleanup_device = None;
        let (label, result) = {
            let Some(rdpdr) = stage.get_svc_processor_mut::<Rdpdr>() else {
                shared.log("drive command ignored: RDPDR channel is not available");
                continue;
            };
            match command {
                DriveCommand::Add {
                    device_id,
                    path,
                    name,
                    read_only,
                } => {
                    if let Some(backend) = rdpdr.downcast_backend_mut::<MultiDriveBackend>() {
                        backend.prepare_drive(device_id, path, read_only);
                    } else {
                        shared.log("drive_add ignored: unexpected RDPDR backend");
                        continue;
                    }
                    cleanup_device = Some(device_id);
                    (
                        format!(
                            "drive_add device_id={device_id} name={name} read_only={read_only}"
                        ),
                        rdpdr.add_dynamic_drive(device_id, name),
                    )
                }
                DriveCommand::Remove { device_id } => (
                    format!("drive_remove device_id={device_id}"),
                    rdpdr.remove_drive(device_id),
                ),
            }
        };

        match result {
            Ok(messages) => {
                shared.log(&format!(
                    "{label} ok announced={}",
                    !messages.is_empty()
                ));
                if messages.is_empty() {
                    continue;
                }
                match stage.process_svc_processor_messages(
                    SvcProcessorMessages::<Rdpdr>::new(messages),
                ) {
                    Ok(frame) if !frame.is_empty() => {
                        if let Err(error) = framed.write_all(&frame) {
                            shared.log(&format!("{label} write failed: {error}"));
                        }
                    }
                    Ok(_) => {}
                    Err(error) => shared.log(&format!("{label} encode failed: {error}")),
                }
            }
            Err(error) => {
                shared.log(&format!("{label} failed: {error}"));
                if let Some(device_id) = cleanup_device {
                    if let Some(rdpdr) = stage.get_svc_processor_mut::<Rdpdr>() {
                        if let Some(backend) =
                            rdpdr.downcast_backend_mut::<MultiDriveBackend>()
                        {
                            backend.forget_drive(device_id);
                        }
                    }
                }
            }
        }
    }
}

/// 首帧看门狗的重试时刻（毫秒）：覆盖 Windows 11 会话迟迟不就绪的整段时间。
const FIRST_FRAME_REDRAW_SCHEDULE_MS: [u64; 6] = [500, 1500, 3000, 6000, 12000, 20000];

/// 已出图后单个坏 PDU 的容忍次数（连续计数，成功处理一个 PDU 即清零）。
/// 超过上限才终止会话，避免真正损坏的图形流让会话永久静默丢帧。
const MAX_CONSECUTIVE_FASTPATH_PDU_ERRORS: u32 = 2;
const MAX_CONSECUTIVE_DVC_PDU_ERRORS: u32 = 8;
/// 「更新指向已销毁表面」：重连到仍存活的 Windows 会话时，服务端 EGFX 状态可能
/// 落后于客户端 ResetGraphics 后的表面表。该 PDU 只是过期数据，可以大量跳过；
/// 每次跳过都会（节流）请求整屏重绘，服务端后续的 CreateSurface/ResetGraphics
/// 会自行恢复。预算足够大，避免持续性的过期更新很快再次触发失败。
const MAX_STALE_SURFACE_PDU_ERRORS: u32 = 512;
/// 跳过 EGFX 坏包后请求整屏重绘的节流间隔。
const EGFX_RECOVERY_REDRAW_INTERVAL: Duration = Duration::from_secs(2);

/// 已出图后，一个 PDU 解码失败是否可以跳过继续读取后续更新。
fn pdu_error_recoverable(
    is_fast_path: bool,
    is_dvc: bool,
    is_stale_surface: bool,
    first_frame: bool,
    consecutive_errors: u32,
    stale_surface_errors: u32,
) -> bool {
    if first_frame {
        return false;
    }
    if is_stale_surface && stale_surface_errors < MAX_STALE_SURFACE_PDU_ERRORS {
        return true;
    }
    if is_fast_path {
        consecutive_errors < MAX_CONSECUTIVE_FASTPATH_PDU_ERRORS
    } else if is_dvc {
        consecutive_errors < MAX_CONSECUTIVE_DVC_PDU_ERRORS
    } else {
        false
    }
}

/// 当前 staging 尺寸（服务端可能已通过 ResetGraphics 改变桌面尺寸）。
fn current_desktop_size(shared: &Shared) -> (u32, u32) {
    let rt = shared.runtime.lock().unwrap_or_else(|e| e.into_inner());
    (rt.width, rt.height)
}

fn process_pending_resize(
    shared: &Shared,
    stage: &mut ActiveStage,
    framed: &mut RdpFramed,
) {
    let request = {
        let guard = shared
            .pending_resize
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        match *guard {
            Some(pending) => pending,
            None => return,
        }
    };
    if Instant::now().duration_since(request.since) < RESIZE_DEBOUNCE {
        return;
    }
    // 多屏布局生效时不发单屏尺寸（防御性：Swift 侧已在多屏模式屏蔽）。
    if shared.monitor_layout_active.load(Ordering::Acquire) {
        return;
    }
    // 能力集到达代表 DVC 已 Create 且可下发；未到达前保留待发请求。
    if !shared.display_control_ready.load(Ordering::Acquire) {
        return;
    }
    let (current_w, current_h, last_sent) = {
        let rt = shared.runtime.lock().unwrap_or_else(|e| e.into_inner());
        (rt.width, rt.height, rt.last_sent_resize)
    };
    // 吸附 ±1px 到服务端当前尺寸：视图测量常带 1px 抖动，避免“假变化”被丢弃。
    let mut target = (request.width, request.height);
    if current_w > 0
        && current_h > 0
        && (i64::from(target.0) - i64::from(current_w)).abs() <= 1
        && (i64::from(target.1) - i64::from(current_h)).abs() <= 1
    {
        target = (current_w, current_h);
    }
    if !request.force && last_sent == Some((target.0, target.1, request.scale)) {
        clear_pending_resize(shared, request.width, request.height, request.scale);
        return;
    }
    match stage.encode_resize(target.0, target.1, Some(request.scale), None) {
        None => {
            // 通道已就绪但尚未 attach：保留待发，下一轮再试（不刷日志）。
        }
        Some(Err(error)) => {
            shared.log(&format!("resize encode failed: {error}"));
            clear_pending_resize(shared, request.width, request.height, request.scale);
        }
        Some(Ok(frame)) => match framed.write_all(&frame) {
            Ok(()) => {
                {
                    let mut rt = shared.runtime.lock().unwrap_or_else(|e| e.into_inner());
                    rt.last_sent_resize = Some((target.0, target.1, request.scale));
                }
                shared.log(&format!(
                    "resize request sent: {}x{} scale={}%",
                    target.0, target.1, request.scale
                ));
                clear_pending_resize(shared, request.width, request.height, request.scale);
            }
            Err(error) => {
                shared.log(&format!("resize write failed: {error}"));
            }
        },
    }
}

/// 首帧等待期间主动请求服务端重绘整屏（MS-RDPBCGR Refresh Rect PDU）。
///
/// 这是协议允许的客户端请求，不是伪造首帧：服务端可忽略，也不会改变认证、
/// 能力协商或图形通道选择。只用于「会话已激活但迟迟没有 GraphicsUpdate」，
/// 让静态桌面/锁屏也立即产生一次真实绘制。
/// 首帧等待期间请求服务端重绘整屏（MS-RDPBCGR 2.2.11.3.1）。
///
/// 优先用 Suppress Output 开关（先抑制、再恢复整屏）：IronRDP 文档与微软规范都把它
/// 列为「服务端忽略 Refresh Rect」时的兼容做法——部分 Windows 11 会话在激活后
/// 迟迟不推图形，收到「恢复显示」后才立即重绘。服务端不支持该 PDU 时自动退回
/// Refresh Rect。两者都是协议内允许的客户端请求，不伪造帧、不影响认证与协商。
fn request_full_redraw(
    shared: &Shared,
    stage: &ActiveStage,
    framed: &mut RdpFramed,
    width: u32,
    height: u32,
) -> bool {
    let (Ok(w), Ok(h)) = (u16::try_from(width), u16::try_from(height)) else {
        return false;
    };
    if w == 0 || h == 0 {
        return false;
    }
    match stage.request_full_redraw(w, h, true, true) {
        Ok(frames) => {
            let mut written = 0usize;
            for frame in &frames {
                match framed.write_all(frame) {
                    Ok(()) => written += 1,
                    Err(error) => {
                        shared.log(&format!("full redraw write failed: {error}"));
                        return false;
                    }
                }
            }
            shared.log(&format!(
                "full redraw requested: {width}x{height} pdus={written} \
                 (suppress-output toggle, refresh-rect fallback)"
            ));
            written > 0
        }
        Err(error) => {
            shared.log(&format!("full redraw encode failed: {error}"));
            false
        }
    }
}

/// Refresh Rect 单发（保留给排障对照：suppress output 不可用时的退化路径）。
#[allow(dead_code)]
fn send_refresh_rect(
    shared: &Shared,
    stage: &ActiveStage,
    framed: &mut RdpFramed,
    width: u32,
    height: u32,
) -> bool {
    let (Some(right), Some(bottom)) = (width.checked_sub(1), height.checked_sub(1)) else {
        return false;
    };
    if width > u32::from(u16::MAX) || height > u32::from(u16::MAX) {
        return false;
    }
    let mut buf = WriteBuf::new();
    let pdu = ShareDataPdu::RefreshRectangle(RefreshRectanglePdu {
        areas_to_refresh: vec![InclusiveRectangle {
            left: 0,
            top: 0,
            right: right as u16,
            bottom: bottom as u16,
        }],
    });
    match stage.encode_static(&mut buf, pdu) {
        Ok(length) => match framed.write_all(&buf[..length]) {
            Ok(()) => {
                shared.log(&format!("refresh rect sent: {width}x{height}"));
                true
            }
            Err(error) => {
                shared.log(&format!("refresh rect write failed: {error}"));
                false
            }
        },
        Err(error) => {
            shared.log(&format!("refresh rect encode failed: {error}"));
            false
        }
    }
}

/// 执行 Deactivation-Reactivation 序列（DisplayControl 触发 resize 后服务端必然发送）。
///
/// 该序列由 IronRDP 的 `ConnectionActivationFactory` 驱动，复用连接期协商到的
/// MCS 通道 ID；完成后返回服务端在新 Demand Active 中给出的桌面尺寸与 share_id。
fn reactivate(
    shared: &Shared,
    framed: &mut RdpFramed,
    factory: &ConnectionActivationFactory,
) -> Result<(u16, u16, u32)> {
    let mut sequence = factory.create();
    let mut buf = WriteBuf::new();
    let deadline = Instant::now() + Duration::from_secs(20);
    loop {
        if shared.is_aborted() {
            return Err(RdpError::aborted());
        }
        if Instant::now() > deadline {
            return Err(RdpError::new(
                ERR_PROTOCOL,
                "deactivation/reactivation sequence timed out",
            ));
        }
        buf.clear();
        let written = match sequence.next_pdu_hint() {
            Some(hint) => match framed.read_by_hint(hint) {
                Ok(pdu) => sequence.step(&pdu, None, &mut buf).map_err(|e| {
                    RdpError::new(ERR_PROTOCOL, format!("reactivation step: {e}"))
                })?,
                Err(error)
                    if matches!(
                        error.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                    ) =>
                {
                    continue;
                }
                Err(error) => {
                    return Err(RdpError::new(
                        ERR_TCP,
                        format!("reactivation read: {error}"),
                    ));
                }
            },
            None => sequence.step_no_input(&mut buf).map_err(|e| {
                RdpError::new(ERR_PROTOCOL, format!("reactivation finalize: {e}"))
            })?,
        };
        if let Some(length) = written.size() {
            framed
                .write_all(&buf[..length])
                .map_err(|e| RdpError::new(ERR_TCP, format!("reactivation write: {e}")))?;
        }
        if sequence.state().is_terminal() {
            break;
        }
    }
    match sequence.connection_activation_state() {
        ConnectionActivationState::Finalized {
            desktop_size,
            share_id,
            ..
        } => Ok((desktop_size.width, desktop_size.height, share_id)),
        _ => Err(RdpError::new(
            ERR_PROTOCOL,
            "reactivation sequence did not finalize",
        )),
    }
}

/// 会话线程入口。
pub fn run(shared: Arc<Shared>, rx: Receiver<(InputEvent, Instant)>) {    shared.mark("session_thread_start");
    shared.emit_state(STATE_CONNECTING, 0);
    shared.log(&format!(
        "connecting to {}:{} ({}x{}, scale {}%)",
        shared.config.host,
        shared.config.port,
        shared.config.width,
        shared.config.height,
        shared.config.desktop_scale_percent
    ));

    let (clipboard_tx, clipboard_rx) = mpsc::channel::<ClipboardMessage>();
    let connected = match connect(&shared, clipboard_tx) {
        Ok(value) => value,
        Err(error) => {
            shared.clear_socket_fd();
            if shared.is_aborted() {
                shared.emit_state(STATE_DISCONNECTED, 0);
            } else {
                shared.fail(&error);
            }
            return;
        }
    };
    let (connection_result, mut framed) = connected;

    if shared.is_aborted() {
        shared.clear_socket_fd();
        shared.emit_state(STATE_DISCONNECTED, 0);
        return;
    }

    let width = connection_result.desktop_size.width;
    let height = connection_result.desktop_size.height;
    // Deactivation-Reactivation 序列工厂：DisplayControl 触发 resize 后，服务端会
    // 发 Server Deactivate All，客户端必须用它重新走一遍能力交换。
    let activation_factory = connection_result.activation_factory.clone();
    {
        let mut security = shared.security.lock().unwrap_or_else(|e| e.into_inner());
        *security = Some(shared.config.security_description());
    }
    shared.init_staging(width, height);
    {
        let mut rt = shared.runtime.lock().unwrap_or_else(|e| e.into_inner());
        // 初始尺寸已在 Client Core Data 中协商，视为已下发，避免首帧后重复请求。
        rt.last_sent_resize = Some((
            u32::from(width),
            u32::from(height),
            shared.config.desktop_scale_percent,
        ));
    }
    shared.emit_resize(u32::from(width), u32::from(height));
    shared.emit_state(STATE_CHANNELS_READY, 0);
    shared.timing.mark_channels_ready();
    shared.mark(&format!(
        "channels_ready desktop={width}x{height} security_channels_ready"
    ));
    if shared.config.drive_path.is_some() {
        shared.emit_drive_state(2);
        shared.log(&format!(
            "drive_mapped name={} read_only={} path={:?}",
            shared.config.drive_name,
            shared.config.drive_read_only,
            shared.config.drive_path
        ));
    } else {
        shared.emit_drive_state(0);
    }

    let mut image = DecodedImage::new(PixelFormat::BgrA32, width, height);
    let user_channel_id = connection_result.user_channel_id;
    let mut stage = build_active_stage(connection_result);

    let mut first_frame = true;
    let mut terminate_reason: Option<String> = None;
    // 已出图后的服务端数据流偶发解码失败：有限次跳过，避免一个坏包终结整条会话。
    let mut skipped_pdu_errors = 0u32;
    let mut skipped_pdu_total = 0u32;
    // 「指向已销毁表面」的过期 EGFX 更新（重连到仍存活会话时的服务端状态滞后）。
    let mut stale_surface_errors = 0u32;
    let mut last_egfx_recovery_redraw: Option<Instant> = None;
    // 首帧看门狗：激活完成后主动请求一次整屏重绘；1.5s 仍无图形更新再重试一次。
    // 仅两次、只记日志，不改变认证/协商；服务端不支持时会忽略该 PDU。
    let channels_ready_at = Instant::now();
    let mut refresh_requests = 0u32;
    let mut pdus_received = 0u64;
    let mut slow_wait_logged = false;
    let mut last_clipboard_text_gen = 0u64;
    let mut last_clipboard_files_gen = 0u64;
    let mut clipboard_cleanup_at = Instant::now() + Duration::from_secs(1);
    if shared.config.enable_clipboard {
        shared.mark(&format!(
            "clipboard_enabled text={} files={}",
            shared.config.enable_clipboard, shared.config.enable_file_clipboard
        ));
    }
    if shared.config.enable_audio {
        shared.mark("audio_enabled rdpsnd pcm16 stereo");
    }

    loop {
        if shared.is_aborted() {
            terminate_reason = Some("user requested disconnect".to_owned());
            break;
        }

        // 1) 输入：先于阻塞读取下发，保证输入不等待帧。
        let mut outbound: Vec<Vec<u8>> = Vec::new();
        while let Ok((event, queued_at)) = rx.try_recv() {
            shared.timing.push_input(queued_at.elapsed());
            match apply_input(&mut stage, &mut image, event) {
                Ok(frames) => outbound.extend(frames),
                Err(error) => {
                    shared.log(&format!("input error: {}", error.message));
                }
            }
        }
        for frame in outbound {
            if let Err(error) = framed.write_all(&frame) {
                terminate_reason = Some(format!("write input: {error}"));
                break;
            }
        }
        if terminate_reason.is_some() {
            break;
        }

        // 2) 运行期 RDPDR 挂载/卸载：即时通告/移除，不需要重连。
        process_drive_commands(&shared, &mut stage, &mut framed);

        // 3) 动态分辨率：500ms 静默窗口 + 尺寸/缩放去重后经 DisplayControl 下发。
        process_pending_resize(&shared, &mut stage, &mut framed);

        // 4) 多显示器布局：300ms 静默窗口后经 DisplayControl 下发。
        process_pending_monitor_layout(&shared, &mut stage, &mut framed);

        // 3) 读一个 PDU（短超时；超时回到循环顶部检查 abort/输入）。
        match framed.read_pdu() {
            Ok((action, payload)) => {
                pdus_received += 1;
                if shared.timing.first_pdu_ms() == 0 {
                    shared.timing.mark_first_pdu();
                    shared.mark(&format!("first_pdu bytes={}", payload.len()));
                }
                // 首帧诊断：记录激活后前 12 个服务端 PDU 的通道/长度，区分
                // 「服务端一个字节都没发」与「只发了非图形 PDU」。GraphicsUpdate
                // 由 ActiveStage 解码后产生，不在这里猜测类型。
                if pdus_received <= 12 {
                    let (kind, hex) = describe_incoming_pdu(action, &payload);
                    shared.mark(&format!(
                        "server_pdu seq={pdus_received} action={action:?} bytes={} kind={kind} hex={hex}",
                        payload.len()
                    ));
                }
                let process_start = Instant::now();
                let processed = stage.process(&mut image, action, &payload, None);
                shared.timing.push_process(process_start.elapsed());
                match processed {
                Ok(outputs) => {
                    skipped_pdu_errors = 0;
                    let mut need_reactivation = false;
                    if let Err(error) = handle_outputs(
                        &shared,
                        &mut framed,
                        &image,
                        outputs,
                        &mut first_frame,
                        &mut terminate_reason,
                        &mut need_reactivation,
                    ) {
                        shared.fail(&error);
                        return;
                    }
                    // EGFX 输出不在 ActiveStageOutput 里，需要从 Graphics DVC 取出。
                    drain_egfx(&shared, &mut stage, &mut first_frame);
                    if need_reactivation {
                        match reactivate(&shared, &mut framed, &activation_factory) {
                            Ok((new_width, new_height, share_id)) => {
                                stage.set_share_id(share_id);
                                image = DecodedImage::new(PixelFormat::BgrA32, new_width, new_height);
                                shared.init_staging(new_width, new_height);
                                {
                                    let mut rt = shared
                                        .runtime
                                        .lock()
                                        .unwrap_or_else(|e| e.into_inner());
                                    // 保留“最近一次请求目标”用于去重：不要用服务端回传尺寸覆盖，
                                    // 否则服务端钳位时会与视图目标反复不一致，造成 resize 循环。
                                    // 服务端重绘整屏前，暂存是新分配的零页；标记整屏脏区，
                                    // 让 Swift 重建纹理并全量上传，避免残影。
                                    rt.frame_id += 1;
                                    rt.has_frame = true;
                                    rt.pending.clear();
                                    rt.deferred.clear();
                                }
                                shared.emit_resize(u32::from(new_width), u32::from(new_height));
                                shared.emit_state(STATE_CONNECTED, 0);
                                shared.mark(&format!(
                                    "reactivated desktop={new_width}x{new_height} share_id={share_id}"
                                ));
                                shared.maybe_notify_frame();
                            }
                            Err(error) => {
                                if shared.is_aborted() {
                                    terminate_reason = Some("user requested disconnect".to_owned());
                                } else {
                                    shared.fail(&error);
                                    return;
                                }
                            }
                        }
                    }
                }
                Err(error) => {
                    let detail = error_chain(&error);
                    let (kind, hex) = describe_incoming_pdu(action, &payload);
                    shared.mark(&format!(
                        "server_pdu_error seq={pdus_received} action={action:?} bytes={} \
                         kind={kind} first_frame={first_frame} detail={detail} hex={hex}",
                        payload.len()
                    ));
                    // 已出图之后，单个 PDU 的语义/解码失败不应直接判死：丢弃该包并
                    // 继续读取后续更新（服务端随后通常会重绘修复）。
                    //
                    // 其中 `WireToSurface2` 指向客户端已销毁的表面，是重连到「仍存活
                    // 的 Windows 会话」时服务端 EGFX 状态滞后于客户端表面表的典型表现：
                    // 服务端在 ResetGraphics 后仍发送上一条连接的表面更新。该包只是
                    // 过期数据，跳过并请求整屏重绘即可自愈，不应让整条会话失败。
                    let channel_id = match action {
                        ironrdp::pdu::Action::X224 => decode_send_data_indication(&payload)
                            .ok()
                            .map(|ctx| ctx.channel_id),
                        ironrdp::pdu::Action::FastPath => None,
                    };
                    let is_fast_path = matches!(action, ironrdp::pdu::Action::FastPath);
                    let is_dvc = channel_id == Some(user_channel_id);
                    let is_stale_surface = detail.contains("unknown surface in WireToSurface2");
                    let recoverable = pdu_error_recoverable(
                        is_fast_path,
                        is_dvc,
                        is_stale_surface,
                        first_frame,
                        skipped_pdu_errors,
                        stale_surface_errors,
                    );
                    if recoverable {
                        skipped_pdu_errors += 1;
                        skipped_pdu_total += 1;
                        if is_stale_surface {
                            stale_surface_errors += 1;
                        }
                        shared.mark(&format!(
                            "server_pdu_skipped seq={pdus_received} consecutive={skipped_pdu_errors} \
                             total={skipped_pdu_total} dvc={is_dvc} channel={channel_id:?} \
                             stale_surface={is_stale_surface}"
                        ));
                        if is_dvc {
                            let now = Instant::now();
                            let throttled = last_egfx_recovery_redraw.is_some_and(|at| {
                                now.duration_since(at) < EGFX_RECOVERY_REDRAW_INTERVAL
                            });
                            if !throttled {
                                last_egfx_recovery_redraw = Some(now);
                                let (cur_w, cur_h) = current_desktop_size(&shared);
                                let sent = request_full_redraw(
                                    &shared,
                                    &stage,
                                    &mut framed,
                                    cur_w,
                                    cur_h,
                                );
                                shared.log(&format!(
                                    "egfx_pdu_skipped_redraw sent={sent} desktop={cur_w}x{cur_h}"
                                ));
                            }
                        }
                        continue;
                    }
                    shared.fail(&RdpError::new(
                        ERR_PROTOCOL_STREAM,
                        format!(
                            "远端图形数据解析失败（已跳过 {skipped_pdu_errors} 次）：{detail}"
                        ),
                    ));
                    return;
                }
                }
            }
            Err(error)
                if matches!(
                    error.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) => {}
            Err(error) => {
                terminate_reason = Some(format!("read server PDU: {error}"));
                break;
            }
        }

        // 4) 补拷贝持锁期间的更新并通知 Swift。
        shared.flush_deferred(&image);
        shared.maybe_notify_frame();

        // 4.1) 剪贴板：本地变化、后端消息与锁超时清理（每轮 5ms 检查）。
        if let Err(error) = sync_clipboard(
            &shared,
            &mut stage,
            &mut framed,
            &clipboard_rx,
            &mut last_clipboard_text_gen,
            &mut last_clipboard_files_gen,
            &mut clipboard_cleanup_at,
        ) {
            terminate_reason = Some(error.message);
            break;
        }

        // 5) 首帧看门狗：服务端激活后长时间不发图形时，主动请求整屏重绘并留证。
        //    500ms 起按 500/1500/3000/6000/12000/20000ms 六次退避重试：
        //    实测部分 Windows 11 会话在前两次请求后仍静默（最长 60s 才出首帧），
        //    前两次就放弃会让用户整段等待期都无法加速出图。重试全是协议内 PDU。
        if first_frame {
            let since_ready = channels_ready_at.elapsed();
            let attempt = refresh_requests as usize;
            if attempt < FIRST_FRAME_REDRAW_SCHEDULE_MS.len()
                && since_ready >= Duration::from_millis(FIRST_FRAME_REDRAW_SCHEDULE_MS[attempt])
            {
                // 无论编码/写入是否成功都只尝试一次，避免异常时每 5ms 重试刷屏。
                let sent = request_full_redraw(
                    &shared,
                    &stage,
                    &mut framed,
                    u32::from(width),
                    u32::from(height),
                );
                refresh_requests += 1;
                shared.mark(&format!(
                    "first_frame_redraw attempt={refresh_requests} sent={sent} \
                     elapsed_ms={:.1} pdus={pdus_received}",
                    since_ready.as_secs_f64() * 1000.0
                ));
            } else if !slow_wait_logged && since_ready >= Duration::from_secs(10) {
                slow_wait_logged = true;
                shared.mark(&format!(
                    "first_graphics_wait_slow elapsed_ms={:.1} pdus={pdus_received} \
                     refresh_requests={refresh_requests}",
                    since_ready.as_secs_f64() * 1000.0
                ));
            }
        }

        if terminate_reason.is_some() {
            break;
        }
    }

    shared.clear_socket_fd();

    // 优雅断开（尽最大努力，不因失败覆盖真实原因）。
    let _ = stage.graceful_shutdown().map(|outputs| {
        for out in outputs {
            if let ActiveStageOutput::ResponseFrame(frame) = out {
                let _ = framed.write_all(&frame);
            }
        }
    });

    if let Some(reason) = terminate_reason {
        shared.log(&format!("session ended: {reason}"));
    }
    shared.emit_state(STATE_DISCONNECTED, 0);
}

fn apply_input(
    stage: &mut ActiveStage,
    image: &mut DecodedImage,
    event: InputEvent,
) -> Result<Vec<Vec<u8>>> {
    let fast_path_event = match event {
        InputEvent::Key {
            down,
            scancode,
            extended,
        } => {
            let mut flags = KeyboardFlags::empty();
            if !down {
                flags |= KeyboardFlags::RELEASE;
            }
            if extended {
                flags |= KeyboardFlags::EXTENDED;
            }
            FastPathInputEvent::KeyboardEvent(flags, scancode)
        }
        InputEvent::Unicode { down, code_unit } => {
            let mut flags = KeyboardFlags::empty();
            if !down {
                flags |= KeyboardFlags::RELEASE;
            }
            FastPathInputEvent::UnicodeKeyboardEvent(flags, code_unit)
        }
        InputEvent::Mouse { flags, x, y } => {
            let x = x.min(u32::from(u16::MAX)) as u16;
            let y = y.min(u32::from(u16::MAX)) as u16;
            stage.update_mouse_pos(x, y);
            let mut pointer = PointerFlags::from_bits_truncate(flags as u16);
            let mut wheel_units = 0i16;
            if pointer.contains(PointerFlags::VERTICAL_WHEEL) {
                let magnitude = (flags & 0x00FF) as i16;
                let magnitude = if magnitude == 0 { 1 } else { magnitude };
                wheel_units = if pointer.contains(PointerFlags::WHEEL_NEGATIVE) {
                    -magnitude
                } else {
                    magnitude
                };
                pointer.remove(PointerFlags::WHEEL_NEGATIVE);
            }
            FastPathInputEvent::MouseEvent(MousePdu {
                flags: pointer,
                number_of_wheel_rotation_units: wheel_units,
                x_position: x,
                y_position: y,
            })
        }
    };

    let mut frames = Vec::new();
    let outputs = stage
        .process_fastpath_input(image, &[fast_path_event])
        .map_err(|e| RdpError::new(ERR_PROTOCOL, format!("encode input: {e}")))?;
    for out in outputs {
        if let ActiveStageOutput::ResponseFrame(frame) = out {
            frames.push(frame);
        }
    }
    Ok(frames)
}

fn handle_outputs(
    shared: &Shared,
    framed: &mut RdpFramed,
    image: &DecodedImage,
    outputs: Vec<ActiveStageOutput>,
    first_frame: &mut bool,
    terminate_reason: &mut Option<String>,
    need_reactivation: &mut bool,
) -> Result<()> {
    for out in outputs {
        match out {
            ActiveStageOutput::ResponseFrame(frame) => {
                framed
                    .write_all(&frame)
                    .map_err(|e| RdpError::new(ERR_TCP, format!("write response: {e}")))?;
            }
            ActiveStageOutput::GraphicsUpdate(rect) => {
                let rect_width = rect.right - rect.left + 1;
                let rect_height = rect.bottom - rect.top + 1;
                shared.mark_rect(image, rect);
                if *first_frame {
                    *first_frame = false;
                    shared.timing.mark_first_graphics();
                    shared.emit_state(STATE_CONNECTED, 0);
                    shared.mark(&format!(
                        "first_graphics rect={rect_width}x{rect_height}"
                    ));
                }
            }
            ActiveStageOutput::Terminate(reason) => {
                *terminate_reason = Some(format!("server terminated: {}", reason.description()));
            }
            ActiveStageOutput::DeactivateAll => {
                // DisplayControl 触发 resize 后服务端会发送 Server Deactivate All，
                // 客户端必须执行 Deactivation-Reactivation 序列（不是断开连接）。
                shared.mark("deactivate_all_received");
                *need_reactivation = true;
            }
            ActiveStageOutput::MultitransportRequest(request) => {
                // 我方未声明 UDP 多传输（multitransport_flags=None），不接受侧带传输；
                // 但必须留证：若服务端在激活后发此请求并等待响应，可能造成固定时长静默。
                shared.mark(&format!(
                    "multitransport_request id={} protocol={:?} (no UDP transport)",
                    request.request_id, request.requested_protocol
                ));
            }
            ActiveStageOutput::SaveSessionInfo { logon_complete } => {
                // 直接回答「首帧为什么慢」：远端会话是否已完成登录/桌面初始化。
                shared.mark(&format!(
                    "save_session_info logon_complete={logon_complete}"
                ));
            }
            ActiveStageOutput::SessionId(id) => {
                shared.mark(&format!("remote_session_id={id}"));
            }
            ActiveStageOutput::LogonErrors(errors) => {
                shared.mark(&format!("logon_errors={errors:?}"));
            }
            ActiveStageOutput::PointerDefault
            | ActiveStageOutput::PointerHidden
            | ActiveStageOutput::PointerPosition { .. }
            | ActiveStageOutput::PointerBitmap(_)
            | ActiveStageOutput::AutoDetect(_) => {}
            // 新版本新增的诊断类输出（MonitorLayout / WindowingOrders /
            // SaveSessionInfo / AutoReconnectCookie 等）不影响本项目的帧路径。
            _ => {}
        }
    }
    Ok(())
}

/// 取出 EGFX Graphics Pipeline 的输出并写入 staging。
///
/// 必须在 `stage.process()` 之后调用：`GraphicsPipelineClient` 在 process 内
/// 完成解码/合成，`drain_output()` 返回已合成的 RGBA 区域。
fn drain_egfx(shared: &Shared, stage: &mut ActiveStage, first_frame: &mut bool) {
    let Some(mut gfx) = stage.get_dvc_mut::<GraphicsPipelineClient>() else {
        // 能力已确认却取不到 accessor：说明 Graphics DVC 被服务端关闭或从未真正激活。
        // 只记一次，避免每个 PDU 刷屏。
        if shared.egfx_ready.load(Ordering::Acquire)
            && !shared.egfx_drain_logged.swap(true, Ordering::AcqRel)
        {
            shared.log("egfx_drain_no_accessor (caps confirmed but DVC accessor unavailable)");
        }
        return;
    };
    if shared.egfx_ready.load(Ordering::Acquire)
        && !shared.egfx_drain_logged.swap(true, Ordering::AcqRel)
    {
        shared.log(&format!(
            "egfx_drain_accessor_ok active={} caps={:?}",
            gfx.processor().is_active(),
            gfx.processor().negotiated_capabilities()
        ));
    }
    let dropped = gfx.processor_mut().dropped_updates();
    let previous = shared
        .egfx_dropped_seen
        .swap(dropped, std::sync::atomic::Ordering::Relaxed);
    if dropped > previous {
        shared.log(&format!("egfx_dropped_updates total={dropped}"));
    }
    if let Some((width, height)) = gfx.processor_mut().take_output_reset() {
        shared.reset_output(width, height);
    }
    let updates = gfx.processor_mut().drain_output();
    if updates.is_empty() {
        return;
    }
    let mut pixels: u64 = 0;
    for update in &updates {
        pixels += u64::from(update.region.right.saturating_sub(update.region.left))
            * u64::from(update.region.bottom.saturating_sub(update.region.top));
        shared.apply_egfx_update(update);
    }
    shared.timing.mark_first_decode();
    if *first_frame {
        *first_frame = false;
        shared.timing.mark_first_graphics();
        shared.emit_state(STATE_CONNECTED, 0);
        shared.mark(&format!(
            "first_graphics source=egfx updates={} pixels={pixels}",
            updates.len()
        ));
    }
    shared.maybe_notify_frame();
}

/// 剪贴板同步：本地文本/文件变化 → 后端；后端消息 → CliprdrClient；锁超时清理。
#[allow(clippy::too_many_arguments)]
fn sync_clipboard(
    shared: &Shared,
    stage: &mut ActiveStage,
    framed: &mut RdpFramed,
    rx: &Receiver<ClipboardMessage>,
    last_text_gen: &mut u64,
    last_files_gen: &mut u64,
    cleanup_at: &mut Instant,
) -> Result<()> {
    if !shared.config.enable_clipboard {
        return Ok(());
    }

    let (text, text_gen) = shared.local_clipboard_text();
    if text_gen != *last_text_gen {
        *last_text_gen = text_gen;
        if let Some(cliprdr) = stage.get_svc_processor_mut::<CliprdrClient>() {
            if let Some(backend) =
                cliprdr.downcast_backend_mut::<crate::clipboard::ClipboardBackend>()
            {
                backend.update_local_text(text);
            }
        }
    }

    let (files, files_gen) = shared.local_clipboard_files();
    if files_gen != *last_files_gen {
        *last_files_gen = files_gen;
        if !files.is_empty() {
            if let Some(cliprdr) = stage.get_svc_processor_mut::<CliprdrClient>() {
                if let Some(backend) =
                    cliprdr.downcast_backend_mut::<crate::clipboard::ClipboardBackend>()
                {
                    if let Err(error) = backend.update_local_files(files) {
                        shared.emit_clipboard_error(10, &error);
                    }
                }
            }
        }
    }

    while let Ok(message) = rx.try_recv() {
        let Some(cliprdr) = stage.get_svc_processor_mut::<CliprdrClient>() else {
            break;
        };
        let was_ready = cliprdr.is_ready();
        let is_file_copy = matches!(message, ClipboardMessage::SendInitiateFileCopy(_));
        let result = match message {
            ClipboardMessage::SendInitiateCopy(formats) => cliprdr.initiate_copy(&formats),
            ClipboardMessage::SendInitiateFileCopy(files) => cliprdr.initiate_file_copy(files),
            ClipboardMessage::SendFormatData(response) => cliprdr.submit_format_data(response),
            ClipboardMessage::SendInitiatePaste(format) => cliprdr.initiate_paste(format),
            ClipboardMessage::SendFileContentsRequest(request) => {
                cliprdr.request_file_contents(request)
            }
            ClipboardMessage::SendFileContentsResponse(response) => {
                cliprdr.submit_file_contents(response)
            }
            ClipboardMessage::Error(error) => {
                shared.log(&format!("clipboard backend error: {error}"));
                continue;
            }
        };
        match result {
            Ok(messages) => match stage.process_svc_processor_messages(messages) {
                Ok(frame) => {
                    if !frame.is_empty() {
                        if let Err(error) = framed.write_all(&frame) {
                            return Err(RdpError::new(
                                ERR_TCP,
                                format!("write clipboard: {error}"),
                            ));
                        }
                    }
                }
                Err(error) => shared.log(&format!("clipboard encode failed: {error}")),
            },
            Err(error) => {
                shared.log(&format!(
                    "clipboard send failed (ready={was_ready}): {error}"
                ));
                if is_file_copy {
                    shared.emit_clipboard_error(11, &format!("文件剪贴板不可用: {error}"));
                }
            }
        }
    }

    if Instant::now() >= *cleanup_at {
        *cleanup_at = Instant::now() + Duration::from_secs(1);
        if let Some(cliprdr) = stage.get_svc_processor_mut::<CliprdrClient>() {
            if let Ok(messages) = cliprdr.drive_timeouts() {
                if let Ok(frame) = stage.process_svc_processor_messages(messages) {
                    if !frame.is_empty() {
                        let _ = framed.write_all(&frame);
                    }
                }
            }
        }
    }
    Ok(())
}

fn build_active_stage(result: ConnectionResult) -> ActiveStage {
    ActiveStageBuilder {
        static_channels: result.static_channels,
        user_channel_id: result.user_channel_id,
        io_channel_id: result.io_channel_id,
        message_channel_id: result.message_channel_id,
        share_id: result.share_id,
        compression_type: result.compression_type,
        enable_server_pointer: result.enable_server_pointer,
        pointer_software_rendering: result.pointer_software_rendering,
    }
    .build()
}

fn build_connector_config(config: &Config) -> connector::Config {
    // IronRDP 0.17.0：NLA 由 CredSSP 完成；`enable_tls` 是旧的「TLS-only」协议。
    // TermFlow 只提供 NLA 或 TLS-only 两种真实路径，不启用二者混合的猜测。
    let enable_tls = !config.credssp && config.tls;
    connector::Config {
        credentials: connector::Credentials::UsernamePassword {
            username: config.username.clone(),
            password: config.password.clone(),
        },
        domain: config.domain.clone(),
        enable_tls,
        enable_credssp: config.credssp,
        enable_standard_rdp_security: false,
        keyboard_type: KeyboardType::IBM_ENHANCED,
        keyboard_subtype: 0,
        keyboard_layout: 0,
        keyboard_functional_keys_count: 12,
        connection_type: ironrdp::pdu::gcc::ConnectionType::Lan,
        ime_file_name: String::new(),
        dig_product_id: String::new(),
        desktop_size: connector::DesktopSize {
            width: config.width,
            height: config.height,
        },
        monitor_layout: None,
        bitmap: None,
        // 与 Netcatty/mstsc 对齐：客户端版本号不能为 0（0 会被部分 Windows
        // 视为未知/极旧客户端）；platform 用 UNSPECIFIED（Netcatty 同值）。
        client_build: 10,
        client_name: "TermFlow".to_owned(),
        client_dir: "C:\\Windows\\System32\\mstscax.dll".to_owned(),
        platform: MajorPlatformType::UNSPECIFIED,
        enable_server_pointer: false,
        request_data: None,
        autologon: false,
        enable_audio_playback: config.enable_audio,
        enable_audio_capture: false,
        // EGFX：必须让服务端知道客户端支持 Graphics Pipeline（DVC），
        // 否则 Win11 仍会走“拒绝 EGFX → 约 60s 回退 GDI”的路径。
        support_dyn_vc_gfx_protocol: true,
        rdp_version: ironrdp::pdu::gcc::RdpVersion::V5_PLUS,
        // Netcatty 默认 None；RDP61 会让服务端走 bulk 压缩输出路径，
        // 在 Win11 上与 Netcatty 的行为不一致（且我们不需要该路径）。
        compression_type: None,
        pointer_software_rendering: true,
        multitransport_flags: None,
        performance_flags: PerformanceFlags::default(),
        desktop_scale_factor: config.desktop_scale_percent,
        desktop_physical_size: None,
        desktop_orientation: None,
        device_scale_factor: None,
        monitor_extended_layout: None,
        relative_mouse_input: false,
        hardware_id: None,
        license_cache: None,
        timezone_info: TimezoneInfo::default(),
        alternate_shell: String::new(),
        work_dir: String::new(),
        remote_application_mode: false,
        rail_support_level: ironrdp::pdu::rdp::capability_sets::RailSupportLevel::SUPPORTED,
    }
}

fn connect(
    shared: &Arc<Shared>,
    clipboard_tx: Sender<ClipboardMessage>,
) -> Result<(ConnectionResult, RdpFramed)> {
    let config = &shared.config;
    let address = (config.host.as_str(), config.port)
        .to_socket_addrs()
        .map_err(|e| RdpError::new(ERR_DNS, format!("resolve {}: {e}", config.host)))?
        .next()
        .ok_or_else(|| RdpError::new(ERR_DNS, format!("no address for {}", config.host)))?;

    let tcp = TcpStream::connect_timeout(&address, CONNECT_TIMEOUT)
        .map_err(|e| RdpError::new(ERR_TCP, format!("connect {address}: {e}")))?;
    // 真实时延读数：TCP_INFO 需要原始 fd；TLS 升级不改变 socket fd。
    shared.set_socket_fd(tcp.as_raw_fd());
    shared.mark(&format!("tcp_connected {address}"));
    tcp.set_nodelay(true).ok();
    tcp.set_read_timeout(Some(HANDSHAKE_IO_TIMEOUT))
        .map_err(|e| RdpError::new(ERR_TCP, format!("set read timeout: {e}")))?;
    tcp.set_write_timeout(Some(HANDSHAKE_IO_TIMEOUT))
        .map_err(|e| RdpError::new(ERR_TCP, format!("set write timeout: {e}")))?;
    let client_addr = tcp
        .local_addr()
        .map_err(|e| RdpError::new(ERR_TCP, format!("local addr: {e}")))?;

    let mut framed = Framed::new(crate::net::CountingStream::new(
        tcp,
        shared.counters.clone(),
    ));
    // 注册 DRDYNVC：EGFX Graphics Pipeline + DisplayControl。
    // 顺序与 Netcatty 一致（Graphics 先、DisplayControl 后）；EGFX 必须注册，
    // 否则 Win11 会在拒绝 Graphics 通道后等待约 60s 才回退 GDI。
    let egfx = GraphicsPipelineClient::new(
        Box::new(EgfxHandler::new(Arc::clone(shared))),
        None,
    );
    let caps_shared = Arc::clone(shared);
    let display_control = DisplayControlClient::new(move |caps| {
        caps_shared.display_control_ready.store(true, Ordering::Release);
        {
            let mut mirror = caps_shared
                .display_caps
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            *mirror = Some(DisplayCapsSnapshot {
                max_num_monitors: caps.max_num_monitors(),
                max_monitor_area: caps.max_monitor_area(),
            });
        }
        caps_shared.log(&format!(
            "display control caps: max_monitors={} max_monitor_area={}",
            caps.max_num_monitors(),
            caps.max_monitor_area()
        ));
        Ok(Vec::new())
    });
    let drdynvc = DrdynvcClient::new()
        .with_dynamic_channel(egfx)
        .with_dynamic_channel(display_control);
    let mut connector =
        ClientConnector::new(build_connector_config(config), client_addr).with_static_channel(drdynvc);

    // 静态通道：剪贴板、音频（RDPSND）与设备重定向（RDPDR）。
    // Windows 只有在 RDPSND 同时通告时才会向 RDPDR 发送数据（MS-RDPEFS Appendix A<1>）。
    // RDPDR 始终挂载并预先配置 drive capability（即使初始没有共享目录），
    // 这样会话运行中新增的目录可以通过 add_dynamic_drive 立即通告。
    if shared.config.enable_clipboard {
        let backend = crate::clipboard::ClipboardBackend::new(
            Arc::clone(shared),
            clipboard_tx,
        );
        connector.attach_static_channel(CliprdrClient::new(Box::new(backend)));
    }
    if shared.config.enable_audio {
        connector.attach_static_channel(Rdpsnd::new(Box::new(
            crate::audio::AudioBackend::new(Arc::clone(shared)),
        )));
    } else {
        connector.attach_static_channel(Rdpsnd::new(Box::new(NoopRdpsndBackend)));
    }
    let backend: Box<dyn ironrdp::rdpdr::RdpdrBackend> = crate::rdpdr::build_backend(shared);
    let mut rdpdr = Rdpdr::new(backend, shared.config.host.clone());
    let initial_drives = if shared.config.drive_path.is_some() {
        vec![(1, shared.config.drive_name.clone())]
    } else {
        Vec::new()
    };
    rdpdr = rdpdr.with_drives(Some(initial_drives));
    connector.attach_static_channel(rdpdr);

    let should_upgrade = ironrdp_blocking::connect_begin(&mut framed, &mut connector)
        .map_err(map_connector_error("begin connection"))?;
    let stream = framed.into_inner_no_leftover();

    let (upgraded_stream, server_public_key, tls_info) = crate::tls::upgrade(
        stream,
        &config.host,
        config.fingerprint,
        config.allow_unverified_cert,
    )?;
    shared.mark(&format!(
        "tls_ready version={} cipher={} cert_sha256={}",
        tls_info.version, tls_info.cipher, tls_info.cert_sha256
    ));

    let upgraded = ironrdp_blocking::mark_as_upgraded(should_upgrade, &mut connector);
    // 明文 PDU 证据：包住 finalize + 活跃阶段前 64 次写，覆盖 Client Info /
    // Confirm Active / Client Synchronize / Control / Font List，以及激活后
    // 的 DVC Create Response、Refresh Rect 等——用于和 Netcatty 逐项对照。
    let log_shared = Arc::clone(shared);
    let mut framed = Framed::new(crate::net::LoggingStream::new(
        upgraded_stream,
        Box::new(move |line| log_shared.mark(line)),
    ));

    let mut network_client = NoNetworkClient;
    let result = ironrdp_blocking::connect_finalize(
        upgraded,
        connector,
        &mut framed,
        &mut network_client,
        config.host.clone().into(),
        server_public_key,
        None,
    )
    .map_err(map_connector_error("finalize connection"))?
    .into_connected()
    .map_err(map_connector_error("activate connection"))?;
    shared.mark("auth_and_channel_negotiation_done");

    // 活跃阶段使用短读超时，让输入与 abort 不被阻塞。
    framed
        .get_inner_mut()
        .0
        .tcp()
        .set_read_timeout(Some(ACTIVE_READ_TIMEOUT))
        .map_err(|e| RdpError::new(ERR_TCP, format!("set active read timeout: {e}")))?;

    Ok((result, framed))
}

/// EGFX Graphics Pipeline 的处理器。
///
/// 只做能力/尺寸/帧诊断：真正的像素由 `GraphicsPipelineClient::drain_output()`
/// 在会话线程取出后写入 staging，避免在 handler 里和 `ActiveStage` 抢占
/// `Shared`（handler 的调用发生在 `process()` 内部）。
struct EgfxHandler {
    shared: Arc<Shared>,
    bitmap_updates: u64,
    frames: u64,
    progressive_pdus: u64,
    /// 客户端表面表（ResetGraphics 会清空）。用于把「更新指向已销毁表面」的
    /// 过期 EGFX 包显式记录下来，便于定位重连后的服务端状态滞后。
    known_surfaces: Vec<u16>,
}

impl EgfxHandler {
    fn new(shared: Arc<Shared>) -> Self {
        Self {
            shared,
            bitmap_updates: 0,
            frames: 0,
            progressive_pdus: 0,
            known_surfaces: Vec::new(),
        }
    }
}

impl GraphicsPipelineHandler for EgfxHandler {
    /// 兼容策略：本机没有 H.264 解码器，因此所有 AVC 能力都关闭；但保留
    /// V10.x（`AVC_DISABLED`）而不是只留 V8。
    ///
    /// Windows Server 2019 在 V8 下会使用 legacy RemoteFX 通道；该路径在部分
    /// 服务端版本上会产出无法渲染的更新。V10（AVC 关闭）允许服务端使用
    /// RemoteFX Progressive，IronRDP 的 progressive 解码器是完整实现，
    /// 且 V10 的 surface/cache 语义与本项目的输出合成一致。
    fn capabilities(&self) -> Vec<CapabilitySet> {
        vec![
            CapabilitySet::V10_7 {
                flags: CapabilitiesV107Flags::AVC_DISABLED | CapabilitiesV107Flags::SMALL_CACHE,
            },
            CapabilitySet::V10_6 {
                flags: CapabilitiesV104Flags::AVC_DISABLED | CapabilitiesV104Flags::SMALL_CACHE,
            },
            CapabilitySet::V10_5 {
                flags: CapabilitiesV104Flags::AVC_DISABLED | CapabilitiesV104Flags::SMALL_CACHE,
            },
            CapabilitySet::V10_4 {
                flags: CapabilitiesV104Flags::AVC_DISABLED | CapabilitiesV104Flags::SMALL_CACHE,
            },
            CapabilitySet::V10_3 {
                flags: CapabilitiesV103Flags::AVC_DISABLED,
            },
            CapabilitySet::V10_2 {
                flags: CapabilitiesV10Flags::AVC_DISABLED | CapabilitiesV10Flags::SMALL_CACHE,
            },
            CapabilitySet::V10 {
                flags: CapabilitiesV10Flags::AVC_DISABLED | CapabilitiesV10Flags::SMALL_CACHE,
            },
            // 只支持 V8.1 的服务端：不含 AVC420 标志，客户端仍可正常合成。
            CapabilitySet::V8_1 {
                flags: CapabilitiesV81Flags::SMALL_CACHE,
            },
            CapabilitySet::V8 {
                flags: CapabilitiesV8Flags::SMALL_CACHE,
            },
        ]
    }

    fn on_capabilities_confirmed(&mut self, caps: &CapabilitySet) {
        self.shared.egfx_ready.store(true, Ordering::Release);
        self.shared.timing.mark_graphics_ready();
        self.shared.mark(&format!(
            "egfx_caps_confirmed version={caps:?} at={:.1}ms",
            self.shared.timing.elapsed_ms()
        ));
    }

    fn on_reset_graphics(&mut self, width: u32, height: u32) {
        self.known_surfaces.clear();
        self.shared
            .mark(&format!("egfx_reset_graphics {width}x{height}"));
    }

    fn on_reset_graphics_rejected(&mut self, width: u32, height: u32) {
        self.shared
            .log(&format!("egfx_reset_rejected {width}x{height}"));
    }

    fn on_surface_created(&mut self, surface: &Surface) {
        if !self.known_surfaces.contains(&surface.id) {
            self.known_surfaces.push(surface.id);
        }
        self.shared.mark(&format!(
            "egfx_surface_created id={} {}x{} format={:?} mapped={} origin={},{}",
            surface.id,
            surface.width,
            surface.height,
            surface.pixel_format,
            surface.is_mapped,
            surface.output_origin_x,
            surface.output_origin_y
        ));
    }

    fn on_surface_mapped(&mut self, surface_id: u16, origin_x: u32, origin_y: u32) {
        self.shared.mark(&format!(
            "egfx_surface_mapped id={surface_id} origin={origin_x},{origin_y}"
        ));
    }

    fn on_surface_deleted(&mut self, surface_id: u16) {
        self.known_surfaces.retain(|id| *id != surface_id);
    }

    fn on_wire_to_surface2(&mut self, pdu: &WireToSurface2Pdu) {
        self.progressive_pdus += 1;
        if !self.known_surfaces.contains(&pdu.surface_id) {
            self.shared.log(&format!(
                "egfx_wire_to_surface2_unknown_surface surface={} known={:?} bitmap_len={}",
                pdu.surface_id,
                self.known_surfaces,
                pdu.bitmap_data.len()
            ));
        }
        if self.progressive_pdus <= 3 {
            self.shared.log(&format!(
                "egfx_progressive pdu surface={} bitmap_len={}",
                pdu.surface_id,
                pdu.bitmap_data.len()
            ));
        }
    }

    fn on_bitmap_updated(&mut self, update: &BitmapUpdate) {
        self.bitmap_updates += 1;
        if self.bitmap_updates <= 3 {
            let width = update
                .destination_rectangle
                .right
                .saturating_sub(update.destination_rectangle.left);
            let height = update
                .destination_rectangle
                .bottom
                .saturating_sub(update.destination_rectangle.top);
            self.shared.log(&format!(
                "egfx_bitmap_update n={} surface={} codec={:?} dest={}x{} data={}",
                self.bitmap_updates,
                update.surface_id,
                update.codec_id,
                width,
                height,
                update.data.len()
            ));
        }
    }

    fn on_frame_complete(&mut self, frame_id: u32) {
        self.frames += 1;
        if self.frames <= 3 {
            self.shared
                .log(&format!("egfx_frame_complete id={frame_id}"));
        }
    }

    fn on_close(&mut self) {
        self.shared.log(&format!(
            "egfx_channel_closed bitmaps={} frames={} progressive={}",
            self.bitmap_updates, self.frames, self.progressive_pdus
        ));
    }
}

/// 把服务端 PDU 解到类型级别（仅诊断）：ShareDataPdu 直接给短名；
/// 静态通道/DVC 数据给出 MCS channel_id；无法解析时保留前 48 字节十六进制
/// （足以覆盖 DVC Create Request 里的通道名字符串）。
/// 完整错误链（含底层 source），用于定位是哪一个 PDU/字段解码失败。
fn error_chain(error: &dyn std::error::Error) -> String {
    let mut parts = Vec::new();
    let mut current = Some(error);
    while let Some(item) = current {
        parts.push(item.to_string());
        current = item.source();
    }
    parts.join(" <- ")
}

fn describe_incoming_pdu(action: ironrdp::pdu::Action, payload: &[u8]) -> (String, String) {    let hex: String = payload
        .iter()
        .take(48)
        .map(|byte| format!("{byte:02x}"))
        .collect();
    let kind = match action {
        ironrdp::pdu::Action::FastPath => "FastPath".to_owned(),
        ironrdp::pdu::Action::X224 => match decode_send_data_indication(payload) {
            Ok(ctx) => {
                let channel_id = ctx.channel_id;
                match decode_share_data(ctx) {
                    Ok(share) => share.pdu.as_short_name().to_owned(),
                    Err(_) => format!("channel_{channel_id}"),
                }
            }
            Err(_) => "x224_unparsed".to_owned(),
        },
    };
    (kind, hex)
}

fn map_connector_error(context: &'static str) -> impl Fn(connector::ConnectorError) -> RdpError {    move |error| {
        let text = error.to_string();
        let lower = text.to_lowercase();
        let code = if lower.contains("credssp")
            || lower.contains("credential")
            || lower.contains("logon")
            || lower.contains("password")
            || lower.contains("ntlm")
        {
            ERR_AUTH
        } else if lower.contains("tls") || lower.contains("ssl") {
            ERR_TLS
        } else {
            ERR_PROTOCOL
        };
        RdpError::new(code, format!("{context}: {text}"))
    }
}

/// NTLM/NLA 不需要 KDC 网络请求；Kerberos 在 TermFlow 无凭据入口。
/// 返回明确错误而不是静默降级。
struct NoNetworkClient;

impl sspi::network_client::NetworkClient for NoNetworkClient {
    fn send(&self, _request: &sspi::generator::NetworkRequest) -> sspi::Result<Vec<u8>> {
        Err(sspi::Error::new(
            sspi::ErrorKind::NoAuthenticatingAuthority,
            "Kerberos network authentication is not supported by the TermFlow IronRDP core",
        ))
    }
}

/// 供 FFI 使用：启动线程并返回接收端发送器。
pub fn spawn(
    shared: Arc<Shared>,
) -> (Sender<(InputEvent, Instant)>, std::thread::JoinHandle<()>) {
    let (tx, rx) = mpsc::channel();
    {
        let mut guard = shared.input_tx.lock().unwrap_or_else(|e| e.into_inner());
        *guard = Some(tx.clone());
    }
    let thread_shared = Arc::clone(&shared);
    let handle = std::thread::Builder::new()
        .name("termflow-iron-rdp".to_owned())
        .spawn(move || {
            // 把 IronRDP 内部的 warn/error 转发到会话日志（只装在本线程，WARN 级）。
            // EGFX 解码失败、surface 越界等上游诊断只经 tracing 输出，没有它只能看到
            // “没有输出”而看不到原因。
            let subscriber = build_diagnostic_subscriber(Arc::clone(&thread_shared));
            tracing::subscriber::with_default(subscriber, || run(thread_shared, rx))
        })
        .expect("spawn termflow-iron-rdp thread");
    (tx, handle)
}

/// IronRDP tracing → 会话日志的桥接写入器。
struct SharedLogWriter {
    shared: Arc<Shared>,
    pending: String,
}

impl SharedLogWriter {
    fn emit(&mut self, line: &str) {
        let line = line.trim_end();
        if !line.is_empty() {
            self.shared.log(&format!("ironrdp {line}"));
        }
    }
}

impl std::io::Write for SharedLogWriter {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.pending.push_str(&String::from_utf8_lossy(buf));
        while let Some(index) = self.pending.find('\n') {
            let line: String = self.pending.drain(..=index).collect();
            self.emit(&line);
        }
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        if !self.pending.is_empty() {
            let line = std::mem::take(&mut self.pending);
            self.emit(&line);
        }
        Ok(())
    }
}

struct SharedLogMakeWriter(Arc<Shared>);

impl<'a> tracing_subscriber::fmt::MakeWriter<'a> for SharedLogMakeWriter {
    type Writer = SharedLogWriter;

    fn make_writer(&'a self) -> Self::Writer {
        SharedLogWriter {
            shared: Arc::clone(&self.0),
            pending: String::new(),
        }
    }
}

fn build_diagnostic_subscriber(
    shared: Arc<Shared>,
) -> impl tracing::Subscriber + Send + Sync + 'static {
    tracing_subscriber::fmt::Subscriber::builder()
        .with_writer(SharedLogMakeWriter(shared))
        .with_max_level(tracing::Level::WARN)
        .with_ansi(false)
        .with_target(true)
        .finish()
}


/// 供 FFI 使用：断开输入通道。
pub fn close_input(shared: &Shared) {
    let mut guard = shared.input_tx.lock().unwrap_or_else(|e| e.into_inner());
    *guard = None;
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Config;

    fn shared() -> Arc<Shared> {
        let config = Config {
            host: "127.0.0.1".to_owned(),
            port: 3389,
            username: "tester".to_owned(),
            domain: None,
            password: "secret".to_owned(),
            fingerprint: None,
            width: 1280,
            height: 720,
            desktop_scale_percent: 100,
            credssp: true,
            tls: true,
            allow_unverified_cert: true,
            enable_audio: false,
            enable_clipboard: false,
            enable_file_clipboard: false,
            clipboard_temp_dir: None,
            drive_path: None,
            drive_name: "TermFlow".to_owned(),
            drive_read_only: false,
        };
        Shared::new(
            config,
            Callbacks {
                user: 0,
                state: None,
                frame: None,
                resize: None,
                log: None,
                error: None,
                ..Callbacks::default()
            },
        )
    }

    #[test]
    fn egfx_wide_source_stride_keeps_rows_aligned_when_clipped() {
        // 源区域 4 像素宽，但目标被裁剪到 2 像素宽：仍须按源 stride 16 取行，
        // 不能把裁剪后的 8 当作源 stride（否则每行错位，Server 2019 会花屏）。
        let mut dst = vec![0u8; 2 * 2 * 4];
        let src = [
            1, 1, 1, 255, 2, 2, 2, 255, 3, 3, 3, 255, 4, 4, 4, 255, // row 0
            5, 5, 5, 255, 6, 6, 6, 255, 7, 7, 7, 255, 8, 8, 8, 255, // row 1
        ];
        write_bgra_from_rgba(&mut dst, 2 * 4, Rect { x: 0, y: 0, w: 2, h: 2 }, &src, 4 * 4);
        assert_eq!(&dst[0..4], &[1, 1, 1, 255], "row 0 first pixel");
        assert_eq!(&dst[4..8], &[2, 2, 2, 255], "row 0 second pixel");
        // 第二行必须来自源 row 1（像素 5、6），而不是源 row 0 的剩余部分。
        assert_eq!(&dst[8..12], &[5, 5, 5, 255], "row 1 first pixel");
        assert_eq!(&dst[12..16], &[6, 6, 6, 255], "row 1 second pixel");
    }

    #[test]
    fn egfx_capabilities_keep_v10_with_avc_disabled() {
        let handler = EgfxHandler::new(shared());
        let caps = handler.capabilities();
        assert!(
            caps.iter()
                .any(|cap| matches!(cap, CapabilitySet::V10_3 { .. })),
            "V10 must be advertised so Server 2019 can use RemoteFX Progressive"
        );
        assert!(
            !caps.iter().any(|cap| matches!(
                cap,
                CapabilitySet::V8_1 { flags }
                    if flags.contains(CapabilitiesV81Flags::AVC420_ENABLED)
            )),
            "AVC must not be advertised without an H.264 decoder"
        );
    }

    #[test]
    fn egfx_rgba_is_converted_to_bgra_with_stride() {
        // 2x2 destination, rect at (1,0), source tightly packed RGBA.
        let mut dst = vec![0u8; 4 * 2 * 4];
        let src = [
            1, 2, 3, 4, 5, 6, 7, 8, // row 0
            9, 10, 11, 12, 13, 14, 15, 16, // row 1
        ];
        write_bgra_from_rgba(
            &mut dst,
            4 * 2,
            Rect { x: 1, y: 0, w: 2, h: 2 },
            &src,
            2 * 4,
        );
        // (1,0): RGBA 1,2,3,4 -> BGRA 3,2,1,4
        assert_eq!(&dst[4..8], &[3, 2, 1, 4]);
        // (2,0): RGBA 5,6,7,8 -> BGRA 7,6,5,8
        assert_eq!(&dst[8..12], &[7, 6, 5, 8]);
        // (1,1): RGBA 9,10,11,12 -> BGRA 11,10,9,12
        assert_eq!(&dst[12..16], &[11, 10, 9, 12]);
        // (2,1): RGBA 13,14,15,16 -> BGRA 15,14,13,16
        assert_eq!(&dst[16..20], &[15, 14, 13, 16]);
        // Pixel (0,0) untouched.
        assert_eq!(&dst[0..4], &[0, 0, 0, 0]);
    }

    #[test]
    fn resize_keeps_locked_staging_alive_until_unlock() {
        let shared = shared();
        shared.init_staging(8, 8);
        {
            let mut rt = shared.runtime.lock().unwrap();
            rt.has_frame = true;
            rt.pending.push(Rect { x: 0, y: 0, w: 8, h: 8 });
        }
        let locked = lock_frame(&shared, 8).expect("locked frame");
        assert_eq!(locked.width, 8);
        let old_ptr = locked.data_ptr;
        // Resize while Swift still holds the old pointer.
        shared.init_staging(16, 16);
        {
            let rt = shared.runtime.lock().unwrap();
            assert_eq!(rt.width, 16);
            assert_eq!(rt.retired_staging.len(), 1);
        }
        // The old buffer must still be readable (not freed).
        // SAFETY: retired_staging keeps the allocation alive until unlock.
        assert_eq!(unsafe { *old_ptr }, 0);
        unlock_frame(&shared);
        let rt = shared.runtime.lock().unwrap();
        assert!(rt.retired_staging.is_empty());
        assert!(!rt.locked);
    }

    #[test]
    fn deferred_egfx_is_flushed_after_unlock() {
        let shared = shared();
        shared.init_staging(4, 2);
        {
            let mut rt = shared.runtime.lock().unwrap();
            rt.deferred_egfx = Some(DeferredEgfx {
                width: 4,
                height: 2,
                patches: vec![EgfxPatch {
                    rect: Rect { x: 1, y: 0, w: 2, h: 2 },
                    data: vec![
                        3, 2, 1, 4, 7, 6, 5, 8,
                        11, 10, 9, 12, 15, 14, 13, 16,
                    ],
                }],
                total_bytes: 16,
                full: None,
                full_rects: Vec::new(),
            });
        }
        let image = DecodedImage::new(PixelFormat::BgrA32, 4, 2);
        shared.flush_deferred(&image);
        let rt = shared.runtime.lock().unwrap();
        assert!(rt.deferred_egfx.is_none());
        assert!(rt.has_frame);
        assert_eq!(&rt.staging[4..8], &[3, 2, 1, 4]);
        assert_eq!(&rt.staging[24..28], &[15, 14, 13, 16]);
    }

    #[test]
    fn deferred_egfx_full_fallback_is_flushed() {
        let shared = shared();
        shared.init_staging(4, 2);
        // 屏幕上已有的画面：回退整帧必须以它为底，未更新区域不能被零页覆盖。
        {
            let mut rt = shared.runtime.lock().unwrap();
            rt.staging.fill(0x5a);
        }
        let mut full = vec![0x5a_u8; 4 * 2 * 4];
        full[4..8].copy_from_slice(&[9, 8, 7, 6]);
        {
            let mut rt = shared.runtime.lock().unwrap();
            rt.deferred_egfx = Some(DeferredEgfx {
                width: 4,
                height: 2,
                patches: Vec::new(),
                total_bytes: 0,
                full: Some(full),
                full_rects: vec![Rect { x: 1, y: 0, w: 1, h: 1 }],
            });
        }
        let image = DecodedImage::new(PixelFormat::BgrA32, 4, 2);
        shared.flush_deferred(&image);
        let rt = shared.runtime.lock().unwrap();
        assert!(rt.deferred_egfx.is_none());
        assert!(rt.has_frame);
        assert_eq!(&rt.staging[4..8], &[9, 8, 7, 6]);
        // 脏矩形之外保持原画面。
        assert_eq!(&rt.staging[0..4], &[0x5a; 4]);
        assert_eq!(&rt.staging[8..12], &[0x5a; 4]);
        // 只上报实际脏矩形，不再整帧上传。
        assert_eq!(rt.pending, vec![Rect { x: 1, y: 0, w: 1, h: 1 }]);
    }

    #[test]
    fn deferred_egfx_overflow_snapshots_staging_and_keeps_patch_order() {
        // 累计超过上限触发整帧回退：回退缓冲要以当前 staging 为底，
        // 且重叠补丁按到达顺序叠加（后到者覆盖先到者）。
        let mut staging = vec![0u8; 4 * 2 * 4];
        staging.fill(0x11);
        let first = EgfxPatch {
            rect: Rect { x: 0, y: 0, w: 2, h: 1 },
            data: vec![1, 1, 1, 255, 1, 1, 1, 255],
        };
        let second = EgfxPatch {
            rect: Rect { x: 1, y: 0, w: 2, h: 1 },
            data: vec![2, 2, 2, 255, 2, 2, 2, 255],
        };
        let mut deferred = DeferredEgfx {
            width: 4,
            height: 2,
            patches: vec![first],
            total_bytes: 8,
            full: None,
            full_rects: Vec::new(),
        };
        merge_deferred_to_full(&mut deferred, second, &staging);
        let full = deferred.full.as_ref().expect("full buffer");
        // 像素 (0,0) 来自第一个补丁，(1,0) 与 (2,0) 由第二个补丁覆盖，(3,0) 保留底色。
        assert_eq!(&full[0..4], &[1, 1, 1, 255]);
        assert_eq!(&full[4..8], &[2, 2, 2, 255]);
        assert_eq!(&full[8..12], &[2, 2, 2, 255]);
        assert_eq!(&full[12..16], &[0x11; 4]);
        // 回退后只记录脏矩形。
        assert_eq!(deferred.patches.len(), 0);
        assert_eq!(
            deferred.full_rects,
            vec![Rect { x: 0, y: 0, w: 3, h: 1 }]
        );
        assert_eq!(deferred.total_bytes, 0);
    }

    #[test]
    fn pdu_error_recovery_allows_stale_surface_updates_after_first_frame() {
        // 重连到仍存活的 Windows 会话时，服务端会发出指向已销毁表面的更新：
        // 只要已经出过帧，就应跳过而不是终结会话。
        assert!(pdu_error_recoverable(false, true, true, false, 0, 0));
        assert!(pdu_error_recoverable(false, true, true, false, 5, 31));
        // 超过预算后回落到普通 DVC 的连续容忍；连续次数也超限则判死。
        assert!(!pdu_error_recoverable(
            false,
            true,
            true,
            false,
            MAX_CONSECUTIVE_DVC_PDU_ERRORS,
            MAX_STALE_SURFACE_PDU_ERRORS
        ));
        assert!(!pdu_error_recoverable(false, true, true, true, 0, 0));
        // 普通 DVC / FastPath 解码失败的连续容忍有限。
        assert!(pdu_error_recoverable(false, true, false, false, 7, 0));
        assert!(!pdu_error_recoverable(
            false,
            true,
            false,
            false,
            MAX_CONSECUTIVE_DVC_PDU_ERRORS,
            0
        ));
        assert!(pdu_error_recoverable(true, false, false, false, 1, 0));
        assert!(!pdu_error_recoverable(
            true,
            false,
            false,
            false,
            MAX_CONSECUTIVE_FASTPATH_PDU_ERRORS,
            0
        ));
        // 非 FastPath、非 DVC 的其它通道不宽容。
        assert!(!pdu_error_recoverable(false, false, false, false, 0, 0));
    }

    #[test]
    fn resize_target_is_normalized_and_repeat_does_not_reset_debounce() {
        let shared = shared();
        assert!(request_resize(&shared, 801, 601, 100, false));
        let first = {
            let guard = shared.pending_resize.lock().unwrap();
            guard.expect("pending resize")
        };
        // 宽度必须为偶数（MS-RDPEDISP），高度保持。
        assert_eq!((first.width, first.height, first.scale), (802, 601, 100));

        std::thread::sleep(Duration::from_millis(15));
        assert!(request_resize(&shared, 801, 601, 100, false));
        let again = {
            let guard = shared.pending_resize.lock().unwrap();
            guard.expect("pending resize")
        };
        // 同目标重复上报不重置 500ms 静默计时。
        assert_eq!(again.since, first.since);
    }

    #[test]
    fn resize_rejects_non_positive_size() {
        let shared = shared();
        assert!(!request_resize(&shared, 0, 600, 100, false));
        assert!(!request_resize(&shared, 800, -1, 100, false));
        assert!(shared.pending_resize.lock().unwrap().is_none());
    }

    #[test]
    fn rtt_is_absent_without_a_live_socket() {
        let shared = shared();
        assert!(shared.tcp_rtt_ms().is_none());
    }

    /// 回归：内核回填的 tcp_connection_info 比 libc 结构体短（macOS 27 = 112B），
    /// 旧实现要求 info_len >= size_of::<...>() 导致真实 RTT 永远读不到（UI 显示 N/A）。
    /// 这里只断言「内核确实写回了 tcpi_srtt 所在的前缀」，与实现使用同一判据。
    #[test]
    fn tcp_info_writes_srtt_prefix() {
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let client = std::net::TcpStream::connect(address).unwrap();
        let _accepted = listener.accept().unwrap();
        client.set_nodelay(true).unwrap();

        // SAFETY: 仅读取本测试自建连接的 socket 状态。
        unsafe {
            let mut info: libc::tcp_connection_info = std::mem::zeroed();
            let mut len = std::mem::size_of::<libc::tcp_connection_info>() as libc::socklen_t;
            let rc = libc::getsockopt(
                client.as_raw_fd(),
                libc::IPPROTO_TCP,
                libc::TCP_CONNECTION_INFO,
                &mut info as *mut _ as *mut c_void,
                &mut len,
            );
            assert_eq!(rc, 0, "getsockopt(TCP_CONNECTION_INFO) failed");
            const SRTT_END: usize =
                std::mem::offset_of!(libc::tcp_connection_info, tcpi_srtt) + 4;
            assert!(
                (len as usize) >= SRTT_END,
                "kernel info_len={len} does not cover tcpi_srtt (needs {SRTT_END})"
            );
            assert_eq!(info.tcpi_state, 4, "loopback must be ESTABLISHED");
        }
    }

    /// 端到端回归：已建立的 socket 必须给出真实 RTT（旧实现因结构体长度判据
    /// 永远返回 None，UI 只能显示 N/A）。局域网/回环可能 <1ms → srtt=0，仍算真实样本。
    #[test]
    fn rtt_reads_a_real_sample_from_an_established_socket() {
        use std::io::Write;
        use std::net::TcpListener;

        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let mut client = std::net::TcpStream::connect(("127.0.0.1", port)).unwrap();
        let mut accepted = listener.accept().unwrap().0;
        client.set_nodelay(true).unwrap();
        // 往返若干字节，确保内核有 RTT 采样窗口。
        for _ in 0..3 {
            client.write_all(b"ping").unwrap();
            let mut buf = [0u8; 4];
            std::io::Read::read_exact(&mut accepted, &mut buf).unwrap();
        }
        std::thread::sleep(Duration::from_millis(10));

        let config = Config {
            host: "127.0.0.1".to_owned(),
            port,
            username: "tester".to_owned(),
            domain: None,
            password: String::new(),
            fingerprint: None,
            width: 1280,
            height: 720,
            desktop_scale_percent: 100,
            credssp: true,
            tls: true,
            allow_unverified_cert: true,
            enable_audio: false,
            enable_clipboard: false,
            enable_file_clipboard: false,
            clipboard_temp_dir: None,
            drive_path: None,
            drive_name: "TermFlow".to_owned(),
            drive_read_only: false,
        };
        let shared = Shared::new(
            config,
            Callbacks {
                user: 0,
                state: None,
                frame: None,
                resize: None,
                log: None,
                error: None,
                ..Callbacks::default()
            },
        );
        shared.set_socket_fd(client.as_raw_fd());
        let sample = shared.tcp_rtt_ms();
        shared.clear_socket_fd();
        assert!(
            sample.is_some(),
            "established socket must report a real kernel RTT, not N/A"
        );
    }
}
