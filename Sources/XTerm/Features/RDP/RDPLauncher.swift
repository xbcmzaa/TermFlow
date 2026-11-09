import AppKit
import Foundation

/// RDP 会话启动器：委托 FreeRDP（Apache-2.0）的 SDL 客户端。
///
/// 说明：
/// - FreeRDP 不在 macOS 系统内，需通过 Homebrew 安装（`brew install freerdp`），
///   或由安装包内置（`TermFlow.app/Contents/Resources/freerdp/sdl-freerdp`）。
/// - 未检测到引擎时给出可执行的安装指引，不静默失败。
/// - SDL 客户端使用独立窗口，TermFlow 只负责凭据与参数拼装及生命周期回收。
///
/// v0.28.10（RDP 认证改造 P0 安全整改）：
/// - **命令行明文密码移除**：原 `/p:<密码>` 会出现在进程参数中（`ps` 同机同用户
///   可见）。改为 `/from-stdin`——密码经子进程 stdin 管道传递（一行 + EOF），
///   FreeRDP 在 NLA/CredSSP 认证回调中读取（sdl_authenticate_ex 的取凭据链：
///   FREERDP_ASKPASS → /from-stdin → SDL 弹窗；前两级生效时 SDL 英文认证窗不出现）。
/// - **无条件证书信任移除**：原 `/cert:ignore` 接受任意证书（含中间人替换）。
///   改 `/cert:tofu`（FreeRDP 3.33.0 实证语义）：首连记录服务器证书指纹并放行、
///   再连指纹匹配静默通过、**指纹变化时拒绝并弹出确认**（tls.c：match==-1 →
///   VerifyChangedCertificateEx）。P1 起由 TermFlow 原生证书确认卡接管。
/// - **stderr 管道捕获 + 退出分类**：原 stderr 弃入 nullDevice，认证失败原因全部
///   丢失。现捕获（环形缓冲）并在进程退出后按退出码 + WLog 标记分类
///   （凭据被拒/安全协商失败/连接失败/正常/取消），供 P1 原生认证 UI 展示。
/// - **密码生命周期收窄**：本类型不再持有 `password` 存储属性——launch(password:)
///   参数写入 stdin 管道后即出作用域（Swift String 无法清零是已知限制，但存活
///   时间已缩至最短，见需求文档 5.1 节）。
/// - **子进程证书存储路径钉死**：FreeRDP 的 TOFU 存储位置随 XDG_CONFIG_HOME
///   环境漂移（终端启动 vs GUI 启动路径不同）。统一钉到
///   `~/Library/Application Support/TermFlow/rdp`（与其他 TermFlow 数据同区）。
@MainActor
final class RDPLauncher {
    let config: SessionConfig
    /// 测试注入：覆盖引擎路径（默认走 executableURL 探测；/bin/cat 等替身可验证
    /// stdin 管道接线而不触发真实连接）
    private let injectedExecutableURL: URL?
    private var process: Process?

    /// 最近一次进程退出分类（P0 groundwork：P1 原生认证 UI 的错误展示数据源）
    private(set) var lastOutcome: RDPConnectionOutcome?
    /// 分类依据的关键 stderr 行（截尾 3 行；不含密码——FreeRDP 日志不回显凭据）
    private(set) var lastErrorLines: [String] = []
    /// 最近一次启动的实际子进程参数（诊断/测试：证明 argv 无密码）
    private(set) var lastLaunchArguments: [String] = []
    /// P1：退出分类回调（MainActor；AppState 编排原生认证卡：凭据被拒→弹卡重试）。
    /// 在终止处理 Task 内与 lastOutcome 同帧调用，保证调用方读到的是最终态
    var onOutcome: (@MainActor (RDPConnectionOutcome) -> Void)?

    init(config: SessionConfig, executableURL: URL? = nil) {
        self.config = config
        self.injectedExecutableURL = executableURL
    }

    // MARK: 引擎探测

