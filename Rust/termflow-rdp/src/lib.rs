//! TermFlow IronRDP 协议核心的 C ABI（Phase 1）。
//!
//! 该库只负责协议与像素解码；Metal 呈现、VideoToolbox、剪贴板/驱动器/音频
//! 通道属于后续 Phase，不在本层伪装可用。

mod audio;
mod clipboard;
mod config;
mod error;
mod frame;
mod net;
mod rdpdr;
mod session;
mod timing;
mod tls;

use std::os::raw::{c_char, c_void};
use std::panic::AssertUnwindSafe;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;

use config::Config;
use error::{RdpError, ERR_INTERNAL, ERR_INVALID_ARGUMENT, ERR_TLS};
use session::{Callbacks, Shared};

#[repr(C)]
pub struct TFIronConfig {
    pub host: *const c_char,
    pub port: u16,
    pub username: *const c_char,
    pub domain: *const c_char,
    pub password: *const c_char,
    pub fingerprint: *const c_char,
    pub width: u32,
    pub height: u32,
    pub desktop_scale_percent: u32,
    pub security_flags: u32,
    pub allow_unverified_cert: bool,
}

/// v2 配置：在基础连接参数上追加音频/剪贴板/映射盘开关。
#[repr(C)]
pub struct TFIronConfigV2 {
    pub base: TFIronConfig,
    pub enable_audio: u32,
    pub enable_clipboard: u32,
    pub enable_file_clipboard: u32,
    pub clipboard_temp_dir: *const c_char,
    pub drive_path: *const c_char,
    pub drive_name: *const c_char,
    pub drive_read_only: u32,
}

/// 远端剪贴板文件的元数据（回调数组元素）。
#[repr(C)]
#[derive(Clone, Copy)]
pub struct TFIronFileInfo {
    pub name: *const c_char,
    pub size: u64,
    pub is_dir: u32,
}

/// v2 扩展回调；全部可为 NULL。
#[repr(C)]
#[derive(Clone, Copy)]
pub struct TFIronCallbacksV2 {
    pub audio_pcm: Option<session::AudioPcmFn>,
    pub audio_volume: Option<session::AudioVolumeFn>,
    pub clipboard_text: Option<session::ClipboardTextFn>,
    pub remote_files: Option<session::RemoteFilesFn>,
    pub file_progress: Option<session::FileProgressFn>,
    pub file_complete: Option<session::FileCompleteFn>,
    pub clipboard_error: Option<session::ClipboardErrorFn>,
    pub drive_state: Option<session::DriveStateFn>,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TFIronRect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TFIronStats {
    pub has_socket_stats: bool,
    pub rtt_valid: bool,
    pub rtt_ms: f64,
    pub rx_bytes: u64,
    pub tx_bytes: u64,
    pub frames_decoded: u64,
    pub frames_notified: u64,
    pub frames_coalesced: u64,
    pub desktop_width: u32,
    pub desktop_height: u32,
}

/// 单台远端显示器（像素坐标；primary != 0 的屏必须位于 (0,0)）。
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TFIronMonitor {
    pub left: i32,
    pub top: i32,
    pub width: u32,
    pub height: u32,
    pub primary: u32,
    /// Windows UI 缩放（100..500；< 100 视为不设置）。
    pub desktop_scale_percent: u32,
}

/// DisplayControl 能力快照（主线程查询）。
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TFIronDisplayCaps {
    /// 通道已建立（安全协商与 DRDYNVC 完成）。
    pub channel_available: bool,
    /// 服务端能力集已到达；false 时 max_* 无意义。
    pub caps_received: bool,
    pub max_num_monitors: u32,
    pub max_monitor_area: u64,
}

pub struct TFIronSession {
    shared: Arc<Shared>,
    thread: Mutex<Option<JoinHandle<()>>>,
    started: AtomicBool,
}

/// 连接阶段与流水线耗时（毫秒/微秒）。0 = 尚未发生；*_count = 有效样本数。
#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct TFIronTiming {
    pub channels_ready_ms: u64,
    pub first_pdu_ms: u64,
    pub first_graphics_ms: u64,
    pub first_notify_ms: u64,
    pub notify_count: u64,
    pub copy_bytes: u64,
    pub copy_rects: u64,
    pub input_count: u32,
    pub input_p50_us: u32,
    pub input_p90_us: u32,
    pub input_p99_us: u32,
    pub input_max_us: u32,
    pub copy_count: u32,
    pub copy_p50_us: u32,
    pub copy_p90_us: u32,
    pub copy_p99_us: u32,
    pub copy_max_us: u32,
    pub process_count: u32,
    pub process_p50_us: u32,
    pub process_p90_us: u32,
    pub process_p99_us: u32,
    pub process_max_us: u32,
    pub notify_interval_count: u32,
    pub notify_interval_p50_ms: u32,
    pub notify_interval_p90_ms: u32,
    pub notify_interval_p99_ms: u32,
    pub notify_interval_max_ms: u32,
    /// EGFX Graphics DVC 能力协商完成（毫秒，0 = 未发生）。
    pub graphics_ready_ms: u64,
    /// 第一条 EGFX 输出完成解码/合成的耗时（毫秒，0 = 未发生）。
    pub first_decode_ms: u64,
    /// EGFX 输出更新计数（矩形级）。
    pub egfx_updates: u64,
}

