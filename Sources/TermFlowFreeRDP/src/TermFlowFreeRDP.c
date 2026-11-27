/// TermFlowFreeRDP —— FreeRDP 3.33.0 进程内客户端引擎（C 实现）
///
/// 架构（Phase 1 报告 §3 的落地）：
///   主线程(Swift/AppKit)                     RDP 线程(freerdp 事件循环)
///   ──────────────────                      ─────────────────────────
///   create/start/destroy  ── pthread ──▶    freerdp_connect
///   send_mouse/send_key   ── 输入环形队列 ─▶ 循环: WaitForMultipleObjects(10ms)
///   request_resize        ── 待发尺寸 ──▶     + freerdp_check_event_handles
///   lock_frame/unlock     ◀─ 暂存帧+脏区 ──   + flush 输入/发分辨率
///   回调(经跳主线程)      ◀── state/frame/resize ── GDI EndPaint 收割
///
/// 关键约束（用户批准的执行要求）：
/// - 密码仅经 settings（内存）传递，销毁时 SecureZeroMemory；
/// - 证书仅「指纹钉死+AutoDeny」或「AutoDeny」——IgnoreCertificate 无设置入口；
/// - GDI 图像处理全部复用 FreeRDP（gdi_init/primary_buffer），本文件只做
///   脏区收割与暂存拷贝，不实现任何解码；
/// - 所有 freerdp 调用集中在 RDP 线程（创建/订阅除外），线程边界清晰。
///
/// 参考实现：FreeRDP 3.33.0 SDL 客户端（client/SDL/SDL3/sdl_context.cpp——
/// PostConnect/BeginPaint/EndPaint/DesktopResize 的标准挂接与 EndPaint 的
/// hwnd->cinvalid 失效区迭代；client/SDL/SDL3/sdl_disp.cpp——500ms 去抖）。
#include "TermFlowFreeRDP.h"

#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <stdarg.h>
#include <pthread.h>
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/stat.h>
#include <time.h>
#include <dispatch/dispatch.h>

#include <winpr/crt.h>
#include <winpr/synch.h>
#include <winpr/sysinfo.h>
#include <winpr/wlog.h>

#include <freerdp/freerdp.h>
#include <freerdp/settings.h>
#include <freerdp/error.h>
#include <freerdp/event.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/client.h>
#include <freerdp/client/disp.h>
#include <freerdp/channels/disp.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/client/client_cliprdr_file.h>
#include <freerdp/utils/cliprdr_utils.h>
#include <freerdp/input.h>
#include <freerdp/scancode.h>
#include <winpr/user.h>   /* CF_UNICODETEXT */
#include <winpr/shell.h>  /* FILEDESCRIPTORW / FD_* */
#include <winpr/string.h> /* UTF-8 ↔ UTF-16 转换 */

/* ---------- 前置 ---------- */

typedef struct {
	rdpClientContext common; /* 首成员 = rdpContext（freerdp_client_context_new 返回值可直转） */
	TFRDPEngine* engine;
} TFRDPClientContext;

/* 文件剪贴板（v0.28.40）：本地文件列表条目。
   列表顺序即发送给服务器的 listIndex 语义——服务端按此顺序回引，
   内容请求按同一索引读本地文件，二者必须同源同序（见 docs 审计 §七）。 */
typedef struct {
	char* path;       /* 本地绝对路径（读文件内容用） */
	char* relative;   /* 发送给服务器的名字：顶层文件名或 dir\sub\file */
	bool isDirectory;
	uint64_t size;    /* 文件字节数（目录 0；列表构造时 stat 一次） */
} TFRDPClipFileEntry;

typedef enum {
	TFRDP_INPUT_MOUSE = 1,
	TFRDP_INPUT_KEY = 2,
	TFRDP_INPUT_UNICODE = 3, /* Phase 3：IME/未映射字符（UTF-16 码元） */
} TFRDPInputKind;

typedef struct {
	uint8_t kind;
	uint8_t scancode;
	bool extended;
	bool down;
	uint16_t unicode; /* TFRDP_INPUT_UNICODE：UTF-16 码元 */
	uint16_t flags;   /* mouse: PTR_FLAGS_* 组合 */
	uint16_t x, y;
} TFRDPInputEvent;

struct TFRDPEngine {
	/* 配置副本（生命周期与引擎一致） */
	char* host;
	char* username;
	char* domain;
	char* password;
	char* fingerprint;
	uint32_t port;
	uint32_t initialWidth;
	uint32_t initialHeight;
	uint32_t initialScalePercent;

	/* 回调 */
	void* user;
	TFRDPStateChangedFn onState;
	TFRDPFrameReadyFn onFrame;
	TFRDPDesktopResizeFn onResize;
	TFRDPLogFn onLog;

	/* freerdp 上下文（create 后有效；== &((TFRDPClientContext*)->common.context)） */
	rdpContext* ctx;

	/* RDP 线程 */
	pthread_t thread;
	bool threadStarted;
	bool threadFinished;
	bool abortRequested;

	/* 帧：RDP 线程写（EndPaint），主线程读（lock_frame）；同锁保护尺寸 */
	pthread_mutex_t frameMutex;
	uint8_t* staging; /* 桌面尺寸 BGRA32（stride = width*4，紧密行距） */
	int32_t stageW, stageH;
	TFRDPRect pendingRects[16];
	int32_t pendingCount;

	/* 输入：主线程入队，RDP 线程 flush */
	pthread_mutex_t inputMutex;
	TFRDPInputEvent inputQueue[256];
	uint32_t inputHead; /* 写入位（主线程） */
	uint32_t inputTail; /* 读取位（RDP 线程） */
	bool inputOverflowLogged;

	/* 动态分辨率：主线程请求（去抖由 RDP 线程计时），经 disp 通道发送 */
	DispClientContext* disp; /* 通道连接后由 RDP 线程赋值 */
	uint64_t dispReadyMs;    /* DisplayControl 通道连上的时刻（首个布局延迟发送） */
	int32_t pendingResizeW, pendingResizeH;
	uint32_t pendingScalePercent; /* Windows UI 缩放（DesktopScaleFactor；v0.28.38 前硬编码 100） */
	uint64_t pendingResizeSinceMs;
	int32_t lastSentW, lastSentH;
	uint32_t lastSentScale;
	BOOL forceResize; /* 手动兜底：跳过 lastSent 去重，允许同目标重试 */

	/* 剪贴板（Phase 3：首版仅 UTF-8 文本双向）：cliprdr 通道上下文。
	   生命周期：RDP 线程通道 connected/disconnected 事件在 clipMutex 内写；
	   主线程发送路径持同一把锁读——断开时置 NULL 防悬挂指针。
	   协议流向：
	   远程→Mac：ServerFormatList（记格式）→ ClientFormatDataRequest 主动拉取 →
	             ServerFormatDataResponse（UTF-16LE→UTF-8）→ 回调 Swift 写 NSPasteboard；
	   Mac→远程：Swift 轮询 changeCount → notify_clipboard_changed（FormatList 通告）→
	             远程粘贴时 ServerFormatDataRequest → 回调 Swift 读 NSPasteboard →
	             send_clipboard_response（UTF-8→UTF-16LE）。
	   首版仅 CF_UNICODETEXT，无文件/位图格式（用户批准的六决策点）。 */
	pthread_mutex_t clipMutex;
	CliprdrClientContext* clip;
	bool serverHasUnicodeText; /* 服务器当前剪贴板是否含 CF_UNICODETEXT（仅诊断/日志用） */
	TFRDPClipboardTextFn onClipboardText;
	TFRDPClipboardRequestFn onClipboardRequest;

	/* 文件剪贴板（v0.28.40，用户批准方案 A：复用 FreeRDP 3.33.0 上游实现）。
	   两个方向的数据所有权全在 C 层，Swift 只负责取/放 NSPasteboard：
	   Mac→远程：主线程 refresh_local_files 调 get_local_uri_list（NSPasteboard 只能主线程）
	             → 展开为 entries + descriptors（列表顺序 = listIndex 语义）
	             → RDP 线程按请求序列化列表 / 读文件块应答；
	   远程→Mac：RDP 线程保存 FileGroupDescriptorW → 跳主线程
	             set_local_clipboard_data（库内部 offer 惰性 provider，粘贴时按块下载）。
	   文件内容从不进入日志，也不整载内存（读文件按请求块大小）。
	   状态字段统一由 clipMutex 保护（通道 API 调用亦须串行化，见上）。 */
	bool fileClipEnabled;              /* 设置开关（create 时定，连接期不变） */
	CliprdrFileContext* clipFile;      /* 远程→Mac 的 offer 载体；init 会接管 clip->custom */
	bool clipFileReady;                /* init 成功（此后 clip->custom == clipFile） */
	char* localUriList;                /* 最近一次本地 uri-list（仅诊断计数用） */
	TFRDPClipFileEntry* localEntries;
	uint32_t localEntryCount;
	FILEDESCRIPTORW* localDescriptors;
	uint32_t localDescriptorCount;
	BYTE* serverFileList;              /* 远程 FileGroupDescriptorW 原始数据副本 */
	size_t serverFileListSize;
	uint32_t serverFileCount;
	uint64_t serverFileGeneration;     /* 递增版本，主线程 offer 前校验是否仍最新 */
	bool serverFilesOffered;           /* 已把当前远程文件挂到本地粘贴板 */
	bool serverFilesPending;           /* 远程文件列表已到，待主线程 pump 挂载 */
	UINT32 pendingDataFormat;          /* 已发出、等待响应的格式 ID（服务端实际值） */
	bool pendingFileList;              /* 待响应的是文件列表（不依赖固定 0xC00C） */
	TFRDPClipboardFilesFn onClipboardFiles; /* 远程文件进入剪贴板（主线程回调） */
	TFRDPClipboardLocalFilesFn onLocalFiles; /* 本地文件已通告（主线程回调） */

	/* v0.28.41：本地 → 远程传输进度（remote 粘贴时按块累计）。
	   entryServed[i] 记录第 i 项已发送到的最大偏移；批次空闲 1.5s 后归零，
	   避免同一份列表第二次粘贴时进度从 100% 开始。 */
	uint64_t localTotalBytes;
	uint64_t localServedBytes;
	uint64_t* localEntryServed;
	uint64_t lastFileRequestTick;
	uint64_t lastProgressEmitTick;
	TFRDPClipboardProgressFn onClipboardProgress;

	bool connectedOnce; /* PostConnect 已发生（GDI 有效） */
	bool channelsReadyNotified; /* v0.28.39：首个通道连接事件已上报（连接阶段展示） */
	uint32_t lastError;
};

/* ---------- 小工具 ---------- */

static TFRDPEngine* engine_from_context(rdpContext* context) {
	if (!context)
		return NULL;
	return ((TFRDPClientContext*)context)->engine;
}

static void tf_state(TFRDPEngine* e, int32_t state) {
	if (e && e->onState)
		e->onState(e->user, state, e->lastError);
}

static void tf_log(TFRDPEngine* e, const char* fmt, ...) {
	if (!e || !e->onLog)
		return;
	char buf[512];
	va_list args;
	va_start(args, fmt);
	vsnprintf(buf, sizeof(buf), fmt, args);
	va_end(args);
	e->onLog(e->user, buf);
}

/// 单调毫秒时钟（进度节流与粘贴批次划分用）
static uint64_t tf_now_ms(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000u + (uint64_t)ts.tv_nsec / 1000000u;
}

static char* tf_strdup(const char* s) {
	if (!s)
		return NULL;
	const size_t n = strlen(s) + 1;
	char* p = malloc(n);
	if (p)
		memcpy(p, s, n);
	return p;
}

/* ---------- 脏区合并（纯函数，单测直查） ---------- */

static bool tf_rects_intersect(TFRDPRect a, TFRDPRect b) {
	return !(a.x + a.w <= b.x || b.x + b.w <= a.x || a.y + a.h <= b.y || b.y + b.h <= a.y);
}

static TFRDPRect tf_rect_union(TFRDPRect a, TFRDPRect b) {
	const int32_t x1 = a.x < b.x ? a.x : b.x;
	const int32_t y1 = a.y < b.y ? a.y : b.y;
	const int32_t ax2 = a.x + a.w, ay2 = a.y + a.h;
	const int32_t bx2 = b.x + b.w, by2 = b.y + b.h;
	TFRDPRect r = { x1, y1, (ax2 > bx2 ? ax2 : bx2) - x1, (ay2 > by2 ? ay2 : by2) - y1 };
	return r;
}

