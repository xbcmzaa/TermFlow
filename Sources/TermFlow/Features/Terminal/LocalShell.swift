import Foundation

/// 本机 shell 描述（对齐 Netcatty：`/etc/shells` 发现 + `$SHELL` 兜底，
/// bash/zsh/fish/ksh 以登录 shell 启动）。
struct LocalShell: Identifiable, Hashable {
    /// 用可执行文件绝对路径作为稳定 ID（同时用于持久化用户选择）。
    var id: String { path }
    let name: String
    let path: String

    var loginArguments: [String] {
        let base = (path as NSString).lastPathComponent.lowercased()
        return Self.loginShellNames.contains(base) ? ["-l"] : []
    }

    static let loginShellNames: Set<String> = ["bash", "zsh", "fish", "ksh"]

    static func displayName(for path: String) -> String {
        switch (path as NSString).lastPathComponent.lowercased() {
        case "zsh": return "Zsh"
        case "bash": return "Bash"
        case "fish": return "Fish"
        case "ksh": return "Ksh"
        case "tcsh": return "Tcsh"
        case "csh": return "Csh"
        case "sh": return "sh"
        default: return (path as NSString).lastPathComponent
        }
    }

    /// 解析 `/etc/shells` 内容；过滤注释、空行、不可执行路径，按原顺序去重。
    static func parseShells(_ content: String, fileManager: FileManager = .default) -> [LocalShell] {
        var seen = Set<String>()
        var result: [LocalShell] = []
        for raw in content.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let path = (line as NSString).expandingTildeInPath
            guard path.hasPrefix("/"), fileManager.isExecutableFile(atPath: path) else { continue }
            guard seen.insert(path).inserted else { continue }
            result.append(LocalShell(name: displayName(for: path), path: path))
        }
        return result
    }

    /// 发现本机可用 shell；`/etc/shells` 为空时至少返回 `$SHELL` / `/bin/zsh`。
    static func discover(environment: [String: String] = ProcessInfo.processInfo.environment,
                         fileManager: FileManager = .default) -> [LocalShell] {
        let content = (try? String(contentsOfFile: "/etc/shells", encoding: .utf8)) ?? ""
        var shells = parseShells(content, fileManager: fileManager)
        let candidates = [environment["SHELL"], "/bin/zsh", "/bin/bash", "/bin/sh"]
        for candidate in candidates.compactMap({ $0 }) where !candidate.isEmpty {
            guard fileManager.isExecutableFile(atPath: candidate) else { continue }
            if !shells.contains(where: { $0.path == candidate }) {
                shells.append(LocalShell(name: displayName(for: candidate), path: candidate))
            }
        }
        return shells
    }

    static func defaultShell(environment: [String: String] = ProcessInfo.processInfo.environment,
                             fileManager: FileManager = .default) -> LocalShell {
        let all = discover(environment: environment, fileManager: fileManager)
        if let configured = environment["SHELL"],
           let match = all.first(where: { $0.path == configured }) {
            return match
        }
        return all.first ?? LocalShell(name: "Zsh", path: "/bin/zsh")
    }
}

enum LocalTerminalPhase: Equatable {
    case running
    case exited(Int32?)
    case failed(String)
}

/// 一个本地终端标签（独立 PTY，独立 shell 进程）。
@MainActor
final class LocalTerminalTab: ObservableObject, Identifiable {
    let id = UUID()
    let shell: LocalShell
    @Published var title: String
    @Published var cwd: String
    @Published var phase: LocalTerminalPhase = .running
    @Published var isAlternateScreen = false
    /// 进程退出后点“重新启动”自增，触发 NSView 重建并重新 spawn。
    @Published var restartGeneration = 0

    init(shell: LocalShell, cwd: String) {
        self.shell = shell
        self.title = shell.name
        self.cwd = cwd
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return shell.name }
        // shell 常用 "user@host: ~/dir" 作为标题，过长会挤坏 300pt 面板。
        return trimmed.count > 28 ? String(trimmed.prefix(28)) + "…" : trimmed
    }
}

/// 右侧面板的本地终端标签集合。默认新建一个；支持多标签、关闭、重启。
///
/// 默认 shell / 起始目录来自设置（「终端 → 本地终端」），旧键
/// `termflow.localTerminal.shell` 仅由 TerminalSettings 做一次性迁移读取。
@MainActor
final class LocalTerminalPanelModel: ObservableObject {
    @Published private(set) var tabs: [LocalTerminalTab] = []
    @Published var activeID: UUID?

    let availableShells: [LocalShell]
    private let settings = TerminalSettings.shared

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        availableShells = LocalShell.discover(environment: environment)
        let configured = settings.localTerminalShellPath
        let initial = availableShells.first(where: { $0.path == configured })
            ?? LocalShell.defaultShell(environment: environment)
        addTab(shell: initial)
    }

    var activeTab: LocalTerminalTab? {
        guard let activeID else { return tabs.first }
        return tabs.first { $0.id == activeID } ?? tabs.first
    }

    @discardableResult
    func addTab(shell: LocalShell) -> LocalTerminalTab {
        let tab = LocalTerminalTab(shell: shell, cwd: Self.startDirectory())
        tabs.append(tab)
        activeID = tab.id
        settings.localTerminalShellPath = shell.path
        return tab
    }

    /// 起始目录：显式设置且存在则用设置，否则回落到用户主目录。
    static func startDirectory(fileManager: FileManager = .default) -> String {
        let configured = TerminalSettings.shared.localTerminalStartDirectory
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty,
           fileManager.fileExists(atPath: (configured as NSString).expandingTildeInPath) {
            return (configured as NSString).expandingTildeInPath
        }
        return fileManager.homeDirectoryForCurrentUser.path
    }

    func select(_ id: UUID) {
        activeID = id
    }

    func close(_ id: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs.remove(at: index)
        if activeID == id {
            activeID = tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id
        }
    }

    func restart(_ tab: LocalTerminalTab) {
        tab.phase = .running
        tab.restartGeneration += 1
        activeID = tab.id
    }
}
