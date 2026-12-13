/// TermFlowIronRDP —— IronRDP 协议核心的稳定 C ABI（Phase 1）
///
/// 职责边界：
/// - Rust 侧只做协议：TCP/TLS、CredSSP(NLA) 认证、通道建立、图形解码；
/// - 不解码 H.264/AVC（Phase 2 在 Swift 侧接 VideoToolbox），不碰 Metal；
/// - 输出 BGRA32 全幅暂存 + 脏矩形；Swift 取帧后自行上传纹理。
///
/// 线程契约：
/// - create / start / request_disconnect / destroy / lock_frame / unlock_frame /
///   send_* / stats / security_info 由 Swift 主线程调用；
/// - state / frame / resize / log / error 回调从 Rust 会话线程触发，
///   Swift 侧必须自行 DispatchQueue.main.async 跳转；
/// - 回调实现不得在回调内调用 destroy（会等待会话线程退出而自锁）。
///
/// 内存：
/// - 配置字符串与密码在 create 时拷贝；destroy 后清零密码副本；
/// - lock_frame 返回的指针只在 unlock_frame 之前有效；期间 Rust 不写入该缓冲。
#ifndef TERMFLOW_IRON_RDP_H
#define TERMFLOW_IRON_RDP_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TFIronSession TFIronSession;

/// 会话状态（数值与会话界面的 Phase 映射由 Swift 适配层完成）
enum TFIronState {
    TFIRON_STATE_CONNECTING = 0,
    TFIRON_STATE_CONNECTED = 1,
    TFIRON_STATE_DISCONNECTED = 2,
    TFIRON_STATE_FAILED = 3,
    /// 安全协商与虚拟通道已建立，尚未收到首帧
    TFIRON_STATE_CHANNELS_READY = 4,
};

/// 稳定错误码（FAILED 状态与 error 回调使用；不随内部错误文案变化）
enum TFIronErrorCode {
    TFIRON_OK = 0,
    TFIRON_ERR_INVALID_ARGUMENT = 1,
    TFIRON_ERR_DNS = 2,
    TFIRON_ERR_TCP = 3,
    TFIRON_ERR_TLS = 4,
    TFIRON_ERR_CERT_UNTRUSTED = 5,
    TFIRON_ERR_AUTH = 6,
    TFIRON_ERR_PROTOCOL = 7,
    TFIRON_ERR_ABORTED = 8,
    TFIRON_ERR_INTERNAL = 9,
};

/// 失效矩形（桌面像素坐标，宽高 > 0）
typedef struct TFIronRect {
    int32_t x;
    int32_t y;
    int32_t w;
    int32_t h;
} TFIronRect;

/// 安全协商开关。默认（0）等价于 CredSSP + TLS。
#define TFIRON_SEC_CREDSSP 0x1u
#define TFIRON_SEC_TLS 0x2u

/// 连接参数（字符串按值拷贝；password 生命周期内受保护，destroy 时清零）
typedef struct TFIronConfig {
    const char* host;
    uint16_t port;              /* 0 = 3389 */
    const char* username;
    const char* domain;         /* 可 NULL */
    const char* password;
    const char* fingerprint;    /* "sha256:<hex>"；NULL = 必须显式允许未验证证书 */
    uint32_t width;             /* 初始桌面宽（200..8192） */
    uint32_t height;            /* 初始桌面高（150..8192） */
    uint32_t desktop_scale_percent; /* Windows UI 缩放 100..500，0 视为 100 */
    uint32_t security_flags;    /* TFIRON_SEC_* 位组合；0 视为 CredSSP+TLS */
    /// 仅限本机测试/自签服务器：true 时跳过指纹校验。
    /// 生产路径必须为 false，并由信任库提供 fingerprint。
    bool allow_unverified_cert;
} TFIronConfig;

/// 状态变化（会话线程）：state = enum TFIronState，code = enum TFIronErrorCode
typedef void (*TFIronStateFn)(void* user, int32_t state, uint32_t code);
/// 新帧可消费（会话线程）：Swift 侧随后调用 lock_frame 取脏区
typedef void (*TFIronFrameFn)(void* user, uint32_t frame_id);
/// 远端桌面尺寸（会话线程；连接建立后与尺寸变化时触发）
typedef void (*TFIronResizeFn)(void* user, int32_t width, int32_t height);
/// 诊断日志（会话线程；不含凭据）
typedef void (*TFIronLogFn)(void* user, const char* utf8_message);
/// 错误详情（会话线程；与 FAILED 状态配套，message 不保证稳定）
typedef void (*TFIronErrorFn)(void* user, int32_t code, const char* utf8_message);