fn report_create_error(
    user: *mut c_void,
    on_error: Option<unsafe extern "C" fn(*mut c_void, i32, *const c_char)>,
    error: &RdpError,
) {
    if let Some(cb) = on_error {
        if let Ok(cstring) = std::ffi::CString::new(error.message.replace('\0', " ")) {
            // SAFETY: user 指针由调用方提供；字符串在回调返回前有效。
            unsafe { cb(user, error.code, cstring.as_ptr()) };
        }
    }
}

fn cstr_opt(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    // SAFETY: C ABI 契约要求非 NULL 指针指向 NUL 结尾字符串。
    unsafe { std::ffi::CStr::from_ptr(ptr) }
        .to_str()
        .ok()
        .map(str::to_owned)
}

fn parse_base(raw: &TFIronConfig) -> std::result::Result<Config, RdpError> {
    Config::from_raw(
        raw.host,
        raw.port,
        raw.username,
        raw.domain,
        raw.password,
        raw.fingerprint,
        raw.width,
        raw.height,
        raw.desktop_scale_percent,
        raw.security_flags,
        raw.allow_unverified_cert,
    )
}

fn finish_create(
    mut parsed: Config,
    extensions: Option<config::Extensions>,
    user: *mut c_void,
    on_error: Option<unsafe extern "C" fn(*mut c_void, i32, *const c_char)>,
    callbacks: Callbacks,
) -> *mut TFIronSession {
    if let Some(extensions) = extensions {
        if let Err(error) = parsed.apply_extensions(extensions) {
            report_create_error(user, on_error, &error);
            return std::ptr::null_mut();
        }
    }
    let shared = Shared::new(parsed, callbacks);
    Box::into_raw(Box::new(TFIronSession {
        shared,
        thread: Mutex::new(None),
        started: AtomicBool::new(false),
    }))
}

#[no_mangle]
pub extern "C" fn tfiron_session_create(
    config: *const TFIronConfig,
    user: *mut c_void,
    on_state: Option<unsafe extern "C" fn(*mut c_void, i32, u32)>,
    on_frame: Option<unsafe extern "C" fn(*mut c_void, u32)>,
    on_resize: Option<unsafe extern "C" fn(*mut c_void, i32, i32)>,
    on_log: Option<unsafe extern "C" fn(*mut c_void, *const c_char)>,
    on_error: Option<unsafe extern "C" fn(*mut c_void, i32, *const c_char)>,
) -> *mut TFIronSession {
    let result = std::panic::catch_unwind(AssertUnwindSafe(|| {
        if config.is_null() {
            let error = RdpError::invalid("config pointer is NULL");
            report_create_error(user, on_error, &error);
            return std::ptr::null_mut();
        }
        // SAFETY: 调用方保证 config 指向有效的 TFIronConfig。
        let raw = unsafe { &*config };
        let parsed = match parse_base(raw) {
            Ok(value) => value,
            Err(error) => {
                report_create_error(user, on_error, &error);
                return std::ptr::null_mut();
            }
        };
        let callbacks = Callbacks {
            user: user as usize,
            state: on_state,
            frame: on_frame,
            resize: on_resize,
            log: on_log,
            error: on_error,
            ..Callbacks::default()
        };
        finish_create(parsed, None, user, on_error, callbacks)
    }));
    result.unwrap_or(std::ptr::null_mut())
}