bool tfrdp_rect_merge_add(TFRDPRect* rects, int32_t* count, int32_t capacity, TFRDPRect add) {
	if (!rects || !count || capacity < 1 || add.w <= 0 || add.h <= 0)
		return false;

	/* 相交即并（单遍；跨帧继续收敛） */
	for (int32_t i = 0; i < *count; i++) {
		if (tf_rects_intersect(rects[i], add)) {
			rects[i] = tf_rect_union(rects[i], add);
			return false;
		}
	}
	if (*count < capacity) {
		rects[(*count)++] = add;
		return false;
	}
	/* 容量满：全体收敛为外包络（渲染端一次 replaceRegion 也不产生撕裂） */
	TFRDPRect env = rects[0];
	for (int32_t i = 1; i < *count; i++)
		env = tf_rect_union(env, rects[i]);
	env = tf_rect_union(env, add);
	rects[0] = env;
	*count = 1;
	return true;
}

/* ---------- 帧收割（RDP 线程） ---------- */

static bool tf_stage_ensure(TFRDPEngine* e, int32_t w, int32_t h) {
	if (e->staging && e->stageW == w && e->stageH == h)
		return true;
	uint8_t* p = realloc(e->staging, (size_t)w * (size_t)h * 4);
	if (!p)
		return false;
	e->staging = p;
	e->stageW = w;
	e->stageH = h;
	e->pendingCount = 0; /* 尺寸变化：脏区语义重置（全帧即将随 EndPaint 重发） */
	return true;
}

static void tf_copy_rect_to_stage(TFRDPEngine* e, const rdpGdi* gdi, TFRDPRect r) {
	/* 裁剪到缓冲范围（防御越界） */
	if (r.x < 0) { r.w += r.x; r.x = 0; }
	if (r.y < 0) { r.h += r.y; r.y = 0; }
	if (r.x + r.w > e->stageW) r.w = e->stageW - r.x;
	if (r.y + r.h > e->stageH) r.h = e->stageH - r.y;
	if (r.w <= 0 || r.h <= 0)
		return;

	const int32_t srcStride = gdi->stride;
	const int32_t dstStride = e->stageW * 4;
	const uint8_t* src = gdi->primary_buffer;
	for (int32_t row = 0; row < r.h; row++) {
		const int32_t sy = r.y + row;
		memcpy(e->staging + (size_t)sy * dstStride + (size_t)r.x * 4,
		       src + (size_t)sy * srcStride + (size_t)r.x * 4, (size_t)r.w * 4);
	}
}

static BOOL tf_begin_paint(rdpContext* context) {
	(void)context;
	return TRUE;
}

static BOOL tf_end_paint(rdpContext* context) {
	TFRDPEngine* e = engine_from_context(context);
	if (!e)
		return TRUE;

	const rdpGdi* gdi = context->gdi;
	if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd)
		return TRUE;
	HGDI_WND hwnd = gdi->primary->hdc->hwnd;
	if (gdi->suppressOutput || !hwnd->invalid || hwnd->invalid->null || hwnd->ninvalid < 1)
		return TRUE;

	const int32_t ninvalid = hwnd->ninvalid;
	const GDI_RGN* cinvalid = hwnd->cinvalid;

	pthread_mutex_lock(&e->frameMutex);

	/* 桌面尺寸变化（desktopResize 后首帧）：重配暂存并全帧重发 */
	if (!e->staging || e->stageW != gdi->width || e->stageH != gdi->height) {
		if (!tf_stage_ensure(e, gdi->width, gdi->height)) {
			pthread_mutex_unlock(&e->frameMutex);
			return TRUE;
		}
		TFRDPRect full = { 0, 0, gdi->width, gdi->height };
		tf_copy_rect_to_stage(e, gdi, full);
		tfrdp_rect_merge_add(e->pendingRects, &e->pendingCount,
		                    (int32_t)(sizeof(e->pendingRects) / sizeof(e->pendingRects[0])), full);
	}
	else {
		for (int32_t i = 0; i < ninvalid; i++) {
			TFRDPRect r = { cinvalid[i].x, cinvalid[i].y, cinvalid[i].w, cinvalid[i].h };
			tf_copy_rect_to_stage(e, gdi, r);
			tfrdp_rect_merge_add(e->pendingRects, &e->pendingCount,
			                    (int32_t)(sizeof(e->pendingRects) / sizeof(e->pendingRects[0])), r);
		}
	}
	const bool hasPending = e->pendingCount > 0;
	pthread_mutex_unlock(&e->frameMutex);

	if (hasPending && e->onFrame)
		e->onFrame(e->user);
	return TRUE;
}

static BOOL tf_desktop_resize(rdpContext* context) {
	TFRDPEngine* e = engine_from_context(context);
	if (!e)
		return TRUE;
	rdpGdi* gdi = context->gdi;
	rdpSettings* settings = context->settings;
	if (!gdi || !settings)
		return TRUE;

	/* v0.28.34 根因修复（第三轮实证）：服务器 reactivation/disp 分辨率变更后
	   settings->DesktopWidth/Height 已是新值，但 gdi primary 若不按新尺寸
	   重建，后续位图更新（新坐标系 rect）全部在 gdi 边界校验中被丢弃——
	   画面冻结在 resize 前最后一帧（用户看到的「黑屏/登录动画闪烁」）。
	   修复对齐 xfreerdp xf_sw_desktop_resize：先 gdi_resize 重建 primary。 */
	{
		const BOOL suppress = gdi->suppressOutput;
		gdi->suppressOutput = TRUE;
		const BOOL ok = gdi_resize(gdi,
		                           freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth),
		                           freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight));
		gdi->suppressOutput = suppress;
		if (!ok) {
			tf_log(e, "desktop resize: gdi_resize failed");
			return FALSE;
		}
	}

	pthread_mutex_lock(&e->frameMutex);
	if (!tf_stage_ensure(e, gdi->width, gdi->height)) {
		pthread_mutex_unlock(&e->frameMutex);
		tf_log(e, "desktop resize: staging realloc failed (%dx%d)", gdi->width, gdi->height);
		return TRUE;
	}
	pthread_mutex_unlock(&e->frameMutex);
	tf_log(e, "desktop resize: %dx%d", gdi->width, gdi->height);
	if (e->onResize)
		e->onResize(e->user, gdi->width, gdi->height);
	return TRUE;
}

/* ---------- 文件剪贴板辅助（v0.28.40，用户批准方案 A） ----------
   为什么自己构造列表：winpr 的 macOS 构建没有 CF_HDROP / text/uri-list ↔
   FileGroupDescriptorW 合成器（已实测：No synthesizer），且 FreeRDP 内部
   local_stream 的 listIndex 映射不可观测——若与发送列表顺序不一致会传错文件。
   因此列表与内容供给同源同序（本文件的 entries），只复用 FreeRDP 的列表编码
   （cliprdr_serialize_file_list_ex）与报文发送（ClientFormatDataResponse /
   ClientFileContentsResponse），不自行实现任何协议报文。
   安全边界：只读用户复制进来的路径；不跟随符号链接目录；深度/条目数上限；
   文件内容不写日志。 */

#define TF_CLIP_MAX_ENTRIES 8192U
#define TF_CLIP_MAX_NAME 259
#define TF_CLIP_MAX_DEPTH 32
/// 剪贴板文件列表格式（CFSTR_FILEDESCRIPTORW 的标准注册值，与 Windows 一致）
#define TF_CLIP_FORMAT_FILEDESCRIPTORW 0xC00Cu

/// 格式是否为文件列表：优先按长格式名匹配，名字缺失时才比较标准 ID
static bool tf_clip_format_is_filedescriptor(const CLIPRDR_FORMAT* format) {
	if (!format)
		return false;
	if (format->formatName && format->formatName[0] != '\0')
		return strcmp(format->formatName, "FileGroupDescriptorW") == 0;
	return format->formatId == TF_CLIP_FORMAT_FILEDESCRIPTORW;
}

/// 解析 FileGroupDescriptorW 的顶层条目数（不含 '\\' 的名字即顶层）
static uint32_t tf_clip_count_top_level(const BYTE* data, UINT32 size) {
	FILEDESCRIPTORW* files = NULL;
	UINT32 count = 0;
	if (cliprdr_parse_file_list(data, size, &files, &count) != 0 || !files)
		return 0;
	uint32_t top = 0;
	for (UINT32 i = 0; i < count; i++) {
		char name[260] = WINPR_C_ARRAY_INIT;
		(void)ConvertWCharNToUtf8(files[i].cFileName, ARRAYSIZE(files[i].cFileName), name,
		                          ARRAYSIZE(name));
		if (name[0] != '\0' && strchr(name, '\\') == NULL)
			top++;
	}
	free(files);
	return top;
}

/// cliprdr 上下文 → engine：经 rdpcontext 反查，不依赖 custom 语义
///（cliprdr_file_context_init 会把 custom 改成 CliprdrFileContext）
static TFRDPEngine* tf_clip_engine(CliprdrClientContext* clip) {
	if (!clip)
		return NULL;
	return engine_from_context(clip->rdpcontext);
}

static void tf_clip_entry_free(TFRDPClipFileEntry* ent) {
	if (!ent)
		return;
	free(ent->path);
	free(ent->relative);
	ent->path = NULL;
	ent->relative = NULL;
}

/// 释放本地文件列表与描述符（调用方持 clipMutex）
static void tf_clip_local_clear_locked(TFRDPEngine* e) {
	for (uint32_t i = 0; i < e->localEntryCount; i++)
		tf_clip_entry_free(&e->localEntries[i]);
	free(e->localEntries);
	e->localEntries = NULL;
	e->localEntryCount = 0;
	free(e->localDescriptors);
	e->localDescriptors = NULL;
	e->localDescriptorCount = 0;
	free(e->localUriList);
	e->localUriList = NULL;
	free(e->localEntryServed);
	e->localEntryServed = NULL;
	e->localTotalBytes = 0;
	e->localServedBytes = 0;
	e->lastFileRequestTick = 0;
	e->lastProgressEmitTick = 0;
}

/// 释放远程文件列表（调用方持 clipMutex）
static void tf_clip_remote_clear_locked(TFRDPEngine* e) {
	free(e->serverFileList);
	e->serverFileList = NULL;
	e->serverFileListSize = 0;
	e->serverFileCount = 0;
	e->serverFilesOffered = false;
}

static int tf_clip_name_cmp(const void* a, const void* b) {
	return strcmp(*(const char* const*)a, *(const char* const*)b);
}

/// 追加一条目（调用方持 clipMutex；达上限即失败）
static bool tf_clip_push_entry_locked(TFRDPEngine* e, const char* absPath, const char* rel,
                                      bool isDirectory, uint64_t size) {
	if (e->localEntryCount >= TF_CLIP_MAX_ENTRIES)
		return false;
	TFRDPClipFileEntry* grown =
	    realloc(e->localEntries, (e->localEntryCount + 1) * sizeof(*grown));
	if (!grown)
		return false;
	e->localEntries = grown;
	TFRDPClipFileEntry* ent = &grown[e->localEntryCount];
	ent->path = tf_strdup(absPath);
	ent->relative = tf_strdup(rel);
	ent->isDirectory = isDirectory;
	ent->size = isDirectory ? 0 : size;
	if (!ent->path || !ent->relative) {
		tf_clip_entry_free(ent);
		return false;
	}
	e->localEntryCount++;
	return true;
}

/// 递归展开目录（目录自身条目由调用方先追加）：子项按名称排序，顺序完全确定
static bool tf_clip_scan_dir_locked(TFRDPEngine* e, const char* absPath, const char* relPrefix,
                                    int depth) {
	if (depth >= TF_CLIP_MAX_DEPTH)
		return true; /* 深度保护：符号链接环等，目录条目本身仍然有效 */
	DIR* dir = opendir(absPath);
	if (!dir)
		return true; /* 无权限/已删除：保留目录条目，跳过子项 */

	char** names = NULL;
	size_t count = 0;
	size_t cap = 0;
	struct dirent* de = NULL;
	while ((de = readdir(dir)) != NULL) {
		if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0)
			continue;
		if (count == cap) {
			cap = cap ? cap * 2 : 32;
			char** grown = realloc(names, cap * sizeof(*grown));
			if (!grown)
				break;
			names = grown;
		}
		names[count] = tf_strdup(de->d_name);
		if (!names[count])
			break;
		count++;
	}
	closedir(dir);
	if (count > 1)
		qsort(names, count, sizeof(*names), tf_clip_name_cmp);

	bool ok = true;
	for (size_t i = 0; i < count && ok; i++) {
		char* childAbs = NULL;
		char* childRel = NULL;
		if (asprintf(&childAbs, "%s/%s", absPath, names[i]) < 0)
			ok = false;
		else if (asprintf(&childRel, "%s\\%s", relPrefix, names[i]) < 0)
			ok = false;
		else {
			struct stat st;
			if (lstat(childAbs, &st) != 0)
				ok = true; /* 已消失：跳过 */
			else if (S_ISLNK(st.st_mode))
				ok = true; /* 符号链接：不发送（避免把链接目标的内容复制给远程） */
			else {
				const bool isDir = S_ISDIR(st.st_mode);
				ok = tf_clip_push_entry_locked(e, childAbs, childRel, isDir,
				                               isDir ? 0 : (uint64_t)st.st_size);
				if (ok && isDir)
					ok = tf_clip_scan_dir_locked(e, childAbs, childRel, depth + 1);
			}
		}
		free(childAbs);
		free(childRel);
	}
	for (size_t i = 0; i < count; i++)
		free(names[i]);
	free(names);
	return ok;
}