/// ---- v2 扩展：音频 / 剪贴板 / 映射盘 ----
/// 远端 PCM（会话线程）：16-bit 小端交错；Swift 必须立即复制数据。
typedef void (*TFIronAudioPcmFn)(void* user, int32_t sample_rate, int32_t channels,
                                 const uint8_t* data, int32_t len);
/// 远端音量（0..65535，对数刻度）。
typedef void (*TFIronAudioVolumeFn)(void* user, int32_t left, int32_t right);
/// 远端剪贴板文本（UTF-8，不是 NUL 结尾；按 len 读取）。
typedef void (*TFIronClipboardTextFn)(void* user, const char* utf8, int32_t len);
/// 远端剪贴板文件元数据。
typedef struct TFIronFileInfo {
    const char* name;
    uint64_t size;
    uint32_t is_dir;
} TFIronFileInfo;
typedef void (*TFIronRemoteFilesFn)(void* user, const TFIronFileInfo* files,
                                    int32_t count, int32_t transfer_id);
typedef void (*TFIronFileProgressFn)(void* user, int32_t transfer_id, int32_t index,
                                     uint64_t transferred, uint64_t total);
/// 下载完成：dir 为落盘目录（成功时），ok=0 表示失败/取消。
typedef void (*TFIronFileCompleteFn)(void* user, int32_t transfer_id,
                                     const char* dir, int32_t ok);
typedef void (*TFIronClipboardErrorFn)(void* user, int32_t code, const char* utf8_message);
/// 映射盘状态：0=none 1=pending 2=mapped 3=failed
typedef void (*TFIronDriveStateFn)(void* user, int32_t state);

typedef struct TFIronConfigV2 {
    TFIronConfig base;
    uint32_t enable_audio;
    uint32_t enable_clipboard;
    uint32_t enable_file_clipboard;
    const char* clipboard_temp_dir; /* 可 NULL */
    const char* drive_path;         /* 可 NULL；用户显式选择的目录 */
    const char* drive_name;         /* 可 NULL；默认 "TermFlow" */
    uint32_t drive_read_only;
} TFIronConfigV2;

typedef struct TFIronCallbacksV2 {
    TFIronAudioPcmFn on_audio_pcm;
    TFIronAudioVolumeFn on_audio_volume;
    TFIronClipboardTextFn on_clipboard_text;
    TFIronRemoteFilesFn on_remote_files;
    TFIronFileProgressFn on_file_progress;
    TFIronFileCompleteFn on_file_complete;
    TFIronClipboardErrorFn on_clipboard_error;
    TFIronDriveStateFn on_drive_state;
} TFIronCallbacksV2;

/// v2 创建：扩展开关与回调；ext 可为 NULL（等同全部关闭）。
TFIronSession* tfiron_session_create_v2(const TFIronConfigV2* config, void* user,
                                        TFIronStateFn on_state,
                                        TFIronFrameFn on_frame,
                                        TFIronResizeFn on_resize,
                                        TFIronLogFn on_log,
                                        TFIronErrorFn on_error,
                                        const TFIronCallbacksV2* ext);

/// 本地剪贴板文本（len < 0 = NUL 结尾）；空字符串不同步。
void tfiron_session_set_clipboard_text(TFIronSession* session, const char* utf8, int32_t len);
/// 本地剪贴板文件（UTF-8 绝对路径数组）；Rust 侧做安全校验。
void tfiron_session_set_clipboard_files(TFIronSession* session,
                                        const char* const* paths, int32_t count);
/// 取消指定剪贴板传输并删除未完成文件。
void tfiron_session_cancel_transfer(TFIronSession* session, int32_t transfer_id);
/// 取消本机 → 远端的文件发送（对端下一次内容请求时回错误并发出终态回调）。
void tfiron_session_cancel_upload(TFIronSession* session);
/// 会话运行中挂载共享目录（RDPDR）；device_id 建议 >= 10。
/// 返回 0 = 已入队（随后向服务器通告），-1 = 参数/会话无效。
int32_t tfiron_session_add_drive(TFIronSession* session, uint32_t device_id,
                                 const char* path, const char* name,
                                 uint8_t read_only);
/// 会话运行中卸载共享目录（RDPDR）。返回 0 = 已入队。
int32_t tfiron_session_remove_drive(TFIronSession* session, uint32_t device_id);

