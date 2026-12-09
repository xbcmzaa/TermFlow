import Foundation
import Testing
@testable import TermFlow

// MARK: - Phase 1：资源模型

struct WorkbenchModelTests {

    @Test func identity完整性检查() {
        var identity = OpsIdentity(name: "", username: "", authType: .password)
        #expect(identity.validationIssues().contains("缺少身份名称"))
        #expect(identity.validationIssues().contains("缺少用户名"))
        #expect(identity.validationIssues().contains("密码认证缺少凭据引用"))

        identity.name = "生产"
        identity.username = "root"
        identity.credentialID = UUID()
        #expect(identity.validationIssues().isEmpty)

        identity.authType = .key
        #expect(identity.validationIssues().contains("SSH Key 认证缺少密钥引用"))
    }

    @Test func 代理配置校验() {
        var profile = OpsProxyProfile(name: "", kind: .socks5, host: "", port: 0)
        #expect(profile.validationIssues().contains("缺少代理名称"))
        #expect(profile.validationIssues().contains("缺少代理地址"))
        #expect(profile.validationIssues().contains("代理端口非法（1-65535）"))

        profile.name = "公司代理"
        profile.host = "127.0.0.1"
        profile.port = 1080
        #expect(profile.validationIssues().isEmpty)

        profile.kind = .command
        profile.command = "nc %h %p"
        #expect(profile.validationIssues().isEmpty)
        profile.command = "nc proxy"
        #expect(profile.validationIssues().contains("ProxyCommand 必须包含 %h 与 %p"))
    }

    @Test func 转发规则校验与旧规则桥接() {
        var rule = OpsForwardRule(name: "", kind: .local, sessionID: UUID(),
                                  localPort: 0, remoteHost: "", remotePort: 0)
        #expect(rule.validationIssues().contains("缺少规则名称"))
        #expect(rule.validationIssues().contains("本地端口非法（1-65535）"))
        #expect(rule.validationIssues().contains("缺少远端主机"))

        rule.name = "数据库"
        rule.localPort = 54320
        rule.remoteHost = "db.internal"
        rule.remotePort = 5432
        #expect(rule.validationIssues().isEmpty)

        let legacy = ForwardRule(localPort: 8080, remoteHost: "web", remotePort: 80)
        let bridged = OpsForwardRule.legacy(legacy, sessionID: UUID(), index: 0)
        #expect(bridged.id == legacy.id)
        #expect(bridged.kind == .local)
        #expect(bridged.localPort == 8080)
        #expect(bridged.remoteHost == "web")
        #expect(bridged.remotePort == 80)
    }

    @Test func 笔记标题推导() {
        var note = OpsNote()
        #expect(note.derivedTitle == "未命名笔记")
        note.bodyMarkdown = "# 部署记录\n\n内容"
        #expect(note.derivedTitle == "部署记录")
        note.title = "手工标题"
        #expect(note.derivedTitle == "手工标题")
    }

    @Test func 旧会话JSON无新字段时回落默认值() throws {
        let json = """
        {"id":"\(UUID().uuidString)","name":"旧会话","host":"192.0.2.1","port":22,
         "username":"root","auth":"password","keyPath":"","group":"","isFavorite":false,"forwards":[]}
        """
        let config = try JSONDecoder().decode(SessionConfig.self, from: Data(json.utf8))
        #expect(config.identityID == nil)
        #expect(config.proxyMode == .direct)
        #expect(config.proxyProfileID == nil)
        #expect(config.rdpCredentialID == nil)
    }

    @Test func 会话新字段可编解码() throws {
        var config = SessionConfig()
        config.identityID = UUID()
        config.proxyMode = .profile
        config.proxyProfileID = UUID()
        config.rdpCredentialID = UUID()
        let data = try JSONEncoder().encode(config)
        let decoded = try JSONDecoder().decode(SessionConfig.self, from: data)
        #expect(decoded.identityID == config.identityID)
        #expect(decoded.proxyMode == .profile)
        #expect(decoded.proxyProfileID == config.proxyProfileID)
        #expect(decoded.rdpCredentialID == config.rdpCredentialID)
    }
}