/// 追加一个顶层路径（文件或目录，目录递归展开）
static bool tf_clip_add_top_locked(TFRDPEngine* e, const char* absPath, const char* rel) {
	struct stat st;
	if (lstat(absPath, &st) != 0)
		return true; /* 已删除/不可访问：跳过该条，不影响其余 */
	if (S_ISLNK(st.st_mode))
		return true; /* 符号链接不发送：内容归属与用户复制意图不一致 */
	const bool isDir = S_ISDIR(st.st_mode);
	if (!tf_clip_push_entry_locked(e, absPath, rel, isDir, isDir ? 0 : (uint64_t)st.st_size))
		return false;
	if (isDir)
		return tf_clip_scan_dir_locked(e, absPath, rel, 0);
	return true;
}

/// UTF-16 码元长度（不用 wcslen：macOS 的 wchar_t 是 32 位，WCHAR 是 16 位，
/// 类型不匹配会按 32 位读取，得到约一半长度——曾导致 cFileName 溢出）
static size_t tf_wlen16(const WCHAR* s) {
	size_t n = 0;
	if (!s)
		return 0;
	while (s[n] != 0)
		n++;
	return n;
}

/// 由 entries 生成 FILEDESCRIPTORW（严格同序；任一名字不可表示则整体失败）
static bool tf_clip_build_descriptors_locked(TFRDPEngine* e) {
	free(e->localDescriptors);
	e->localDescriptors = NULL;
	e->localDescriptorCount = 0;
	if (e->localEntryCount == 0)
		return true;

	FILEDESCRIPTORW* arr = calloc(e->localEntryCount, sizeof(*arr));
	if (!arr)
		return false;

	uint64_t totalBytes = 0;
	for (uint32_t i = 0; i < e->localEntryCount; i++) {
		TFRDPClipFileEntry* ent = &e->localEntries[i];
		WCHAR* wname = ConvertUtf8ToWCharAlloc(ent->relative, NULL);
		if (!wname) {
			free(arr);
			return false;
		}
		const size_t wlen = tf_wlen16(wname);
		if (wlen == 0 || wlen > TF_CLIP_MAX_NAME) {
			free(wname);
			free(arr);
			tf_log(e, "cliprdr: 文件名超出 RDP 限制（%u 字符），文件列表整体回退", (unsigned)wlen);
			return false;
		}
		FILEDESCRIPTORW* d = &arr[i];
		memcpy(d->cFileName, wname, (wlen + 1) * sizeof(WCHAR));
		free(wname);
		d->dwFlags = FD_ATTRIBUTES;
		if (ent->isDirectory) {
			d->dwFileAttributes = FILE_ATTRIBUTE_DIRECTORY;
		} else {
			d->dwFileAttributes = FILE_ATTRIBUTE_ARCHIVE;
			struct stat st;
			if (stat(ent->path, &st) == 0) {
				const uint64_t size = (uint64_t)st.st_size;
				ent->size = size;
				d->dwFlags |= FD_FILESIZE | FD_WRITESTIME;
				d->nFileSizeHigh = (DWORD)(size >> 32);
				d->nFileSizeLow = (DWORD)(size & 0xFFFFFFFFu);
			} else {
				ent->size = 0;
			}
			totalBytes += ent->size;
		}
	}
	uint64_t* served = calloc(e->localEntryCount ? e->localEntryCount : 1, sizeof(*served));
	if (!served) {
		free(arr);
		return false;
	}
	free(e->localEntryServed);
	e->localEntryServed = served;
	e->localTotalBytes = totalBytes;
	e->localServedBytes = 0;
	e->lastFileRequestTick = 0;
	e->lastProgressEmitTick = 0;
	e->localDescriptors = arr;
	e->localDescriptorCount = e->localEntryCount;
	return true;
}

/// 由 uri-list 构建本地文件列表（调用方持 clipMutex）：
/// 清空旧状态 → 逐行解码路径 → 展开目录 → 生成描述符。返回顶层条目数。
/// 任一条目无法表示时整体回退（清空并返回 0），保证列表与内容供给同序。
static uint32_t tf_clip_build_from_uri_list_locked(TFRDPEngine* e, const char* uriList,
                                                   size_t uriLen) {
	tf_clip_local_clear_locked(e);
	uint32_t topCount = 0;
	if (uriList && uriLen > 0) {
		char* copy = strndup(uriList, uriLen);
		if (copy) {
			char* saveptr = NULL;
			for (char* line = strtok_r(copy, "\r\n", &saveptr); line;
			     line = strtok_r(NULL, "\r\n", &saveptr)) {
				const char* cname = line;
				/* file:///abs/path → /abs/path（第 7 字符即第三个斜杠，与库解析一致） */
				if (strncmp(line, "file:///", 8) == 0)
					cname = line + 7;
				else if (strncmp(line, "file:/", 6) == 0)
					cname = line + 5;
				if (cname[0] == '\0')
					continue;
				char* decoded = winpr_str_url_decode(cname, strlen(cname));
				if (!decoded)
					continue;
				const char* base = strrchr(decoded, '/');
				base = base ? base + 1 : decoded;
				if (base[0] != '\0' && tf_clip_add_top_locked(e, decoded, base))
					topCount++;
				free(decoded);
			}
			free(copy);
		}
	}
	const bool built = tf_clip_build_descriptors_locked(e);
	if (!built) {
		tf_clip_local_clear_locked(e);
		return 0;
	}
	return e->localDescriptorCount > 0 ? topCount : 0;
}

/// 序列化本地文件列表（调用方持 clipMutex）：失败返回 false
static bool tf_clip_serialize_locked(TFRDPEngine* e, BYTE** outData, UINT32* outLen) {
	*outData = NULL;
	*outLen = 0;
	if (!e->localDescriptors || e->localDescriptorCount == 0)
		return false;
	uint32_t flags = 0;
	if (e->clipFile)
		flags = cliprdr_file_context_remote_get_flags(e->clipFile);
	BYTE* data = NULL;
	UINT32 len = 0;
	const UINT rc = cliprdr_serialize_file_list_ex(flags, e->localDescriptors,
	                                               e->localDescriptorCount, &data, &len);
	if (rc != 0 || !data) {
		tf_log(e, "cliprdr: 文件列表序列化失败 rc=%u", rc);
		free(data);
		return false;
	}
	*outData = data;
	*outLen = len;
	return true;
}

/* ---------- 剪贴板（Phase 3：cliprdr 客户端——首版仅 CF_UNICODETEXT） ----------
   回调均在 RDP 线程（freerdp_check_event_handles → cliprdr_order_recv）；
   实现模式对齐 FreeRDP SDL3 客户端（sdl_clip.cpp）：custom 存 engine 指针，
   MonitorReady 后发能力集 + 首次格式通告，远程格式列表变化即主动拉取文本。 */

static UINT tf_cliprdr_send_format_list_ex(TFRDPEngine* e, bool hasText, bool hasFiles);

/* MonitorReady：服务器剪贴板子系统就绪 → 发客户端能力（版本 2 + 长格式名）
   + 首次格式通告（固定 CF_UNICODETEXT——Mac 剪贴板当前状态由 Swift 轮询链路
   精化：变化时会重发精确格式列表；首版无文本时服务器请求会得到空响应，无害） */
static UINT tf_cliprdr_monitor_ready(CliprdrClientContext* context,
                                     const CLIPRDR_MONITOR_READY* monitorReady) {
	(void)monitorReady;
	TFRDPEngine* e = tf_clip_engine(context);
	if (!e)
		return CHANNEL_RC_NOT_INITIALIZED;

	/* 能力集：文件剪贴板开启时并入库给出的文件能力位（v0.28.40）。
	   注意 cliprdr_file_context_current_flags 依赖服务器能力（remote_set_flags），
	   MonitorReady 阶段通常为 0——服务器能力到达后由 tf_cliprdr_server_capabilities 重发。 */
	UINT32 generalFlags = CB_USE_LONG_FORMAT_NAMES;
	pthread_mutex_lock(&e->clipMutex);
	const bool fileClip = e->fileClipEnabled && e->clipFile;
	if (fileClip)
		generalFlags |= cliprdr_file_context_current_flags(e->clipFile);
	pthread_mutex_unlock(&e->clipMutex);

	CLIPRDR_GENERAL_CAPABILITY_SET generalCapabilitySet = {
		CB_CAPSTYPE_GENERAL, 12, CB_CAPS_VERSION_2, generalFlags
	};
	const CLIPRDR_CAPABILITIES capabilities = {
		{ CB_TYPE_NONE, 0, 0 }, 1, (CLIPRDR_CAPABILITY_SET*)&generalCapabilitySet
	};
	UINT rc = context->ClientCapabilities(context, &capabilities);
	if (rc != CHANNEL_RC_OK)
		return rc;

	pthread_mutex_lock(&e->clipMutex);
	const bool hasFiles = e->fileClipEnabled && e->localDescriptorCount > 0;
	rc = tf_cliprdr_send_format_list_ex(e, true, hasFiles);
	pthread_mutex_unlock(&e->clipMutex);
	tf_log(e, "cliprdr: monitor ready，能力集 flags=0x%x，首次格式通告（含文件=%d）rc=%u",
	       generalFlags, hasFiles, rc);
	return rc;
}

/* ServerCapabilities：记录服务器能力位（文件剪贴板协商依据），随后重发客户端能力集，
   使服务器明确知道本端支持 CB_STREAM_FILECLIP_ENABLED（v0.28.40） */
static UINT tf_cliprdr_server_capabilities(CliprdrClientContext* context,
                                           const CLIPRDR_CAPABILITIES* capabilities) {
	TFRDPEngine* e = tf_clip_engine(context);
	if (!e)
		return CHANNEL_RC_NOT_INITIALIZED;

	UINT32 remoteFlags = 0;
	const BYTE* capsPtr = (const BYTE*)capabilities->capabilitySets;
	for (UINT32 i = 0; i < capabilities->cCapabilitiesSets && capsPtr; i++) {
		const CLIPRDR_CAPABILITY_SET* caps = (const CLIPRDR_CAPABILITY_SET*)capsPtr;
		if (caps->capabilitySetType == CB_CAPSTYPE_GENERAL) {
			const CLIPRDR_GENERAL_CAPABILITY_SET* general =
			    (const CLIPRDR_GENERAL_CAPABILITY_SET*)caps;
			remoteFlags = general->generalFlags;
		}
		if (caps->capabilitySetLength == 0)
			break;
		capsPtr += caps->capabilitySetLength;
	}

	pthread_mutex_lock(&e->clipMutex);
	if (e->fileClipEnabled && e->clipFile)
		cliprdr_file_context_remote_set_flags(e->clipFile, remoteFlags);

	UINT32 generalFlags = CB_USE_LONG_FORMAT_NAMES;
	if (e->fileClipEnabled && e->clipFile) {
		generalFlags |= cliprdr_file_context_current_flags(e->clipFile);
		CLIPRDR_GENERAL_CAPABILITY_SET set = { CB_CAPSTYPE_GENERAL, 12, CB_CAPS_VERSION_2,
		                                       generalFlags };
		const CLIPRDR_CAPABILITIES caps = { { CB_TYPE_NONE, 0, 0 }, 1,
			                                (CLIPRDR_CAPABILITY_SET*)&set };
		const UINT rc = context->ClientCapabilities(context, &caps);
		pthread_mutex_unlock(&e->clipMutex);
		tf_log(e, "cliprdr: 服务器能力 flags=0x%x，已重发能力集 flags=0x%x rc=%u", remoteFlags,
		       generalFlags, rc);
		return rc;
	}
	pthread_mutex_unlock(&e->clipMutex);
	tf_log(e, "cliprdr: 服务器能力 flags=0x%x（文件剪贴板未启用）", remoteFlags);
	return CHANNEL_RC_OK;
}

/* ServerFormatList（远程用户复制了内容）：应答 OK → 按优先级拉取数据。
   文件优先：远程复制文件时通常同时附带 CF_UNICODETEXT（路径文本），若两路都拉取，
   本地粘贴板会被路径文本覆盖；只拉文件列表，路径文本由 offer 时的 text/plain 提供。 */