/// 创建会话。返回 NULL = 参数非法（此时若提供 error 回调会收到原因）。
TFIronSession* tfiron_session_create(const TFIronConfig* config, void* user,
                                     TFIronStateFn on_state,
                                     TFIronFrameFn on_frame,
                                     TFIronResizeFn on_resize,
                                     TFIronLogFn on_log,
                                     TFIronErrorFn on_error);

/// 启动连接线程（幂等保护；重复调用返回 false）
bool tfiron_session_start(TFIronSession* session);

/// 请求优雅断开（主线程安全：置 abort，由会话线程收尾并发出 DISCONNECTED）
void tfiron_session_request_disconnect(TFIronSession* session);

/// 销毁（幂等）：未断开先断开 → join 会话线程 → 释放暂存与配置。
/// 回调不再触发；密码副本清零。
void tfiron_session_destroy(TFIronSession* session);

/// ---- 帧通道（主线程） ----
/// 锁定暂存帧快照：返回 BGRA32 缓冲指针（stride 字节/行）。
/// out_rects 返回自上次 lock 以来合并的脏区；容量不足时收敛为外包络。
/// 返回 NULL = 暂存未就绪（未连接/无新帧/已被锁定）。配对调用 unlock_frame。
const uint8_t* tfiron_session_lock_frame(TFIronSession* session,
                                         int32_t* out_width, int32_t* out_height,
                                         int32_t* out_stride,
                                         TFIronRect* out_rects, int32_t rect_capacity,
                                         int32_t* out_rect_count,
                                         uint32_t* out_frame_id);
void tfiron_session_unlock_frame(TFIronSession* session);

/// ---- 输入（主线程 → 会话线程队列；溢出丢弃并记日志） ----
/// flags 与 RDP 指针事件标志位一致（PTR_FLAGS_*）。
void tfiron_session_send_mouse(TFIronSession* session, uint32_t flags, uint32_t x, uint32_t y);
/// down: 按下/释放；extended: 扩展键（方向键/Delete/小键盘回车等）
void tfiron_session_send_key(TFIronSession* session, bool down, uint8_t scancode, bool extended);
/// Unicode 键事件（UTF-16 码元；IME 输入/未映射字符）
void tfiron_session_send_unicode_key(TFIronSession* session, bool down, uint16_t code_unit);

/// ---- 动态分辨率（DisplayControl） ----
/// 登记目标桌面尺寸；会话线程按 500ms 静默去抖 + 尺寸/缩放去重后经
/// Microsoft::Windows::RDS::DisplayControl 通道下发，服务端随后走
/// Deactivation-Reactivation 序列，新尺寸通过 resize 回调回报。
/// 返回 false 仅表示参数非法/会话为空，不代表服务端已接受。
bool tfiron_session_request_resize(TFIronSession* session, int32_t width, int32_t height,
                                   uint32_t desktop_scale_percent);

/// 同上；force=true 跳过“与上次下发相同”的去重（用于手动重试）。
bool tfiron_session_request_resize_ex(TFIronSession* session, int32_t width, int32_t height,
                                      uint32_t desktop_scale_percent, bool force);

/// ---- 多显示器布局（DisplayControl，MS-RDPEDISP 2.2.2.2） ----
/// 单台显示器描述（像素坐标）。协议约束：
/// - 恰好一台 primary != 0，且该屏必须位于 (0,0)；
/// - 任两屏不得重叠；多屏时每屏必须与另一屏相邻（共边或共点）；
/// - width 为 200..8192 的偶数，height 为 200..8192。
/// desktop_scale_percent 为 Windows UI 缩放（100..500，< 100 视为不设置）。
typedef struct TFIronMonitor {
    int32_t left;
    int32_t top;
    uint32_t width;
    uint32_t height;
    uint32_t primary;
    uint32_t desktop_scale_percent;
} TFIronMonitor;

/// 登记一次完整显示器布局（count = 1 表示退回单屏）。
/// 返回 0 = 已入队；-1 = 参数/会话无效。真正下发由会话线程在
/// DisplayControl 能力集到达后去抖完成；服务端接受结果由 resize 回调体现
/// （合并桌面尺寸变化），失败原因写入 log 回调。
int32_t tfiron_session_set_monitor_layout(TFIronSession* session,
                                         const TFIronMonitor* monitors, int32_t count);

