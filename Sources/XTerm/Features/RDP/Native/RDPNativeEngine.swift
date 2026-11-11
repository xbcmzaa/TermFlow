import Foundation
import AppKit
import XTermFreeRDP
import os

/// RDP 原生会话引擎（Phase 2）：包装 C shim（tfrdp_* 系列函数）。
///
/// 线程模型：C 层跑专用 RDP 线程；本类在 MainActor 上暴露状态/帧/输入/分辨率，
/// C 回调经 DispatchQueue.main 跳转（回调参数即线程边界快照）。
/// 生命周期：connecting → connected → disconnected/failed；close() 幂等，
/// disconnected/failed 回调时自动销毁引擎（Tab 关闭/App 退出/远程断线三路收敛）。
@MainActor
final class RDPNativeEngine: ObservableObject {
    enum Phase: Equatable {
        case connecting
        case connected
        case disconnected
        case failed(String)
    }

    @Published private(set) var phase: Phase = .connecting
    @Published private(set) var desktopSize = CGSize(width: 0, height: 0)

    let config: SessionConfig

    private var engine: OpaquePointer?    // TFRDPEngine*
    private let box: Box                   // C 回调 user 上下文（引擎持有弱引用）
    var closed = false
    private var destroyed = false

    /// 帧通道：RDP 线程回调 → 主线程（RDPMetalView 消费）
    var onFrameReady: (() -> Void)?
    var onDesktopResize: ((CGSize) -> Void)?

    /// 剪贴板轮询（Phase 3）：connected 期间每 0.5s 检查 NSPasteboard.changeCount，
    /// 变化（非远程写入推进的基准）→ 通告服务器格式（有文本 → CF_UNICODETEXT）。
    private var pasteboardTimer: Timer?
    private var pasteboardChangeBaseline = -1

    private nonisolated static let rdpLog = Logger(subsystem: "com.xterm.mac", category: "rdp")

    /// C 字符串副本：create 后引擎内部拷贝，本副本可立即释放（返回非可选安全指针）
    private static func cStringCopy(_ s: String) -> UnsafeMutablePointer<CChar>? {
        guard let utf8 = s.cString(using: .utf8) else { return nil }
        let n = strlen(utf8) + 1
        guard let p = malloc(n) else { return nil }
        memcpy(p, utf8, n)
        return UnsafeMutableRawPointer(p).assumingMemoryBound(to: CChar.self)
    }

    init(config: SessionConfig, username: String, domain: String?, password: String,
         fingerprint: String?, initialSize: CGSize) {
        self.config = config

        var params = TFRDPConnectionParams()
        let cHost = RDPNativeEngine.cStringCopy(config.host)
        let cUser = RDPNativeEngine.cStringCopy(username)
        let cDomain = domain.flatMap { RDPNativeEngine.cStringCopy($0) }
        let cPassword = RDPNativeEngine.cStringCopy(password)
        let cFingerprint = fingerprint.flatMap { RDPNativeEngine.cStringCopy($0) }
        defer { free(cHost); free(cUser); free(cDomain); free(cPassword); free(cFingerprint) }
        params.host = UnsafePointer(cHost)
        params.username = UnsafePointer(cUser)
        // domain/fingerprint 可空：传入空串（C 层按 NULL 分支处理的字段置为 NULL 语义
        // 由值是否为空决定——安全：空串与 NULL 在 C 判空分支均不命中钉死逻辑）
        params.domain = (domain != nil) ? UnsafePointer(cDomain) : nil
        params.password = UnsafePointer(cPassword)
        params.fingerprint = (fingerprint != nil) ? UnsafePointer(cFingerprint) : nil
        params.port = UInt32(config.port)
        params.initialWidth = UInt32(max(200, min(8192, Int(initialSize.width))))
        params.initialHeight = UInt32(max(150, min(8192, Int(initialSize.height))))

        // v0.28.22 诊断：帧转储开关同时启用 FreeRDP 内部协议日志（WLog → 文件）
        // ——“服务器画面全黑”需看到位图编解码协商/通道连接等协议层事实
        //（须在 tfrdp_engine_create 前设置；默认关零开销）
        if ProcessInfo.processInfo.environment["TERMFLOW_RDP_FRAMEDUMP"] == "1" {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Desktop/termflow-rdp-dump", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            setenv("TERMFLOW_RDP_WLOG_PATH", dir.appendingPathComponent("freerdp-wlog.log").path, 1)
        }

        box = Box()
        let user = UnsafeMutableRawPointer(Unmanaged.passRetained(box).toOpaque())
        engine = nil

        // C 函数指针直接引用顶层函数（非 MainActor init 内的字面量闭包——
        // 字面量闭包会被推断为 MainActor 隔离，C 侧从 RDP 线程调起时
        // dispatch_assert_queue_fail trap；顶层函数天然 nonisolated 可直接转 C 指针）
        guard let e = tfrdp_engine_create(&params, user,
                                          tfrdp_on_state, tfrdp_on_frame,
                                          tfrdp_on_resize, tfrdp_on_log,
                                          tfrdp_on_clip_text, tfrdp_on_clip_request) else {
            Unmanaged<Box>.fromOpaque(user).release()
            phase = .failed("FreeRDP 引擎创建失败")
            return
        }
        engine = e
        box.engine = self

        guard tfrdp_engine_start(e) else {
            tfrdp_engine_destroy(e)
            engine = nil
            box.engine = nil
            Unmanaged<Box>.fromOpaque(user).release()
            phase = .failed("FreeRDP 引擎启动失败")
            return
        }
        userPointer = user
    }

