import Foundation

// MARK: - 部署项目命令加密存储（Phase 9 最终安全补测）
//
// 背景：部署项目里的 6 个命令是用户自建文本，可能包含密码、Token、连接串、
// 私钥路径或认证参数。它们不能再以明文写入 SQLite。
//
// 方案：
// - 整组命令编码为 JSON，交由既有 SecretStore（AES-GCM + 0600 主密钥文件）加密保存；
// - 数据库 deployment_project 的命令列只保存引用标记 `vault:v1`，不出现任何命令原文；
// - 读取时解密回内存供编辑与执行；执行仍使用原始命令，绝不使用脱敏文本；
// - 解密失败 / 主密钥缺失 → 项目标记为 commandsUnavailable，禁止执行与保存（fail closed），
//   不静默地把命令当成空字符串继续跑；
// - 旧版本明文行在首次打开运维数据时一次性加密迁移；迁移失败保留明文并给出明确提示，
//   不删除、不改写用户数据。
//
// 局限（如实）：SecretStore 使用本机 0600 主密钥文件，可防其他用户与物理访问，
// 不防同一用户下的其他进程；这与既有的 SSH/AI 凭据保护等级一致。

enum OpsCommandVault {

    /// 数据库中的引用标记（不含项目 ID，避免暴露可关联信息）
    static let marker = "vault:v1"

    enum Failure: LocalizedError, Equatable {
        /// 主密钥不可用或密文缺失
        case unavailable
        /// 密文存在但无法解析（主密钥不匹配 / 数据损坏）
        case corrupted
        /// 项目命令当前不可用，禁止保存覆盖
        case locked

        var errorDescription: String? {
            switch self {
            case .unavailable:
                return "部署命令加密存储不可用（主密钥缺失），已阻止使用已保存的命令"
            case .corrupted:
                return "部署命令密文无法解析（主密钥不匹配或数据损坏），已阻止执行"
            case .locked:
                return "部署命令当前无法解密，已阻止保存以免覆盖原始命令"
            }
        }
    }

    /// 6 个命令字段的加密载荷
    struct Payload: Codable, Equatable {
        var precheck: String = ""
        var deploy: String = ""
        var health: String = ""
        var backup: String = ""
        var rollback: String = ""
        var diff: String = ""

        init() {}

        init(project: OpsDeploymentProject) {
            precheck = project.precheckCommand
            deploy = project.deployCommand
            health = project.healthCommand
            backup = project.backupCommand
            rollback = project.rollbackCommand
            diff = project.diffCommand
        }

        init(orderedValues values: [String]) {
            precheck = values.indices.contains(0) ? values[0] : ""
            deploy = values.indices.contains(1) ? values[1] : ""
            health = values.indices.contains(2) ? values[2] : ""
            backup = values.indices.contains(3) ? values[3] : ""
            rollback = values.indices.contains(4) ? values[4] : ""
            diff = values.indices.contains(5) ? values[5] : ""
        }

        var isEmpty: Bool {
            precheck.isEmpty && deploy.isEmpty && health.isEmpty
                && backup.isEmpty && rollback.isEmpty && diff.isEmpty
        }

        func apply(to project: inout OpsDeploymentProject) {
            project.precheckCommand = precheck
            project.deployCommand = deploy
            project.healthCommand = health
            project.backupCommand = backup
            project.rollbackCommand = rollback
            project.diffCommand = diff
        }
    }

    static func account(projectID: UUID) -> String {
        "ops.deployment.commands:\(projectID.uuidString.lowercased())"
    }

    /// 测试可注入独立凭据库；nil 时使用生产 SecretStore。
    nonisolated(unsafe) static var vaultOverride: SecretVault?

    private static var vault: SecretVault { vaultOverride ?? SecretStore.shared }

    static func isReference(_ stored: String) -> Bool {
        stored == marker
    }

    /// 加密保存并返回数据库引用标记；失败时抛错，调用方不得写入标记。
    static func seal(_ payload: Payload, projectID: UUID) throws -> String {
        let data = try JSONEncoder().encode(payload)
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.corrupted }
        do {
            try vault.save(text, account: account(projectID: projectID))
        } catch {
            throw Failure.unavailable
        }
        return marker
    }

    /// 解密读取；缺失与损坏使用不同错误，便于 UI 说明原因。
    static func resolve(projectID: UUID) throws -> Payload {
        let account = account(projectID: projectID)
        let hasEntry = vault.has(account: account)
        guard hasEntry else { throw Failure.unavailable }
        guard let text = vault.read(account: account, allowKeychainLoad: true),
              let data = text.data(using: .utf8) else {
            throw Failure.corrupted
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw Failure.corrupted
        }
        return payload
    }

    /// 删除项目时清理对应密文（尽力而为，不抛错）。
    static func discard(projectID: UUID) {
        vault.delete(account: account(projectID: projectID))
    }

    /// UI/日志/导出使用的脱敏预览（执行不使用该文本）。
    static func maskedPreview(_ command: String) -> String {
        AICommandSecretMasker.masked(command)
    }
}
