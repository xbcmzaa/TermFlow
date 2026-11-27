import AppKit
import Foundation
import os

/// RDP 会话启动器：委托 FreeRDP（Apache-2.0）的 SDL 客户端。
///
/// v0.28.10（P0 安全整改）：
/// - **命令行明文密码移除**：`/p:` → stdin 管道（进程参数对 ps 不可见）
/// - **无条件证书信任移除**：`/cert:ignore` → 证书策略由 TermFlow 显式决策
/// - **stderr 管道捕获 + 退出分类**：凭据被拒/安全协商/连接失败/正常/取消
///
/// v0.28.13（P2 认证兼容性）：
/// - **probe 模式（凭据确定性验证 + 证书收割）**：`+auth-only /from-stdin:force`
///   + 全新临时 XDG + 无头（SDL_VIDEODRIVER=dummy）。机制（全部源码实证）：
///   · cmdline.c:6039-6051——`:force` 在命令行解析期读 stdin 一行写入 settings
///     FreeRDP_Password（auth-only 的 pre_connect 密码检查由此通过，密码仍不进 argv）
///   · nla.c:318-337——settings 同时有 Username+Password 时 PromptPassword=FALSE，
///     认证回调不触发，身份直接取自 settings——probe 全程无窗、结果即凭据真伪
///   · tls.c:1774-2090——`/cert:tofu` + 全新临时 XDG：未信任证书在 TLS 阶段首用
///     即写 PEM（认证失败也先写）→ 探针结束后从临时 store 收割证书
///   · PEM 缺失 ⇒ 证书经系统信任链验证通过（tls.c:1881，未写 store）——免证书卡
/// - **session 模式证书钉死**：已信任指纹 → `/cert:fingerprint:sha256:<fp>,deny`
///   （tls.c:1812 is_accepted_fingerprint 在 deny 之前判定，命中穿透）；
///   无钉指纹（系统信任证书）→ `/cert:deny`（未信任证书被干净拒绝，无英文窗）
/// - **FREERDP_ASKPASS 通道**（session 模式）：RDPAskpassServer（UDS）承载运行中
///   凭据请求；stdin 管道保留为兜底（helper 失败时 freerdp 自动回落，belt-and-suspenders）
/// - **TERMFLOW_RDP_LEGACY=1 回退开关**：恢复 P0 行为（/cert:tofu + 无 askpass +
///   跳过 probe）——「原 SDL 方案回退」验收项
@MainActor
final class RDPLauncher {
    let config: SessionConfig
    /// 测试注入：覆盖引擎路径（默认走 executableURL 探测；/bin/cat 等替身可验证
    /// stdin 管道接线而不触发真实连接）
    private let injectedExecutableURL: URL?
    private var process: Process?

    /// 最近一次进程退出分类（错误展示数据源）
    private(set) var lastOutcome: RDPConnectionOutcome?
    /// 分类依据的关键 stderr 行（截尾 3 行；不含密码——FreeRDP 日志不回显凭据）
    private(set) var lastErrorLines: [String] = []
    /// 最近一次启动的实际子进程参数（诊断/测试：证明 argv 无密码）
    private(set) var lastLaunchArguments: [String] = []
    /// 最近一次启动的 RDP 相关环境变量（测试断言 askpass/XDG/无头接线；不含机密）
    private(set) var lastLaunchEnvironment: [String: String] = [:]
    /// P2：运行中凭据请求服务器（session 模式创建；生命周期与子进程绑定，
    /// terminate/退出时自动 stop）。AppState 经 askpassServer?.onReauthRequest 接
    /// 原生重认证卡
    private(set) var askpassServer: RDPAskpassServer?

    /// P1：退出分类回调（MainActor；AppState 编排原生认证卡：凭据被拒→弹卡重试）。
    /// 在终止处理 Task 内与 lastOutcome 同帧调用，保证调用方读到的是最终态
    var onOutcome: (@MainActor (RDPConnectionOutcome) -> Void)?

