import Foundation

// MARK: - Shell Integration（P3）
//
// 路线（Phase 0 审计定案）：
//   L0 降级 = 光标行启发式（SuggestionController 内建，零侵入，默认就能用）
//   L1 精确 = OSC 133 序列（SwiftTerm 已内建解析；需要 shell 端配合）
//
// L1 的安装方式：不自动注入、不改服务器任何文件（任务书 §6.3 红线）。
// 提供「复制注入片段」让用户把 ~10 行钩子贴进自己的 .bashrc/.zshrc；
// 片段带 TERM_PROGRAM 守卫——只在 TermFlow 会话里生效，别的终端零影响，
// 删除即卸载，断开连接对服务器无影响。

/// 当前会话的 shell 集成状态
enum ShellIntegrationStatus: Equatable, Sendable {
    case unknown      // 尚未观察到输入态（刚连接/未打字）
    case integrated   // OSC 133 激活（精确模式）
    case heuristic    // 光标行启发式（降级模式）
}

/// Bash / Zsh 注入片段生成器（纯函数，可测）
enum ShellIntegrationScript {

    /// TermFlow 的 TERM_PROGRAM 标识（TerminalSession 建连时已通过 env 请求下发；
    /// 片段以此为守卫，仅在 TermFlow 会话内激活）
    static let termProgram = "TermFlow"

    // MARK: - Bash（PROMPT_COMMAND + PS0）

    /// bash 注入片段：A=prompt 起、B=输入起、C=执行前、D=结束（含退出码）、OSC 7=目录
    static func bash() -> String {
        """
        # --- TermFlow shell integration (bash) ---
        if [ "$TERM_PROGRAM" = "\(termProgram)" ]; then
          __tf_prompt() {
            printf '\\e]133;D;%s\\a' "$__tf_exit"
            printf '\\e]133;A\\a'
            printf '\\e]7;file://%s%s\\a' "$(hostname)" "$PWD"
            printf '\\e]133;B\\a'
          }
          __tf_exec() { printf '\\e]133;C\\a'; }
          __tf_exit=0
          trap '__tf_exit=$?; __tf_exec' DEBUG
          PROMPT_COMMAND="__tf_prompt${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
        fi
        # --- end TermFlow ---
        """
    }

    // MARK: - Zsh（precmd/preexec + zle 重绘钩子）

    /// zsh 注入片段：与 bash 同协议；zsh 用 precmd/preexec 钩子（不动 PROMPT 本身）
    static func zsh() -> String {
        """
        # --- TermFlow shell integration (zsh) ---
        if [ "$TERM_PROGRAM" = "\(termProgram)" ]; then
          __tf_prompt() {
            printf '\\e]133;D;%s\\a' "$__tf_exit"
            printf '\\e]133;A\\a'
            printf '\\e]7;file://%s%s\\a' "$(hostname)" "$PWD"
            printf '\\e]133;B\\a'
          }
          __tf_exec() { printf '\\e]133;C\\a'; }
          __tf_exit=0
          preexec() { __tf_exit=$?; __tf_exec; }
          precmd() { __tf_prompt; }
        fi
        # --- end TermFlow ---
        """
    }

    /// 按目标 shell 生成片段（rcfile 名 → 片段）
    static func script(forShell shell: String) -> String {
        switch shell {
        case "zsh": return zsh()
        default: return bash()
        }
    }

    /// 安装指引文案（设置页/提示用）
    static func installHint(forShell shell: String) -> String {
        let rc = shell == "zsh" ? "~/.zshrc" : "~/.bashrc"
        return """
        1. 把下面的片段追加到 \(rc) 末尾；
        2. 断开并重新连接该服务器；
        3. 片段仅在 TermFlow 会话内生效（TERM_PROGRAM 守卫），其他终端不受影响；
        4. 想卸载时，从 \(rc) 删除「--- TermFlow shell integration」到「--- end TermFlow ---」之间即可。
        """
    }
}

/// 会话级集成状态收集（从补全控制器观察输入模式）
@MainActor
final class ShellIntegrationManager: ObservableObject {

    @Published private(set) var status: ShellIntegrationStatus = .unknown

    /// 接收补全控制器的输入模式更新（refresh 时驱动）
    func observe(_ mode: SuggestionController.InputMode) {
        switch mode {
        case .integrated:
            if status != .integrated { status = .integrated }
        case .heuristic:
            // 已激活过精确模式则保持（一次会话内 shell 不会降级）
            if status != .integrated { status = .heuristic }
        case .none:
            break
        }
    }

    var statusDescription: String {
        switch status {
        case .unknown: return "尚未观察到输入（连接后输入任意命令即可检测）"
        case .integrated: return "已激活（OSC 133 精确模式）"
        case .heuristic: return "降级模式（光标行启发式，可用；安装集成片段可获得精确模式）"
        }
    }
}