/// v2 创建：在 `TFIronConfig` 基础上启用音频/剪贴板/映射盘。
#[no_mangle]
pub extern "C" fn tfiron_session_create_v2(
    config: *const TFIronConfigV2,
    user: *mut c_void,
    on_state: Option<unsafe extern "C" fn(*mut c_void, i32, u32)>,
    on_frame: Option<unsafe extern "C" fn(*mut c_void, u32)>,
    on_resize: Option<unsafe extern "C" fn(*mut c_void, i32, i32)>,
    on_log: Option<unsafe extern "C" fn(*mut c_void, *const c_char)>,
    on_error: Option<unsafe extern "C" fn(*mut c_void, i32, *const c_char)>,
    ext: *const TFIronCallbacksV2,
) -> *mut TFIronSession {
    let result = std::panic::catch_unwind(AssertUnwindSafe(|| {
        if config.is_null() {
            let error = RdpError::invalid("config pointer is NULL");
            report_create_error(user, on_error, &error);
            return std::ptr::null_mut();
        }
        // SAFETY: 调用方保证 config 指向有效的 TFIronConfigV2。
        let raw = unsafe { &*config };
        let parsed = match parse_base(&raw.base) {
            Ok(value) => value,
            Err(error) => {
                report_create_error(user, on_error, &error);
                return std::ptr::null_mut();
            }
        };
        let extensions = config::Extensions {
            enable_audio: raw.enable_audio != 0,
            enable_clipboard: raw.enable_clipboard != 0,
            enable_file_clipboard: raw.enable_file_clipboard != 0,
            clipboard_temp_dir: cstr_opt(raw.clipboard_temp_dir),
            drive_path: cstr_opt(raw.drive_path),
            drive_name: cstr_opt(raw.drive_name),
            drive_read_only: raw.drive_read_only != 0,
        };
        let ext = if ext.is_null() {
            TFIronCallbacksV2 {
                audio_pcm: None,
                audio_volume: None,
                clipboard_text: None,
                remote_files: None,
                file_progress: None,
                file_complete: None,
                clipboard_error: None,
                drive_state: None,
            }
        } else {
            // SAFETY: 调用方保证非 NULL 时指向有效的 TFIronCallbacksV2。
            unsafe { *ext }
        };
        let callbacks = Callbacks {
            user: user as usize,
            state: on_state,
            frame: on_frame,
            resize: on_resize,
            log: on_log,
            error: on_error,
            audio_pcm: ext.audio_pcm,
            audio_volume: ext.audio_volume,
            clipboard_text: ext.clipboard_text,
            remote_files: ext.remote_files,
            file_progress: ext.file_progress,
            file_complete: ext.file_complete,
            clipboard_error: ext.clipboard_error,
            drive_state: ext.drive_state,
        };
        finish_create(parsed, Some(extensions), user, on_error, callbacks)
    }));
    result.unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn tfiron_session_start(session: *mut TFIronSession) -> bool {
    if session.is_null() {
        return false;
    }
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 非 NULL 指针来自 tfiron_session_create，且调用方保证未 destroy。
        let session = unsafe { &*session };
        if session.started.swap(true, Ordering::SeqCst) {
            return false;
        }
        let (_, handle) = session::spawn(Arc::clone(&session.shared));
        let mut guard = session.thread.lock().unwrap_or_else(|e| e.into_inner());
        *guard = Some(handle);
        true
    }))
    .unwrap_or(false)
}

#[no_mangle]
pub extern "C" fn tfiron_session_request_disconnect(session: *mut TFIronSession) {
    if session.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        session.shared.abort.store(true, Ordering::Release);
        session::close_input(&session.shared);
    }));
}

