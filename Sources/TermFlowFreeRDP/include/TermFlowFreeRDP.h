/// TermFlowFreeRDP —— FreeRDP 3.33.0 进程内客户端精简 C 接口
///
/// 设计（Phase 2 原生渲染原型）：
/// - 引擎跑在专用 RDP 线程（freerdp 事件循环 + GDI 帧收割）；
/// - Swift/AppKit 在主线程，所有跨线程数据经引擎内锁保护的
///   暂存帧（staging）+ 输入环形队列 + 待发分辨率请求传递；
/// - 凭据仅经 settings（内存）传递，绝无 argv；证书策略仅
///   「指纹钉死 + AutoDeny」或「AutoDeny」，IgnoreCertificate 无任何入口；
/// - 通道（DisplayControl/disp）经 ChannelConnected 事件自动挂接。
///
/// 线程契约：create/start/request_disconnect/destroy/lock_frame/
/// unlock_frame/send_* 由主线程调用；state/frame/resize/log 回调从
/// RDP 线程触发（Swift 侧需自行跳主线程）。
#ifndef TERMFLOW_FREE_RDP_H
#define TERMFLOW_FREE_RDP_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct TFRDPEngine TFRDPEngine;

enum TFRDPState {
    TFRDP_STATE_CONNECTING = 0,
    TFRDP_STATE_CONNECTED = 1,
    TFRDP_STATE_DISCONNECTED = 2,
    TFRDP_STATE_FAILED = 3,
    /// 安全协商完成、虚拟通道已连接（首个 ChannelConnected 事件：DisplayControl/
    /// Cliprdr）——发生在 PostConnect 之前，供 Swift 侧展示真实连接阶段
    ///（FreeRDP 不暴露 TLS/NLA 分步回调，见 v0.28.39 审计）。
    TFRDP_STATE_CHANNELS_READY = 4,
};

/// 失效矩形（桌面像素坐标）
typedef struct TFRDPRect {
    int32_t x;
    int32_t y;
    int32_t w;
    int32_t h;
} TFRDPRect;

/// 连接参数（字符串按值拷贝进引擎；password 生命周期内受保护、销毁时清零）
typedef struct TFRDPConnectionParams {
    const char* host;
    uint32_t port;
    const char* username;
    const char* domain;     /* 可 NULL */
    const char* password;   /* SecretStore 内存直传 settings，不进 argv */
    const char* fingerprint; /* 可 NULL；非空为 "sha256:<hex>"（信任库钉死决策结果） */
    uint32_t initialWidth;  /* 初始桌面像素尺寸（连接期请求） */
    uint32_t initialHeight;
    uint32_t initialDesktopScalePercent; /* 初始 Windows UI 缩放（100..500，0 视为 100） */
} TFRDPConnectionParams;

/// 状态回调（RDP 线程）：lastError 为 FreeRDP 错误码（state=FAILED 时有意义）
typedef void (*TFRDPStateChangedFn)(void* user, int32_t state, uint32_t lastError);
/// 帧就绪（RDP 线程，EndPaint 后）：主线程经 lock_frame 取脏区快照
typedef void (*TFRDPFrameReadyFn)(void* user);
/// 桌面分辨率变更（RDP 线程）：desktopResize / 初始 PostConnect
typedef void (*TFRDPDesktopResizeFn)(void* user, int32_t width, int32_t height);
/// 诊断日志（RDP 线程；不含凭据）
typedef void (*TFRDPLogFn)(void* user, const char* utf8Message);

/// 剪贴板：远程文本到达（RDP 线程；utf8Text 归属 C 层——回调内复制后 C 层即释放。
/// Swift 侧需跳主线程写 NSPasteboard）
typedef void (*TFRDPClipboardTextFn)(void* user, const char* utf8Text);
/// 剪贴板：服务器请求 Mac 剪贴板数据（RDP 线程；远程用户粘贴时触发。
/// Swift 主线程读 NSPasteboard 后调 tfrdp_engine_send_clipboard_response 回应）
typedef void (*TFRDPClipboardRequestFn)(void* user);
/// 剪贴板：远程复制了文件（主线程回调，C 层已跳主线程）。count 为顶层条目数，
/// 全部内容仍在远程，Local 端粘贴时才逐块下载（FreeRDP 3.33.0 上游语义）。
typedef void (*TFRDPClipboardFilesFn)(void* user, int32_t count);
/// 剪贴板：本地文件已通告服务器（主线程回调）。count 为顶层条目数，
/// totalBytes 为展开后所有文件的字节总和（目录/空文件计 0）。
typedef void (*TFRDPClipboardLocalFilesFn)(void* user, int32_t count, uint64_t totalBytes);
/// 剪贴板：本地 → 远程文件传输进度（RDP 线程回调，远程粘贴触发）。
/// sentBytes/totalBytes 为当前粘贴批次的累计发送量与总字节数；传输完成后
/// sentBytes == totalBytes。空目录/空文件（totalBytes=0）不会触发。
typedef void (*TFRDPClipboardProgressFn)(void* user, uint64_t sentBytes, uint64_t totalBytes);