    /// v0.28.17：会话建立宽限（秒）——session 运行 ≥ 此时长后的结束不再作为失败上报
    /// （关窗/断开/服务器断开均属已建立会话的生命周期；上游退出码随服务器响应
    /// 形态漂移，与“连接失败”同码异义，白名单无法全覆盖——真机实证：关窗退出码
    /// 145 落 connectFailed 弹“无法连接”卡。probe 不适用：探针失败发生在秒级）。
    /// 实例属性便于测试覆盖（避免跨测试竞争）
    var sessionEstablishedGrace: TimeInterval = 30
    /// 本次启动时刻（宽限计时基准）
    private var launchedAt: Date?

    /// 分类日志（os.Logger public 插值——NSLog 的动态串在 unified log 被 <private>
    /// 遮蔽，真机两次 log show 均不可见，排障断粮；改用显式 public 标记）
    private static let rdpLog = Logger(subsystem: "com.termflow.mac", category: "rdp")

    init(config: SessionConfig, executableURL: URL? = nil) {
        self.config = config
        self.injectedExecutableURL = executableURL
    }

    // MARK: 启动模式（P2）

    enum LaunchMode: Equatable {
        /// 探针：凭据验证 + 证书收割（一次性；无头、临时 XDG、全程无窗）
        case probe
        /// 真实会话：askpass 通道 + stdin 兜底；pinned 非空则指纹钉死证书
        case session(pinnedFingerprintSHA256: String?)
    }

    /// 探针结果（runProbe 产出）：凭据验证结论 + 收割的证书 PEM（可 nil = 系统信任）
    struct ProbeResult: Equatable {
        let outcome: RDPConnectionOutcome
        let harvestedPEM: Data?
        let stderrTail: [String]
    }

    // MARK: 引擎探测

    /// 候选路径：内置 → 可执行文件同目录（debug 裸二进制实验形态）→ Homebrew(arm64)
    /// → Homebrew(intel) → 系统 PATH
    static var executableURL: URL? {
        var candidates: [String] = []
        if let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("freerdp/sdl-freerdp") {
            candidates.append(bundled.path)
        }
        // debug 裸二进制（.build/…/Debug/TermFlow）：Bundle.resourceURL 指向可执行目录，
        // 无 freerdp 子目录——补"可执行文件同目录"候选，实验时把 Vendor 引擎拷入
        // <exeDir>/freerdp/ 即可复现打包版内嵌链路（打包版 .app 下此路径不命中，无影响）
        if let exeSibling = Bundle.main.executableURL?.deletingLastPathComponent()
            .appendingPathComponent("freerdp/sdl-freerdp") {
            candidates.append(exeSibling.path)
        }
        candidates.append(contentsOf: [
            "/opt/homebrew/opt/freerdp/bin/sdl-freerdp",
            "/opt/homebrew/bin/sdl-freerdp",
            "/usr/local/opt/freerdp/bin/sdl-freerdp",
            "/usr/local/bin/sdl-freerdp",
            "/usr/bin/sdl-freerdp"
        ])
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    static var isEngineAvailable: Bool { executableURL != nil }

    static let installCommand = "brew install freerdp"

    /// 子进程 XDG 配置根（P0：TOFU 存储钉死 <此目录>/freerdp/server/<host>_<port>.pem）
    static var rdpConfigHome: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("TermFlow/rdp", isDirectory: true)
    }

    /// P2 回退开关：TERMFLOW_RDP_LEGACY=1 → 恢复 P0 行为（tofu + 无 askpass + 跳过 probe）
    static var isLegacyModeEnabled: Bool {
        ProcessInfo.processInfo.environment["TERMFLOW_RDP_LEGACY"] == "1"
    }

    // MARK: 启动