static UINT tf_cliprdr_server_format_list(CliprdrClientContext* context,
                                          const CLIPRDR_FORMAT_LIST* formatList) {
	TFRDPEngine* e = tf_clip_engine(context);
	if (!e)
		return CHANNEL_RC_NOT_INITIALIZED;

	bool hasText = false;
	bool hasFile = false;
	UINT32 fileFormatId = 0;
	/* 诊断：服务端格式列表是排查「文件能列出但拿不到内容」的关键事实 */
	char formats[512] = WINPR_C_ARRAY_INIT;
	size_t used = 0;
	for (UINT32 i = 0; i < formatList->numFormats; i++) {
		const CLIPRDR_FORMAT* f = &formatList->formats[i];
		if (f->formatId == CF_UNICODETEXT)
			hasText = true;
		else if (tf_clip_format_is_filedescriptor(f)) {
			hasFile = true;
			fileFormatId = f->formatId; /* 请求必须用服务端实际 ID，不能假定 0xC00C */
		}
		if (used + 48 < sizeof(formats)) {
			used += (size_t)snprintf(formats + used, sizeof(formats) - used, "%s[0x%x%s%s]",
			                         used ? " " : "", f->formatId,
			                         f->formatName ? "=" : "", f->formatName ? f->formatName : "");
		}
	}

	const CLIPRDR_FORMAT_LIST_RESPONSE response = {
		{ CB_FORMAT_LIST_RESPONSE, CB_RESPONSE_OK, 0 }
	};
	UINT rc = context->ClientFormatListResponse(context, &response);

	pthread_mutex_lock(&e->clipMutex);
	e->serverHasUnicodeText = hasText;
	if (e->fileClipEnabled && e->clipFile) {
		cliprdr_file_context_notify_new_server_format_list(e->clipFile);
		/* 对齐上游 SDL：新格式列表清空上一轮文件会话（锁 ID/stream 等） */
		(void)cliprdr_file_context_clear(e->clipFile);
		e->serverFilesOffered = false;
	}
	if (hasFile && e->fileClipEnabled && e->clip) {
		e->pendingFileList = true;
		e->pendingDataFormat = fileFormatId;
		const CLIPRDR_FORMAT_DATA_REQUEST request = { { CB_TYPE_NONE, 0, 0 }, fileFormatId };
		rc = e->clip->ClientFormatDataRequest(e->clip, &request);
		tf_log(e, "cliprdr: 远程文件列表请求 formatId=0x%x rc=%u", fileFormatId, rc);
	} else if (hasText && e->clip) {
		e->pendingFileList = false;
		e->pendingDataFormat = CF_UNICODETEXT;
		const CLIPRDR_FORMAT_DATA_REQUEST request = { { CB_TYPE_NONE, 0, 0 }, CF_UNICODETEXT };
		rc = e->clip->ClientFormatDataRequest(e->clip, &request);
	} else if (hasFile) {
		tf_log(e, "cliprdr: 远程复制了文件但文件剪贴板未启用，忽略");
	}
	pthread_mutex_unlock(&e->clipMutex);
	tf_log(e, "cliprdr: 远程剪贴板更新（文本=%d 文件=%d，格式：%s）", hasText, hasFile,
	       used ? formats : "空");
	return rc;
}

/* ServerFormatDataRequest（远程用户粘贴 → 请求 Mac 剪贴板数据）：
   文本 → 跳主线程回调 Swift 读 NSPasteboard，再由 send_clipboard_response 回应；
   文件列表 → 序列化本端条目（与内容供给同源同序）直接响应（v0.28.40）；
   其余格式回 CB_RESPONSE_FAIL。 */
static UINT tf_cliprdr_server_format_data_request(
    CliprdrClientContext* context, const CLIPRDR_FORMAT_DATA_REQUEST* request) {
	TFRDPEngine* e = tf_clip_engine(context);
	if (!e)
		return CHANNEL_RC_NOT_INITIALIZED;

	const bool wantFiles =
	    e->fileClipEnabled && request->requestedFormatId == TF_CLIP_FORMAT_FILEDESCRIPTORW;
	if (wantFiles) {
		uint32_t count = 0;
		pthread_mutex_lock(&e->clipMutex);
		CliprdrClientContext* clip = e->clip;
		BYTE* data = NULL;
		UINT32 len = 0;
		const bool ok = clip && tf_clip_serialize_locked(e, &data, &len);
		count = e->localDescriptorCount;
		UINT rc = CHANNEL_RC_OK;
		if (clip) {
			if (ok) {
				const CLIPRDR_FORMAT_DATA_RESPONSE resp = {
					{ CB_TYPE_NONE, CB_RESPONSE_OK, len }, data
				};
				rc = clip->ClientFormatDataResponse(clip, &resp);
			} else {
				const CLIPRDR_FORMAT_DATA_RESPONSE failResp = {
					{ CB_TYPE_NONE, CB_RESPONSE_FAIL, 0 }, NULL
				};
				rc = clip->ClientFormatDataResponse(clip, &failResp);
			}
		}
		free(data);
		pthread_mutex_unlock(&e->clipMutex);
		tf_log(e, "cliprdr: 远程请求文件列表（%u 条），已响应 rc=%u", count, rc);
		return rc;
	}

	if (request->requestedFormatId != CF_UNICODETEXT) {
		pthread_mutex_lock(&e->clipMutex);
		CLIPRDR_FORMAT_DATA_RESPONSE empty = { { CB_TYPE_NONE, CB_RESPONSE_FAIL, 0 }, NULL };
		if (e->clip)
			e->clip->ClientFormatDataResponse(e->clip, &empty);
		pthread_mutex_unlock(&e->clipMutex);
		return CHANNEL_RC_OK;
	}
	if (e->onClipboardRequest)
		e->onClipboardRequest(e->user);
	return CHANNEL_RC_OK;
}

/* ServerFormatDataResponse：
   - 文本（pendingDataFormat=CF_UNICODETEXT）：UTF-16LE → UTF-8 → 回调 Swift；
   - 文件列表（pendingDataFormat=FileGroupDescriptorW）：保存原始 FileGroupDescriptorW，
     置 pending 标志，由主线程 pump 调 cliprdr_file_context_set_local_clipboard_data
     把文件挂到 NSPasteboard（AppKit 只能在主线程），文件内容此时不下载。
   数据归 C 层所有，回调返回即释放。 */
static UINT tf_cliprdr_server_format_data_response(
    CliprdrClientContext* context, const CLIPRDR_FORMAT_DATA_RESPONSE* response) {
	TFRDPEngine* e = tf_clip_engine(context);
	if (!e)
		return CHANNEL_RC_NOT_INITIALIZED;
	const UINT32 size = response->common.dataLen;
	const BYTE* data = response->requestedFormatData;
	if ((response->common.msgFlags & CB_RESPONSE_FAIL) != 0) {
		pthread_mutex_lock(&e->clipMutex);
		const bool wasFile = e->pendingFileList;
		const UINT32 fmt = e->pendingDataFormat;
		e->pendingFileList = false;
		pthread_mutex_unlock(&e->clipMutex);
		if (wasFile)
			tf_log(e, "cliprdr: 远程文件列表请求被服务器拒绝（formatId=0x%x）", fmt);
		return CHANNEL_RC_OK; /* 服务器给不出该格式（如仅位图）——忽略 */
	}
	if (!data || size == 0) {
		pthread_mutex_lock(&e->clipMutex);
		const bool wasFile = e->pendingFileList;
		const UINT32 fmt = e->pendingDataFormat;
		e->pendingFileList = false;
		pthread_mutex_unlock(&e->clipMutex);
		if (wasFile)
			tf_log(e, "cliprdr: 远程文件列表响应为空（formatId=0x%x）", fmt);
		return CHANNEL_RC_OK;
	}

	pthread_mutex_lock(&e->clipMutex);
	const bool pendingFile = e->pendingFileList;
	const UINT32 pendingFormat = e->pendingDataFormat;
	e->pendingFileList = false;
	if (pendingFile && e->fileClipEnabled && e->clipFile) {
		BYTE* copy = malloc(size);
		if (copy) {
			memcpy(copy, data, size);
			tf_clip_remote_clear_locked(e);
			e->serverFileList = copy;
			e->serverFileListSize = size;
			e->serverFileCount = tf_clip_count_top_level(data, size);
			e->serverFileGeneration++;
			e->serverFilesPending = true;
			tf_log(e, "cliprdr: 远程文件列表到达（formatId=0x%x，%u 字节，顶层 %u 项），待主线程挂载",
			       pendingFormat, size, e->serverFileCount);
		} else {
			tf_log(e, "cliprdr: 远程文件列表内存分配失败（%u 字节）", size);
		}
		pthread_mutex_unlock(&e->clipMutex);
		return CHANNEL_RC_OK;
	}
	if (pendingFile) {
		tf_log(e, "cliprdr: 收到文件列表但文件剪贴板未就绪（formatId=0x%x）", pendingFormat);
		pthread_mutex_unlock(&e->clipMutex);
		return CHANNEL_RC_OK; /* 文件数据不能按文本解析 */
	}
	pthread_mutex_unlock(&e->clipMutex);

	if (size < sizeof(WCHAR))
		return CHANNEL_RC_OK;

	size_t wlen = size / sizeof(WCHAR);
	while (wlen > 0 && ((const WCHAR*)data)[wlen - 1] == 0)
		wlen--; /* 去尾部 NUL（CF_UNICODETEXT 惯例终止符） */
	if (wlen == 0)
		return CHANNEL_RC_OK;

	char* utf8 = ConvertWCharNToUtf8Alloc((const WCHAR*)data, wlen, NULL);
	if (!utf8)
		return CHANNEL_RC_OK;
	if (e->onClipboardText)
		e->onClipboardText(e->user, utf8);
	free(utf8);
	tf_log(e, "cliprdr: 远程文本到达（%u 字节 UTF-16）", size);
	return CHANNEL_RC_OK;
}

/* 文件列表数据回调：set_local_clipboard_data 在持 clipMutex 的主线程路径内同步调用，
   直接返回保存的原始 FileGroupDescriptorW（内容仍按列表描述，粘贴时才逐块下载） */
static const void* tf_clip_server_data_cb(void* userdata, const char* mimeType, size_t* size) {
	TFRDPEngine* e = (TFRDPEngine*)userdata;
	if (!e || !mimeType || !size)
		return NULL;
	if (strcmp(mimeType, "FileGroupDescriptorW") != 0)
		return NULL;
	if (!e->serverFileList)
		return NULL;
	*size = e->serverFileListSize;
	return e->serverFileList;
}

/* 主线程：把已保存的远程文件列表挂到本机 NSPasteboard（惰性 provider）。
   全程持 clipMutex：set_local_clipboard_data 会同步回调 tf_clip_server_data_cb 读字段。 */
static void tf_clip_offer_server_files(TFRDPEngine* e) {
	pthread_mutex_lock(&e->clipMutex);
	if (!e->serverFilesPending || !e->clipFile || !e->clip || !e->serverFileList) {
		pthread_mutex_unlock(&e->clipMutex);
		return;
	}
	/* mime_types 必须含 text/uri-list：库以此识别「文件型粘贴板」；
	   text/plain 让只取文本的应用拿到路径文本。 */
	const char* mimes[2] = { "text/uri-list", "text/plain;charset=utf-8" };
	const bool ok = cliprdr_file_context_set_local_clipboard_data(
	    e->clipFile, tf_clip_server_data_cb, e, mimes, 2);
	e->serverFilesPending = false;
	e->serverFilesOffered = ok;
	const uint32_t count = e->serverFileCount;
	pthread_mutex_unlock(&e->clipMutex);
	tf_log(e, "cliprdr: 远程文件已挂到本地粘贴板（顶层 %u 项）ok=%d", count, ok);
	if (ok && e->onClipboardFiles)
		e->onClipboardFiles(e->user, (int32_t)count);
}

/* 格式通告（内部：调用方持 clipMutex）
   文件格式用长格式名通告，formatId 取标准注册值；文本格式用 CF_UNICODETEXT */
static UINT tf_cliprdr_send_format_list_ex(TFRDPEngine* e, bool hasText, bool hasFiles) {
	CliprdrClientContext* clip = e->clip;
	if (!clip)
		return CHANNEL_RC_NOT_INITIALIZED;
	CLIPRDR_FORMAT formats[2];
	UINT32 count = 0;
	if (hasText) {
		formats[count].formatId = CF_UNICODETEXT;
		formats[count].formatName = NULL;
		count++;
	}
	if (hasFiles) {
		formats[count].formatId = TF_CLIP_FORMAT_FILEDESCRIPTORW;
		formats[count].formatName = "FileGroupDescriptorW";
		count++;
	}
	const CLIPRDR_FORMAT_LIST formatList = {
		{ CB_TYPE_NONE, 0, 0 }, count, count ? formats : NULL
	};
	if (e->fileClipEnabled && e->clipFile && hasFiles)
		cliprdr_file_context_notify_new_client_format_list(e->clipFile);
	return clip->ClientFormatList(clip, &formatList);
}