TFRDPEngine* tfrdp_engine_create(const TFRDPConnectionParams* params, void* user,
                                 TFRDPStateChangedFn onState, TFRDPFrameReadyFn onFrame,
                                 TFRDPDesktopResizeFn onResize, TFRDPLogFn onLog,
                                 TFRDPClipboardTextFn onClipboardText,
                                 TFRDPClipboardRequestFn onClipboardRequest);

/// 文件剪贴板开关（create 之后、start 之前调用）。
/// enabled=true 时挂接 FreeRDP 文件上下文；false 时保持纯文本剪贴板（v0.28.39 行为）。
/// onFiles / onLocalFiles / onProgress 均可为 NULL。
/// 默认关闭，须显式启用（UI 设置默认开启，见 docs/RDP_CLIPBOARD_FILE_AUDIT.md）。
void tfrdp_engine_set_file_clipboard(TFRDPEngine* engine, bool enabled,
                                     TFRDPClipboardFilesFn onFiles,
                                     TFRDPClipboardLocalFilesFn onLocalFiles,
                                     TFRDPClipboardProgressFn onProgress);

/// 启动连接线程（幂等保护；重复调用返回 false）
bool tfrdp_engine_start(TFRDPEngine* engine);

/// 请求优雅断开（主线程安全：置 abort，由 RDP 线程完成 disconnect 与收尾）
void tfrdp_engine_request_disconnect(TFRDPEngine* engine);

/// 销毁（幂等）：未断开先断开 → join 线程 → 释放 freerdp 上下文/暂存/字符串。
/// 回调不再触发；password 副本 SecureZeroMemory 后释放。
void tfrdp_engine_destroy(TFRDPEngine* engine);

/// ---- 帧通道（主线程） ----
/// 锁定暂存帧快照：返回暂存缓冲指针（BGRA32，stride 字节/行），
/// outRects 返回自上次 drain 以来合并的脏区（容量不足时引擎已收敛为外包络）。
/// 返回 NULL = 暂存未就绪（未连接/无帧）。配对调用 unlock_frame。
const uint8_t* tfrdp_engine_lock_frame(TFRDPEngine* engine, int32_t* width, int32_t* height,
                                       int32_t* stride, TFRDPRect* outRects, int32_t capacity,
                                       int32_t* outRectCount);
void tfrdp_engine_unlock_frame(TFRDPEngine* engine);

/// ---- 输入（主线程 → RDP 线程队列；溢出丢弃并记日志） ----
/// flags 取值 = 下方 TFRDP_PTR_FLAGS_* 组合（与 FreeRDP PTR_FLAGS_* 数值一致）
void tfrdp_engine_send_mouse(TFRDPEngine* engine, uint32_t flags, uint32_t x, uint32_t y);
/// down: 按下/释放；extended: KBD_FLAGS_EXTENDED（方向键/Delete/小键盘回车等）
void tfrdp_engine_send_key(TFRDPEngine* engine, bool down, uint8_t scancode, bool extended);
/// Unicode 键事件（Phase 3：IME 输入/未映射字符）；codeUnit 为 UTF-16 码元（含代理对成员），
/// 远程注入为 VK_PACKET 字符。down/up 由调用方成对发送。
void tfrdp_engine_send_unicode_key(TFRDPEngine* engine, bool down, uint16_t codeUnit);

/// ---- 动态分辨率（主线程 → RDP 线程；引擎侧 500ms 去抖 + 尺寸/缩放去重；连接上首个布局立即发送） ----
/// desktop_scale_percent：Windows UI 缩放（Monitor Layout.DesktopScaleFactor；
/// 自动档 = 窗口当前屏 backingScale×100。DeviceScaleFactor 恒 100 不受此参数影响）。
void tfrdp_engine_request_resize(TFRDPEngine* engine, int32_t width, int32_t height,
                                 uint32_t desktop_scale_percent);
/* force=TRUE：跳过“与上次已发送目标相同”去重，用于用户手动兜底重试。 */
void tfrdp_engine_request_resize_ex(TFRDPEngine* engine, int32_t width, int32_t height,
                                    uint32_t desktop_scale_percent, bool force);