    /// 启动子进程；返回错误信息（nil 表示已启动）。
    ///
    /// - Parameter password: 密码——probe/session 两种模式均经 stdin 管道传递，
    ///   **绝不进入命令行参数**（probe 由 `:force` 解析期读取；session 由
    ///   askpass/认证回调读取）
    @discardableResult
    func launch(password: String, mode: LaunchMode = .session(pinnedFingerprintSHA256: nil)) -> String? {
        guard let executable = injectedExecutableURL ?? Self.executableURL else {
            DiagnosticLog.warning(.rdp, event: "rdp_engine_missing",
                                  message: "FreeRDP engine not found",
                                  errorCode: "engine_missing",
                                  correlation: config.id)
            return "未检测到 FreeRDP 引擎"
        }
        if let process, process.isRunning {
            process.terminate()
            self.process = nil
        }

        let legacy = Self.isLegacyModeEnabled && mode != .probe
        DiagnosticLog.info(.rdp, event: "rdp_launch_started",
                           message: "RDP launch started",
                           correlation: config.id,
                           fields: [.publicValue("mode", mode == .probe ? "probe" : "session"),
                                    .publicValue("legacy", legacy ? "true" : "false")])
        let process = Process()
        process.executableURL = executable
        switch mode {
        case .probe:
            process.arguments = Self.probeArguments(for: config)
        case .session(let pinned):
            process.arguments = Self.sessionArguments(for: config,
                                                       pinnedFingerprintSHA256: pinned,
                                                       legacy: legacy)
        }
        lastLaunchArguments = process.arguments ?? []

        // 密码通道：stdin 管道（probe：`:force` 解析期读取；session：askpass 失败兜底）
        let stdinPipe = Pipe()
        process.standardInput = stdinPipe
        // 错误通道：stderr 管道（退出分类数据源；FreeRDP WLog 不输出凭据明文）
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = FileHandle.nullDevice

        var env = ProcessInfo.processInfo.environment
        let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/homebrew/opt/freerdp/bin"]
        env["PATH"] = (extraPaths + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")

        switch mode {
        case .probe:
            // 无头 + 全新临时 XDG（TOFU 首用必写 PEM = 收割点；复用旧目录会命中
            // 既有指纹 match==0 临时接受而不落盘）
            env["SDL_VIDEODRIVER"] = "dummy"
            probeXDGHome = Self.makeTempProbeXDG()
            env["XDG_CONFIG_HOME"] = probeXDGHome
        case .session:
            // P0：TOFU/证书存储位置钉死（legacy 模式使用；fingerprint/deny 模式不写）；
            // v0.28.15：连接前确保存储树存在（幂等——真机实证缺树时 tofu 首用 TLS 即 abort）
            Self.ensureCertificateStoreTree(at: Self.rdpConfigHome)
            env["XDG_CONFIG_HOME"] = Self.rdpConfigHome.path
            // P2：FREERDP_ASKPASS 通道（legacy 模式不接——严格 P0 行为）
            if !legacy, let appBinary = Bundle.main.executableURL?.path {
                let server = try? RDPAskpassServer(firstPassword: password)
                if let server {
                    askpassServer = server
                    env["FREERDP_ASKPASS"] = Self.askpassEnvironmentValue(
                        socketPath: server.socketPath,
                        executablePath: appBinary
                    )
                }
            }
        }
        // 记录 RDP 相关环境（测试断言；无机密值）
        lastLaunchEnvironment = [
            "XDG_CONFIG_HOME": env["XDG_CONFIG_HOME"] ?? "",
            "SDL_VIDEODRIVER": env["SDL_VIDEODRIVER"] ?? "",
            "FREERDP_ASKPASS": env["FREERDP_ASKPASS"] ?? "",
        ]
        process.environment = env

        // stderr 连续读取（避免管道缓冲写满阻塞子进程）+ 环形缓冲（尾部 400 行）
        let capture = ProcessOutputCapture(limit: 400)
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: data, encoding: .utf8) {
                capture.append(text)
            }
        }

        // v0.28.17：记录启动时刻（会话建立宽限计时基准）
        launchedAt = Date()

        do {
            try process.run()
        } catch {
            cleanupProbeTemp()
            askpassServer?.stop()
            askpassServer = nil
            DiagnosticLog.error(.rdp, event: "rdp_launch_failed",
                                message: "FreeRDP process launch failed",
                                errorCode: "process_start_failed",
                                correlation: config.id)
            return "无法启动 FreeRDP：\(error.localizedDescription)"
        }
        self.process = process

