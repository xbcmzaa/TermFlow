import Foundation
import AppKit
import TermFlowFreeRDP
import os

/// RDP 原生会话引擎（Phase 2）：包装 C shim（tfrdp_* 系列函数）。
///
/// 线程模型：C 层跑专用 RDP 线程；本类在 MainActor 上暴露状态/帧/输入/分辨率，
/// C 回调经 DispatchQueue.main 跳转（回调参数即线程边界快照）。
/// 生命周期：preparing（延迟启动）→ connecting → connected → disconnected/failed；
/// close() 幂等，disconnected/failed 回调时自动销毁引擎（Tab 关闭/App 退出/远程断线
/// 三路收敛）。
///
/// v0.28.39（首次自适应）：支持延迟启动——会话先建立（phase=.preparing），待 RDP
/// 宿主视图完成首次有效布局后，按**实际工作区尺寸**调用 start(initialSize:) 再发起
/// FreeRDP 连接，从源头消除「先按主屏估算值建桌面、再靠动态分辨率收敛」的跳变。
@MainActor
final class RDPNativeEngine: ObservableObject {
    enum Phase: Equatable {
        /// 已创建、尚未发起连接（等待宿主视图首次有效布局）
        case preparing
        case connecting
        case connected
        case disconnected
        case failed(String)
    }

    /// 连接阶段（v0.28.39）：**只由真实事件推进**，不按时间伪造进度。
    ///
    /// 事件映射（FreeRDP 3.33 实际可观测点）：
    /// - preparing：会话创建（Swift 侧，尚无 FreeRDP 事件）
    /// - securing：C 层 TFRDP_STATE_CONNECTING（freerdp_connect 开始；TCP/TLS/NLA/
    ///   MCS 由 FreeRDP 内部完成——库不暴露 TLS/NLA 分步回调，故合并为一个阶段，
    ///   不对其中子步骤打勾，如实呈现「进行中」）
    /// - desktop：C 层 TFRDP_STATE_CHANNELS_READY（首个 ChannelConnected：安全协商
    ///   完成、显示/剪贴板通道已加入）
    /// - syncing：C 层 TFRDP_STATE_CONNECTED（PostConnect：GDI 就绪、桌面尺寸确定）
    /// - ready：首帧回调（EndPaint 数据已进入暂存帧）
    enum Stage: Int, Equatable, CaseIterable {
        case preparing = 0
        case securing = 1
        case desktop = 2
        case syncing = 3
        case ready = 4

        var title: String {
            switch self {
            case .preparing: return "准备连接"
            case .securing: return "建立安全连接"
            case .desktop: return "初始化远程桌面"
            case .syncing: return "同步分辨率与画面"
            case .ready: return "连接成功"
            }
        }

        /// 该阶段内的真实工作内容（子步骤不单独打勾——避免伪造完成状态）
        var detail: String {
            switch self {
            case .preparing: return "等待工作区完成布局，按实际尺寸创建远程桌面"
            case .securing: return "TCP 连接 · TLS 握手 · NLA 身份验证（FreeRDP 统一完成）"
            case .desktop: return "安全协商完成，正在协商显示与剪贴板通道"
            case .syncing: return "远程桌面已创建，正在同步分辨率并等待首帧"
            case .ready: return "远程画面已呈现"
            }
        }
    }

    /// 连接日志行（连接界面右侧面板；只记录真实事件，不含密码等敏感信息）
    struct ConnectLogLine: Identifiable, Equatable {
        enum Level: Equatable { case info, success, failure }
        let id: Int
        let level: Level
        let text: String
        let date: Date
    }

    @Published private(set) var phase: Phase = .preparing
    @Published private(set) var desktopSize = CGSize(width: 0, height: 0)
    @Published private(set) var stage: Stage = .preparing
    @Published private(set) var connectLog: [ConnectLogLine] = []
    /// 首次连接请求的远程尺寸（start 时固定；测试观测点/状态栏诊断用）
    @Published private(set) var initialRemoteSize: CGSize?
    /// 首次连接随 Client Core Data 下发的 UI 缩放（v0.28.43：会话创建即生效）
    private var initialUIScalePercent = 100

