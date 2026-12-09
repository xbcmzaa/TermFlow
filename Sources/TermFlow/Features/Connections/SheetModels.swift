import Foundation
import SwiftUI

// MARK: - 活跃 Sheet（单一枚举驱动，避免同一视图多 sheet 修饰符冲突）

enum ActiveSheet: Identifiable {
    case editor(SessionEditorModel)
    case credentials(CredentialPromptModel)
    case hostKey(HostKeyPromptModel)

    var id: String {
        switch self {
        case .editor(let m): return "editor-\(m.id)"
        case .credentials(let m): return "cred-\(m.id)"
        case .hostKey(let m): return "hostkey-\(m.id)"
        }
    }
}

// MARK: - 会话编辑器模型（表单状态与视图生命周期解耦，杜绝视图重建丢输入）

@MainActor
final class SessionEditorModel: ObservableObject, Identifiable {

    @Published var config: SessionConfig
    /// 端口用自由文本输入：新建时留空（不预填），保存时空=默认 22；填了则校验 1–65535
    @Published var portText: String
    /// 新密码：编辑时留空 = 不改；密码存本地加密库
    @Published var passwordInput: String = ""
    /// v0.28.133：直接粘贴的私钥原文（非空时保存落盘为受管密钥文件，优先于路径）
    @Published var privateKeyText: String = ""
    /// v0.28.133：私钥口令（非空时写入本地加密库；留空 = 保持原口令）
    @Published var keyPassphraseInput: String = ""

    let isNew: Bool

    /// nonisolated 存储（Identifiable 要求），取配置 ID 的拷贝
    nonisolated let id: UUID

    init(config: SessionConfig, isNew: Bool) {
        var config = config
        // v0.28.134：新建不预填私钥路径，让拖拽区显示空态提示；路径示例交给占位符
        if isNew { config.keyPath = "" }
        self.config = config
        self.isNew = isNew
        // 新建不预填端口：占位提示代替默认值，避免“预置值”误导；空值保存时按默认 22
        self.portText = isNew ? "" : String(config.port)
        self.id = config.id
    }

    var isValid: Bool {
        switch config.proto {
        case .ssh:
            let host = config.host.trimmingCharacters(in: .whitespaces)
            let user = config.username.trimmingCharacters(in: .whitespaces)
            guard !host.isEmpty, !user.isEmpty else { return false }
            // 密钥认证必须有私钥来源：拖入/选择的路径，或粘贴的私钥原文；Identity 引用除外
            if config.auth == .key,
               config.identityID == nil,
               config.keyPath.trimmingCharacters(in: .whitespaces).isEmpty,
               privateKeyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return false
            }
        case .telnet, .rdp, .vnc:
            guard !config.host.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        case .serial:
            guard !config.protoSettings.serialPath.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        }
        return isPortValid
    }

    /// 端口可留空（默认 22）；填了必须是 1–65535
    private var isPortValid: Bool {
        if config.proto == .serial { return true }
        let trimmed = portText.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return true }
        guard let port = Int(trimmed) else { return false }
        return (1...65535).contains(port)
    }

    /// 清理 + 保存到会话库（含密码写加密库），返回整理后的配置
    @discardableResult
    func save(store: SessionStore,
              vault: SecretVault = SecretStore.shared,
              keychain: WorkbenchKeyStore? = nil) -> SessionConfig {
        config.host = config.host.trimmingCharacters(in: .whitespaces)
        config.name = config.name.trimmingCharacters(in: .whitespaces)
        config.group = config.group.trimmingCharacters(in: .whitespaces)
        config.username = config.username.trimmingCharacters(in: .whitespaces)
        config.keyPath = config.keyPath.trimmingCharacters(in: .whitespaces)
        config.note = config.note.trimmingCharacters(in: .whitespacesAndNewlines)
        config.loginCommand = config.loginCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        config.connectTimeoutSeconds = min(300, max(3, config.connectTimeoutSeconds))
        config.protoSettings.connectTimeoutMs = min(120_000, max(1_000, config.protoSettings.connectTimeoutMs))
        config.protoSettings.baudRate = max(300, config.protoSettings.baudRate)
        if config.proto == .rdp {
            // TF-RDP-RDPDR-02：持久化前清洗共享名（唯一）并丢弃空授权；
            // 旧单目录字段迁移完成后清空，避免配置里残留两套来源。
            let normalized = RDPDriveMapping.normalizedSharesForPersistence(
                config.protoSettings.rdpDriveShares ?? [])
            config.protoSettings.rdpDriveShares = normalized.isEmpty ? nil : normalized
            if !normalized.isEmpty {
                config.protoSettings.rdpDrivePath = nil
            }
        }
        let trimmedPort = portText.trimmingCharacters(in: .whitespaces)
        if trimmedPort.isEmpty {
            // 未填写：按协议默认端口保存（SSH 22 / Telnet 23 / RDP 3389 / VNC 5900）
            if let defaultPort = config.proto.defaultPort {
                config.port = defaultPort
            }
        } else if let port = Int(trimmedPort), (1...65535).contains(port) {
            config.port = port
        }

        if config.proto == .ssh, config.identityID != nil {
            // Identity 统一管理凭据：不把密码/私钥/口令复制进 SessionConfig
        } else if config.proto == .rdp, let credentialID = config.rdpCredentialID {
            // RDP 凭据独立引用：密码写入 Credential 的安全存储，不落会话账号
            if !passwordInput.isEmpty {
                do {
                    try keychain?.setCredentialSecret(id: credentialID, secret: passwordInput)
                } catch {
                    NSLog("TermFlow：会话编辑器写 RDP 凭据失败（credential:%@）：%@",
                          credentialID.uuidString, String(describing: error))
                }
            }
        } else if config.auth == .password {
            if !passwordInput.isEmpty {
                do {
                    try vault.save(passwordInput, account: SecretStore.sessionAccount(config.id))
                } catch {
                    // 不静默吞：写加密库失败要在日志里暴露真实原因（钥匙串/主密钥问题等）
                    NSLog("TermFlow：会话编辑器写加密库失败（账号 session:%@）：%@",
                          config.id.uuidString, String(describing: error))
                }
            }
        } else {
            // 粘贴的私钥原文优先：落盘（0600）后把 keyPath 指向受管文件
            let pem = privateKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !pem.isEmpty {
                do {
                    config.keyPath = try ManagedKeyFile.write(pem, sessionID: config.id).path
                } catch {
                    NSLog("TermFlow：保存粘贴私钥失败（会话 %@）：%@",
                          config.id.uuidString, String(describing: error))
                }
            }
            // 口令留空 = 保持加密库里已有的口令
            if !keyPassphraseInput.isEmpty {
                do {
                    try vault.save(keyPassphraseInput, account: SecretStore.sessionAccount(config.id))
                } catch {
                    NSLog("TermFlow：会话编辑器写私钥口令失败（账号 session:%@）：%@",
                          config.id.uuidString, String(describing: error))
                }
            }
        }
        store.upsert(config)
        return config
    }
}

