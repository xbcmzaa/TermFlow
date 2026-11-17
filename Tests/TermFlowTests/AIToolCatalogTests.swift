import Foundation
import Testing
@testable import TermFlow

// MARK: - 工具目录与命令生成（Phase 7B/7C）

struct AIToolCatalogTests {

    @Test("所有工具的 JSON Schema 均可解析，名称唯一")
    func schemasAreValid() {
        #expect(AIToolCatalog.all.count >= 20)
        #expect(Set(AIToolCatalog.all.map(\.name)).count == AIToolCatalog.all.count)
        for tool in AIToolCatalog.all {
            let data = tool.parametersJSON.data(using: .utf8) ?? Data()
            #expect((try? JSONDecoder().decode(AIJSONValue.self, from: data)) != nil,
                    "Schema 不是合法 JSON：\(tool.name)")
            #expect(!tool.description.isEmpty)
        }
    }

    @Test("只读命令工具拒绝变更命令")
    func readonlyCommandToolRejectsMutation() throws {
        for command in ["rm -rf /tmp/x", "systemctl restart nginx", "sudo ls"] {
            #expect(throws: AIToolPlanError.self) {
                try AIToolCommandBuilder.plan(
                    tool: "execute_readonly_command",
                    arguments: AIToolArguments(json: "{\"command\":\"\(command)\"}")
                )
            }
        }
        let plan = try AIToolCommandBuilder.plan(
            tool: "execute_readonly_command",
            arguments: AIToolArguments(json: #"{"command":"df -h"}"#)
        )
        #expect(plan.declaredOperation.kind == .readOnly)
    }

    @Test("只读命令工具拒绝凭据与环境变量读取")
    func readonlyCommandToolRejectsSecrets() {
        for command in ["cat /etc/shadow", "env", "printenv", "cat /proc/1/environ"] {
            #expect(throws: AIToolPlanError.self) {
                try AIToolCommandBuilder.plan(
                    tool: "execute_readonly_command",
                    arguments: AIToolArguments(json: "{\"command\":\"\(command)\"}")
                )
            }
        }
    }

    @Test("服务与软件包参数经过白名单校验")
    func argumentValidation() {
        #expect(throws: AIToolPlanError.self) {
            try AIToolCommandBuilder.plan(
                tool: "restart_service",
                arguments: AIToolArguments(json: #"{"unit":"nginx; rm -rf /"}"#)
            )
        }
        #expect(throws: AIToolPlanError.self) {
            try AIToolCommandBuilder.plan(
                tool: "install_package",
                arguments: AIToolArguments(json: #"{"name":"nginx && reboot"}"#)
            )
        }
        let plan = try? AIToolCommandBuilder.plan(
            tool: "install_package",
            arguments: AIToolArguments(json: #"{"name":"nginx"}"#)
        )
        #expect(plan?.command.contains("apt-get install") == true)
        #expect(plan?.declaredOperation.kind == .packageChange)
    }

    @Test("写入关键配置提升风险，敏感文件拒绝写入")
    func fileWriteRisk() throws {
        let normal = try AIToolCommandBuilder.plan(
            tool: "create_remote_file",
            arguments: AIToolArguments(json: #"{"path":"/var/www/app/index.html","content":"hello"}"#)
        )
        #expect(normal.declaredOperation.kind == .fileWrite)
        #expect(normal.declaredOperation.risk == .medium)

        let critical = try AIToolCommandBuilder.plan(
            tool: "update_remote_file",
            arguments: AIToolArguments(json: #"{"path":"/etc/ssh/sshd_config","content":"Port 22"}"#)
        )
        #expect(critical.declaredOperation.risk == .high)

        #expect(throws: AIToolPlanError.self) {
            try AIToolCommandBuilder.plan(
                tool: "update_remote_file",
                arguments: AIToolArguments(json: #"{"path":"/etc/shadow","content":"x"}"#)
            )
        }
    }

    @Test("sudo 命令被改写为非交互执行并标记权限提升")
    func sudoIsNonInteractive() throws {
        let plan = try AIToolCommandBuilder.plan(
            tool: "execute_shell_command",
            arguments: AIToolArguments(json: #"{"command":"sudo systemctl restart nginx"}"#)
        )
        #expect(plan.command.contains("sudo -n"))
        #expect(plan.declaredOperation.isPrivileged)
        #expect(plan.declaredOperation.kind == .privilegeEscalation)
    }

    @Test("脚本默认按变更操作处理，语法检查保持只读")
    func scriptsAreConservative() throws {
        let mutating = try AIToolCommandBuilder.plan(
            tool: "execute_script",
            arguments: AIToolArguments(json: #"{"script":"df -h\nuptime"}"#)
        )
        #expect(mutating.declaredOperation.kind == .unknown)
        #expect(mutating.declaredOperation.risk == .high)

        let check = try AIToolCommandBuilder.plan(
            tool: "validate_shell_script",
            arguments: AIToolArguments(json: #"{"script":"echo ok"}"#)
        )
        #expect(check.declaredOperation.kind == .readOnly)
    }

    @Test("未知工具与缺失参数被拒绝")
    func unknownToolAndMissingArguments() {
        #expect(throws: AIToolPlanError.self) {
            try AIToolCommandBuilder.plan(tool: "sudo_everything",
                                          arguments: .empty)
        }
        #expect(throws: AIToolPlanError.self) {
            try AIToolCommandBuilder.plan(tool: "restart_service",
                                          arguments: .empty)
        }
    }
}