    let config: SessionConfig

    private var engine: OpaquePointer?    // TFRDPEngine*
    private let box: Box                   // C 回调 user 上下文（引擎持有弱引用）
    var closed = false
    private var destroyed = false
    /// v0.28.39：是否已发起连接（延迟启动模式下由 start 置位）
    private(set) var started = false

    /// 延迟启动时保留的连接参数（start 前不触碰 C 层；start 后密码立即清零）
    private let username: String
    private let domain: String?
    private var password: String?
    private let fingerprint: String?
    /// v0.28.40：文件剪贴板开关（设置项，默认开启；create 后、start 前传给 C 层）
    private let fileClipboardEnabled: Bool

    /// 帧通道：RDP 线程回调 → 主线程（RDPMetalView 消费）
    var onFrameReady: (() -> Void)?
    var onDesktopResize: ((CGSize) -> Void)?
    /// 文件剪贴板（v0.28.40）：远程复制了文件 → 已挂到本机粘贴板（主线程）。
    /// 参数为顶层条目数；UI 据此提示「已在粘贴板，粘贴时下载」。
    var onFileClipboardAvailable: ((Int) -> Void)?
    /// 本地复制了文件并已通告服务器（v0.28.41）：顶层条目数 + 总字节数。
    /// RDP 文件剪贴板复制只传元数据，真正传输发生在远程粘贴时。
    var onLocalFilesCopied: ((Int, UInt64) -> Void)?
    /// 本地 → 远程文件传输进度（v0.28.41）：已发送字节 / 总字节（RDP 线程回调）。
    var onFileTransferProgress: ((UInt64, UInt64) -> Void)?

    /// 剪贴板轮询（Phase 3）：connected 期间每 0.5s 检查 NSPasteboard.changeCount，
    /// 变化（非远程写入推进的基准）→ 通告服务器格式（有文本 → CF_UNICODETEXT）。
    private var pasteboardTimer: Timer?
    private var pasteboardChangeBaseline = -1

    private var logSequence = 0
    private var lastRequestedResize: CGSize = .zero
    private var lastRequestedScale = 0

    private nonisolated static let rdpLog = Logger(subsystem: "com.termflow.mac", category: "rdp")

    /// C 字符串副本：create 后引擎内部拷贝，本副本可立即释放（返回非可选安全指针）
    private static func cStringCopy(_ s: String) -> UnsafeMutablePointer<CChar>? {
        guard let utf8 = s.cString(using: .utf8) else { return nil }
        let n = strlen(utf8) + 1
        guard let p = malloc(n) else { return nil }
        memcpy(p, utf8, n)
        return UnsafeMutableRawPointer(p).assumingMemoryBound(to: CChar.self)
    }

    /// - Parameters:
    ///   - initialSize: 初始远程桌面尺寸（延迟启动模式下仅为兜底估算，真正尺寸由
    ///     `start(initialSize:)` 决定）
    ///   - startImmediately: false = 延迟启动（v0.28.39 首次自适应；宿主视图测量后
    ///     再 start），true = 立即连接（测试/无视图场景，行为与 v0.28.38 一致）
    init(config: SessionConfig, username: String, domain: String?, password: String,
         fingerprint: String?, initialSize: CGSize, startImmediately: Bool = true,
         fileClipboardEnabled: Bool = true) {
        self.config = config
        self.username = username
        self.domain = domain
        self.password = password
        self.fingerprint = fingerprint
        self.fileClipboardEnabled = fileClipboardEnabled
        box = Box()

        if startImmediately {
            start(initialSize: initialSize)
        } else {
            phase = .preparing
            appendLog("已创建 RDP 会话，等待工作区完成布局后按实际尺寸连接…")
        }
    }

    // MARK: - 启动（延迟启动入口）