/// DisplayControl 能力快照（主线程轮询；通道就绪后 caps_received 才为 true）。
typedef struct TFIronDisplayCaps {
    bool channel_available;  /* 安全协商与 DRDYNVC 已建立 */
    bool caps_received;      /* 服务端能力集已到达；false 时 max_* 无意义 */
    uint32_t max_num_monitors;
    uint64_t max_monitor_area; /* MaxNumMonitors × FactorA × FactorB（平方像素） */
} TFIronDisplayCaps;

/// 返回 false = 参数非法（会话未创建）。
bool tfiron_session_display_caps(TFIronSession* session, TFIronDisplayCaps* out);

/// ---- 遥测（主线程轮询） ----
typedef struct TFIronStats {
    bool has_socket_stats;   /* rx/tx 计数可用 */
    bool rtt_valid;          /* rtt_ms 为真实内核 TCP 平滑 RTT 样本 */
    double rtt_ms;
    uint64_t rx_bytes;
    uint64_t tx_bytes;
    uint64_t frames_decoded;    /* 收到 GraphicsUpdate 的批次数 */
    uint64_t frames_notified;   /* 实际通知 Swift 的次数 */
    uint64_t frames_coalesced;  /* 并入未消费帧的次数（不是丢弃） */
    uint32_t desktop_width;
    uint32_t desktop_height;
} TFIronStats;

void tfiron_session_stats(TFIronSession* session, TFIronStats* out);

/// ---- 阶段时间线与耗时分布（主线程轮询；只读诊断） ----
/// 阶段时间从会话线程启动起算（单调时钟）。0 = 尚未发生。
/// input_* : 事件进入 Rust 队列 → 会话线程取出（不含 socket 写/网络）。
/// copy_*  : 脏区 BGRA 从解码缓冲拷入暂存（含等 runtime 锁）。
/// process_*: ActiveStage::process 处理一个 PDU。
/// notify_interval_*: 相邻两次帧通知间隔。
typedef struct TFIronTiming {
    uint64_t channels_ready_ms;
    uint64_t first_pdu_ms;
    uint64_t first_graphics_ms;
    uint64_t first_notify_ms;
    uint64_t notify_count;
    uint64_t copy_bytes;
    uint64_t copy_rects;

    uint32_t input_count;
    uint32_t input_p50_us;
    uint32_t input_p90_us;
    uint32_t input_p99_us;
    uint32_t input_max_us;

    uint32_t copy_count;
    uint32_t copy_p50_us;
    uint32_t copy_p90_us;
    uint32_t copy_p99_us;
    uint32_t copy_max_us;

    uint32_t process_count;
    uint32_t process_p50_us;
    uint32_t process_p90_us;
    uint32_t process_p99_us;
    uint32_t process_max_us;

    uint32_t notify_interval_count;
    uint32_t notify_interval_p50_ms;
    uint32_t notify_interval_p90_ms;
    uint32_t notify_interval_p99_ms;
    uint32_t notify_interval_max_ms;

    /// EGFX Graphics DVC 能力协商完成（毫秒，0 = 未发生）。
    uint64_t graphics_ready_ms;
    /// 第一条 EGFX 输出完成解码/合成（毫秒，0 = 未发生）。
    uint64_t first_decode_ms;
    /// EGFX 输出更新计数（矩形级）。
    uint64_t egfx_updates;
} TFIronTiming;

/// 读取耗时快照；返回 false = 参数非法。未发生的阶段保持 0。
bool tfiron_session_timing(TFIronSession* session, TFIronTiming* out);

/// 安全通道描述（主线程）：成功握手后返回如 "NLA (CredSSP) · TLS"。
/// IronRDP 不暴露 SelectedProtocol 回读，文案来自实际成功走通的协商路径；
/// 未连接返回 false（调用方显示 N/A）。
bool tfiron_session_security_info(TFIronSession* session, char* out, size_t capacity);

/// ---- 轻量证书探针（不建立会话） ----
/// TCP + RDP 安全协商 + TLS 握手，只取服务器叶子证书 SHA-256 指纹。
/// 成功：把 64 字节小写十六进制 + NUL 写入 out，返回 0；
/// 失败：返回负错误码（见 enum TFIronErrorCode）。
/// 不发送任何 RDP 凭据或会话数据，握手后立即关闭连接。
int32_t tfiron_probe_certificate(const char* host, uint16_t port, uint32_t timeout_ms,
                                 char* out, size_t out_len);

/// 库版本（静态字符串，便于 Swift 侧诊断输出）
const char* tfiron_version(void);

#ifdef __cplusplus
}
#endif

#endif /* TERMFLOW_IRON_RDP_H */
