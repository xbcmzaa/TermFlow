import Foundation
import Testing
@testable import TermFlow

// MARK: - 命令分类与权限策略（Phase 7A）

struct AICommandPolicyTests {

    @Test("只读命令被识别为只读")
    func readOnlyCommands() {
        let commands = [
            "df -h", "free -m", "uptime", "ps aux | head -n 5",
            "systemctl status nginx", "ss -tuln", "journalctl -u nginx -n 50",
            "ls -la /var/log", "grep -r error /var/log/nginx", "nginx -t",
            "cat /etc/nginx/nginx.conf", "sh -n /tmp/app.sh"
        ]
        for command in commands {
            let operation = AICommandAnalyzer.analyze(command)
            #expect(operation.kind == .readOnly, "应识别为只读：\(command) → \(operation.kind)")
            #expect(!operation.isPrivileged)
        }
    }

    @Test("变更命令被识别且风险分级保守")
    func mutatingCommands() {
        #expect(AICommandAnalyzer.analyze("systemctl restart nginx").kind == .serviceChange)
        #expect(AICommandAnalyzer.analyze("apt-get install -y nginx").kind == .packageChange)
        #expect(AICommandAnalyzer.analyze("rm /tmp/a.log").kind == .destructive)
        #expect(AICommandAnalyzer.analyze("rm -rf /var/www/app").risk == .critical)
        #expect(AICommandAnalyzer.analyze("sed -i 's/a/b/' /etc/nginx/nginx.conf").kind == .fileWrite)
        #expect(AICommandAnalyzer.analyze("echo hi > /etc/motd").kind == .fileWrite)
        #expect(AICommandAnalyzer.analyze("mkfs.ext4 /dev/sdb1").risk == .critical)
        #expect(AICommandAnalyzer.analyze("shutdown -h now").kind == .destructive)
    }

    @Test("未知命令按高风险处理，且不因出现在管道中而放宽")
    func unknownIsHighRisk() {
        #expect(AICommandAnalyzer.analyze("frobnicate --all").kind == .unknown)
        #expect(AICommandAnalyzer.analyze("frobnicate --all").risk == .high)
        #expect(AICommandAnalyzer.analyze("df -h && frobnicate").risk == .high)
        #expect(AICommandAnalyzer.analyze("echo $(reboot)").risk == .high)
    }

    @Test("sudo 被识别为权限提升")
    func sudoDetection() {
        let operation = AICommandAnalyzer.analyze("sudo systemctl restart nginx")
        #expect(operation.isPrivileged)
        #expect(operation.kind == .privilegeEscalation)
        #expect(operation.risk == .critical)
    }

    @Test("只读模式拒绝一切变更")
    func readOnlyDeniesMutation() {
        for command in ["systemctl restart nginx", "rm -rf /tmp/x",
                        "sudo ls", "frobnicate", "sed -i 's/a/b/' /etc/hosts"] {
            let operation = AICommandAnalyzer.analyze(command)
            let decision = AIPermissionPolicy.decide(mode: .readOnly, operation: operation)
            if case .deny = decision {
                continue
            }
            Issue.record("只读模式不应放行：\(command) → \(decision)")
        }
        #expect(AIPermissionPolicy.decide(mode: .readOnly, operation: .readOnly()).isAllowed)
    }

    @Test("手动批准：变更逐条批准，高风险与 sudo 升级确认")
    func manualModeDecisions() {
        let fileWrite = AICommandAnalyzer.analyze("mkdir -p /opt/app")
        #expect(AIPermissionPolicy.decide(mode: .manual, operation: fileWrite)
            == .requiresApproval(.standard))

        let destructive = AICommandAnalyzer.analyze("rm -rf /opt/app")
        #expect(AIPermissionPolicy.decide(mode: .manual, operation: destructive)
            == .requiresApproval(.highRisk))

        let sudo = AICommandAnalyzer.analyze("sudo systemctl restart nginx")
        #expect(AIPermissionPolicy.decide(mode: .manual, operation: sudo)
            == .requiresApproval(.sudo))
    }

    @Test("完全访问：普通变更放行，高风险/未知/sudo 仍需批准")
    func fullAccessDecisions() {
        let service = AICommandAnalyzer.analyze("systemctl restart nginx")
        #expect(AIPermissionPolicy.decide(mode: .fullAccess, operation: service).isAllowed)

        let package = AICommandAnalyzer.analyze("apt-get install -y nginx")
        #expect(AIPermissionPolicy.decide(mode: .fullAccess, operation: package).isAllowed)

        let destructive = AICommandAnalyzer.analyze("rm -rf /opt/app")
        #expect(AIPermissionPolicy.decide(mode: .fullAccess, operation: destructive)
            == .requiresApproval(.highRisk))

        let unknown = AICommandAnalyzer.analyze("frobnicate --all")
        #expect(AIPermissionPolicy.decide(mode: .fullAccess, operation: unknown)
            == .requiresApproval(.highRisk))

        let sudo = AICommandAnalyzer.analyze("sudo systemctl restart nginx")
        #expect(AIPermissionPolicy.decide(mode: .fullAccess, operation: sudo)
            == .requiresApproval(.sudo))
    }
}

struct AISensitiveDataGuardTests {

    @Test("凭据与环境变量读取被拒绝")
    func blocksCredentials() {
        for command in ["cat /etc/shadow", "cat /root/.ssh/id_rsa", "printenv",
                        "cat /proc/1/environ", "cat /etc/sudoers", "cat .env"] {
            #expect(AISensitiveDataGuard.containsSensitiveReference(command),
                    "应拒绝：\(command)")
        }
        #expect(!AISensitiveDataGuard.containsSensitiveReference("df -h"))
        #expect(!AISensitiveDataGuard.containsSensitiveReference("systemctl status nginx"))
    }

    @Test("敏感路径写入被拒绝，关键配置文件提升为高风险")
    func writePathRules() {
        #expect(AISensitiveDataGuard.isWriteDenied("/etc/shadow"))
        #expect(AISensitiveDataGuard.isWriteDenied("/root/.ssh/authorized_keys"))
        #expect(AISensitiveDataGuard.isWriteDenied("/boot/grub/grub.cfg"))
        #expect(!AISensitiveDataGuard.isWriteDenied("/var/www/app/index.html"))
        #expect(AISensitiveDataGuard.writeRisk("/etc/ssh/sshd_config") == .high)
        #expect(AISensitiveDataGuard.writeRisk("/var/www/app/index.html") == .medium)
    }

    @Test("路径必须是绝对路径且禁止 .. 穿越")
    func pathValidation() throws {
        #expect(throws: AIToolPlanError.self) {
            try AISafeRemotePath.readPath("relative/file")
        }
        #expect(throws: AIToolPlanError.self) {
            try AISafeRemotePath.readPath("/etc/../etc/shadow")
        }
        #expect(try AISafeRemotePath.readPath("/etc/nginx/nginx.conf") == "/etc/nginx/nginx.conf")
        #expect(throws: AIToolPlanError.self) {
            try AISafeRemotePath.writePath("/etc/shadow")
        }
    }

    @Test("sudo 统一改写为非交互形式")
    func nonInteractiveSudo() {
        #expect(AICommandSanitizer.nonInteractiveSudo("sudo systemctl restart nginx")
            == "sudo -n systemctl restart nginx")
        #expect(AICommandSanitizer.nonInteractiveSudo("df -h") == "df -h")
    }
}