/// 记录某条目已发送到的最大偏移（调用方持 clipMutex）。返回是否有新增字节。
static bool tf_clip_note_served_locked(TFRDPEngine* e, uint32_t index, uint64_t offset,
                                       uint64_t length) {
	if (!e->localEntryServed || index >= e->localEntryCount)
		return false;
	const TFRDPClipFileEntry* ent = &e->localEntries[index];
	if (ent->isDirectory || ent->size == 0)
		return false;
	uint64_t end = offset + length;
	if (end > ent->size)
		end = ent->size;
	if (end <= e->localEntryServed[index])
		return false;
	e->localServedBytes += end - e->localEntryServed[index];
	e->localEntryServed[index] = end;
	return true;
}

/* 服务器请求文件内容（远程粘贴本机复制的文件）：
   FILECONTENTS_SIZE = 返回 8 字节总大小；FILECONTENTS_RANGE = 按偏移读一块。
   索引严格对应 tf_cliprdr_send_format_list_ex 发出去的列表顺序（同一 entries 来源），
   每次只读请求大小的块，内存不随文件增长；读失败即回失败，不留半文件。 */
static UINT tf_cliprdr_server_file_contents_request(
    CliprdrClientContext* context, const CLIPRDR_FILE_CONTENTS_REQUEST* request) {
	TFRDPEngine* e = tf_clip_engine(context);
	if (!e)
		return CHANNEL_RC_NOT_INITIALIZED;
	if (!e->fileClipEnabled)
		return CHANNEL_RC_OK;

	UINT rc = CHANNEL_RC_OK;
	BYTE* payload = NULL;
	UINT32 payloadLen = 0;
	uint64_t reportedSize = 0;
	bool progressDirty = false;

	pthread_mutex_lock(&e->clipMutex);
	if (!e->clip || request->listIndex >= e->localEntryCount ||
	    e->localEntries[request->listIndex].isDirectory) {
		pthread_mutex_unlock(&e->clipMutex);
		return CHANNEL_RC_OK; /* 目录条目没有内容；越界索引直接忽略 */
	}
	TFRDPClipFileEntry* entry = &e->localEntries[request->listIndex];
	const char* path = entry->path;

	/* 新一次粘贴：距上一块请求超过 1.5s 视为新批次，进度归零 */
	const uint64_t now = tf_now_ms();
	if (e->lastFileRequestTick != 0 && now - e->lastFileRequestTick > 1500 &&
	    e->localEntryServed) {
		memset(e->localEntryServed, 0, e->localEntryCount * sizeof(uint64_t));
		e->localServedBytes = 0;
		e->lastProgressEmitTick = 0;
	}
	e->lastFileRequestTick = now;

	if ((request->dwFlags & FILECONTENTS_SIZE) != 0) {
		struct stat st;
		if (stat(path, &st) == 0) {
			reportedSize = (uint64_t)st.st_size;
			payload = malloc(sizeof(uint64_t));
			if (payload) {
				memcpy(payload, &reportedSize, sizeof(uint64_t));
				payloadLen = sizeof(uint64_t);
			}
		}
	} else if ((request->dwFlags & FILECONTENTS_RANGE) != 0) {
		const uint64_t offset = ((uint64_t)request->nPositionHigh << 32) |
		                        (uint64_t)request->nPositionLow;
		/* 单块上限 16MB：协议实现通常请求 64KB~1MB，超大请求视为异常，
		   避免远端诱导按任意大小分配内存（不整载文件的保证也依赖此上限） */
		const int fd = (request->cbRequested > 0 && request->cbRequested <= 16u * 1024u * 1024u)
		                   ? open(path, O_RDONLY)
		                   : -1;
		if (fd >= 0) {
			BYTE* buf = malloc(request->cbRequested ? request->cbRequested : 1);
			if (buf) {
				const ssize_t got = pread(fd, buf, request->cbRequested, (off_t)offset);
				if (got > 0) {
					payload = buf;
					payloadLen = (UINT32)got;
					/* 进度按每项「已读到的最大偏移」累计，重复/乱序请求不会超计 */
					if (tf_clip_note_served_locked(e, request->listIndex, offset, payloadLen))
						progressDirty = true;
				} else {
					free(buf);
				}
			}
			close(fd);
		}
	}

	const bool failed = (payload == NULL);
	if (e->clip) {
		CLIPRDR_FILE_CONTENTS_RESPONSE response = {
			{ CB_TYPE_NONE,
			  failed ? CB_RESPONSE_FAIL : CB_RESPONSE_OK,
			  payloadLen },
			request->streamId, payloadLen, payload
		};
		rc = e->clip->ClientFileContentsResponse(e->clip, &response);
	}
	free(payload);
	const UINT32 index = request->listIndex;
	const uint64_t totalBytes = e->localTotalBytes;
	const uint64_t servedBytes = e->localServedBytes;
	const bool completed = progressDirty && totalBytes > 0 && servedBytes >= totalBytes;
	const bool emit = progressDirty && totalBytes > 0 &&
	                  (completed || e->lastProgressEmitTick == 0 ||
	                   now - e->lastProgressEmitTick >= 150);
	if (emit)
		e->lastProgressEmitTick = now;
	pthread_mutex_unlock(&e->clipMutex);
	if (failed)
		tf_log(e, "cliprdr: 文件内容请求失败（index=%u flags=0x%x）", index, request->dwFlags);
	if (emit) {
		if (completed)
			tf_log(e, "cliprdr: 本地文件传输完成（%llu 字节）", (unsigned long long)servedBytes);
		if (e->onClipboardProgress)
			e->onClipboardProgress(e->user, servedBytes, totalBytes);
	}
	return rc;
}

/* ---------- 连接生命周期回调（RDP 线程内由 freerdp 调用） ---------- */

static BOOL tf_pre_connect(freerdp* instance) {
	TFRDPEngine* e = engine_from_context(instance->context);
	if (e)
		tf_log(e, "pre-connect: %s:%u", e->host, e->port);

	/* v0.28.24：对齐 SDL 客户端 preConnect（sdl_context.cpp:145）——客户端 OS
	   标识与会话能力协商相关：SDL 客户端必设 OSMAJORTYPE_UNIX + 专属 MinorType。
	   MinorType 沿用 SDL 同值（OSMINORTYPE_NATIVE_SDL——协议常量无「原生 Tab」
	   专属值，与已被真机验证的独立窗口路径保持同一标识）；CertificateCallbackPreferPEM
	   同步对齐（证书回调形态统一）。 */
	rdpSettings* settings = instance->context->settings;
	BOOL ok = TRUE;
	ok &= freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_UNIX);
	ok &= freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType, OSMINORTYPE_NATIVE_SDL);
	ok &= freerdp_settings_set_bool(settings, FreeRDP_CertificateCallbackPreferPEM, TRUE);
	if (!ok)
		tf_log(e, "pre-connect: OS 标识设置失败");
	return ok;
}

static BOOL tf_post_connect(freerdp* instance) {
	TFRDPEngine* e = engine_from_context(instance->context);
	rdpContext* context = instance->context;
	if (!e || !context)
		return FALSE;

	if (!gdi_init(instance, PIXEL_FORMAT_BGRA32)) {
		tf_log(e, "gdi_init failed");
		return FALSE;
	}
	rdpUpdate* update = context->update;
	update->BeginPaint = tf_begin_paint;
	update->EndPaint = tf_end_paint;
	update->DesktopResize = tf_desktop_resize;

	const rdpGdi* gdi = context->gdi;
	pthread_mutex_lock(&e->frameMutex);
	const bool ok = tf_stage_ensure(e, gdi->width, gdi->height);
	pthread_mutex_unlock(&e->frameMutex);
	if (!ok) {
		tf_log(e, "post-connect: staging alloc failed (%dx%d)", gdi->width, gdi->height);
		return FALSE;
	}

	/* v0.28.43：初始 DPI 已随 Client Core Data 下发（tfrdp_engine_start），
	   这里只补「尺寸确实不同」的布局。±1px 视为同尺寸：服务器会把桌面尺寸
	   对齐到偶数，这种抖动请求会被当成无变化整包丢弃（含 DesktopScaleFactor）。 */
	pthread_mutex_lock(&e->inputMutex);
	if (e->pendingResizeW == 0 && e->initialWidth > 0 && e->initialHeight > 0) {
		const int32_t dw = (int32_t)e->initialWidth - gdi->width;
		const int32_t dh = (int32_t)e->initialHeight - gdi->height;
		const bool sameSize = dw >= -1 && dw <= 1 && dh >= -1 && dh <= 1;
		if (!sameSize) {
			e->pendingResizeW = (int32_t)e->initialWidth;
			e->pendingResizeH = (int32_t)e->initialHeight;
			e->pendingScalePercent = e->initialScalePercent;
			e->pendingResizeSinceMs = GetTickCount64();
			tf_log(e, "首次布局同步排队: %ux%u scale=%u%%（服务器初始 %dx%d）",
			       e->initialWidth, e->initialHeight, e->initialScalePercent,
			       gdi->width, gdi->height);
		}
	}
	pthread_mutex_unlock(&e->inputMutex);

	e->connectedOnce = true;
	tf_state(e, TFRDP_STATE_CONNECTED);
	tf_log(e, "connected: %dx%d", gdi->width, gdi->height);
	if (e->onResize)
		e->onResize(e->user, gdi->width, gdi->height);
	return TRUE;
}

/* ---------- 通道事件（RDP 线程）：DisplayControl 挂接 ---------- */

static void tf_channel_connected(void* context, const ChannelConnectedEventArgs* e) {
	TFRDPEngine* engine = engine_from_context((rdpContext*)context);
	if (!engine)
		return;
	if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
		engine->disp = (DispClientContext*)e->pInterface;
		engine->dispReadyMs = GetTickCount64();
		engine->lastSentW = 0;
		engine->lastSentH = 0;
		engine->lastSentScale = 0;
		tf_log(engine, "channel connected: DisplayControl（动态分辨率可用）");
	}
	else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
		CliprdrClientContext* clip = (CliprdrClientContext*)e->pInterface;

		/* 文件剪贴板（v0.28.40）：先建文件上下文并 init——init 会把 custom 改成
		   CliprdrFileContext 并挂 Lock/Unlock/FileContents 回调；随后再覆盖
		   ServerFileContentsRequest 为本端「列表与内容同源同序」实现。
		   文本回调照旧挂接；所有回调取 engine 一律经 tf_clip_engine（rdpcontext 反查），
		   不再依赖 custom 语义。 */
		CliprdrFileContext* file = NULL;
		if (engine->fileClipEnabled) {
			file = cliprdr_file_context_new(engine);
			if (file) {
				if (!cliprdr_file_context_set_locally_available(file, TRUE) ||
				    !cliprdr_file_context_init(file, clip)) {
					tf_log(engine, "cliprdr: 文件上下文初始化失败，回退纯文本");
					cliprdr_file_context_free(file);
					file = NULL;
				}
			} else {
				tf_log(engine, "cliprdr: 文件上下文创建失败，回退纯文本");
			}
		}
		if (!file)
			clip->custom = engine;

		clip->MonitorReady = tf_cliprdr_monitor_ready;
		clip->ServerCapabilities = tf_cliprdr_server_capabilities;
		clip->ServerFormatList = tf_cliprdr_server_format_list;
		clip->ServerFormatDataRequest = tf_cliprdr_server_format_data_request;
		clip->ServerFormatDataResponse = tf_cliprdr_server_format_data_response;
		if (file)
			clip->ServerFileContentsRequest = tf_cliprdr_server_file_contents_request;

		pthread_mutex_lock(&engine->clipMutex);
		engine->clipFile = file;
		engine->clipFileReady = (file != NULL);
		engine->clip = clip;
		engine->serverHasUnicodeText = false;
		engine->pendingDataFormat = 0;
		engine->serverFilesPending = false;
		pthread_mutex_unlock(&engine->clipMutex);
		tf_log(engine, "channel connected: Cliprdr（文本 + %s）",
		       file ? "文件剪贴板" : "仅文本");
	}
	else {
		freerdp_client_OnChannelConnectedEventHandler(context, e);
	}
	/* v0.28.39：连接阶段真实事件——首个通道连接即安全协商（TCP/TLS/NLA/MCS）
	   已完成（FreeRDP 无 TLS/NLA 分步回调，阶段划分见 Swift 侧 Stage 注释）。
	   只上报一次，避免每个通道重复触发阶段推进。 */
	if (!engine->channelsReadyNotified) {
		engine->channelsReadyNotified = true;
		tf_state(engine, TFRDP_STATE_CHANNELS_READY);
	}
}