// MARK: - Phase 1：仓储与 schema v26

@MainActor
struct WorkbenchRepositoryTests {

    private struct Fixture {
        let dir: URL
        let dbPath: String
    }

    private func makeFixture() throws -> Fixture {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("xt-workbench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return Fixture(dir: dir, dbPath: dir.appendingPathComponent("test.sqlite").path)
    }

    private func teardown(_ f: Fixture) {
        try? FileManager.default.removeItem(at: f.dir)
        for suffix in ["-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: f.dbPath + suffix)
        }
    }

    @Test func schema版本为26且新表存在() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let db = try AppDatabase.openDatabase(at: f.dbPath)
        #expect(try db.scalarInt("PRAGMA user_version") == 26)
        let tables = try db.query(
            "SELECT name FROM sqlite_master WHERE type='table' ORDER BY name",
            map: { $0.text(0) }
        )
        for name in ["ops_identity", "ops_ssh_key", "ops_credential", "ops_proxy_profile",
                     "ops_forward_rule", "ops_monitor_panel", "ops_monitor_panel_host",
                     "ops_note", "ops_note_host", "ops_note_tag"] {
            #expect(tables.contains(name))
        }
    }

    @Test func 会话新字段通过SQLite往返() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let db = try AppDatabase.openDatabase(at: f.dbPath)
        let store = SessionStore(database: db)

        let identityID = UUID()
        let proxyID = UUID()
        let rdpCredentialID = UUID()
        var config = SessionConfig()
        config.host = "192.0.2.10"
        config.identityID = identityID
        config.proxyMode = .profile
        config.proxyProfileID = proxyID
        config.rdpCredentialID = rdpCredentialID
        store.upsert(config)