#[no_mangle]
pub extern "C" fn tfiron_session_destroy(session: *mut TFIronSession) {
    if session.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 指针由 create 产生且调用方保证只调用一次 destroy。
        let boxed = unsafe { Box::from_raw(session) };
        boxed.shared.abort.store(true, Ordering::Release);
        session::close_input(&boxed.shared);

        let thread_id = boxed
            .thread
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .map(|handle| handle.thread().id());
        if thread_id == Some(std::thread::current().id()) {
            // 在会话回调内调用 destroy：join 自身会死锁。放弃释放，让线程自行退出。
            std::mem::forget(boxed);
            return;
        }
        if let Some(handle) = boxed
            .thread
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .take()
        {
            let _ = handle.join();
        }
        drop(boxed);
    }));
}

#[no_mangle]
pub extern "C" fn tfiron_session_lock_frame(
    session: *mut TFIronSession,
    out_width: *mut i32,
    out_height: *mut i32,
    out_stride: *mut i32,
    out_rects: *mut TFIronRect,
    rect_capacity: i32,
    out_rect_count: *mut i32,
    out_frame_id: *mut u32,
) -> *const u8 {
    if session.is_null() {
        return std::ptr::null();
    }
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        let Some(locked) = session::lock_frame(&session.shared, rect_capacity) else {
            return std::ptr::null();
        };
        // SAFETY: 输出参数由调用方提供；仅在非 NULL 时写入。
        unsafe {
            if !out_width.is_null() {
                *out_width = locked.width as i32;
            }
            if !out_height.is_null() {
                *out_height = locked.height as i32;
            }
            if !out_stride.is_null() {
                *out_stride = locked.stride as i32;
            }
            if !out_frame_id.is_null() {
                *out_frame_id = locked.frame_id;
            }
            let capacity = rect_capacity.max(0) as usize;
            let count = if out_rects.is_null() {
                0
            } else {
                let count = locked.rects.len().min(capacity);
                for (index, rect) in locked.rects.iter().take(count).enumerate() {
                    *out_rects.add(index) = TFIronRect {
                        x: rect.x,
                        y: rect.y,
                        w: rect.w,
                        h: rect.h,
                    };
                }
                count
            };
            if !out_rect_count.is_null() {
                *out_rect_count = count as i32;
            }
        }
        locked.data_ptr
    }))
    .unwrap_or(std::ptr::null())
}

#[no_mangle]
pub extern "C" fn tfiron_session_unlock_frame(session: *mut TFIronSession) {
    if session.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        session::unlock_frame(&session.shared);
    }));
}

#[no_mangle]
pub extern "C" fn tfiron_session_send_mouse(
    session: *mut TFIronSession,
    flags: u32,
    x: u32,
    y: u32,
) {
    if session.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        session::push_input(&session.shared, session::InputEvent::Mouse { flags, x, y });
    }));
}

#[no_mangle]
pub extern "C" fn tfiron_session_send_key(
    session: *mut TFIronSession,
    down: bool,
    scancode: u8,
    extended: bool,
) {
    if session.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        session::push_input(
            &session.shared,
            session::InputEvent::Key {
                down,
                scancode,
                extended,
            },
        );
    }));
}

#[no_mangle]
pub extern "C" fn tfiron_session_send_unicode_key(
    session: *mut TFIronSession,
    down: bool,
    code_unit: u16,
) {
    if session.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        session::push_input(
            &session.shared,
            session::InputEvent::Unicode { down, code_unit },
        );
    }));
}

/// 本地剪贴板文本变化；len < 0 时按 NUL 结尾字符串读取。
#[no_mangle]
pub extern "C" fn tfiron_session_set_clipboard_text(
    session: *mut TFIronSession,
    utf8: *const c_char,
    len: i32,
) {
    if session.is_null() || utf8.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        let bytes = if len < 0 {
            // SAFETY: 调用方保证 NUL 结尾。
            unsafe { std::ffi::CStr::from_ptr(utf8) }.to_bytes()
        } else {
            // SAFETY: 调用方保证 len 字节可读。
            unsafe { std::slice::from_raw_parts(utf8 as *const u8, len as usize) }
        };
        if let Ok(text) = std::str::from_utf8(bytes) {
            session.shared.set_local_clipboard_text(text.to_owned());
        }
    }));
}