static void tf_channel_disconnected(void* context, const ChannelDisconnectedEventArgs* e) {
	TFRDPEngine* engine = engine_from_context((rdpContext*)context);
	if (!engine)
		return;
	if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
		engine->disp = NULL;
		tf_log(engine, "channel disconnected: DisplayControl");
	}
	else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
		pthread_mutex_lock(&engine->clipMutex);
		CliprdrClientContext* clip = engine->clip;
		CliprdrFileContext* file = engine->clipFile;
		engine->clip = NULL;
		engine->clipFile = NULL;
		engine->clipFileReady = false;
		engine->serverHasUnicodeText = false;
		engine->serverFilesPending = false;
		engine->pendingDataFormat = 0;
		engine->serverFilesOffered = false;
		tf_clip_remote_clear_locked(engine);
		tf_clip_local_clear_locked(engine);
		pthread_mutex_unlock(&engine->clipMutex);
		/* uninit 会从粘贴板撤下文件并删除下载目录；free 释放上下文 */
		if (file) {
			(void)cliprdr_file_context_uninit(file, clip);
			cliprdr_file_context_free(file);
		}
		tf_log(engine, "channel disconnected: Cliprdr");
	}
	else {
		freerdp_client_OnChannelDisconnectedEventHandler(context, e);
	}
}

/* ---------- 输入队列 ---------- */

static void tf_enqueue_input(TFRDPEngine* e, const TFRDPInputEvent* ev) {
	pthread_mutex_lock(&e->inputMutex);
	const uint32_t next = (e->inputHead + 1) % (sizeof(e->inputQueue) / sizeof(e->inputQueue[0]));
	if (next == e->inputTail) {
		/* 满队列：丢弃新事件（输入可丢弃；避免阻塞主线程） */
		if (!e->inputOverflowLogged) {
			e->inputOverflowLogged = true;
			tf_log(e, "input queue overflow, dropping events");
		}
		pthread_mutex_unlock(&e->inputMutex);
		return;
	}
	e->inputQueue[e->inputHead] = *ev;
	e->inputHead = next;
	pthread_mutex_unlock(&e->inputMutex);
}

void tfrdp_engine_send_mouse(TFRDPEngine* engine, uint32_t flags, uint32_t x, uint32_t y) {
	if (!engine)
		return;
	TFRDPInputEvent ev = { 0 };
	ev.kind = TFRDP_INPUT_MOUSE;
	ev.flags = (uint16_t)(flags & 0xFFFFu);
	ev.x = (uint16_t)(x & 0xFFFFu);
	ev.y = (uint16_t)(y & 0xFFFFu);
	tf_enqueue_input(engine, &ev);
}

void tfrdp_engine_send_key(TFRDPEngine* engine, bool down, uint8_t scancode, bool extended) {
	if (!engine)
		return;
	TFRDPInputEvent ev = { 0 };
	ev.kind = TFRDP_INPUT_KEY;
	ev.down = down;
	ev.extended = extended;
	ev.scancode = scancode;
	tf_enqueue_input(engine, &ev);
}

void tfrdp_engine_send_unicode_key(TFRDPEngine* engine, bool down, uint16_t codeUnit) {
	if (!engine)
		return;
	TFRDPInputEvent ev = { 0 };
	ev.kind = TFRDP_INPUT_UNICODE;
	ev.down = down;
	ev.unicode = codeUnit;
	tf_enqueue_input(engine, &ev);
}

static void tf_flush_input(TFRDPEngine* e) {
	/* 只在 RDP 线程调用（与事件循环同线程，避免与 transport 竞争） */
	for (;;) {
		TFRDPInputEvent ev;
		pthread_mutex_lock(&e->inputMutex);
		if (e->inputTail == e->inputHead) {
			pthread_mutex_unlock(&e->inputMutex);
			return;
		}
		ev = e->inputQueue[e->inputTail];
		e->inputTail = (e->inputTail + 1) % (sizeof(e->inputQueue) / sizeof(e->inputQueue[0]));
		pthread_mutex_unlock(&e->inputMutex);

		switch (ev.kind) {
			case TFRDP_INPUT_MOUSE: {
				/* 位置裁剪到当前桌面范围 */
				int32_t mx = ev.x, my = ev.y;
				const rdpGdi* gdi = e->ctx ? e->ctx->gdi : NULL;
				if (gdi) {
					if (mx >= gdi->width) mx = gdi->width > 0 ? gdi->width - 1 : 0;
					if (my >= gdi->height) my = gdi->height > 0 ? gdi->height - 1 : 0;
				}
				if (e->ctx && e->ctx->input)
					freerdp_input_send_mouse_event(e->ctx->input, ev.flags, (UINT16)mx, (UINT16)my);
				break;
			}
		case TFRDP_INPUT_KEY: {
			if (!e->ctx || !e->ctx->input)
				break;
			UINT16 flags = ev.down ? 0 : KBD_FLAGS_RELEASE;
			if (ev.extended)
				flags |= KBD_FLAGS_EXTENDED;
			freerdp_input_send_keyboard_event(e->ctx->input, flags, ev.scancode);
			break;
		}
		case TFRDP_INPUT_UNICODE: {
			if (!e->ctx || !e->ctx->input)
				break;
			/* Unicode 键事件（VK_PACKET 注入）：down=0/down，up=KBD_FLAGS_RELEASE——
			   与 scancode 键事件相同的标志语义（input.c 同款分支） */
			const UINT16 flags = ev.down ? 0 : KBD_FLAGS_RELEASE;
			freerdp_input_send_unicode_keyboard_event(e->ctx->input, flags, ev.unicode);
			break;
		}
			default:
				break;
		}
	}
}

/* ---------- 动态分辨率（RDP 线程侧：500ms 静默去抖 + 尺寸/缩放去重） ---------- */

static void tf_process_resize(TFRDPEngine* e) {
	if (!e->disp || e->pendingResizeW <= 0 || e->pendingResizeH <= 0)
		return;
	const uint64_t now = GetTickCount64();
	if (e->pendingResizeSinceMs == 0)
		e->pendingResizeSinceMs = now;
	/* v0.28.38：连接上首个布局立即发送（不等 500ms）——首次会话即应用
	   正确 DPI（用户批复三.1）；首个请求无风暴风险。
	   v0.28.43：但 DisplayControl 通道刚连上时服务端 DVC 尚未就绪，实测发出后
	   无任何 desktop resize 回应；首个布局等 300ms 再发。 */
	const BOOL firstOfConnection = (e->lastSentW == 0 && e->lastSentH == 0);
	if (firstOfConnection && e->dispReadyMs != 0 && now - e->dispReadyMs < 300)
		return;
	/* 500ms 静默窗口：目标最后一次变化后 500ms 才发，避免拖动中反复 resize */
	if (!firstOfConnection && now - e->pendingResizeSinceMs < 500)
		return;
	/* v0.28.43：服务器把桌面尺寸对齐到偶数，视图测量常带 ±1px 抖动。把待发尺寸
	   吸附到服务器当前尺寸，避免「+1px 假变化」请求被服务端当作无变化丢弃。 */
	if (e->ctx && e->ctx->gdi) {
		const int32_t cw = e->ctx->gdi->width;
		const int32_t ch = e->ctx->gdi->height;
		if (cw > 0 && ch > 0) {
			const int32_t dw = e->pendingResizeW - cw;
			const int32_t dh = e->pendingResizeH - ch;
			if (dw >= -1 && dw <= 1 && dh >= -1 && dh <= 1) {
				e->pendingResizeW = cw;
				e->pendingResizeH = ch;
			}
		}
	}
	/* 去重含 scale：仅缩放档变化（同尺寸）也必须下发（v0.28.38）。
	   forceResize=TRUE 时跳过，允许用户手动重试相同目标。 */
	if (!e->forceResize
	    && e->pendingResizeW == e->lastSentW && e->pendingResizeH == e->lastSentH
	    && e->pendingScalePercent == e->lastSentScale) {
		e->pendingResizeW = 0;
		e->pendingResizeH = 0;
		e->pendingResizeSinceMs = 0;
		return;
	}

	DISPLAY_CONTROL_MONITOR_LAYOUT layout = { 0 };
	layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
	layout.Width = (UINT32)e->pendingResizeW;
	layout.Height = (UINT32)e->pendingResizeH;
	/* v0.28.38：DesktopScaleFactor = Windows UI 缩放（经 Swift 换算层传入，
	   自动档 = backingScale×100）；DeviceScaleFactor 恒 100——设备物理 DPI，
	   与 UI 缩放无关，不得混用（用户批复一.4） */
	layout.DesktopScaleFactor = (e->pendingScalePercent >= 100) ? e->pendingScalePercent : 100;
	layout.DeviceScaleFactor = 100;
	layout.PhysicalWidth = 0;
	layout.PhysicalHeight = 0;
	layout.Orientation = ORIENTATION_LANDSCAPE;

	const UINT rc = e->disp->SendMonitorLayout(e->disp, 1, &layout);
	if (rc == CHANNEL_RC_OK) {
		tf_log(e, "resize request sent: %dx%d scale=%u%%",
		       e->pendingResizeW, e->pendingResizeH, layout.DesktopScaleFactor);
		e->lastSentW = e->pendingResizeW;
		e->lastSentH = e->pendingResizeH;
		e->lastSentScale = layout.DesktopScaleFactor;
	}
	else {
		tf_log(e, "SendMonitorLayout rc=%u（服务器可能不支持动态分辨率）", rc);
	}
	e->pendingResizeW = 0;
	e->pendingResizeH = 0;
	e->pendingResizeSinceMs = 0;
	e->forceResize = FALSE;
}

void tfrdp_engine_request_resize_ex(TFRDPEngine* engine, int32_t width, int32_t height,
                                    uint32_t desktop_scale_percent, bool force) {
	if (!engine || width <= 0 || height <= 0)
		return;
	/* 输入队列锁复用为待发尺寸锁（两者均为低频主线程写入，RDP 线程 10ms 轮询） */
	pthread_mutex_lock(&engine->inputMutex);
	/* 静默去抖：目标每次变化都重新计时；只有尺寸/缩放稳定 500ms 后才发送一次。
	   重复上报同一目标不重置计时，避免拖动期间每 500ms 发一轮。 */
	const BOOL targetChanged = engine->pendingResizeW != width
		|| engine->pendingResizeH != height
		|| engine->pendingScalePercent != desktop_scale_percent;
	if (engine->pendingResizeW == 0 || targetChanged)
		engine->pendingResizeSinceMs = GetTickCount64();
	engine->pendingResizeW = width;
	engine->pendingResizeH = height;
	engine->pendingScalePercent = desktop_scale_percent;
	if (force)
		engine->forceResize = TRUE;
	pthread_mutex_unlock(&engine->inputMutex);
}

void tfrdp_engine_request_resize(TFRDPEngine* engine, int32_t width, int32_t height,
                                 uint32_t desktop_scale_percent) {
	tfrdp_engine_request_resize_ex(engine, width, height, desktop_scale_percent, FALSE);
}

/* ---------- 剪贴板公共 API（主线程；持 clipMutex 防通道断开竞态） ---------- */

void tfrdp_engine_set_file_clipboard(TFRDPEngine* engine, bool enabled,
                                     TFRDPClipboardFilesFn onFiles,
                                     TFRDPClipboardLocalFilesFn onLocalFiles,
                                     TFRDPClipboardProgressFn onProgress) {
	if (!engine)
		return;
	engine->fileClipEnabled = enabled;
	engine->onClipboardFiles = onFiles;
	engine->onLocalFiles = onLocalFiles;
	engine->onClipboardProgress = onProgress;
}

void tfrdp_engine_notify_clipboard_changed(TFRDPEngine* engine, bool hasText) {
	if (!engine)
		return;
	UINT rc = CHANNEL_RC_OK;
	bool sent = false;
	pthread_mutex_lock(&engine->clipMutex);
	/* 本地文本变化：本地不再持有文件列表（粘贴板已被文本覆盖） */
	if (engine->fileClipEnabled)
		tf_clip_local_clear_locked(engine);
	if (engine->clip) {
		/* 锁内调用：ClientFormatList 内部同步拷贝入 wStream 后立即发送，
		   通道断开路径同锁互斥——不会使用已释放的 context */
		rc = tf_cliprdr_send_format_list_ex(engine, hasText, false);
		sent = true;
	}
	pthread_mutex_unlock(&engine->clipMutex);
	if (sent && rc != CHANNEL_RC_OK)
		tf_log(engine, "cliprdr: ClientFormatList rc=%u", rc);
}