    /// 以给定远程尺寸（backing 像素）发起连接；幂等——仅首次生效。
    func start(initialSize: CGSize, uiScalePercent: Int = 100) {
        guard !started, !closed else { return }
        started = true

        let w = Int(max(200, min(8192, initialSize.width.rounded(.down))))
        let h = Int(max(150, min(8192, initialSize.height.rounded(.down))))
        let initialScale = min(max(uiScalePercent, 100), 500)
        let size = CGSize(width: CGFloat(w), height: CGFloat(h))
        initialRemoteSize = size
        initialUIScalePercent = initialScale
        phase = .connecting
        advance(to: .securing,
                log: "按工作区实际尺寸 \(w)×\(h) 发起连接")
        DiagnosticLog.info(.rdp, event: "rdp_connecting",
                           message: "RDP native engine connecting",
                           correlation: config.id,
                           fields: [.count("width", w), .count("height", h)])

        var params = TFRDPConnectionParams()
        let cHost = RDPNativeEngine.cStringCopy(config.host)
        let cUser = RDPNativeEngine.cStringCopy(username)
        let cDomain = domain.flatMap { RDPNativeEngine.cStringCopy($0) }
        let cPassword = RDPNativeEngine.cStringCopy(password ?? "")
        let cFingerprint = fingerprint.flatMap { RDPNativeEngine.cStringCopy($0) }
        defer {
            free(cHost); free(cUser); free(cDomain); free(cPassword); free(cFingerprint)
            password = nil   // 引擎内部已拷贝；Swift 侧不长期保留
        }
        params.host = UnsafePointer(cHost)
        params.username = UnsafePointer(cUser)
        // domain/fingerprint 可空：传入空串（C 层按 NULL 分支处理的字段置为 NULL 语义
        // 由值是否为空决定——安全：空串与 NULL 在 C 判空分支均不命中钉死逻辑）
        params.domain = (domain != nil) ? UnsafePointer(cDomain) : nil
        params.password = UnsafePointer(cPassword)
        params.fingerprint = (fingerprint != nil) ? UnsafePointer(cFingerprint) : nil
        params.port = UInt32(config.port)
        params.initialWidth = UInt32(w)
        params.initialHeight = UInt32(h)
        params.initialDesktopScalePercent = UInt32(initialScale)

        // v0.28.22 诊断：帧转储开关同时启用 FreeRDP 内部协议日志（WLog → 文件）
        // ——“服务器画面全黑”需看到位图编解码协商/通道连接等协议层事实
        //（须在 tfrdp_engine_create 前设置；默认关零开销）
        if ProcessInfo.processInfo.environment["TERMFLOW_RDP_FRAMEDUMP"] == "1" {
            let dir = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Desktop/termflow-rdp-dump", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            setenv("TERMFLOW_RDP_WLOG_PATH", dir.appendingPathComponent("freerdp-wlog.log").path, 1)
        }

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
            fail("FreeRDP 引擎创建失败")
            return
        }
        engine = e
        box.engine = self
        // v0.28.40：文件剪贴板开关（须在 start 前设置——通道连接时读取）
        // v0.28.41：追加本地已复制/传输进度回调
        tfrdp_engine_set_file_clipboard(e, fileClipboardEnabled,
                                        tfrdp_on_clip_files,
                                        tfrdp_on_local_files,
                                        tfrdp_on_file_progress)