/// 本地剪贴板文件列表（绝对路径）；Rust 侧会做符号链接/敏感目录/大小校验。
#[no_mangle]
pub extern "C" fn tfiron_session_set_clipboard_files(
    session: *mut TFIronSession,
    paths: *const *const c_char,
    count: i32,
) {
    if session.is_null() || count <= 0 || paths.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        let mut files = Vec::with_capacity(count as usize);
        for index in 0..count as usize {
            // SAFETY: 调用方保证数组至少 count 项。
            let ptr = unsafe { *paths.add(index) };
            if let Some(path) = cstr_opt(ptr) {
                files.push(std::path::PathBuf::from(path));
            }
        }
        session.shared.set_local_clipboard_files(files);
    }));
}

/// 取消指定剪贴板传输（会话线程在下次检查时删除部分文件）。
#[no_mangle]
pub extern "C" fn tfiron_session_cancel_transfer(
    session: *mut TFIronSession,
    transfer_id: i32,
) {
    if session.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        session.shared.request_cancel_transfer(transfer_id);
    }));
}

/// 取消本机 → 远端的文件发送（下一次内容请求回错误并发出终态回调）。
#[no_mangle]
pub extern "C" fn tfiron_session_cancel_upload(session: *mut TFIronSession) {
    if session.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        session.shared.request_cancel_upload();
    }));
}

/// 会话运行中挂载一个共享目录（RDPDR DeviceListAnnounce）。
///
/// - `device_id` 由调用方分配（建议 >= 10，避开保留 ID）；
/// - 返回 0 = 已入队（会话线程随后通告），-1 = 参数/会话无效。
#[no_mangle]
pub extern "C" fn tfiron_session_add_drive(
    session: *mut TFIronSession,
    device_id: u32,
    path: *const c_char,
    name: *const c_char,
    read_only: u8,
) -> i32 {
    if session.is_null() || path.is_null() || name.is_null() {
        return -1;
    }
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 指针由调用方保证为合法 NUL 结尾字符串，且在调用期间有效。
        let path = unsafe { std::ffi::CStr::from_ptr(path) }
            .to_string_lossy()
            .into_owned();
        let name = unsafe { std::ffi::CStr::from_ptr(name) }
            .to_string_lossy()
            .into_owned();
        if path.is_empty() || name.is_empty() {
            return -1;
        }
        let session = unsafe { &*session };
        session.shared.queue_drive_add(
            device_id,
            std::path::PathBuf::from(path),
            name,
            read_only != 0,
        );
        0
    }))
    .unwrap_or(-1)
}

/// 会话运行中卸载一个共享目录（RDPDR DeviceListRemove）。返回 0 = 已入队。
#[no_mangle]
pub extern "C" fn tfiron_session_remove_drive(
    session: *mut TFIronSession,
    device_id: u32,
) -> i32 {
    if session.is_null() {
        return -1;
    }
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        session.shared.queue_drive_remove(device_id);
        0
    }))
    .unwrap_or(-1)
}

#[no_mangle]
pub extern "C" fn tfiron_session_request_resize(
    session: *mut TFIronSession,
    width: i32,
    height: i32,
    desktop_scale_percent: u32,
) -> bool {
    tfiron_session_request_resize_ex(session, width, height, desktop_scale_percent, false)
}

/// 动态分辨率（DisplayControl）：登记目标尺寸，由会话线程按 500ms 静默去抖后下发。
/// 返回 false 仅表示参数非法/会话为空；不代表服务端已接受（接受结果由 resize 回调体现）。
#[no_mangle]
pub extern "C" fn tfiron_session_request_resize_ex(
    session: *mut TFIronSession,
    width: i32,
    height: i32,
    desktop_scale_percent: u32,
    force: bool,
) -> bool {
    if session.is_null() {
        return false;
    }
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        session::request_resize(&session.shared, width, height, desktop_scale_percent, force)
    }))
    .unwrap_or(false)
}