uint32_t tfrdp_engine_refresh_local_files(TFRDPEngine* engine, bool hasText) {
	if (!engine || !engine->fileClipEnabled)
		return 0;

	/* 1) 主线程读 NSPasteboard 文件 URL（macOS 限定主线程；库内部走 generalPasteboard） */
	pthread_mutex_lock(&engine->clipMutex);
	CliprdrFileContext* file = engine->clipFile;
	pthread_mutex_unlock(&engine->clipMutex);

	size_t uriLen = 0;
	char* uriList = file ? cliprdr_file_context_get_local_uri_list(file, &uriLen) : NULL;

	/* 2) 锁内重建条目 / 描述符（顺序完全确定：顶层按粘贴板顺序，目录内按名排序） */
	pthread_mutex_lock(&engine->clipMutex);
	uint32_t topCount = tf_clip_build_from_uri_list_locked(engine, uriList, uriLen);
	if (uriList)
		engine->localUriList = uriList; /* 归 engine 所有，随列表一起释放 */
	uriList = NULL;
	free(uriList);

	const bool hasFiles =
	    engine->clipFileReady && engine->localDescriptorCount > 0;
	const uint32_t entryCount = engine->localEntryCount;
	const uint64_t totalBytes = engine->localTotalBytes;
	UINT rc = CHANNEL_RC_OK;
	bool sent = false;
	if (engine->clip) {
		rc = tf_cliprdr_send_format_list_ex(engine, hasText, hasFiles);
		sent = true;
	}
	pthread_mutex_unlock(&engine->clipMutex);

	if (sent && rc != CHANNEL_RC_OK)
		tf_log(engine, "cliprdr: 文件格式通告 rc=%u", rc);
	tf_log(engine, "cliprdr: 本地文件列表刷新（顶层 %u 项，展开 %u 项，%.1f MB）", topCount,
	       entryCount, (double)totalBytes / (1024.0 * 1024.0));
	if (hasFiles && engine->onLocalFiles)
		engine->onLocalFiles(engine->user, (int32_t)topCount, totalBytes);
	return topCount;
}

void tfrdp_engine_pump_main(TFRDPEngine* engine) {
	if (!engine)
		return;
	bool pending = false;
	pthread_mutex_lock(&engine->clipMutex);
	pending = engine->serverFilesPending;
	pthread_mutex_unlock(&engine->clipMutex);
	if (pending)
		tf_clip_offer_server_files(engine);
}

uint32_t tfrdp_engine_local_file_count(TFRDPEngine* engine) {
	if (!engine)
		return 0;
	pthread_mutex_lock(&engine->clipMutex);
	const uint32_t count = engine->localEntryCount;
	pthread_mutex_unlock(&engine->clipMutex);
	return count;
}

uint32_t tfrdp_engine_remote_file_count(TFRDPEngine* engine) {
	if (!engine)
		return 0;
	pthread_mutex_lock(&engine->clipMutex);
	const uint32_t count = engine->serverFileCount;
	pthread_mutex_unlock(&engine->clipMutex);
	return count;
}

uint32_t tfrdp_debug_build_local_files(TFRDPEngine* engine, const char* uriList) {
	if (!engine)
		return 0;
	if (!engine->fileClipEnabled)
		return 0;
	const size_t len = uriList ? strlen(uriList) : 0;
	pthread_mutex_lock(&engine->clipMutex);
	const uint32_t top = tf_clip_build_from_uri_list_locked(engine, uriList, len);
	pthread_mutex_unlock(&engine->clipMutex);
	return top;
}

uint32_t tfrdp_debug_local_entry_count(TFRDPEngine* engine) {
	return tfrdp_engine_local_file_count(engine);
}

bool tfrdp_debug_local_entry_name(TFRDPEngine* engine, uint32_t index, char* out, size_t cap) {
	if (!engine || !out || cap == 0)
		return false;
	bool ok = false;
	pthread_mutex_lock(&engine->clipMutex);
	if (index < engine->localEntryCount && engine->localEntries[index].relative) {
		snprintf(out, cap, "%s", engine->localEntries[index].relative);
		ok = true;
	}
	pthread_mutex_unlock(&engine->clipMutex);
	return ok;
}

uint64_t tfrdp_debug_local_total_bytes(TFRDPEngine* engine) {
	if (!engine)
		return 0;
	pthread_mutex_lock(&engine->clipMutex);
	const uint64_t total = engine->localTotalBytes;
	pthread_mutex_unlock(&engine->clipMutex);
	return total;
}

uint64_t tfrdp_debug_local_sent_bytes(TFRDPEngine* engine) {
	if (!engine)
		return 0;
	pthread_mutex_lock(&engine->clipMutex);
	const uint64_t sent = engine->localServedBytes;
	pthread_mutex_unlock(&engine->clipMutex);
	return sent;
}

bool tfrdp_debug_note_file_served(TFRDPEngine* engine, uint32_t index, uint64_t offset,
                                  uint32_t length) {
	if (!engine)
		return false;
	pthread_mutex_lock(&engine->clipMutex);
	const bool ok = tf_clip_note_served_locked(engine, index, offset, length);
	pthread_mutex_unlock(&engine->clipMutex);
	return ok;
}

void tfrdp_debug_reset_transfer_progress(TFRDPEngine* engine) {
	if (!engine)
		return;
	pthread_mutex_lock(&engine->clipMutex);
	if (engine->localEntryServed && engine->localEntryCount > 0)
		memset(engine->localEntryServed, 0, engine->localEntryCount * sizeof(uint64_t));
	engine->localServedBytes = 0;
	engine->lastFileRequestTick = 0;
	engine->lastProgressEmitTick = 0;
	pthread_mutex_unlock(&engine->clipMutex);
}

void tfrdp_engine_send_clipboard_response(TFRDPEngine* engine, const char* utf8Text) {
	if (!engine)
		return;
	pthread_mutex_lock(&engine->clipMutex);
	CliprdrClientContext* clip = engine->clip;
	if (!clip) {
		pthread_mutex_unlock(&engine->clipMutex);
		return;
	}
	if (!utf8Text || !*utf8Text) {
		/* 无文本/失败：回 CB_RESPONSE_FAIL（MS-RDPECLIP：服务器据此保持原内容） */
		CLIPRDR_FORMAT_DATA_RESPONSE empty = { { CB_TYPE_NONE, CB_RESPONSE_FAIL, 0 }, NULL };
		clip->ClientFormatDataResponse(clip, &empty);
		pthread_mutex_unlock(&engine->clipMutex);
		return;
	}
	/* UTF-8 → UTF-16LE（含 NUL 终止符——CF_UNICODETEXT 惯例）；
	   ConvertUtf8ToWCharAlloc 返回的缓冲含终止符，dataLen = (wcslen+1)*2 */
	size_t wlen = 0;
	WCHAR* w = ConvertUtf8ToWCharAlloc(utf8Text, &wlen);
	if (!w) {
		CLIPRDR_FORMAT_DATA_RESPONSE empty = { { CB_TYPE_NONE, CB_RESPONSE_FAIL, 0 }, NULL };
		clip->ClientFormatDataResponse(clip, &empty);
		pthread_mutex_unlock(&engine->clipMutex);
		tf_log(engine, "cliprdr: UTF-8→UTF-16 转换失败");
		return;
	}
	/* 数据同步拷入 wStream（cliprdr_packet_send），返回后即可释放 */
	CLIPRDR_FORMAT_DATA_RESPONSE response = {
		{ CB_TYPE_NONE, CB_RESPONSE_OK, (UINT32)(wlen + 1) * (UINT32)sizeof(WCHAR) },
		(const BYTE*)w
	};
	const UINT rc = clip->ClientFormatDataResponse(clip, &response);
	free(w);
	pthread_mutex_unlock(&engine->clipMutex);
	if (rc != CHANNEL_RC_OK)
		tf_log(engine, "cliprdr: ClientFormatDataResponse rc=%u", rc);
	else
		tf_log(engine, "cliprdr: 已响应服务器文本请求（%zu 字符）", wlen);
}

/* ---------- RDP 线程主循环 ---------- */

static void* tf_rdp_thread(void* arg) {
	TFRDPEngine* e = arg;
	freerdp* instance = e->ctx->instance;

	e->lastError = 0;
	tf_state(e, TFRDP_STATE_CONNECTING);

	const BOOL ok = freerdp_connect(instance);
	if (!ok) {
		e->lastError = freerdp_get_last_error(e->ctx);
		tf_log(e, "connect failed: %s [0x%08x]",
		       freerdp_get_last_error_name((UINT32)e->lastError), e->lastError);
		tf_state(e, TFRDP_STATE_FAILED);
		e->threadFinished = true;
		return NULL;
	}

	/* 事件循环（SDL 客户端 rdpThreadRun/thread_run 同构）：
	   10ms 超时兑底输入 flush 与分辨率去抖计时 */
	/* Phase 3：连接成功后同步键盘指示器（NumLock on）——Windows 会话默认开；
	   macOS 小键盘无硬件锁定概念，固定 on 保证远程小键盘行为与本地一致 */
	if (e->ctx->input)
		freerdp_input_send_synchronize_event(e->ctx->input, KBD_SYNC_NUM_LOCK);
	while (!freerdp_shall_disconnect_context(e->ctx) && !e->abortRequested) {
		HANDLE handles[64];
		const DWORD n = freerdp_get_event_handles(e->ctx, handles, 64);
		if (n == 0) {
			tf_log(e, "freerdp_get_event_handles returned 0, exiting loop");
			break;
		}
		const DWORD wait = WaitForMultipleObjects(n, handles, FALSE, 10);
		if (wait == WAIT_FAILED) {
			tf_log(e, "WaitForMultipleObjects failed [%u]", GetLastError());
			break;
		}
		if (!freerdp_check_event_handles(e->ctx)) {
			e->lastError = freerdp_get_last_error(e->ctx);
			tf_log(e, "event loop failed: %s [0x%08x]",
			       freerdp_get_last_error_name((UINT32)e->lastError), e->lastError);
			break;
		}
		tf_flush_input(e);
		tf_process_resize(e);
	}

	freerdp_disconnect(instance);
	tf_state(e, TFRDP_STATE_DISCONNECTED);
	e->threadFinished = true;
	return NULL;
}

/* ---------- 客户端入口（复刻 SDL 客户端 RdpClientEntry 模式） ---------- */

static BOOL tf_client_global_init(void) {
	return TRUE;
}

static void tf_client_global_uninit(void) {
}

static BOOL tf_client_new(freerdp* instance, rdpContext* context) {
	/* engine 反向指针在 tfrdp_engine_create 中补齐（此处尚无 engine 引用） */
	(void)instance;
	(void)context;
	return TRUE;
}

static void tf_client_free(freerdp* instance, rdpContext* context) {
	(void)instance;
	(void)context;
}

static int tf_client_start(rdpContext* context) {
	/* 线程由 tfrdp_engine_start 自管（不走 freerdp_client_start 通道） */
	(void)context;
	return 0;
}

static int tf_client_stop(rdpContext* context) {
	(void)context;
	return 0;
}

static void tf_client_entry(RDP_CLIENT_ENTRY_POINTS* pEntryPoints) {
	ZeroMemory(pEntryPoints, sizeof(RDP_CLIENT_ENTRY_POINTS));
	pEntryPoints->Version = RDP_CLIENT_INTERFACE_VERSION;
	pEntryPoints->Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
	pEntryPoints->GlobalInit = tf_client_global_init;
	pEntryPoints->GlobalUninit = tf_client_global_uninit;
	pEntryPoints->ContextSize = sizeof(TFRDPClientContext);
	pEntryPoints->ClientNew = tf_client_new;
	pEntryPoints->ClientFree = tf_client_free;
	pEntryPoints->ClientStart = tf_client_start;
	pEntryPoints->ClientStop = tf_client_stop;
}

/* ---------- 公共 API ---------- */

/* freerdp 全局初始化串行锁：client_context_new 首次调用会跑 WLog/全局
   初始化（非线程安全）——多引擎并发创建时竞态（swift-testing 并发隔离
   实证偶发 signal 5）。App 单用户场景串行创建；库级保护最稳 */
static pthread_mutex_t g_freerdpInitMutex = PTHREAD_MUTEX_INITIALIZER;

