import Testing
import Foundation
@testable import TermFlow

// MARK: - Shell Integration P3：注入片段正确性
//
// 片段的安全契约（任务书 §6.3）：
// 1. TERM_PROGRAM 守卫：仅在 TermFlow 会话内激活，其他终端零影响；
// 2. 不改 PROMPT 外观（133/OSC7 是零宽转义序列）；
// 3. 卸载 = 删除片段本身；断开连接对服务器无影响；
// 4. bash/zsh 语法可过（/bin/bash -n / /bin/zsh -n 实机校验）。
// 133 序列的接收端（SwiftTerm 解析）已在 SuggestionInteractionTests 覆盖。

@Suite("Shell 集成·注入片段")
struct ShellIntegrationTests {

    @Test("bash 片段结构：守卫 + A/B/C/D + OSC7 + 卸载边界")
    func bashScriptStructure() {
        let script = ShellIntegrationScript.bash()
        #expect(script.contains("TERM_PROGRAM") && script.contains(ShellIntegrationScript.termProgram),
                "必须有 TERM_PROGRAM 守卫")
        #expect(script.contains("133;A") && script.contains("133;B"),
                "缺少 prompt 起/输入起标记")
        #expect(script.contains("133;C"), "缺少执行前标记")
        #expect(script.contains("133;D"), "缺少执行结束标记")
        #expect(script.contains("7;file://"), "缺少 OSC 7 目录上报")
        #expect(script.contains("PROMPT_COMMAND"), "bash 应挂 PROMPT_COMMAND")
        #expect(script.contains("--- TermFlow shell integration") && script.contains("--- end TermFlow ---"),
                "须有可识别的卸载边界注释")
        // PS1 不被改动：片段不得触碰 PS1 定义
        #expect(!script.contains("PS1="))
    }

    @Test("zsh 片段结构：precmd/preexec 钩子而非 PROMPT_COMMAND")
    func zshScriptStructure() {
        let script = ShellIntegrationScript.zsh()
        #expect(script.contains("TERM_PROGRAM"))
        #expect(script.contains("precmd()"))
        #expect(script.contains("preexec()"))
        #expect(!script.contains("PROMPT_COMMAND"), "zsh 不该用 bash 的机制")
        #expect(script.contains("133;A") && script.contains("133;B") && script.contains("133;D"))
    }

    @Test("bash 片段实机语法校验（/bin/bash -n）")
    func bashSyntaxCheck() throws {
        let bash = "/bin/bash"
        guard FileManager.default.isExecutableFile(atPath: bash) else {
            Issue.record("本机无 /bin/bash")
            return
        }
        let script = ShellIntegrationScript.bash()
        let result = runSyntaxCheck(interpreter: bash, script: script)
        #expect(result.isSuccess, "bash -n 应通过：\(result.output)")
    }

    @Test("zsh 片段实机语法校验（/bin/zsh -n）")
    func zshSyntaxCheck() throws {
        let zsh = "/bin/zsh"
        guard FileManager.default.isExecutableFile(atPath: zsh) else {
            Issue.record("本机无 /bin/zsh")
            return
        }
        let script = ShellIntegrationScript.zsh()
        let result = runSyntaxCheck(interpreter: zsh, script: zsh)
        #expect(result.isSuccess, "zsh -n 应通过：\(result.output)")
    }

    @Test("安装指引提到对应 rc 文件；脚本选择正确")
    func installHintAndSelection() {
        #expect(ShellIntegrationScript.installHint(forShell: "zsh").contains(".zshrc"))
        #expect(ShellIntegrationScript.installHint(forShell: "bash").contains(".bashrc"))
        #expect(ShellIntegrationScript.script(forShell: "zsh").contains("precmd()"))
        #expect(ShellIntegrationScript.script(forShell: "bash").contains("PROMPT_COMMAND"))
        // 未知 shell 按 bash 兜底
        #expect(ShellIntegrationScript.script(forShell: "fish").contains("PROMPT_COMMAND"))
    }

    @Test("集成状态机：heuristic→integrated 只升不降")
    @MainActor
    func integrationStatusUpgrade() {
        let manager = ShellIntegrationManager()
        manager.observe(.heuristic)
        #expect(manager.status == .heuristic)
        manager.observe(.integrated)
        #expect(manager.status == .integrated)
        // 观察到启发式不回退（同会话 shell 不会撤销集成）
        manager.observe(.heuristic)
        #expect(manager.status == .integrated)
        // unknown 起始
        let fresh = ShellIntegrationManager()
        #expect(fresh.status == .unknown)
        #expect(fresh.statusDescription.contains("尚未观察"))
    }

    // MARK: - 实机语法校验辅助

    private func runSyntaxCheck(interpreter: String, script: String) -> (isSuccess: Bool, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: interpreter)
        task.arguments = ["-n"]
        let input = Pipe()
        let output = Pipe()
        task.standardInput = input
        task.standardOutput = output
        task.standardError = output
        do {
            try task.run()
        } catch {
            return (false, "无法启动 \(interpreter): \(error.localizedDescription)")
        }
        input.fileHandleForWriting.write(Data(script.utf8))
        input.fileHandleForWriting.closeFile()
        task.waitUntilExit()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        return (task.terminationStatus == 0, String(decoding: data, as: UTF8.self))
    }
}