/// 多显示器布局（DisplayControl）：登记完整显示器布局，由会话线程在能力集到达后
/// 去抖下发。primary 必须恰好一个且位于 (0,0)；width 须为偶数（200..8192）。
/// 返回 0 = 已入队，-1 = 参数/会话无效。
#[no_mangle]
pub extern "C" fn tfiron_session_set_monitor_layout(
    session: *mut TFIronSession,
    monitors: *const TFIronMonitor,
    count: i32,
) -> i32 {
    if session.is_null() || monitors.is_null() || count <= 0 {
        return -1;
    }
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 调用方保证 monitors 指向 count 个有效 TFIronMonitor。
        let raw = unsafe { std::slice::from_raw_parts(monitors, count as usize) };
        let specs: Vec<session::MonitorSpec> = raw
            .iter()
            .map(|monitor| session::MonitorSpec {
                left: monitor.left,
                top: monitor.top,
                width: monitor.width,
                height: monitor.height,
                primary: monitor.primary != 0,
                desktop_scale_percent: monitor.desktop_scale_percent,
            })
            .collect();
        // SAFETY: 同上。
        let session = unsafe { &*session };
        if session::set_monitor_layout(&session.shared, &specs) {
            0
        } else {
            -1
        }
    }))
    .unwrap_or(-1)
}

/// DisplayControl 能力快照；返回 false = 参数非法。
#[no_mangle]
pub extern "C" fn tfiron_session_display_caps(
    session: *mut TFIronSession,
    out: *mut TFIronDisplayCaps,
) -> bool {
    if session.is_null() || out.is_null() {
        return false;
    }
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        let channel_available = {
            let rt = session
                .shared
                .runtime
                .lock()
                .unwrap_or_else(|e| e.into_inner());
            rt.phase == session::STATE_CONNECTED || rt.phase == session::STATE_CHANNELS_READY
        };
        let mirror = *session
            .shared
            .display_caps
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let caps = TFIronDisplayCaps {
            channel_available,
            caps_received: mirror.is_some(),
            max_num_monitors: mirror.map(|value| value.max_num_monitors).unwrap_or(0),
            max_monitor_area: mirror.map(|value| value.max_monitor_area).unwrap_or(0),
        };
        // SAFETY: out 非 NULL，由调用方提供可写 TFIronDisplayCaps。
        unsafe { std::ptr::write(out, caps) };
        true
    }))
    .unwrap_or(false)
}

#[no_mangle]
pub extern "C" fn tfiron_session_stats(session: *mut TFIronSession, out: *mut TFIronStats) {
    if session.is_null() || out.is_null() {
        return;
    }
    let _ = std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        let rt = session
            .shared
            .runtime
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let rtt = session.shared.tcp_rtt_ms();
        let stats = TFIronStats {
            has_socket_stats: rt.phase == session::STATE_CONNECTED
                || rt.phase == session::STATE_CHANNELS_READY,
            // 真实内核 TCP 平滑 RTT；未建立或拿不到样本时为 false（UI 显示 N/A）。
            rtt_valid: rtt.is_some(),
            rtt_ms: rtt.unwrap_or(0.0),
            rx_bytes: session.shared.counters.rx_bytes(),
            tx_bytes: session.shared.counters.tx_bytes(),
            frames_decoded: rt.frames_decoded,
            frames_notified: rt.frames_notified,
            frames_coalesced: rt.frames_coalesced,
            desktop_width: rt.width,
            desktop_height: rt.height,
        };
        drop(rt);
        // SAFETY: out 非 NULL，由调用方提供可写 TFIronStats。
        unsafe { std::ptr::write(out, stats) };
    }));
}

#[no_mangle]
pub extern "C" fn tfiron_session_timing(
    session: *mut TFIronSession,
    out: *mut TFIronTiming,
) -> bool {
    if session.is_null() || out.is_null() {
        return false;
    }
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        let s = session.shared.timing.snapshot();
        let to_ms = |us: u32| ((us + 500) / 1000).max(1);
        let timing = TFIronTiming {
            channels_ready_ms: s.channels_ready_ms,
            first_pdu_ms: s.first_pdu_ms,
            first_graphics_ms: s.first_graphics_ms,
            first_notify_ms: s.first_notify_ms,
            notify_count: s.notify_count,
            copy_bytes: s.copy_bytes,
            copy_rects: s.copy_rects,
            input_count: s.input.count,
            input_p50_us: s.input.p50,
            input_p90_us: s.input.p90,
            input_p99_us: s.input.p99,
            input_max_us: s.input.max,
            copy_count: s.copy.count,
            copy_p50_us: s.copy.p50,
            copy_p90_us: s.copy.p90,
            copy_p99_us: s.copy.p99,
            copy_max_us: s.copy.max,
            process_count: s.process.count,
            process_p50_us: s.process.p50,
            process_p90_us: s.process.p90,
            process_p99_us: s.process.p99,
            process_max_us: s.process.max,
            notify_interval_count: s.notify_interval.count,
            notify_interval_p50_ms: to_ms(s.notify_interval.p50),
            notify_interval_p90_ms: to_ms(s.notify_interval.p90),
            notify_interval_p99_ms: to_ms(s.notify_interval.p99),
            notify_interval_max_ms: to_ms(s.notify_interval.max),
            graphics_ready_ms: s.graphics_ready_ms,
            first_decode_ms: s.first_decode_ms,
            egfx_updates: s.egfx_updates,
        };
        // SAFETY: out 非 NULL，由调用方提供可写 TFIronTiming。
        unsafe { std::ptr::write(out, timing) };
    }))
    .is_ok()
}

