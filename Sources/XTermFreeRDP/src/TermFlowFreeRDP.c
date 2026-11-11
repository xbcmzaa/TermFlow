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
#include <freerdp/input.h>
#include <freerdp/scancode.h>
#include <winpr/user.h>   /* CF_UNICODETEXT */
#include <winpr/string.h> /* UTF-8 ↔ UTF-16 转换 */

/* ---------- 前置 ---------- */

typedef struct {
	rdpClientContext common; /* 首成员 = rdpContext（freerdp_client_context_new 返回值可直转） */
	TFRDPEngine* engine;
} TFRDPClientContext;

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
	int32_t pendingResizeW, pendingResizeH;
	uint32_t pendingScalePercent; /* Windows UI 缩放（DesktopScaleFactor；v0.28.38 前硬编码 100） */
	uint64_t pendingResizeSinceMs;
	int32_t lastSentW, lastSentH;
	uint32_t lastSentScale;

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

/* ---------- 剪贴板（Phase 3：cliprdr 客户端——首版仅 CF_UNICODETEXT） ----------
   回调均在 RDP 线程（freerdp_check_event_handles → cliprdr_order_recv）；
   实现模式对齐 FreeRDP SDL3 客户端（sdl_clip.cpp）：custom 存 engine 指针，
   MonitorReady 后发能力集 + 首次格式通告，远程格式列表变化即主动拉取文本。 */

static UINT tf_cliprdr_send_format_list_locked(TFRDPEngine* e, bool hasText);

/* MonitorReady：服务器剪贴板子系统就绪 → 发客户端能力（版本 2 + 长格式名）
   + 首次格式通告（固定 CF_UNICODETEXT——Mac 剪贴板当前状态由 Swift 轮询链路
   精化：变化时会重发精确格式列表；首版无文本时服务器请求会得到空响应，无害） */
static UINT tf_cliprdr_monitor_ready(CliprdrClientContext* context,
                                     const CLIPRDR_MONITOR_READY* monitorReady) {
	(void)monitorReady;
	TFRDPEngine* e = (TFRDPEngine*)context->custom;

	CLIPRDR_GENERAL_CAPABILITY_SET generalCapabilitySet = {
		CB_CAPSTYPE_GENERAL, 12, CB_CAPS_VERSION_2, CB_USE_LONG_FORMAT_NAMES
	};
	const CLIPRDR_CAPABILITIES capabilities = {
		{ CB_TYPE_NONE, 0, 0 }, 1, (CLIPRDR_CAPABILITY_SET*)&generalCapabilitySet
	};
	UINT rc = context->ClientCapabilities(context, &capabilities);
	if (rc != CHANNEL_RC_OK)
		return rc;
	rc = tf_cliprdr_send_format_list_locked(e, true);
	tf_log(e, "cliprdr: monitor ready，已发能力集与首次格式通告 rc=%u", rc);
	return rc;
}

/* ServerFormatList（远程用户复制了内容）：应答 OK + 扫描 CF_UNICODETEXT →
   主动拉取（eager，SDL 同构）——数据在 ServerFormatDataResponse 回调到达 */
static UINT tf_cliprdr_server_format_list(CliprdrClientContext* context,
                                          const CLIPRDR_FORMAT_LIST* formatList) {
	TFRDPEngine* e = (TFRDPEngine*)context->custom;

	bool hasText = false;
	for (UINT32 i = 0; i < formatList->numFormats; i++) {
		if (formatList->formats[i].formatId == CF_UNICODETEXT) {
			hasText = true;
			break;
		}
	}

	const CLIPRDR_FORMAT_LIST_RESPONSE response = {
		{ CB_FORMAT_LIST_RESPONSE, CB_RESPONSE_OK, 0 }
	};
	UINT rc = context->ClientFormatListResponse(context, &response);

	pthread_mutex_lock(&e->clipMutex);
	e->serverHasUnicodeText = hasText;
	if (hasText && e->clip) {
		const CLIPRDR_FORMAT_DATA_REQUEST request = { { CB_TYPE_NONE, 0, 0 }, CF_UNICODETEXT };
		rc = e->clip->ClientFormatDataRequest(e->clip, &request);
	}
	pthread_mutex_unlock(&e->clipMutex);
	tf_log(e, "cliprdr: 远程剪贴板更新（含文本=%d），已请求文本数据 rc=%u", hasText, rc);
	return rc;
}

/* ServerFormatDataRequest（远程用户粘贴 → 请求 Mac 剪贴板数据）：
   跳主线程回调 Swift 读 NSPasteboard，再由 send_clipboard_response 回应。
   非 CF_UNICODETEXT 请求直接回空（首版能力边界，用户批准的六决策点） */