    /// C 回调上下文指针（create 成功后记录；destroy 后清零）
    private var userPointer: UnsafeMutableRawPointer?

    /// C 字符串生命周期：create 后引擎内部拷贝，Swift 侧副本即释放
    private func unownedBoxRelease(_ p: UnsafeMutableRawPointer) {
        Unmanaged<Box>.fromOpaque(p).release()
    }

    /// 引擎回调上下文盒（弱引用：引擎销毁后回调反查落空）
    final class Box {
        weak var engine: RDPNativeEngine?
    }

    // MARK: - C 回调（RDP 线程 → 跳主线程；nonisolated 防隔离断言）

    /// 从 C 函数指针调起（RDP 线程）：nonisolated 全局分发函数（不捕获 MainActor
    /// 上下文——闭包字面量在 MainActor init 里会被隔离化，在 RDP 线程调起时
    /// dispatch_assert_queue_fail trap）
    func handleState(_ state: Int32, lastError: UInt32) {
        guard !closed else { return }
        switch state {
        case 1:
            phase = .connected
            startPasteboardPolling()
        case 2:
            closed = true
            phase = .disconnected
            stopPasteboardPolling()
            destroyEngine()
        case 3:
            closed = true
            phase = .failed(RDPNativeEngine.errorName(lastError))
            stopPasteboardPolling()
            destroyEngine()
        default:
            break
        }
    }

    func handleResize(_ w: Int32, _ h: Int32) {
        let size = CGSize(width: CGFloat(w), height: CGFloat(h))
        desktopSize = size
        // v0.28.38：服务器应用布局（DESKTOP_RESIZE 回调）——确认待定的 UI 缩放已生效
        if let pending = uiScaleRequestPending {
            uiScaleEffective = pending
            uiScaleRequestPending = nil
        }
        onDesktopResize?(size)
    }

    // MARK: - 剪贴板（Phase 3：UTF-8 文本双向）

    /// 远程文本到达（远程用户复制 → 写入 Mac 剪贴板）。基准推进防回环：
    /// 本地写入也使 changeCount +1，不推进会把「远程→本地」误判为本地复制
    /// 再向服务器回发一次通告（无害但多余）。
    func handleRemoteClipboardText(_ text: String) {
        guard !text.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        pasteboardChangeBaseline = pasteboard.changeCount
        Self.rdpLog.notice("rdp: 远程剪贴板文本已同步到本地（\(text.count) 字符）")
    }

    /// 服务器请求本地剪贴板数据（远程用户粘贴）：读 NSPasteboard → 回应；
    /// 无文本回 nil（C 层发 CB_RESPONSE_FAIL，服务器保持原内容）。
    func handleClipboardRequest() {
        guard let engine else { return }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else {
            tfrdp_engine_send_clipboard_response(engine, nil)
            return
        }
        text.withCString { ptr in
            tfrdp_engine_send_clipboard_response(engine, ptr)
        }
    }

    /// 轮询启动/停止（connected 期间持续；断开/失败即停）
    private func startPasteboardPolling() {
        guard pasteboardTimer == nil else { return }
        pasteboardChangeBaseline = NSPasteboard.general.changeCount
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollPasteboard() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pasteboardTimer = timer
    }

    private func stopPasteboardPolling() {
        pasteboardTimer?.invalidate()
        pasteboardTimer = nil
    }