/// ---- 剪贴板（主线程调用） ----
/// Mac 剪贴板内容变化 → 向服务器通告格式（hasText：CF_UNICODETEXT / 清空通告）。
/// Swift 侧轮询 NSPasteboard.changeCount 检出变化后调用。会一并清除本地文件列表。
void tfrdp_engine_notify_clipboard_changed(TFRDPEngine* engine, bool hasText);
/// 响应服务器的数据请求（utf8Text = Mac 剪贴板文本；NULL = 无文本/失败——回 CB_RESPONSE_FAIL）。
/// 由 onClipboardRequest 回调链路触发；服务器的请求在 RDP 线程，本函数主线程调用安全。
void tfrdp_engine_send_clipboard_response(TFRDPEngine* engine, const char* utf8Text);

/// ---- 文件剪贴板（主线程调用；需先 tfrdp_engine_set_file_clipboard(true)） ----
/// 重读本地 NSPasteboard 的文件列表（Finder 复制的文件/文件夹）并向服务器通告。
/// NSPasteboard 访问限定在主线程（AppKit 约束）；文件内容不读取，仅枚举列表。
/// hasText：粘贴板同时含文本时一并发 CF_UNICODETEXT 通告。
/// 返回本地顶层条目数（0 = 粘贴板无文件，已退化为纯文本通告）。
uint32_t tfrdp_engine_refresh_local_files(TFRDPEngine* engine, bool hasText);
/// 本地文件列表条目数（诊断/测试用；不触发粘贴板访问）
uint32_t tfrdp_engine_local_file_count(TFRDPEngine* engine);
/// 远程文件列表顶层条目数（诊断/测试用）
uint32_t tfrdp_engine_remote_file_count(TFRDPEngine* engine);
/// 主线程泵（连接期每 0.5s 调用一次）：把远程到达的文件列表挂到本机粘贴板。
/// NSPasteboard 只能在主线程操作，故由调用方定时驱动，C 层不自建跨线程跳转
///（避免销毁竞态）。无待处理事项时开销为一次加锁读标志。
void tfrdp_engine_pump_main(TFRDPEngine* engine);

/// ---- 诊断（单测） ----
/// 以给定 uri-list 构造本地文件列表，走与真实刷新完全相同的解析/展开/描述符路径，
/// 不访问 NSPasteboard、不要求通道已连接。返回顶层条目数（0 = 无可发送条目）。
uint32_t tfrdp_debug_build_local_files(TFRDPEngine* engine, const char* uriList);
/// 本地展开后的条目总数（含目录子项）
uint32_t tfrdp_debug_local_entry_count(TFRDPEngine* engine);
/// 取第 index 条目的服务器可见名（`dir\sub\file`），写入 out（NUL 结尾）。
/// 返回 false = 索引越界或缓冲区不足。
bool tfrdp_debug_local_entry_name(TFRDPEngine* engine, uint32_t index, char* out, size_t cap);
/// 当前本地文件列表的总字节数（目录计 0）
uint64_t tfrdp_debug_local_total_bytes(TFRDPEngine* engine);
/// 当前粘贴批次已发送字节数（进度回调同源）
uint64_t tfrdp_debug_local_sent_bytes(TFRDPEngine* engine);
/// 模拟一次文件内容分块请求的进度记账（与真实 ServerFileContentsRequest 同一路径）。
/// 返回 false = 索引越界/目录条目。
bool tfrdp_debug_note_file_served(TFRDPEngine* engine, uint32_t index, uint64_t offset,
                                  uint32_t length);
/// 重置传输进度（模拟一次新的粘贴批次）
void tfrdp_debug_reset_transfer_progress(TFRDPEngine* engine);

/// ---- 纯函数（单测可直接验证） ----
/// 脏区合并：向 rects[*count] 加入 add——相交即并（union）；容量满则全体收敛为
/// 外包络。返回后 *count ∈ [1, capacity]。返回值 = 是否发生外包络收敛。
bool tfrdp_rect_merge_add(TFRDPRect* rects, int32_t* count, int32_t capacity, TFRDPRect add);

/* 与 FreeRDP input.h 数值一致的鼠标标志（Swift 侧组合使用） */
#define TFRDP_PTR_FLAGS_MOVE 0x0800u
#define TFRDP_PTR_FLAGS_DOWN 0x8000u
#define TFRDP_PTR_FLAGS_BUTTON1 0x1000u /* 左键 */
#define TFRDP_PTR_FLAGS_BUTTON2 0x2000u /* 右键 */
#define TFRDP_PTR_FLAGS_BUTTON3 0x4000u /* 中键 */
#define TFRDP_PTR_FLAGS_WHEEL 0x0200u
#define TFRDP_PTR_FLAGS_WHEEL_NEGATIVE 0x0100u
#define TFRDP_PTR_WHEEL_DEFAULT 0x00FFu

#ifdef __cplusplus
}
#endif

#endif /* TERMFLOW_FREE_RDP_H */