        let reloaded = SessionStore(database: db)
        let loaded = try #require(reloaded.sessions.first)
        #expect(loaded.identityID == identityID)
        #expect(loaded.proxyMode == .profile)
        #expect(loaded.proxyProfileID == proxyID)
        #expect(loaded.rdpCredentialID == rdpCredentialID)
    }

    @Test func 资源CRUD与引用查询() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let db = try AppDatabase.openDatabase(at: f.dbPath)
        let repo = WorkbenchRepository(db: db)

        let fixed = Date(timeIntervalSince1970: 1_700_000_000)

        var key = OpsSSHKey(name: "生产密钥", algorithm: .ed25519,
                            publicKey: "ssh-ed25519 AAAA",
                            fingerprintSHA256: "SHA256:abc",
                            secretAccount: "workbench.sshkey:test")
        key.createdAt = fixed
        key.updatedAt = fixed
        try repo.upsert(key)

        var credential = OpsCredential(name: "部署密码", kind: .sshPassword,
                                       secretAccount: "workbench.credential:test")
        credential.createdAt = fixed
        credential.updatedAt = fixed
        try repo.upsert(credential)

        var identity = OpsIdentity(name: "生产身份", username: "root", authType: .key)
        identity.keyID = key.id
        identity.credentialID = credential.id
        identity.createdAt = fixed
        identity.updatedAt = fixed
        try repo.upsert(identity)

        var proxy = OpsProxyProfile(name: "办公代理", kind: .socks5, host: "127.0.0.1", port: 1080)
        proxy.credentialID = credential.id
        proxy.createdAt = fixed
        proxy.updatedAt = fixed
        try repo.upsert(proxy)

        var sessionConfig = SessionConfig()
        sessionConfig.host = "192.0.2.20"
        sessionConfig.identityID = identity.id
        sessionConfig.proxyMode = .profile
        sessionConfig.proxyProfileID = proxy.id
        let store = SessionStore(database: db)
        store.upsert(sessionConfig)

        var rule = OpsForwardRule(name: "DB", kind: .local, sessionID: sessionConfig.id,
                                  localPort: 15432, remoteHost: "db.internal", remotePort: 5432,
                                  autoStart: true, autoResume: true)
        rule.createdAt = fixed
        rule.updatedAt = fixed
        try repo.upsert(rule)

        var panel = OpsMonitorPanel(name: "生产面板", refreshInterval: 5, layout: .list,
                                    metrics: ["cpu", "memory"])
        panel.createdAt = fixed
        panel.updatedAt = fixed
        try repo.upsert(panel)
        try repo.setPanelHosts(panelID: panel.id, sessionIDs: [sessionConfig.id])

        var note = OpsNote(title: "部署记录", bodyMarkdown: "# 部署记录\n步骤", group: "运维")
        note.createdAt = fixed
        note.updatedAt = fixed
        try repo.upsert(note)
        try repo.setNoteHosts(noteID: note.id, sessionIDs: [sessionConfig.id])
        try repo.setTags(noteID: note.id, tags: ["部署", "生产", "部署"])

        // 读取
        #expect(try repo.sshKey(id: key.id)?.fingerprintSHA256 == "SHA256:abc")
        #expect(try repo.identity(id: identity.id)?.keyID == key.id)
        #expect(try repo.credential(id: credential.id)?.kind == .sshPassword)
        #expect(try repo.proxyProfile(id: proxy.id)?.credentialID == credential.id)
        #expect(try repo.forwardRules(sessionID: sessionConfig.id).count == 1)
        #expect(try repo.forwardRules(sessionID: sessionConfig.id).first?.autoResume == true)
        #expect(try repo.monitorPanel(id: panel.id)?.metrics == ["cpu", "memory"])
        #expect(try repo.panelHosts(panelID: panel.id).map(\.sessionID) == [sessionConfig.id])
        #expect(Set(try repo.tags(noteID: note.id)) == Set(["部署", "生产"]))
        #expect(try repo.noteHosts(noteID: note.id) == [sessionConfig.id])
        #expect(try repo.notes(matching: "步骤").count == 1)

        // 引用查询
        #expect(try repo.sessionsReferencing(identityID: identity.id) == [sessionConfig.id])
        #expect(try repo.sessionsReferencing(proxyProfileID: proxy.id) == [sessionConfig.id])
        #expect(try repo.identitiesReferencing(keyID: key.id) == [identity.id])
        #expect(try repo.identitiesReferencing(credentialID: credential.id) == [identity.id])
        #expect(try repo.proxyProfilesReferencing(credentialID: credential.id) == [proxy.id])
        #expect(try repo.noteIDs(forHostID: sessionConfig.id) == [note.id])
        #expect(try repo.panelIDs(forHostID: sessionConfig.id) == [panel.id])

        // 删除主机关联：笔记保留
        try repo.removeHostLinks(sessionID: sessionConfig.id)
        #expect(try repo.note(id: note.id) != nil)
        #expect(try repo.noteHosts(noteID: note.id).isEmpty)
        #expect(try repo.panelHosts(panelID: panel.id).isEmpty)
    }

    @Test func 删除资源不级联到其他资源() throws {
        let f = try makeFixture()
        defer { teardown(f) }
        let db = try AppDatabase.openDatabase(at: f.dbPath)
        let repo = WorkbenchRepository(db: db)

        var key = OpsSSHKey(name: "K", secretAccount: "workbench.sshkey:k")
        try repo.upsert(key)
        var identity = OpsIdentity(name: "I", username: "root", authType: .key)
        identity.keyID = key.id
        try repo.upsert(identity)

        try repo.deleteSSHKey(id: key.id)
        // 身份仍在（引用完整性由上层展示/阻止，不由 SQLite 级联）
        #expect(try repo.identity(id: identity.id) != nil)
        #expect(try repo.identity(id: identity.id)?.keyID == key.id)
    }
}