    /// 候选路径：内置 → Homebrew(arm64) → Homebrew(intel) → 系统 PATH
    static var executableURL: URL? {
        var candidates: [String] = []
        if let bundled = Bundle.main.resourceURL?
            .appendingPathComponent("freerdp/sdl-freerdp") {
            candidates.append(bundled.path)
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

    /// 子进程 XDG 配置根（TOFU 证书存储钉死处：<此目录>/freerdp/server/<host>_<port>.pem）
    static var rdpConfigHome: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("TermFlow/rdp", isDirectory: true)
    }

    // MARK: 启动

    /// 启动 RDP 会话；返回错误信息（nil 表示已启动）。
    ///
    /// - Parameter password: 登录密码——经 stdin 管道传递给子进程（/from-stdin），
    ///   **绝不进入命令行参数**。写入后立即关闭写端（EOF=不再提供更多凭据）。
    @discardableResult
    func launch(password: String) -> String? {
        guard let executable = injectedExecutableURL ?? Self.executableURL else {
            return "未检测到 FreeRDP 引擎"
        }
        if let process, process.isRunning {
            process.terminate()
            self.process = nil
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = Self.arguments(for: config)
        lastLaunchArguments = process.arguments ?? []

        // 密码通道：stdin 管道（/from-stdin 由子进程在 NLA 认证时读取）
        let stdinPipe = Pipe()
        process.standardInput = stdinPipe
        // 错误通道：stderr 管道（退出分类数据源；FreeRDP WLog 不输出凭据明文）
        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        process.standardOutput = FileHandle.nullDevice

        // Homebrew 安装位置可能不在默认 PATH 内，补齐运行环境
        var env = ProcessInfo.processInfo.environment
        let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/homebrew/opt/freerdp/bin"]
        env["PATH"] = (extraPaths + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        // P0：钉死证书存储位置——不随启动环境的 XDG_CONFIG_HOME 漂移
        env["XDG_CONFIG_HOME"] = Self.rdpConfigHome.path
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

        do {
            try process.run()
        } catch {
            return "无法启动 FreeRDP：\(error.localizedDescription)"
        }
        self.process = process

        // 凭据写入 stdin：一行密码 + EOF（数据滞留管道缓冲直至子进程 NLA 时读取；
        // 32KB 管道缓冲远大于密码长度，写端不阻塞）。
        // P1 细节：密码为空也必须写入空行——若什么都不写即关写端，FreeRDP 读到 EOF
        // 会放弃 /from-stdin 退回 SDL 英文认证窗（本次改造要消灭的界面）；
        // 空行 = 空密码，照常送达 NLA 由服务器裁决（需求 3.1.4 的合理提示路径）
        try? stdinPipe.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8))
        try? stdinPipe.fileHandleForWriting.close()

        // 退出分类（terminationHandler 在后台线程回调 → 切主线程落状态）
        process.terminationHandler = { [weak self] finished in
            let lines = capture.snapshot
            let outcome = Self.classify(terminationReason: finished.terminationReason,
                                        exitStatus: finished.terminationStatus,
                                        stderrLines: lines)
            let errorLines = Self.errorDetail(from: lines)
            let sessionID = self?.config.id.uuidString ?? ""
            Task { @MainActor in
                guard let self else { return }
                self.lastOutcome = outcome
                self.lastErrorLines = errorLines
                // 日志只记分类结论，不回放 stderr 原文（纵深防御：即便上游行为
                // 变化也不经我方日志泄露）
                if outcome != .exitedCleanly && outcome != .cancelled {
                    NSLog("TermFlow RDP：会话 %@ 退出分类=%@",
                          sessionID, String(describing: outcome))
                }
                // P1：通知编排方（AppState → 原生认证卡错误展示/重试）
                self.onOutcome?(outcome)
            }
        }
        return nil
    }

    func terminate() {
        if let process, process.isRunning {
            process.terminate()
        }
        process = nil
    }

    var isRunning: Bool { process?.isRunning ?? false }

    // MARK: 参数拼装

    static func arguments(for config: SessionConfig) -> [String] {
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
        // P0 安全整改：/p:<明文密码> 移除——密码经 stdin 传递（launch(password:)），
        // 进程参数（ps 同机同用户可见）不再包含凭据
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

        // P0 安全整改：/cert:ignore（无条件信任，中间人替换证书也被接受）移除——
        // 改 TOFU：首连记录指纹、再连匹配放行、变化必须确认（拒绝自动放行）。
        // P1 起由 TermFlow 原生证书确认卡 + /cert:fingerprint: 接管（用户决策信任）
        args.append("/cert:tofu")
        args.append("/clipboard")
        args.append("+auto-reconnect")
        // P1：关闭 SDL 连接进度/错误窗（英文）——加载与错误反馈由 TermFlow 原生
        // 认证卡接管（加载态/错误分类/重试）；凭据经 /from-stdin 提供，SDL 认证窗
        // 本就不触发（sdl_authenticate_ex 取凭据链前两级生效）
        args.append("-sdl-connection-dialog")

        return args
    }

    // MARK: 退出分类

    /// 按 FreeRDP 3.33.0 退出码 + WLog 标记分类（实证数据见 P0 报告）。
    ///
    /// 纪律（需求红线 5）：只认凭据专属错误码——不把未分类失败归因为"密码错误"；
    /// 证书首连的 TOFU 模板告警（"HOST IDENTIFICATION HAS CHANGED" 等）是正常
    /// 路径输出，不作为失败依据。
    /// （nonisolated 纯函数：terminationHandler 后台线程直接调用，无状态）
    nonisolated static func classify(terminationReason: Process.TerminationReason,
                         exitStatus: Int32,
                         stderrLines: [String]) -> RDPConnectionOutcome {
        // 被我方 terminate()（SIGTERM）= 用户取消/复用清理，非错误
        if terminationReason == .uncaughtSignal && exitStatus == SIGTERM {
            return .cancelled
        }
        if terminationReason == .exit && exitStatus == 0 {
            return .exitedCleanly
        }
        let joined = stderrLines.joined(separator: "\n")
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