        guard tfrdp_engine_start(e) else {
            tfrdp_engine_destroy(e)
            engine = nil
            box.engine = nil
            Unmanaged<Box>.fromOpaque(user).release()
            fail("FreeRDP 引擎启动失败")
            return
        }
        userPointer = user
    }

    /// C 回调上下文指针（create 成功后记录；destroy 后清零）
    private var userPointer: UnsafeMutableRawPointer?

    /// 引擎回调上下文盒（弱引用：引擎销毁后回调反查落空）
    final class Box {
        weak var engine: RDPNativeEngine?
    }

    // MARK: - 连接阶段 / 日志（真实事件驱动）

    /// 推进到指定阶段（只允许前进；重复事件不重复记录）
    private func advance(to newStage: Stage, log text: String? = nil, level: ConnectLogLine.Level = .info) {
        guard newStage.rawValue > stage.rawValue else { return }
        stage = newStage
        if let text { appendLog(text, level: level) }
    }

    private func appendLog(_ text: String, level: ConnectLogLine.Level = .info) {
        logSequence += 1
        connectLog.append(ConnectLogLine(id: logSequence, level: level, text: text, date: Date()))
        if connectLog.count > 200 {
            connectLog.removeFirst(connectLog.count - 200)
        }
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        appendLog(message, level: .failure)
        DiagnosticLog.error(.rdp, event: "rdp_connect_failed",
                            message: "RDP native engine failed to start",
                            errorCode: "engine_start_failed",
                            correlation: config.id)
    }

    // MARK: - C 回调（RDP 线程 → 跳主线程；nonisolated 防隔离断言）

    /// 从 C 函数指针调起（RDP 线程）：nonisolated 全局分发函数（不捕获 MainActor
    /// 上下文——闭包字面量在 MainActor init 里会被隔离化，在 RDP 线程调起时
    /// dispatch_assert_queue_fail trap）
    func handleState(_ state: Int32, lastError: UInt32) {
        if closed {
            // 已请求关闭（Tab 关闭/取消/应用退出）：不再更新 UI，但仍要在断线/失败
            // 回调到达时销毁 C 引擎（destroy = 线程 join）——否则资源要等 deinit
            // 才释放，关闭后仍会有后台线程/端口占用（v0.28.39 修复）。
            if state == 2 || state == 3 { destroyEngine() }
            return
        }
        switch state {
        case 0:
            // freerdp_connect 已开始：TCP / TLS / NLA / MCS 由 FreeRDP 内部推进
            if phase != .connected { phase = .connecting }
            advance(to: .securing)
        case 4:
            // 首个通道连接：安全协商已完成（真实事件，非计时）
            advance(to: .desktop, log: "安全协商完成，虚拟通道已连接")
            DiagnosticLog.notice(.rdp, event: "rdp_negotiation_completed",
                                 message: "RDP security negotiation completed",
                                 correlation: config.id)
        case 1:
            // PostConnect：GDI 就绪、桌面尺寸确定
            phase = .connected
            // v0.28.43：初始 UI 缩放随 Client Core Data 在建会话时下发，
            // 无需等 SendMonitorLayout 确认——首连即按该 DPI 渲染。
            if uiScaleRequestPending == initialUIScalePercent {
                uiScaleRequestPending = nil
            }
            uiScaleEffective = initialUIScalePercent
            if !desktopSize.equalTo(.zero) {
                appendLog("远程桌面已创建（\(Int(desktopSize.width))×\(Int(desktopSize.height))）",
                          level: .success)
            } else {
                appendLog("远程桌面已创建", level: .success)
            }
            advance(to: .syncing)
            startPasteboardPolling()
            var connectedFields: [DiagnosticField] = []
            if desktopSize.width > 0, desktopSize.height > 0 {
                connectedFields = [.count("width", Int(desktopSize.width)),
                                   .count("height", Int(desktopSize.height))]
            }
            DiagnosticLog.info(.rdp, event: "rdp_connected",
                               message: "RDP session connected",
                               correlation: config.id,
                               fields: connectedFields)
        case 2:
            closed = true
            phase = .disconnected
            appendLog("连接已断开")
            stopPasteboardPolling()
            destroyEngine()
            DiagnosticLog.notice(.rdp, event: "rdp_disconnected",
                                 message: "RDP session disconnected",
                                 correlation: config.id)
        case 3:
            closed = true
            phase = .failed(RDPNativeEngine.errorName(lastError))
            appendLog("连接失败：\(RDPNativeEngine.errorName(lastError))", level: .failure)
            stopPasteboardPolling()
            destroyEngine()
            DiagnosticLog.error(.rdp, event: "rdp_connection_failed",
                                message: "RDP connection failed",
                                errorCode: "freerdp_error",
                                correlation: config.id,
                                fields: [.count("freerdp_error_code", Int(lastError))])
        default:
            break
        }
    }

    func handleResize(_ w: Int32, _ h: Int32) {
        let size = CGSize(width: CGFloat(w), height: CGFloat(h))
        let changed = size != desktopSize
        desktopSize = size
        // v0.28.38：服务器应用布局（DESKTOP_RESIZE 回调）——确认待定的 UI 缩放已生效
        if let pending = uiScaleRequestPending {
            uiScaleEffective = pending
            uiScaleRequestPending = nil
        }
        if changed, phase == .connected {
            appendLog("远程分辨率已更新为 \(w)×\(h)")
        }
        onDesktopResize?(size)
    }

    /// 帧就绪（C：EndPaint 后已写入暂存帧）——首帧即「画面可用」的真实证据
    func handleFrameReady() {
        guard !closed else { return }
        if phase == .connected, stage.rawValue < Stage.ready.rawValue {
            advance(to: .ready, log: "首帧画面已到达，连接完成", level: .success)
        }
        onFrameReady?()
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
        DiagnosticLog.info(.rdp, event: "rdp_clipboard_text_received",
                           message: "Remote clipboard text synchronized",
                           correlation: config.id,
                           fields: [.count("characters", text.count)])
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

    /// 远程文件已挂到本机粘贴板（C 层主线程回调）：推进 changeCount 基准——
/// 否则下一轮轮询会把自己挂载的文件误判为本地复制，读取 file-url 会触发
/// provider 立即下载（阻塞主线程，用户明确要求避免）。
    func handleRemoteFilesAvailable(_ count: Int) {
        pasteboardChangeBaseline = NSPasteboard.general.changeCount
        Self.rdpLog.notice("rdp: 远程文件已在粘贴板（顶层 \(count) 项，粘贴时下载内容）")
        DiagnosticLog.info(.rdp, event: "rdp_clipboard_files_received",
                           message: "Remote files offered to clipboard",
                           correlation: config.id,
                           fields: [.count("items", count)])
        onFileClipboardAvailable?(count)
    }

    /// 本地文件已通告服务器（远程粘贴时才会实际传输）
    func handleLocalFilesCopied(_ count: Int, totalBytes: UInt64) {
        Self.rdpLog.notice("rdp: 本地文件已通告（顶层 \(count) 项，共 \(totalBytes) 字节）")
        DiagnosticLog.info(.rdp, event: "rdp_clipboard_files_advertised",
                           message: "Local files advertised to remote",
                           correlation: config.id,
                           fields: [.count("items", count),
                                    .count("total_bytes", Int(min(totalBytes, UInt64(Int.max))))])
        onLocalFilesCopied?(count, totalBytes)
    }

    /// 本地 → 远程传输进度（发送字节由 C 层按块累计）
    func handleFileTransferProgress(sent: UInt64, total: UInt64) {
        onFileTransferProgress?(sent, total)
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
        // 先泵：把远程到达的文件列表挂到本机粘贴板（NSPasteboard 只能主线程操作）。
        // offer 会改变 changeCount，回调里会推进基准，避免把自己挂载的内容误判为本地复制
        // 再去读粘贴板——那会触发 provider 立即下载（阻塞主线程）。
        tfrdp_engine_pump_main(engine)

        let pasteboard = NSPasteboard.general
        let current = pasteboard.changeCount
        guard current != pasteboardChangeBaseline else { return }
        pasteboardChangeBaseline = current

        // 只查类型不读数据：读 file-url 会触发我们的惰性 provider 立刻下载远程文件
        let hasFiles = pasteboard.types?.contains(.fileURL) == true
        if hasFiles {
            let count = tfrdp_engine_refresh_local_files(engine, false)
            if count > 0 {
                Self.rdpLog.notice("rdp: 本地文件已通告服务器（顶层 \(count) 项，粘贴时传输内容）")
            } else {
                // 文件无法表示（超长名等）或读取失败：退化为纯文本通告
                let hasText = (pasteboard.string(forType: .string)?.isEmpty == false)
                tfrdp_engine_notify_clipboard_changed(engine, hasText)
            }
            return
        }

        let hasText = (pasteboard.string(forType: .string)?.isEmpty == false)
        tfrdp_engine_notify_clipboard_changed(engine, hasText)
        if hasText { Self.rdpLog.notice("rdp: 本地剪贴板变化已通告服务器（含文本）") }
        if hasText {
            DiagnosticLog.info(.rdp, event: "rdp_clipboard_text_advertised",
                               message: "Local clipboard text advertised",
                               correlation: config.id)
        }
    }

    /// 测试桥：直接通告服务器格式列表（cliprdr 未协商/引擎已销毁均为 C 层安全
    /// no-op——覆盖 pollPasteboard 相同调用路径）
    func debugNotifyClipboardChanged(hasText: Bool) {
        tfrdp_engine_notify_clipboard_changed(engine, hasText)
    }

    /// FreeRDP 错误码 → 用户可读分类（ERRCONNECT = 0x00020000 | 基础码）。
    static func errorName(_ code: UInt32) -> String {
        switch code {
        case 0x00020004, 0x00020005: return "无法解析服务器地址（DNS）"
        case 0x00020006: return "无法连接服务器（网络/端口）"
        case 0x00020007: return "MCS 连接失败（协议协商）"
        case 0x00020008: return "TLS 连接失败（证书或加密协商）"
        case 0x00020009: return "身份验证失败"
        case 0x0002000A: return "权限不足（会话被拒绝）"
        case 0x0002000B: return "连接已取消"
        case 0x0002000C: return "安全协商失败（TLS/证书）"
        case 0x0002000D: return "传输层连接中断"
        case 0x0002000E, 0x0002000F: return "密码已过期，需要在服务器上修改"
        case 0x00020010: return "客户端已被吊销访问权限"
        case 0x00020011: return "无法联系域控制器（KDC）"
        case 0x00020012: return "账户已被禁用"
        case 0x00020013: return "密码必须修改后才能登录"
        case 0x00020014: return "登录失败（用户名/密码/域不正确）"
        case 0x00020015: return "密码不正确"
        case 0x00020016: return "访问被拒绝"
        case 0x00020017: return "账户登录限制（时间/设备）"
        case 0x00020018: return "账户已被锁定"
        case 0x00020019: return "账户已过期"
        case 0x0002001A: return "不允许此登录类型"
        case 0x0002001B: return "缺少凭据"
        case 0x0002001C: return "远程桌面激活超时（服务器繁忙）"
        case 0x0002001D: return "服务器正在启动，请稍后重试"
        default: return "连接失败（错误码 0x\(String(code, radix: 16))）"
        }
    }

    // MARK: - 生命周期（主线程）

    /// 用户关闭 Tab / App 退出：请求优雅断开。disconnected 回调后销毁引擎；
    /// 若回调迟迟不到，deinit 兜底 destroy（C 层 join 保证线程退出）。
    func close() {
        guard !closed else { return }
        closed = true
        stopPasteboardPolling()
        if !started {
            // 尚未发起连接（准备阶段取消）：无 C 引擎可收尾
            phase = .disconnected
            appendLog("连接已取消")
            return
        }
        guard let engine else { return }
        tfrdp_engine_request_disconnect(engine)
        // disconnected 回调将触发 destroyEngine；远程悬挂时 deinit 兜底。
    }

    private func destroyEngine() {
        guard !destroyed, let engine else { return }
        // destroy 内含 requestDisconnect + pthread_join：返回后线程确已退出。
        // 先置 destroyed 会让 debugIsTornDown 过早为真（测试等待失效），故后置。
        tfrdp_engine_destroy(engine)
        destroyed = true
        self.engine = nil
        if let p = userPointer {
            Unmanaged<Box>.fromOpaque(p).release()
            userPointer = nil
        }
        boxReleasedFlag = true
    }

    private var boxReleasedFlag = false

    /// 测试观测点：C 引擎是否已销毁（RDP 线程已 join）。FreeRDP 全局初始化非
    /// 并发安全——逐引擎测试需等待上一个引擎真正收尾后再建下一个。
    var debugIsTornDown: Bool { destroyed }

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

    /// 视图（重新）挂载时请求一次重绘：暂存帧仍保有最近画面，新视图据此重建纹理。
    /// 独立窗口 ↔ 工作区切换不重连、不依赖服务器发新帧（v0.28.39）。
    func requestRepaint() {
        guard phase == .connected else { return }
        onFrameReady?()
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

    /// 修饰键 scancode 直发（映射层已决定目标键：⌘→Ctrl / ⌘→Win / Shift 左右等）
    func sendKey(down: Bool, scancode: RDPKeymap.Scancode) {
        debugScancodeKeyEvents += 1
        guard let engine else { return }
        tfrdp_engine_send_key(engine, down, scancode.code, scancode.extended)
    }

    /// 发送 Ctrl+Alt+Delete（Secure Attention Sequence）。
    /// 使用 scancode 直发，不依赖本地修饰键状态；Delete 使用扩展键 0x53。
    func sendCtrlAltDelete() {
        let ctrl = RDPKeymap.Scancode(0x1D)
        let alt = RDPKeymap.Scancode(0x38)
        let delete = RDPKeymap.Scancode(0x53, true)
        sendKey(down: true, scancode: ctrl)
        sendKey(down: true, scancode: alt)
        sendKey(down: true, scancode: delete)
        sendKey(down: false, scancode: delete)
        sendKey(down: false, scancode: alt)
        sendKey(down: false, scancode: ctrl)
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

    func requestResize(_ size: CGSize, uiScalePercent: Int, force: Bool = false) {
        guard let engine else { return }
        let clampedScale = min(max(uiScalePercent, 100), 500)
        let clampedSize = CGSize(width: max(200, min(8192, Int(size.width))),
                                 height: max(150, min(8192, Int(size.height))))
        // 日志去重：只在目标变化时记录（C 层负责 500ms 静默去抖 + 发送去重）
        if clampedSize != lastRequestedResize || clampedScale != lastRequestedScale {
            appendLog("请求远程分辨率 \(Int(clampedSize.width))×\(Int(clampedSize.height))"
                      + "（UI 缩放 \(clampedScale)%）")
            lastRequestedResize = clampedSize
            lastRequestedScale = clampedScale
        }
        uiScaleRequestPending = clampedScale
        tfrdp_engine_request_resize_ex(engine,
                                        Int32(clampedSize.width),
                                        Int32(clampedSize.height),
                                        UInt32(clampedScale),
                                        force)
    }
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
        target.handleFrameReady()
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
private let tfrdpLog = os.Logger(subsystem: "com.termflow.mac", category: "rdp")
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

// MARK: - 文件剪贴板回调（v0.28.40；C 层已在主线程调用）

private func tfrdp_on_clip_files(_ user: UnsafeMutableRawPointer?, _ count: Int32) {
    guard let user,
          let target = Unmanaged<RDPNativeEngine.Box>.fromOpaque(user)
              .takeUnretainedValue().engine else { return }
    Task { @MainActor in
        guard !target.closed else { return }
        target.handleRemoteFilesAvailable(Int(count))
    }
}

private func tfrdp_on_local_files(_ user: UnsafeMutableRawPointer?, _ count: Int32,
                                  _ totalBytes: UInt64) {
    guard let user,
          let target = Unmanaged<RDPNativeEngine.Box>.fromOpaque(user)
              .takeUnretainedValue().engine else { return }
    Task { @MainActor in
        guard !target.closed else { return }
        target.handleLocalFilesCopied(Int(count), totalBytes: totalBytes)
    }
}

private func tfrdp_on_file_progress(_ user: UnsafeMutableRawPointer?, _ sentBytes: UInt64,
                                    _ totalBytes: UInt64) {
    guard let user,
          let target = Unmanaged<RDPNativeEngine.Box>.fromOpaque(user)
              .takeUnretainedValue().engine else { return }
    Task { @MainActor in
        guard !target.closed else { return }
        target.handleFileTransferProgress(sent: sentBytes, total: totalBytes)
    }
}