        // 凭据写入 stdin：一行密码 + EOF
        // · probe：`/from-stdin:force` 在解析期消费（空行 = 空密码照常送达）
        // · session：askpass 失败时认证回调消费（belt-and-suspenders 兜底）
        try? stdinPipe.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8))
        try? stdinPipe.fileHandleForWriting.close()

        // P2：askpass 服务器随子进程就绪（freerdp NLA 回调时回连）
        askpassServer?.start()

        // 退出分类（terminationHandler 后台线程 → 切主线程落状态）
        let isProbe = mode == .probe
        let diagnosticSessionID = config.id
        let diagnosticLaunchTime = launchedAt ?? Date()
        process.terminationHandler = { [weak self] finished in
            let lines = capture.snapshot
            let outcome = Self.classify(terminationReason: finished.terminationReason,
                                        exitStatus: finished.terminationStatus,
                                        stderrLines: lines,
                                        isProbe: isProbe)
            let errorLines = Self.errorDetail(from: lines)
            let diagnosticDuration = Date().timeIntervalSince(diagnosticLaunchTime)
            DiagnosticLog.log(isProbe ? .info : .notice,
                              module: .rdp,
                              event: isProbe ? "rdp_probe_ended" : "rdp_session_ended",
                              message: isProbe ? "RDP probe ended" : "RDP session ended",
                              errorCode: nil,
                              correlation: diagnosticSessionID,
                              fields: [.publicValue("outcome", Self.diagnosticOutcomeToken(outcome)),
                                       .publicValue("duration_seconds", String(format: "%.1f", diagnosticDuration))])
            Task { @MainActor in
                guard let self else { return }
                // probe：收割 PEM → 清理临时目录 → 唤醒 runProbe
                var harvested: Data?
                if isProbe {
                    harvested = self.harvestProbePEM()
                    self.cleanupProbeTemp()
                }
                let finalOutcome = (isProbe && self.probeTimedOut) ? .connectFailed : outcome
                self.probeTimedOut = false
                self.lastOutcome = finalOutcome
                self.lastErrorLines = errorLines
                self.askpassServer?.stop()
                self.askpassServer = nil
                // v0.28.17：会话建立宽限——session 运行 ≥ 宽限后的结束不再上报失败
                //（关窗/断开/服务器断开均属生命周期；lastOutcome 保留真实分类供诊断，
                // 上报路径收 exitedCleanly 编排方静默；连接失败均在秒级发生，不受影响）
                let duration = self.launchedAt.map { Date().timeIntervalSince($0) } ?? 0
                let established = !isProbe && duration >= self.sessionEstablishedGrace
                // 分类日志：os.Logger public 插值（含 reason/status/时长——v0.28.16
                // 真机弹卡后统一日志不可见，本次补齐观测；不回放 stderr 原文，纵深防御）
                Self.rdpLog.notice("会话 \(self.config.id.uuidString, privacy: .public) 退出分类=\(String(describing: finalOutcome), privacy: .public)（\(isProbe ? "probe" : "session", privacy: .public)）reason=\(String(describing: finished.terminationReason), privacy: .public) status=\(finished.terminationStatus, privacy: .public) 时长=\(String(format: "%.1f", duration), privacy: .public)s\(established ? " 已建立会话结束→不上报失败" : "", privacy: .public)")
                if isProbe, let cont = self.probeContinuation {
                    self.probeContinuation = nil
                    cont.resume(returning: ProbeResult(
                        outcome: finalOutcome,
                        harvestedPEM: harvested,
                        stderrTail: Array(lines.suffix(10))
                    ))
                }
                // session 模式：通知编排方（AppState → 原生认证卡错误展示/重试）；
                // 已建立会话的结束收 exitedCleanly（编排方 guard 静默，不弹失败卡）
                if !isProbe {
                    self.onOutcome?(established ? .exitedCleanly : finalOutcome)
                }
            }
        }
        return nil
    }

    // MARK: probe 异步运行

    /// 运行一次性探针：await 进程退出（超时自动终止并归类 connectFailed）。
    /// 调用方（认证卡「连接中」态）期间可经 terminate() 取消 → outcome == .cancelled
    func runProbe(password: String, timeout: TimeInterval = 20) async -> ProbeResult {
        if let error = launch(password: password, mode: .probe) {
            return ProbeResult(outcome: .connectFailed, harvestedPEM: nil, stderrTail: [error])
        }
        let watchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled, let self, self.isRunning else { return }
            self.probeTimedOut = true
            self.terminate()
        }
        let result = await withCheckedContinuation { (cont: CheckedContinuation<ProbeResult, Never>) in
            probeContinuation = cont
        }
        watchdog.cancel()
        return result
    }

    func terminate() {
        if let process, process.isRunning {
            process.terminate()
        }
        process = nil
        askpassServer?.stop()
        askpassServer = nil
    }

    var isRunning: Bool { process?.isRunning ?? false }

    // MARK: probe 内部状态（MainActor）

    private var probeXDGHome: String?
    private var probeContinuation: CheckedContinuation<ProbeResult, Never>?
    private var probeTimedOut = false

    /// 确保证书存储目录树存在（幂等）：`<root>/freerdp/server`（0700）。
    ///
    /// 真机整合验证实证（192.0.2.10，FreeRDP 3.33.0）：`/cert:tofu` 首用要求
    /// freerdp/server 子树已存在——缺树时 PEM 写不进/读不回，TLS 阶段即
    /// abort（certificate not trusted, ERRCONNECT_TLS_CONNECT_FAILED），
    /// 探针永远连不上真实服务器；预建树后首用即写 PEM 并放行到 NLA。
    /// 产品真连路径（rdpConfigHome）历史上从未由代码建树（App Support 下现存
    /// 树为手工产物），同样纳入本函数保障。
    static func ensureCertificateStoreTree(at root: URL) {
        let store = root.appendingPathComponent("freerdp/server", isDirectory: true)
        try? FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        // 0700：目录下存服务器证书材料（与 P0 钉死存储 0700/0600 权限规范一致）
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: root.path)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: store.path)
    }

    private static func makeTempProbeXDG() -> String {
        let template = NSTemporaryDirectory() + "tfrdp-probe-XXXXXX"
        var bytes = Array(template.utf8CString)
        let root: String
        if mkdtemp(&bytes) != nil {
            root = String(cString: bytes)
        } else {
            root = NSTemporaryDirectory() + "tfrdp-probe-fallback-\(UUID().uuidString)"
            try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        }
        // v0.28.15 修复：预建 freerdp/server 树（见 ensureCertificateStoreTree 文档）
        ensureCertificateStoreTree(at: URL(fileURLWithPath: root, isDirectory: true))
        return root
    }

    /// 收割探针写入的服务器证书 PEM（临时 XDG 下 TOFU 首用即写；缺失 = 系统信任）
    private func harvestProbePEM() -> Data? {
        guard let xdg = probeXDGHome else { return nil }
        let port = config.port == 0 ? 3389 : config.port
        let pemPath = xdg + "/freerdp/server/\(config.host)_\(port).pem"
        return try? Data(contentsOf: URL(fileURLWithPath: pemPath))
    }

    private func cleanupProbeTemp() {
        if let xdg = probeXDGHome {
            try? FileManager.default.removeItem(atPath: xdg)
            probeXDGHome = nil
        }
    }

    // MARK: 参数拼装

    /// 真实会话参数（P2：证书策略按钉死指纹/回退开关三态）
    static func sessionArguments(for config: SessionConfig,
                                 pinnedFingerprintSHA256: String?,
                                 legacy: Bool) -> [String] {
        var args: [String] = []

        let host = config.host
        let port = config.port == 0 ? 3389 : config.port
        args.append(port == 3389 ? "/v:\(host)" : "/v:\(host):\(port)")

        // 用户名/域非机密（连接配置的一部分，界面本就可见）→ 仍走命令行
        if !config.username.isEmpty {
            args.append("/u:\(config.username)")
        }
        if !config.protoSettings.domain.isEmpty {
            args.append("/d:\(config.protoSettings.domain)")
        }
        // P0 安全整改：/p:<明文密码> 移除——密码经 stdin 传递（askpass 通道 + 兜底）
        args.append("/from-stdin")

        switch config.protoSettings.resolution {
        case "1280x720":
            args += ["/w:1280", "/h:720"]
        case "1920x1080":
            args += ["/w:1920", "/h:1080"]
        case "2560x1440":
            args += ["/w:2560", "/h:1440"]
        case "3840x2160":
            args += ["/w:3840", "/h:2160"]
        default:
            // 自适应：远桌面随窗口变化
            args.append("/dynamic-resolution")
        }

        let depth = [8, 15, 16, 24, 32].contains(config.protoSettings.colorDepth)
            ? config.protoSettings.colorDepth : 32
        args.append("/bpp:\(depth)")

        // P2 证书策略三态（替代 P0 过渡的 /cert:tofu）：
        // · legacy：TERMFLOW_RDP_LEGACY=1 回退（P0 行为，验收表「原 SDL 方案回退」）
        // · 钉死指纹：/cert:fingerprint:sha256:<hex>,deny——命中穿透 deny 静默放行
        //   （tls.c:1812 is_accepted_fingerprint 在 deny 之前）；未命中干净拒绝
        // · 无钉指纹（探针判定系统信任证书）：/cert:deny——未信任证书被干净
        //   拒绝，无英文证书窗
        if legacy {
            args.append("/cert:tofu")
        } else if let fp = pinnedFingerprintSHA256, !fp.isEmpty {
            args.append("/cert:fingerprint:sha256:\(fp.lowercased()),deny")
        } else {
            args.append("/cert:deny")
        }
        args.append("/clipboard")
        args.append("+auto-reconnect")
        // P1：关闭 SDL 连接进度/错误窗（英文）——加载与错误反馈由 TermFlow 原生
        // 认证卡接管；凭据经 askpass/stdin 提供，SDL 认证窗本就不触发
        args.append("-sdl-connection-dialog")

        return args
    }

    /// 兼容入口（P0/P1 测试沿用）：默认非 legacy、无钉指纹 → /cert:deny
    static func arguments(for config: SessionConfig) -> [String] {
        sessionArguments(for: config, pinnedFingerprintSHA256: nil, legacy: false)
    }

    /// 探针参数：凭据确定性验证 + 证书收割（无分辨率/剪贴板/重连——auth-only 不需要）
    static func probeArguments(for config: SessionConfig) -> [String] {
        var args: [String] = []
        let port = config.port == 0 ? 3389 : config.port
        args.append(port == 3389 ? "/v:\(config.host)" : "/v:\(config.host):\(port)")
        if !config.username.isEmpty {
            args.append("/u:\(config.username)")
        }
        if !config.protoSettings.domain.isEmpty {
            args.append("/d:\(config.protoSettings.domain)")
        }
        // 密码经 stdin（解析期读取，密码不进 argv）；auth-only 要求 settings 有密码
        // （sdl_context.cpp:226 pre_connect 检查）——`:force` 正是为此存在
        args.append("/from-stdin:force")
        args.append("+auth-only")
        // 全新临时 XDG 下 TOFU 首用即写 PEM（tls.c:1938-1942）= 证书收割点
        args.append("/cert:tofu")
        args.append("-sdl-connection-dialog")
        // INFO 级诊断行（"Authentication only, exit status ..."，sdl_context.cpp:662）
        args.append("/log-level:INFO")
        return args
    }

    /// FREERDP_ASKPASS 环境值（FreeRDP 以 popen 执行：<本值> 'FreeRDP authentication
    /// \n<prompt>'；本值即 TermFlow 自身 helper 形态命令行，路径含空格安全）
    static func askpassEnvironmentValue(socketPath: String, executablePath: String) -> String {
        "\"\(executablePath)\" --askpass --socket \"\(socketPath)\""
    }

    // MARK: 退出分类

    /// 按 FreeRDP 3.33.0 退出码 + WLog 标记分类（实证数据见 P0 报告）。
    ///
    /// 纪律（需求红线 5）：只认凭据专属错误码——不把未分类失败归因为"密码错误"；
    /// 证书首连的 TOFU 模板告警（"HOST IDENTIFICATION HAS CHANGED" 等）是正常
    /// 路径输出，不作为失败依据。
    ///
    /// 退出码语义（FreeRDP 3.33.0 源码实证，client/SDL/SDL3/sdl_utils.hpp 枚举 +
    /// sdl_utils.cpp 映射表 + sdl_freerdp.cpp main 收尾）：
    /// · auth-only 探针成功 → `sdl::error::SUCCESS==0`，main 仅在 exitCode()!=0 时
    ///   覆盖 rc，故进程以 `sdl_run` 正常收尾的 rc=**1** 退出——**不能只认 exit==0**；
    ///   成功判据改用 SDL 客户端 thread_connect 的 WLOG_ERROR 标记行
    ///   "Authentication only, ERRCONNECT_SUCCESS [0x00000000]"（先于任何收尾必达；
    ///   cleanup 的 INFO 行在 Homebrew 构建中实证被过滤，不可依赖）
    /// · 真连会话正常结束同为非零枚举退出码：本地关窗/干净断开=1（error_info==0）、
    ///   用户注销=11（ERRINFO_LOGOFF_BY_USER）、LOGOFF=2（上游 XP 特例）、
    ///   **关窗中止=145（CONNECT_CANCELLED）**——真机实证 v0.28.16 后关窗仍弹
    ///   "无法连接"卡的根因：abort 使 LastError=ERRCONNECT_CONNECT_CANCELLED，
    ///   client.c auto_reconnect 判 "Connection aborted by user" 返回 FALSE，
    ///   thread_run error_info==0 → exit_code=errorToExitCode(…)=145，v0.28.16
    ///   白名单为保探针语义刻意排除 145 → 会话关窗落 connectFailed。
    ///   **同码异义**：145 对 probe=中止未验证（须失败），对 session=用户关窗（须
    ///   静默）——故按 isProbe 区分白名单（145 属上游 cleanup"不弹错误窗"良性集合）
    /// （nonisolated 纯函数：terminationHandler 后台线程直接调用，无状态）
    nonisolated static func classify(terminationReason: Process.TerminationReason,
                         exitStatus: Int32,
                         stderrLines: [String],
                         isProbe: Bool = true) -> RDPConnectionOutcome {
        // 被我方 terminate()（SIGTERM）= 用户取消/复用清理，非错误
        if terminationReason == .uncaughtSignal && exitStatus == SIGTERM {
            return .cancelled
        }
        let joined = stderrLines.joined(separator: "\n")
        // auth-only 成功标记（thread_connect auth-only 分支对最终 last_error 的定论行，
        // 成功时 code==0 → ERRCONNECT_SUCCESS；错误密码路径实证为 ERRCONNECT_LOGON_FAILURE；
        // 探针成功若遇 abort 时序竞态退出 145，本行先于 abort 必达仍保成功判定）
        if joined.contains("Authentication only, ERRCONNECT_SUCCESS") {
            return .exitedCleanly
        }
        if terminationReason == .exit {
            if exitStatus == 0 {
                return .exitedCleanly
            }
            if isProbe {
                // 探针：退出码 1 = exitCode()==SUCCESS(0) 经 main rc=1 退出（成功形态）
                if exitStatus == 1 { return .exitedCleanly }
            } else {
                // 会话良性结束白名单（sdl::error 枚举，与上游 cleanup 不弹错误窗
                // 集合一致）：DISCONNECT=1 / LOGOFF=2 / DISCONNECT_BY_USER=11 /
                // CONNECT_CANCELLED=145（关窗中止）；145 对探针须保持失败语义
                if exitStatus == 1 || exitStatus == 2 || exitStatus == 11 || exitStatus == 145 {
                    return .exitedCleanly
                }
            }
        }
        // 凭据被拒（FreeRDP error.h 凭据专属码 + NLA 失败实证标记）
        let credentialMarkers = [
            "ERRCONNECT_LOGON_FAILURE",            // 0x20014：NLA 登录失败（实测 192.0.2.10 错误密码）
            "ERRCONNECT_AUTHENTICATION_FAILED",    // 0x00000009
            "ERRCONNECT_PASSWORD_EXPIRED",         // 0x0000000E
            "ERRCONNECT_PASSWORD_CERTAINLY_EXPIRED", // 0x0000000F
            "ERRCONNECT_INSUFFICIENT_PRIVILEGES",  // 0x0000000A
            "ERRCONNECT_CLIENT_REVOKED",           // 0x00000010
        ]
        if credentialMarkers.contains(where: { joined.contains($0) }) {
            return .credentialsRejected
        }
        // TLS / 安全协商失败（证书类问题的主要落点；具体原因 P1 细分）
        let securityMarkers = [
            "ERRCONNECT_TLS_CONNECT_FAILED",       // 0x00000008
            "ERRCONNECT_SECURITY_NEGO_CONNECT_FAILED", // 0x0000000C
        ]
        if securityMarkers.contains(where: { joined.contains($0) }) {
            return .securityNegotiationFailed
        }
        return .connectFailed
    }

    /// 退出分类的稳定诊断标识（不包含任何错误原文）。
    nonisolated static func diagnosticOutcomeToken(_ outcome: RDPConnectionOutcome) -> String {
        switch outcome {
        case .exitedCleanly: return "exited_cleanly"
        case .credentialsRejected: return "credentials_rejected"
        case .securityNegotiationFailed: return "security_negotiation_failed"
        case .connectFailed: return "connect_failed"
        case .cancelled: return "cancelled"
        }
    }

    /// 分类依据的关键行（ERROR 级，尾部 3 行——P1 认证 UI 展示原文）
    nonisolated static func errorDetail(from stderrLines: [String]) -> [String] {
        let errors = stderrLines.filter { $0.contains("[ERROR]") }
        return Array(errors.suffix(3))
    }

    // MARK: 缺失引擎提示

    static func presentMissingEngineAlert(host: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "未检测到 FreeRDP 引擎"
        alert.informativeText = """
        RDP 会话由开源项目 FreeRDP 提供，安装后即可直接连接 \(host)。

        在「终端」中执行以下命令安装：
        \(installCommand)

        安装完成后重新双击该会话即可。
        """
        alert.addButton(withTitle: "复制安装命令")
        alert.addButton(withTitle: "取消")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(installCommand, forType: .string)
        }
    }
}

// MARK: - 退出结果分类（P0：粗分类；P1/P2 随原生错误 UI 细化）

enum RDPConnectionOutcome: Equatable, Sendable {
    /// 正常退出（用户断开等）
    case exitedCleanly
    /// 凭据被拒（用户名/密码/域错误——NLA/CredSSP 明确拒绝）
    case credentialsRejected
    /// TLS / 安全协商失败（证书问题的主要落点）
    case securityNegotiationFailed
    /// 连接失败（网络中断/超时/未分类失败——如实不归因密码）
    case connectFailed
    /// 被我方主动终止（用户取消/复用清理）
    case cancelled
}

// MARK: - 子进程 stderr 环形缓冲（readabilityHandler 在后台队列回调，线程安全）

private final class ProcessOutputCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private let limit: Int

    init(limit: Int) {
        self.limit = limit
    }

    func append(_ text: String) {
        let newLines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        lock.lock()
        defer { lock.unlock() }
        lines.append(contentsOf: newLines)
        if lines.count > limit {
            lines.removeFirst(lines.count - limit)
        }
    }

    var snapshot: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}