// MARK: - 凭据输入模型（连接时缺密码）

@MainActor
final class CredentialPromptModel: ObservableObject, Identifiable {

    enum Intent {
        case terminal
        case files
    }

    /// 凭据类型：会话密码 / 加密私钥口令（文案不同，存储与提交流程相同）
    enum Kind {
        case password
        case keyPassphrase

        var title: String {
            switch self {
            case .password: return "需要密码"
            case .keyPassphrase: return "需要私钥口令"
            }
        }

        var subtitle: String {
            switch self {
            case .password: return "密码"
            case .keyPassphrase: return "私钥口令（passphrase）"
            }
        }

        var saveLabel: String {
            switch self {
            case .password: return "保存密码（本地加密存储）"
            case .keyPassphrase: return "保存口令（本地加密存储）"
            }
        }
    }

    let config: SessionConfig
    let intent: Intent
    let kind: Kind
    /// v0.28.92：认证失败后重新输入凭据时，原失败标签需要原位替换（nil = 普通新建连接）
    var replaceID: UUID?

    @Published var password: String = ""
    @Published var saveToKeychain: Bool = true

    /// nonisolated 存储（Identifiable 要求）
    nonisolated let id: UUID

    init(config: SessionConfig, intent: Intent, kind: Kind = .password) {
        self.config = config
        self.intent = intent
        self.kind = kind
        self.id = config.id
    }
}

// MARK: - 主机密钥确认模型（TOFU：首次信任 / 变更警告）

@MainActor
final class HostKeyPromptModel: ObservableObject, Identifiable {

    let host: String
    let port: Int
    let challenge: HostKeyChallenge
    /// 已信任记录（非 nil = 主机密钥变更场景，对比展示）
    let existing: KnownHost?

    nonisolated let id = UUID()
    private(set) var isResolved = false
    private let continuation: CheckedContinuation<Bool, Never>
    private let onResolved: @MainActor (Bool) -> Void

    init(host: String, port: Int, challenge: HostKeyChallenge, existing: KnownHost?,
         continuation: CheckedContinuation<Bool, Never>,
         onResolved: @escaping @MainActor (Bool) -> Void) {
        self.host = host
        self.port = port
        self.challenge = challenge
        self.existing = existing
        self.continuation = continuation
        self.onResolved = onResolved
    }

    var endpointText: String { "\(host):\(port)" }
    var isKeyChange: Bool { existing != nil }

    /// 决策（一次性）：弹窗按钮或被关闭时调用
    func resolve(_ accepted: Bool) {
        guard !isResolved else { return }
        isResolved = true
        continuation.resume(returning: accepted)
        onResolved(accepted)
    }
}