#[no_mangle]
pub extern "C" fn tfiron_session_security_info(
    session: *mut TFIronSession,
    out: *mut c_char,
    capacity: usize,
) -> bool {
    if session.is_null() || out.is_null() || capacity == 0 {
        return false;
    }
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 同上。
        let session = unsafe { &*session };
        let security = session
            .shared
            .security
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let Some(text) = *security else {
            return false;
        };
        let bytes = text.as_bytes();
        let count = bytes.len().min(capacity - 1);
        // SAFETY: 目标缓冲容量为 capacity，写入 count+1 字节（含 NUL）。
        unsafe {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), out as *mut u8, count);
            *out.add(count) = 0;
        }
        true
    }))
    .unwrap_or(false)
}

#[no_mangle]
pub extern "C" fn tfiron_version() -> *const c_char {
    b"termflow-rdp 0.1.0 (ironrdp 0.17.0)\0".as_ptr() as *const c_char
}

/// 轻量证书探针：TCP + RDP 安全协商 + TLS 握手，只取服务器叶子证书 SHA-256。
///
/// 成功把 64 字节小写十六进制指纹 + NUL 写入 `out`，返回 0；
/// 失败返回负错误码（-1 参数非法 / -2 DNS / -3 TCP / -4 TLS / -9 内部错误）。
/// 不发送任何 RDP 凭据或会话数据，握手后立即关闭连接。
///
/// # Safety
/// `host` 必须指向 NUL 结尾的 UTF-8 字符串；`out` 必须可写至少 `out_len` 字节。
#[no_mangle]
pub unsafe extern "C" fn tfiron_probe_certificate(
    host: *const c_char,
    port: u16,
    timeout_ms: u32,
    out: *mut c_char,
    out_len: usize,
) -> i32 {
    if host.is_null() || out.is_null() || out_len < 65 {
        return -(ERR_INVALID_ARGUMENT as i32);
    }
    std::panic::catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: 调用方保证 host 为 NUL 结尾字符串。
        let Some(host) = cstr_opt(host) else {
            return -(ERR_INVALID_ARGUMENT as i32);
        };
        let port = if port == 0 { 3389 } else { port };
        let timeout = Duration::from_millis(u64::from(timeout_ms.max(100)));
        match tls::probe_certificate(&host, port, timeout) {
            Ok(fingerprint) => {
                let bytes = fingerprint.as_bytes();
                if bytes.len() != 64 {
                    return -(ERR_TLS as i32);
                }
                // SAFETY: 调用方保证 out 至少 out_len（>= 65）字节可写。
                unsafe {
                    std::ptr::copy_nonoverlapping(bytes.as_ptr(), out as *mut u8, 64);
                    *out.add(64) = 0;
                }
                0
            }
            Err(error) => -(error.code as i32),
        }
    }))
    .unwrap_or(-(ERR_INTERNAL as i32))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicI32, AtomicUsize};

    static LAST_STATE: AtomicI32 = AtomicI32::new(-1);
    static LAST_CODE: AtomicI32 = AtomicI32::new(-1);
    static STATE_COUNT: AtomicUsize = AtomicUsize::new(0);

    unsafe extern "C" fn on_state(_: *mut c_void, state: i32, code: u32) {
        LAST_STATE.store(state, Ordering::SeqCst);
        LAST_CODE.store(code as i32, Ordering::SeqCst);
        STATE_COUNT.fetch_add(1, Ordering::SeqCst);
    }

    struct Fixture {
        _host: CString,
        _user: CString,
        _password: CString,
        config: TFIronConfig,
    }

    fn fixture(host: &str, port: u16, allow_unverified: bool) -> Fixture {
        let host = CString::new(host).unwrap();
        let user = CString::new("tester").unwrap();
        let password = CString::new("secret").unwrap();
        let config = TFIronConfig {
            host: host.as_ptr(),
            port,
            username: user.as_ptr(),
            domain: std::ptr::null(),
            password: password.as_ptr(),
            fingerprint: std::ptr::null(),
            width: 1280,
            height: 720,
            desktop_scale_percent: 100,
            security_flags: 0,
            allow_unverified_cert: allow_unverified,
        };
        Fixture {
            _host: host,
            _user: user,
            _password: password,
            config,
        }
    }

    fn create(fixture: &Fixture) -> *mut TFIronSession {
        tfiron_session_create(
            &fixture.config,
            std::ptr::null_mut(),
            Some(on_state),
            None,
            None,
            None,
            None,
        )
    }

    #[test]
    fn create_rejects_invalid_configuration() {
        // 传入 NULL config 是契约允许的非法输入路径。
        let session = tfiron_session_create(
            std::ptr::null(),
            std::ptr::null_mut(),
            None,
            None,
            None,
            None,
            None,
        );
        assert!(session.is_null());
    }

    #[test]
    fn create_without_fingerprint_requires_opt_in() {
        let fixture = fixture("127.0.0.1", 3389, false);
        let session = create(&fixture);
        assert!(session.is_null(), "untrusted certificate must be rejected");
    }

    #[test]
    fn lifecycle_without_start_is_safe() {
        let fixture = fixture("127.0.0.1", 3389, true);
        let session = create(&fixture);
        assert!(!session.is_null());

        let mut width = 0;
        let mut height = 0;
        let mut stride = 0;
        let mut rects = [TFIronRect::default(); 4];
        let mut count = 0;
        let mut frame_id = 0;
        let ptr = tfiron_session_lock_frame(
            session,
            &mut width,
            &mut height,
            &mut stride,
            rects.as_mut_ptr(),
            rects.len() as i32,
            &mut count,
            &mut frame_id,
        );
        assert!(ptr.is_null(), "no frame before start");
        assert_eq!(count, 0);

        let mut stats = TFIronStats::default();
        tfiron_session_stats(session, &mut stats);
        assert_eq!(stats.frames_decoded, 0);
        assert!(!stats.rtt_valid);

        let mut info = [0i8; 64];
        assert!(!tfiron_session_security_info(
            session,
            info.as_mut_ptr(),
            info.len()
        ));

        // 未连接时也可登记目标：返回 true 表示已排队，不代表服务端接受。
        assert!(tfiron_session_request_resize(session, 800, 600, 100));
        tfiron_session_destroy(session);
    }

    #[test]
    fn connect_failure_reports_failed_state() {
        LAST_STATE.store(-1, Ordering::SeqCst);
        STATE_COUNT.store(0, Ordering::SeqCst);

        let listener = TcpListener::bind("127.0.0.1:0").expect("bind");
        let port = listener.local_addr().unwrap().port();
        let server = std::thread::spawn(move || {
            if let Ok((mut stream, _)) = listener.accept() {
                // 读取一小段协商请求后关闭，触发协议错误路径。
                use std::io::Read as _;
                let mut buf = [0u8; 256];
                let _ = stream.read(&mut buf);
            }
        });

        let fixture = fixture("127.0.0.1", port, true);
        let session = create(&fixture);
        assert!(!session.is_null());
        assert!(tfiron_session_start(session));
        assert!(!tfiron_session_start(session), "start must be idempotent");

        let deadline = std::time::Instant::now() + std::time::Duration::from_secs(8);
        while std::time::Instant::now() < deadline {
            if STATE_COUNT.load(Ordering::SeqCst) > 0 {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(20));
        }

        let state = LAST_STATE.load(Ordering::SeqCst);
        assert!(
            state == session::STATE_FAILED || state == session::STATE_DISCONNECTED,
            "expected FAILED/DISCONNECTED, got {state}"
        );
        tfiron_session_destroy(session);
        let _ = server.join();
    }
}