    private func pollPasteboard() {
        guard let engine else { return }
        let pasteboard = NSPasteboard.general
        let current = pasteboard.changeCount
        guard current != pasteboardChangeBaseline else { return }
        pasteboardChangeBaseline = current
        let hasText = (pasteboard.string(forType: .string)?.isEmpty == false)
        tfrdp_engine_notify_clipboard_changed(engine, hasText)
        if hasText { Self.rdpLog.notice("rdp: 本地剪贴板变化已通告服务器（含文本）") }
    }

    /// 测试桥：直接通告服务器格式列表（cliprdr 未协商/引擎已销毁均为 C 层安全
    /// no-op——覆盖 pollPasteboard 相同调用路径）
    func debugNotifyClipboardChanged(hasText: Bool) {
        tfrdp_engine_notify_clipboard_changed(engine, hasText)
    }

    /// FreeRDP 错误码 → 用户可读分类（RDPLauncher.classify 文案语义对齐）
    static func errorName(_ code: UInt32) -> String {
        switch code {
        case 0x00020014: return "凭据被拒（用户名/密码/域）"
        case 0x0000000C: return "安全协商失败（TLS/证书）"
        case 0x00020006: return "无法连接服务器（网络/端口）"
        case 0x00020008: return "证书被拒（指纹不匹配）"
        default: return "连接失败（错误码 0x\(String(code, radix: 16))）"
        }
    }

    // MARK: - 生命周期（主线程）

    /// 用户关闭 Tab / App 退出：请求优雅断开。disconnected 回调后销毁引擎；
    /// 若回调迟迟不到，deinit 兜底 destroy（C 层 join 保证线程退出）。
    func close() {
        guard !closed else { return }
        closed = true
        guard let engine else { return }
        tfrdp_engine_request_disconnect(engine)
        // disconnected 回调将触发 destroyEngine；远程悬挂时 deinit 兜底。
    }

    private func destroyEngine() {
        guard !destroyed, let engine else { return }
        destroyed = true
        tfrdp_engine_destroy(engine)
        self.engine = nil
        if let p = userPointer {
            Unmanaged<Box>.fromOpaque(p).release()
            userPointer = nil
        }
        boxReleasedFlag = true
    }

    private var boxReleasedFlag = false

    deinit {
        // 兜底（网络悬挂/未收到 disconnected 回调）：destroy 内含 requestDisconnect +
        // pthread_join——RDP 线程退出后才释放上下文；主路径已在回调中清理。
        // Swift 6 隔离：deinit 为 nonisolated——经 MainActor.assumeIsolated 取属性
        //（deinit 必发于主线程：对象仅主线程持有/释放）
        MainActor.assumeIsolated {
            stopPasteboardPolling()
            if let engine {
                tfrdp_engine_destroy(engine)
            }
            if let p = userPointer, !boxReleasedFlag {
                Unmanaged<Box>.fromOpaque(p).release()
            }
        }
    }

    // MARK: - 帧通道

    /// 锁定暂存帧：BGRA 像素 + 尺寸 + 步距 + 自上次 drain 的合并脏区（容量 16）
    func lockFrame(_ body: (UnsafePointer<UInt8>, Int32, Int32, Int32, [TFRDPRect]) -> Void) {
        guard let engine else { return }
        var w: Int32 = 0, h: Int32 = 0, stride: Int32 = 0
        var rects = [TFRDPRect](repeating: TFRDPRect(), count: 16)
        var count: Int32 = 0
        guard let base = tfrdp_engine_lock_frame(engine, &w, &h, &stride, &rects, 16, &count)
        else { return }
        defer { tfrdp_engine_unlock_frame(engine) }
        let n = Int(max(0, count))
        body(base, w, h, stride, Array(rects[0..<n]))
    }

    // MARK: - 输入

    func sendMouse(flags: UInt32, x: UInt32, y: UInt32) {
        guard let engine else { return }
        tfrdp_engine_send_mouse(engine, flags, x, y)
    }

    /// 键盘路由观测点（Phase 3 测试：scancode 直通 vs Unicode 路径分发断言；
    /// 计数在路由决策处 ++（引擎未连接/已销毁也计——view 层路由决策不依赖引擎存活））
    private(set) var debugScancodeKeyEvents = 0
    private(set) var debugUnicodeKeyEvents = 0

    func sendKey(down: Bool, keyCode: UInt16) {
        debugScancodeKeyEvents += 1
        guard let engine, let sc = RDPKeymap.scancode(for: keyCode) else { return }
        tfrdp_engine_send_key(engine, down, sc.code, sc.extended)
    }