static UINT tf_cliprdr_server_format_data_request(
    CliprdrClientContext* context, const CLIPRDR_FORMAT_DATA_REQUEST* request) {
	TFRDPEngine* e = (TFRDPEngine*)context->custom;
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

/* ServerFormatDataResponse（远程文本到达）：UTF-16LE → UTF-8 → 回调 Swift。
   尾部 NUL 终止符剔除后转换；数据归 C 层所有，回调返回即释放 */
static UINT tf_cliprdr_server_format_data_response(
    CliprdrClientContext* context, const CLIPRDR_FORMAT_DATA_RESPONSE* response) {
	TFRDPEngine* e = (TFRDPEngine*)context->custom;
	const UINT32 size = response->common.dataLen;
	const BYTE* data = response->requestedFormatData;
	if (!data || size < sizeof(WCHAR))
		return CHANNEL_RC_OK;
	if ((response->common.msgFlags & CB_RESPONSE_FAIL) != 0)
		return CHANNEL_RC_OK; /* 服务器给不出文本（如仅位图）——静默忽略 */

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

/* 格式通告（内部：调用方持 clipMutex） */
static UINT tf_cliprdr_send_format_list_locked(TFRDPEngine* e, bool hasText) {
	CliprdrClientContext* clip = e->clip;
	if (!clip)
		return CHANNEL_RC_NOT_INITIALIZED;
	CLIPRDR_FORMAT formats[1] = { { CF_UNICODETEXT, NULL } };
	const CLIPRDR_FORMAT_LIST formatList = {
		{ CB_TYPE_NONE, 0, 0 }, hasText ? 1u : 0u, hasText ? formats : NULL
	};
	return clip->ClientFormatList(clip, &formatList);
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
		engine->lastSentW = 0;
		engine->lastSentH = 0;
		engine->lastSentScale = 0;
		tf_log(engine, "channel connected: DisplayControl（动态分辨率可用）");
	}
	else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
		CliprdrClientContext* clip = (CliprdrClientContext*)e->pInterface;
		clip->custom = engine;
		clip->MonitorReady = tf_cliprdr_monitor_ready;
		clip->ServerFormatList = tf_cliprdr_server_format_list;
		clip->ServerFormatDataRequest = tf_cliprdr_server_format_data_request;
		clip->ServerFormatDataResponse = tf_cliprdr_server_format_data_response;
		pthread_mutex_lock(&engine->clipMutex);
		engine->clip = clip;
		engine->serverHasUnicodeText = false;
		pthread_mutex_unlock(&engine->clipMutex);
		tf_log(engine, "channel connected: Cliprdr（剪贴板同步可用）");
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
		engine->clip = NULL;
		engine->serverHasUnicodeText = false;
		pthread_mutex_unlock(&engine->clipMutex);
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

/* ---------- 动态分辨率（RDP 线程侧：500ms 去抖 + 尺寸去重） ---------- */

static void tf_process_resize(TFRDPEngine* e) {
	if (!e->disp || e->pendingResizeW <= 0 || e->pendingResizeH <= 0)
		return;
	const uint64_t now = GetTickCount64();
	if (e->pendingResizeSinceMs == 0)
		e->pendingResizeSinceMs = now;
	/* v0.28.38：连接上首个布局立即发送（不等 500ms）——首次会话即应用
	   正确 DPI（用户批复三.1）；首个请求无风暴风险 */
	const BOOL firstOfConnection = (e->lastSentW == 0 && e->lastSentH == 0);
	/* SDL 客户端 RESIZE_MIN_DELAY=500ms：拖动结束后才发，避免连续 resize 风暴 */
	if (!firstOfConnection && now - e->pendingResizeSinceMs < 500)
		return;
	/* 去重含 scale：仅缩放档变化（同尺寸）也必须下发（v0.28.38） */
	if (e->pendingResizeW == e->lastSentW && e->pendingResizeH == e->lastSentH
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
}

void tfrdp_engine_request_resize(TFRDPEngine* engine, int32_t width, int32_t height,
                                 uint32_t desktop_scale_percent) {
	if (!engine || width <= 0 || height <= 0)
		return;
	/* 输入队列锁复用为待发尺寸锁（两者均为低频主线程写入，RDP 线程 10ms 轮询） */
	pthread_mutex_lock(&engine->inputMutex);
	if (engine->pendingResizeW == 0)
		engine->pendingResizeSinceMs = GetTickCount64();
	engine->pendingResizeW = width;
	engine->pendingResizeH = height;
	engine->pendingScalePercent = desktop_scale_percent;
	pthread_mutex_unlock(&engine->inputMutex);
}

/* ---------- 剪贴板公共 API（主线程；持 clipMutex 防通道断开竞态） ---------- */

void tfrdp_engine_notify_clipboard_changed(TFRDPEngine* engine, bool hasText) {
	if (!engine)
		return;
	UINT rc = CHANNEL_RC_OK;
	bool sent = false;
	pthread_mutex_lock(&engine->clipMutex);
	if (engine->clip) {
		/* 锁内调用：ClientFormatList 内部同步拷贝入 wStream 后立即发送，
		   通道断开路径同锁互斥——不会使用已释放的 context */
		rc = tf_cliprdr_send_format_list_locked(engine, hasText);
		sent = true;
	}
	pthread_mutex_unlock(&engine->clipMutex);
	if (sent && rc != CHANNEL_RC_OK)
		tf_log(engine, "cliprdr: ClientFormatList rc=%u", rc);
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