/* FreeRDP 内部协议日志转发（v0.28.22 诊断：TERMFLOW_RDP_WLOG_PATH 环境变量指定
   文件路径时，把 WLog 根日志（INFO 级）写入文件——定位“服务器画面全黑”需看到
   位图编解码协商（RFX/NSC/interleaved）、桌面 resize、通道连接等协议层事实。
   默认未设环境变量时零开销。pthread_once 保证并发创建时只初始化一次。 */
static pthread_once_t g_wlogOnce = PTHREAD_ONCE_INIT;
static void tf_setup_wlog_once(void) {
	const char* path = getenv("TERMFLOW_RDP_WLOG_PATH");
	if (!path || !*path)
		return;
	wLog* root = WLog_GetRoot();
	if (!root)
		return;
	/* v0.28.23 修复：FileAppender 的 outputfilename 只接受「文件名」——完整绝对
	   路径会被当作文件名与默认 FilePath（$TMPDIR/wlog）拼接成非法路径 → fopen
	   失败且 Open 返回值被忽略 → 日志静默不落盘（v0.28.22 真机实证：只有帧
	   转储、无 wlog）。此处先按最后一个 '/' 拆出目录与文件名分别配置。 */
	char dir[1024] = { 0 };
	char name[256] = { 0 };
	const char* slash = strrchr(path, '/');
	if (slash && slash != path) {
		const size_t dlen = (size_t)(slash - path);
		if (dlen >= sizeof(dir))
			return;
		memcpy(dir, path, dlen);
		dir[dlen] = '\0';
		snprintf(name, sizeof(name), "%s", slash + 1);
	}
	else
		snprintf(name, sizeof(name), "%s", "freerdp-wlog.log");
	WLog_SetLogLevel(root, WLOG_DEBUG);
	WLog_SetLogAppenderType(root, WLOG_APPENDER_FILE);
	wLogAppender* appender = WLog_GetLogAppender(root);
	if (!appender)
		return;
	if (dir[0] != '\0')
		WLog_ConfigureAppender(appender, "outputfilepath", dir);
	WLog_ConfigureAppender(appender, "outputfilename", name);
	if (!WLog_OpenAppender(root))
		fprintf(stderr, "[termflow] WLog file appender open failed: %s\n", path);
}

TFRDPEngine* tfrdp_engine_create(const TFRDPConnectionParams* params, void* user,
                                 TFRDPStateChangedFn onState, TFRDPFrameReadyFn onFrame,
                                 TFRDPDesktopResizeFn onResize, TFRDPLogFn onLog,
                                 TFRDPClipboardTextFn onClipboardText,
                                 TFRDPClipboardRequestFn onClipboardRequest) {
	if (!params || !params->host || !params->username || !params->password)
		return NULL;

	pthread_once(&g_wlogOnce, tf_setup_wlog_once);

	TFRDPEngine* e = calloc(1, sizeof(TFRDPEngine));
	if (!e)
		return NULL;
	pthread_mutex_init(&e->frameMutex, NULL);
	pthread_mutex_init(&e->inputMutex, NULL);
	pthread_mutex_init(&e->clipMutex, NULL);

	e->host = tf_strdup(params->host);
	e->username = tf_strdup(params->username);
	e->domain = tf_strdup(params->domain);
	e->password = tf_strdup(params->password);
	e->fingerprint = tf_strdup(params->fingerprint);
	e->port = params->port ? params->port : 3389;
	e->initialWidth = params->initialWidth;
	e->initialHeight = params->initialHeight;
	e->initialScalePercent =
	    params->initialDesktopScalePercent >= 100 ? params->initialDesktopScalePercent : 100;
	e->pendingScalePercent = 100; /* 未显式请求时的默认 UI 缩放（服务器默认） */
	e->user = user;
	e->onState = onState;
	e->onFrame = onFrame;
	e->onResize = onResize;
	e->onLog = onLog;
	e->onClipboardText = onClipboardText;
	e->onClipboardRequest = onClipboardRequest;

	RDP_CLIENT_ENTRY_POINTS entry;
	tf_client_entry(&entry);
	/* 返回值即 rdpContext*（rdpClientContext 首成员 rdpContext 的地址，
	   其整体为 TFRDPClientContext——SDL 客户端同款转换）。
	   全局锁：context_new 首次的 WLog/全局初始化非并发安全 */
	rdpContext* ctx;
	pthread_mutex_lock(&g_freerdpInitMutex);
	ctx = freerdp_client_context_new(&entry);
	pthread_mutex_unlock(&g_freerdpInitMutex);
	if (!ctx) {
		free(e->host);
		free(e->username);
		free(e->domain);
		free(e->password);
		free(e->fingerprint);
		free(e);
		return NULL;
	}
	e->ctx = ctx;
	((TFRDPClientContext*)ctx)->engine = e;
	return e;
}

bool tfrdp_engine_start(TFRDPEngine* engine) {
	if (!engine || !engine->ctx || engine->threadStarted)
		return false;

	rdpSettings* settings = engine->ctx->settings;
	BOOL ok = freerdp_settings_set_string(settings, FreeRDP_ServerHostname, engine->host);
	ok &= freerdp_settings_set_uint32(settings, FreeRDP_ServerPort, engine->port);
	ok &= freerdp_settings_set_string(settings, FreeRDP_Username, engine->username);
	ok &= freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32);
	if (engine->domain)
		ok &= freerdp_settings_set_string(settings, FreeRDP_Domain, engine->domain);
	/* 凭据仅入 settings（内存）；绝不进 argv */
	ok &= freerdp_settings_set_string(settings, FreeRDP_Password, engine->password);
	/* 证书策略（cmdline.c parse_cert_options 同语义）：
	   钉死 → AcceptedFingerprints 追加 "sha256:<hex>"；AutoDeny 恒开；
	   IgnoreCertificate 无任何设置入口（红线） */
	ok &= freerdp_settings_set_bool(settings, FreeRDP_AutoDenyCertificate, TRUE);
	if (engine->fingerprint)
	{
		/* v0.28.20 修复：「证书被拒（指纹不匹配）」根因——settings 里的指纹必须为
		   "<alg>:<hex>" 形态（tls.c is_accepted_fingerprint 按 ':' strtok 分割算法名
		   与 hex；cmdline /cert:fingerprint:sha256:<hex>,deny 即此形态）。TermFlow
		   信任库存纯 hex（RDPCertificateView %02x joined，无前缀）——裸 hex 会被
		   整串当算法名（x509_utils_get_hash 找不到算法）→ 永不匹配 → AutoDeny 拒。
		   此处补 "sha256:" 前缀；已含 ':' 的输入原样透传（幂等防呆）。比较为
		   _stricmp（大小写不敏感），小写 hex 与 FreeRDP 输出形态一致。 */
		const BOOL prefixed = (strchr(engine->fingerprint, ':') != NULL);
		const size_t len = strlen(engine->fingerprint) + 8; /* "sha256:" + NUL */
		char* pinned = malloc(len);
		if (!pinned)
			return false;
		if (prefixed)
			snprintf(pinned, len, "%s", engine->fingerprint);
		else
			snprintf(pinned, len, "sha256:%s", engine->fingerprint);
		const BOOL appended = freerdp_settings_append_string(
		    settings, FreeRDP_CertificateAcceptedFingerprints, ",", pinned);
		free(pinned);
		ok &= appended;
	}
	/* 动态分辨率（/dynamic-resolution 同语义：SupportDisplayControl +
	   DynamicResolutionUpdate；初始桌面尺寸按视图 backing 请求） */
	ok &= freerdp_settings_set_bool(settings, FreeRDP_SupportDisplayControl, TRUE);
	ok &= freerdp_settings_set_bool(settings, FreeRDP_DynamicResolutionUpdate, TRUE);
	/* v0.28.43：UI 缩放同时写进 Client Core Data（desktopScaleFactor）——服务器
	   在建会话时就按该 DPI 创建桌面。实测（v0.28.42 日志）：DisplayControl 通道
	   刚连上时下发的首个 SendMonitorLayout，若尺寸与当前桌面相同（或仅 ±1px
	   抖动，服务器会把尺寸对齐到偶数），服务端会当作「无变化」整包忽略，
	   DesktopScaleFactor 随之不生效——首连画面按 100% 渲染（内容明显偏小），
	   必须手动拖窗口触发一次真实尺寸变化才恢复 200%。 */
	ok &= freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor,
	                                  engine->initialScalePercent);
	ok &= freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor, 100);
	if (engine->initialWidth > 0 && engine->initialHeight > 0) {
		uint32_t w = engine->initialWidth, h = engine->initialHeight;
		if (w < 200) w = 200;
		if (h < 150) h = 150;
		if (w > 8192) w = 8192;
		if (h > 8192) h = 8192;
		ok &= freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, w);
		ok &= freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, h);
	}
	if (!ok)
		return false;
	tf_log(engine, "Client Core Data: desktopScaleFactor=%u%% deviceScaleFactor=100",
	       engine->initialScalePercent);

	/* 生命周期回调（SDL postConnect 同位）+ 通道事件订阅（start() 内先于 connect） */
	freerdp* instance = engine->ctx->instance;
	instance->PreConnect = tf_pre_connect;
	instance->PostConnect = tf_post_connect;
	PubSub_SubscribeChannelConnected(engine->ctx->pubSub, tf_channel_connected);
	PubSub_SubscribeChannelDisconnected(engine->ctx->pubSub, tf_channel_disconnected);

	/* 512KB 栈（FreeRDP/TLS/crypto 深栈 + swift-testing 默认线程栈可能不足；
	   main 常见 8MB、pthread 默认 512KB 起步——显式加大防栈探针 trap） */
	pthread_attr_t attr;
	pthread_attr_init(&attr);
	pthread_attr_setstacksize(&attr, 4 * 1024 * 1024);
	const int rc = pthread_create(&engine->thread, &attr, tf_rdp_thread, engine);
	pthread_attr_destroy(&attr);
	if (rc != 0)
		return false;
	engine->threadStarted = true;
	return true;
}

void tfrdp_engine_request_disconnect(TFRDPEngine* engine) {
	if (!engine || !engine->ctx || !engine->threadStarted || engine->threadFinished)
		return;
	engine->abortRequested = true;
	/* abort 置位由 RDP 线程在循环里观测并完成 disconnect/收尾（主线程安全） */
	freerdp_abort_connect_context(engine->ctx);
}

void tfrdp_engine_destroy(TFRDPEngine* engine) {
	if (!engine)
		return;
	tfrdp_engine_request_disconnect(engine);
	if (engine->threadStarted && !engine->threadFinished)
		pthread_join(engine->thread, NULL);
	if (engine->ctx) {
		freerdp_client_context_free(engine->ctx);
		engine->ctx = NULL;
	}
	pthread_mutex_lock(&engine->frameMutex);
	free(engine->staging);
	engine->staging = NULL;
	pthread_mutex_unlock(&engine->frameMutex);
	/* 文件剪贴板：RDP 线程已结束（文件上下文随通道断开释放），此处回收列表数据 */
	tf_clip_local_clear_locked(engine);
	tf_clip_remote_clear_locked(engine);
	pthread_mutex_destroy(&engine->frameMutex);
	pthread_mutex_destroy(&engine->inputMutex);
	pthread_mutex_destroy(&engine->clipMutex);
	/* 凭据副本清零后释放（settings 内副本已随 context_free 释放） */
	if (engine->password) {
		SecureZeroMemory(engine->password, strlen(engine->password));
		free(engine->password);
	}
	free(engine->host);
	free(engine->username);
	free(engine->domain);
	free(engine->fingerprint);
	free(engine);
}

const uint8_t* tfrdp_engine_lock_frame(TFRDPEngine* engine, int32_t* width, int32_t* height,
                                       int32_t* stride, TFRDPRect* outRects, int32_t capacity,
                                       int32_t* outRectCount) {
	if (!engine)
		return NULL;
	pthread_mutex_lock(&engine->frameMutex);
	if (!engine->staging) {
		pthread_mutex_unlock(&engine->frameMutex);
		return NULL;
	}
	if (width)
		*width = engine->stageW;
	if (height)
		*height = engine->stageH;
	if (stride)
		*stride = engine->stageW * 4;
	int32_t n = 0;
	if (outRects && capacity > 0) {
		n = engine->pendingCount < capacity ? engine->pendingCount : capacity;
		for (int32_t i = 0; i < n; i++)
			outRects[i] = engine->pendingRects[i];
	}
	/* drain：脏区已转交调用方（纹理 replace 后画面即最新；未及拷贝的后续帧
	   会重新累积 pending——不丢帧，只丢中间版本） */
	engine->pendingCount = 0;
	if (outRectCount)
		*outRectCount = n;
	return engine->staging;
}

void tfrdp_engine_unlock_frame(TFRDPEngine* engine) {
	if (!engine)
		return;
	pthread_mutex_unlock(&engine->frameMutex);
}