    /// Unicode 键事件（Phase 3：IME 输入/未映射字符；UTF-16 码元）
    func sendUnicodeKey(down: Bool, codeUnit: UInt16) {
        debugUnicodeKeyEvents += 1
        guard let engine else { return }
        tfrdp_engine_send_unicode_key(engine, down, codeUnit)
    }

    // MARK: - 动态分辨率

    /// Windows UI 缩放状态（状态条展示「选择 vs 远端实际生效」）：
    /// - initial=100：服务器默认会话 DPI（v0.28.38 审计实证任务栏 40px）；
    /// - 发送缩放请求后置 pending；服务器响应布局（DesktopResize 回调）即确认生效。
    /// 若服务器忽略 DesktopScaleFactor，pending 一直挂起——如实展示「待确认」，不假装成功。
    @Published private(set) var uiScaleEffective: Int = 100
    @Published private(set) var uiScaleRequestPending: Int?

    func requestResize(_ size: CGSize, uiScalePercent: Int) {
        guard let engine else { return }
        let clampedScale = min(max(uiScalePercent, 100), 500)
        uiScaleRequestPending = clampedScale
        tfrdp_engine_request_resize(engine,
                                     Int32(max(200, min(8192, Int(size.width)))),
                                     Int32(max(150, min(8192, Int(size.height)))),
                                     UInt32(clampedScale))
    }
}

extension String {
    /// （已迁移至 RDPNativeEngine.cStringCopy 静态函数——保留扩展位以免外部引用断裂）
    var _cStringCopyUnused: Int { 0 }
}


// MARK: - C 回调顶层函数（nonisolated：MainActor init 内的字面量闭包会被推断为
// MainActor 隔离，C 侧从 RDP 线程调起时 dispatch_assert_queue_fail trap——
// 顶层函数天然非隔离，可直接转 C 函数指针；跳主线程统一 Task { @MainActor in }）

private func tfrdp_on_state(_ user: UnsafeMutableRawPointer?, _ state: Int32,
                            _ lastError: UInt32) {
    guard let user, let target = Unmanaged<RDPNativeEngine.Box>.fromOpaque(user)
        .takeUnretainedValue().engine else { return }
    Task { @MainActor in
        target.handleState(state, lastError: lastError)
    }
}

private func tfrdp_on_frame(_ user: UnsafeMutableRawPointer?) {
    guard let user, let target = Unmanaged<RDPNativeEngine.Box>.fromOpaque(user)
        .takeUnretainedValue().engine else { return }
    Task { @MainActor in
        guard !target.closed else { return }
        target.onFrameReady?()
    }
}

private func tfrdp_on_resize(_ user: UnsafeMutableRawPointer?, _ w: Int32, _ h: Int32) {
    guard let user, let target = Unmanaged<RDPNativeEngine.Box>.fromOpaque(user)
        .takeUnretainedValue().engine else { return }
    Task { @MainActor in
        guard !target.closed else { return }
        target.handleResize(w, h)
    }
}

private let tfrdpLogSerializer = DispatchQueue(label: "termflow.rdp.nativelog")
private let tfrdpLog = os.Logger(subsystem: "com.xterm.mac", category: "rdp")
private func tfrdp_on_log(_ user: UnsafeMutableRawPointer?, _ message: UnsafePointer<CChar>?) {
    guard let message else { return }
    let text = String(cString: message)
    tfrdpLogSerializer.async {
        tfrdpLog.notice("engine: \(text, privacy: .public)")
    }
}

// MARK: - 剪贴板回调（Phase 3：RDP 线程 → 跳主线程）

private func tfrdp_on_clip_text(_ user: UnsafeMutableRawPointer?, _ utf8Text: UnsafePointer<CChar>?) {
    guard let user, let utf8Text,
          let target = Unmanaged<RDPNativeEngine.Box>.fromOpaque(user)
              .takeUnretainedValue().engine else { return }
    let text = String(cString: utf8Text)
    Task { @MainActor in
        guard !target.closed else { return }
        target.handleRemoteClipboardText(text)
    }
}

private func tfrdp_on_clip_request(_ user: UnsafeMutableRawPointer?) {
    guard let user,
          let target = Unmanaged<RDPNativeEngine.Box>.fromOpaque(user)
              .takeUnretainedValue().engine else { return }
    Task { @MainActor in
        guard !target.closed else { return }
        target.handleClipboardRequest()
    }
}
