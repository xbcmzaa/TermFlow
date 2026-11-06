import AppKit
import Foundation

/// RDP 会话启动器：委托 FreeRDP（Apache-2.0）的 SDL 客户端。
///
/// 说明：
/// - FreeRDP 不在 macOS 系统内，需通过 Homebrew 安装（`brew install freerdp`），
///   或由安装包内置（`TermFlow.app/Contents/Resources/freerdp/sdl-freerdp`）。
/// - 未检测到引擎时给出可执行的安装指引，不静默失败。
/// - SDL 客户端使用独立窗口，TermFlow 只负责凭据与参数拼装及生命周期回收。
@MainActor
final class RDPLauncher {
    let config: SessionConfig
    let password: String
    private var process: Process?

    init(config: SessionConfig, password: String) {
        self.config = config
        self.password = password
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

    // MARK: 启动

    /// 启动 RDP 会话；返回错误信息（nil 表示已启动）
    @discardableResult
    func launch() -> String? {
        guard let executable = Self.executableURL else {
            return "未检测到 FreeRDP 引擎"
        }
        if let process, process.isRunning {
            process.terminate()
            self.process = nil
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = Self.arguments(for: config, password: password)
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // Homebrew 安装位置可能不在默认 PATH 内，补齐运行环境
        var env = ProcessInfo.processInfo.environment
        let extraPaths = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/homebrew/opt/freerdp/bin"]
        env["PATH"] = (extraPaths + [env["PATH"] ?? "/usr/bin:/bin"]).joined(separator: ":")
        process.environment = env

        do {
            try process.run()
            self.process = process
            return nil
        } catch {
            return "无法启动 FreeRDP：\(error.localizedDescription)"
        }
    }

    func terminate() {
        if let process, process.isRunning {
            process.terminate()
        }
        process = nil
    }

    var isRunning: Bool { process?.isRunning ?? false }

    // MARK: 参数拼装

    static func arguments(for config: SessionConfig, password: String) -> [String] {
        var args: [String] = []

        let host = config.host
        let port = config.port == 0 ? 3389 : config.port
        args.append(port == 3389 ? "/v:\(host)" : "/v:\(host):\(port)")

        if !config.username.isEmpty {
            args.append("/u:\(config.username)")
        }
        if !config.protoSettings.domain.isEmpty {
            args.append("/d:\(config.protoSettings.domain)")
        }
        // 注意：FreeRDP 通过 /p: 传密码会出现在进程参数中（同机同用户可见）。
        // 后续可改为 /from-stdin 以彻底避免命令行泄漏。
        if !password.isEmpty {
            args.append("/p:\(password)")
        }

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

        args.append("/cert:ignore")
        args.append("/clipboard")
        args.append("+auto-reconnect")

        return args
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