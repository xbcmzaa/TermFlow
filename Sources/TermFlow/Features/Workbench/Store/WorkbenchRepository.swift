import Foundation

/// TF-OPS-01 / Phase 1：统一资源仓储（SQLite）。
///
/// 约束：
/// - 只做资源与引用关系的 CRUD；运行实例/遥测不落这里；
/// - 凭据内容不进入 SQLite（只存 `secretAccount` 指针）；
/// - 删除保护由调用方基于引用查询决定；仓储本身不做级联删除。
final class WorkbenchRepository {

    private let db: SQLiteDatabase

    init(db: SQLiteDatabase) {
        self.db = db
    }

    // MARK: - Identity

    func identities() throws -> [OpsIdentity] {
        try db.query("""
            SELECT id, name, username, authType, keyID, credentialID, certificateID, agentMode, agentIdentity, createdAt, updatedAt
            FROM ops_identity ORDER BY name COLLATE NOCASE
            """, map: Self.identity)
    }

    func identity(id: UUID) throws -> OpsIdentity? {
        try db.query("""
            SELECT id, name, username, authType, keyID, credentialID, certificateID, agentMode, agentIdentity, createdAt, updatedAt
            FROM ops_identity WHERE id = ?
            """, [.text(id.uuidString)], map: Self.identity).first
    }

    func upsert(_ identity: OpsIdentity) throws {
        try db.run("""
            INSERT INTO ops_identity (id, name, username, authType, keyID, credentialID, certificateID, agentMode, agentIdentity, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, username = excluded.username, authType = excluded.authType,
                keyID = excluded.keyID, credentialID = excluded.credentialID,
                certificateID = excluded.certificateID, agentMode = excluded.agentMode,
                agentIdentity = excluded.agentIdentity,
                updatedAt = excluded.updatedAt
            """, [
                .text(identity.id.uuidString), .text(identity.name), .text(identity.username),
                .text(identity.authType.rawValue),
                identity.keyID.map { .text($0.uuidString) } ?? .null,
                identity.credentialID.map { .text($0.uuidString) } ?? .null,
                identity.certificateID.map { .text($0.uuidString) } ?? .null,
                .text(identity.agentMode),
                .text(identity.agentIdentity),
                .real(identity.createdAt.timeIntervalSince1970),
                .real(identity.updatedAt.timeIntervalSince1970),
            ])
    }

    func deleteIdentity(id: UUID) throws {
        try db.run("DELETE FROM ops_identity WHERE id = ?", [.text(id.uuidString)])
    }

    // MARK: - SSH Key

    func sshKeys() throws -> [OpsSSHKey] {
        try db.query("""
            SELECT id, name, algorithm, publicKey, fingerprintSHA256, comment, secretAccount,
                   hasPassphrase, managedFilePath, source, createdAt, updatedAt
            FROM ops_ssh_key ORDER BY name COLLATE NOCASE
            """, map: Self.sshKey)
    }

    func sshKey(id: UUID) throws -> OpsSSHKey? {
        try db.query("""
            SELECT id, name, algorithm, publicKey, fingerprintSHA256, comment, secretAccount,
                   hasPassphrase, managedFilePath, source, createdAt, updatedAt
            FROM ops_ssh_key WHERE id = ?
            """, [.text(id.uuidString)], map: Self.sshKey).first
    }

    func upsert(_ key: OpsSSHKey) throws {
        try db.run("""
            INSERT INTO ops_ssh_key (id, name, algorithm, publicKey, fingerprintSHA256, comment, secretAccount,
                                     hasPassphrase, managedFilePath, source, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, algorithm = excluded.algorithm, publicKey = excluded.publicKey,
                fingerprintSHA256 = excluded.fingerprintSHA256, comment = excluded.comment,
                secretAccount = excluded.secretAccount, hasPassphrase = excluded.hasPassphrase,
                managedFilePath = excluded.managedFilePath, source = excluded.source,
                updatedAt = excluded.updatedAt
            """, [
                .text(key.id.uuidString), .text(key.name), .text(key.algorithm.rawValue),
                .text(key.publicKey), .text(key.fingerprintSHA256), .text(key.comment),
                .text(key.secretAccount), .int(key.hasPassphrase ? 1 : 0),
                key.managedFilePath.map { .text($0) } ?? .null,
                .text(key.source.rawValue),
                .real(key.createdAt.timeIntervalSince1970),
                .real(key.updatedAt.timeIntervalSince1970),
            ])
    }

    func deleteSSHKey(id: UUID) throws {
        try db.run("DELETE FROM ops_ssh_key WHERE id = ?", [.text(id.uuidString)])
    }

    // MARK: - Credential

    func credentials() throws -> [OpsCredential] {
        try db.query("""
            SELECT id, name, kind, username, secretAccount, createdAt, updatedAt
            FROM ops_credential ORDER BY name COLLATE NOCASE
            """, map: Self.credential)
    }

    func credential(id: UUID) throws -> OpsCredential? {
        try db.query("""
            SELECT id, name, kind, username, secretAccount, createdAt, updatedAt
            FROM ops_credential WHERE id = ?
            """, [.text(id.uuidString)], map: Self.credential).first
    }

    func upsert(_ credential: OpsCredential) throws {
        try db.run("""
            INSERT INTO ops_credential (id, name, kind, username, secretAccount, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, kind = excluded.kind, username = excluded.username,
                secretAccount = excluded.secretAccount, updatedAt = excluded.updatedAt
            """, [
                .text(credential.id.uuidString), .text(credential.name),
                .text(credential.kind.rawValue),
                credential.username.map { .text($0) } ?? .null,
                .text(credential.secretAccount),
                .real(credential.createdAt.timeIntervalSince1970),
                .real(credential.updatedAt.timeIntervalSince1970),
            ])
    }

    func deleteCredential(id: UUID) throws {
        try db.run("DELETE FROM ops_credential WHERE id = ?", [.text(id.uuidString)])
    }

    // MARK: - SSH Certificate

    func certificates() throws -> [OpsSSHCertificate] {
        try db.query("""
            SELECT id, name, certificateText, publicCertPath, keyType, baseAlgorithm, keyID,
                   principalsJSON, validAfter, validBefore, caFingerprintSHA256,
                   publicKeyFingerprintSHA256, createdAt, updatedAt
            FROM ops_ssh_certificate ORDER BY name COLLATE NOCASE
            """, map: Self.certificate)
    }

    func certificate(id: UUID) throws -> OpsSSHCertificate? {
        try db.query("""
            SELECT id, name, certificateText, publicCertPath, keyType, baseAlgorithm, keyID,
                   principalsJSON, validAfter, validBefore, caFingerprintSHA256,
                   publicKeyFingerprintSHA256, createdAt, updatedAt
            FROM ops_ssh_certificate WHERE id = ?
            """, [.text(id.uuidString)], map: Self.certificate).first
    }

    func upsert(_ certificate: OpsSSHCertificate) throws {
        let principalsJSON = (try? JSONEncoder().encode(certificate.principals))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        try db.run("""
            INSERT INTO ops_ssh_certificate (id, name, certificateText, publicCertPath, keyType,
                                             baseAlgorithm, keyID, principalsJSON, validAfter, validBefore,
                                             caFingerprintSHA256, publicKeyFingerprintSHA256, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, certificateText = excluded.certificateText,
                publicCertPath = excluded.publicCertPath, keyType = excluded.keyType,
                baseAlgorithm = excluded.baseAlgorithm, keyID = excluded.keyID,
                principalsJSON = excluded.principalsJSON, validAfter = excluded.validAfter,
                validBefore = excluded.validBefore, caFingerprintSHA256 = excluded.caFingerprintSHA256,
                publicKeyFingerprintSHA256 = excluded.publicKeyFingerprintSHA256,
                updatedAt = excluded.updatedAt
            """, [
                .text(certificate.id.uuidString),
                .text(certificate.name),
                .text(certificate.certificateText),
                .text(certificate.publicCertPath),
                .text(certificate.keyType),
                .text(certificate.baseAlgorithm),
                .text(certificate.keyID),
                .text(principalsJSON),
                certificate.validAfter.map { .real($0.timeIntervalSince1970) } ?? .null,
                certificate.validBefore.map { .real($0.timeIntervalSince1970) } ?? .null,
                .text(certificate.caFingerprintSHA256),
                .text(certificate.publicKeyFingerprintSHA256),
                .real(certificate.createdAt.timeIntervalSince1970),
                .real(certificate.updatedAt.timeIntervalSince1970),
            ])
    }

    func deleteCertificate(id: UUID) throws {
        try db.run("DELETE FROM ops_ssh_certificate WHERE id = ?", [.text(id.uuidString)])
    }

    /// 引用该证书的身份（删除保护）
    func identitiesReferencing(certificateID: UUID) throws -> [UUID] {
        try idList("SELECT id FROM ops_identity WHERE certificateID = ?", certificateID)
    }

    // MARK: - Proxy Profile

    func proxyProfiles() throws -> [OpsProxyProfile] {
        try db.query("""
            SELECT id, name, kind, host, port, username, credentialID, command, enabled, createdAt, updatedAt
            FROM ops_proxy_profile ORDER BY name COLLATE NOCASE
            """, map: Self.proxyProfile)
    }

    func proxyProfile(id: UUID) throws -> OpsProxyProfile? {
        try db.query("""
            SELECT id, name, kind, host, port, username, credentialID, command, enabled, createdAt, updatedAt
            FROM ops_proxy_profile WHERE id = ?
            """, [.text(id.uuidString)], map: Self.proxyProfile).first
    }

    func upsert(_ profile: OpsProxyProfile) throws {
        try db.run("""
            INSERT INTO ops_proxy_profile (id, name, kind, host, port, username, credentialID, command, enabled, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, kind = excluded.kind, host = excluded.host, port = excluded.port,
                username = excluded.username, credentialID = excluded.credentialID,
                command = excluded.command, enabled = excluded.enabled, updatedAt = excluded.updatedAt
            """, [
                .text(profile.id.uuidString), .text(profile.name), .text(profile.kind.rawValue),
                .text(profile.host), .int(Int64(profile.port)), .text(profile.username),
                profile.credentialID.map { .text($0.uuidString) } ?? .null,
                .text(profile.command), .int(profile.enabled ? 1 : 0),
                .real(profile.createdAt.timeIntervalSince1970),
                .real(profile.updatedAt.timeIntervalSince1970),
            ])
    }

    func deleteProxyProfile(id: UUID) throws {
        try db.run("DELETE FROM ops_proxy_profile WHERE id = ?", [.text(id.uuidString)])
    }

    // MARK: - Forward Rule

    func forwardRules(sessionID: UUID) throws -> [OpsForwardRule] {
        try db.query("""
            SELECT id, name, kind, sessionID, localHost, localPort, remoteHost, remotePort,
                   autoStart, autoResume, enabled, socksAuth, socksUsername, socksCredentialID,
                   createdAt, updatedAt
            FROM ops_forward_rule WHERE sessionID = ? ORDER BY createdAt, id
            """, [.text(sessionID.uuidString)], map: Self.forwardRule)
    }

    func allForwardRules() throws -> [OpsForwardRule] {
        try db.query("""
            SELECT id, name, kind, sessionID, localHost, localPort, remoteHost, remotePort,
                   autoStart, autoResume, enabled, socksAuth, socksUsername, socksCredentialID,
                   createdAt, updatedAt
            FROM ops_forward_rule ORDER BY createdAt, id
            """, map: Self.forwardRule)
    }

    func upsert(_ rule: OpsForwardRule) throws {
        try db.run("""
            INSERT INTO ops_forward_rule (id, name, kind, sessionID, localHost, localPort, remoteHost, remotePort,
                                          autoStart, autoResume, enabled, socksAuth, socksUsername, socksCredentialID,
                                          createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, kind = excluded.kind, sessionID = excluded.sessionID,
                localHost = excluded.localHost, localPort = excluded.localPort,
                remoteHost = excluded.remoteHost, remotePort = excluded.remotePort,
                autoStart = excluded.autoStart, autoResume = excluded.autoResume,
                enabled = excluded.enabled, socksAuth = excluded.socksAuth,
                socksUsername = excluded.socksUsername,
                socksCredentialID = excluded.socksCredentialID,
                updatedAt = excluded.updatedAt
            """, [
                .text(rule.id.uuidString), .text(rule.name), .text(rule.kind.rawValue),
                .text(rule.sessionID.uuidString), .text(rule.localHost),
                .int(Int64(rule.localPort)), .text(rule.remoteHost), .int(Int64(rule.remotePort)),
                .int(rule.autoStart ? 1 : 0), .int(rule.autoResume ? 1 : 0),
                .int(rule.enabled ? 1 : 0),
                .int(rule.socksAuthEnabled ? 1 : 0), .text(rule.socksUsername),
                rule.socksCredentialID.map { .text($0.uuidString) } ?? .null,
                .real(rule.createdAt.timeIntervalSince1970),
                .real(rule.updatedAt.timeIntervalSince1970),
            ])
    }

    func deleteForwardRule(id: UUID) throws {
        try db.run("DELETE FROM ops_forward_rule WHERE id = ?", [.text(id.uuidString)])
    }

    func deleteForwardRules(sessionID: UUID) throws {
        try db.run("DELETE FROM ops_forward_rule WHERE sessionID = ?", [.text(sessionID.uuidString)])
    }

    // MARK: - Monitor Panel

    func monitorPanels() throws -> [OpsMonitorPanel] {
        try db.query("""
            SELECT id, name, refreshInterval, layout, metricsJSON, createdAt, updatedAt
            FROM ops_monitor_panel ORDER BY name COLLATE NOCASE
            """, map: Self.monitorPanel)
    }

    func monitorPanel(id: UUID) throws -> OpsMonitorPanel? {
        try db.query("""
            SELECT id, name, refreshInterval, layout, metricsJSON, createdAt, updatedAt
            FROM ops_monitor_panel WHERE id = ?
            """, [.text(id.uuidString)], map: Self.monitorPanel).first
    }

    func upsert(_ panel: OpsMonitorPanel) throws {
        let metricsJSON = Self.encodeMetrics(panel.metrics)
        try db.run("""
            INSERT INTO ops_monitor_panel (id, name, refreshInterval, layout, metricsJSON, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                name = excluded.name, refreshInterval = excluded.refreshInterval,
                layout = excluded.layout, metricsJSON = excluded.metricsJSON, updatedAt = excluded.updatedAt
            """, [
                .text(panel.id.uuidString), .text(panel.name),
                .real(panel.refreshInterval), .text(panel.layout.rawValue), .text(metricsJSON),
                .real(panel.createdAt.timeIntervalSince1970),
                .real(panel.updatedAt.timeIntervalSince1970),
            ])
    }

    func deleteMonitorPanel(id: UUID) throws {
        try db.run("DELETE FROM ops_monitor_panel WHERE id = ?", [.text(id.uuidString)])
        try db.run("DELETE FROM ops_monitor_panel_host WHERE panelID = ?", [.text(id.uuidString)])
    }

    func panelHosts(panelID: UUID) throws -> [OpsMonitorPanelHost] {
        try db.query("""
            SELECT panelID, sessionID, sortOrder FROM ops_monitor_panel_host
            WHERE panelID = ? ORDER BY sortOrder, sessionID
            """, [.text(panelID.uuidString)]) { row in
            OpsMonitorPanelHost(
                panelID: UUID(uuidString: row.text(0)) ?? panelID,
                sessionID: UUID(uuidString: row.text(1)) ?? UUID(),
                sortOrder: Int(row.int(2))
            )
        }
    }

    func setPanelHosts(panelID: UUID, sessionIDs: [UUID]) throws {
        try db.exec("BEGIN IMMEDIATE")
        do {
            try db.run("DELETE FROM ops_monitor_panel_host WHERE panelID = ?", [.text(panelID.uuidString)])
            for (index, sessionID) in sessionIDs.enumerated() {
                try db.run("""
                    INSERT INTO ops_monitor_panel_host (panelID, sessionID, sortOrder) VALUES (?, ?, ?)
                    """, [.text(panelID.uuidString), .text(sessionID.uuidString), .int(Int64(index))])
            }
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
    }

    // MARK: - Note

    func notes() throws -> [OpsNote] {
        try db.query("""
            SELECT id, title, bodyMarkdown, groupName, createdAt, updatedAt
            FROM ops_note ORDER BY updatedAt DESC, id
            """, map: Self.note)
    }

    func note(id: UUID) throws -> OpsNote? {
        try db.query("""
            SELECT id, title, bodyMarkdown, groupName, createdAt, updatedAt
            FROM ops_note WHERE id = ?
            """, [.text(id.uuidString)], map: Self.note).first
    }

    func notes(matching query: String) throws -> [OpsNote] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try notes() }
        let pattern = "%\(trimmed)%"
        return try db.query("""
            SELECT id, title, bodyMarkdown, groupName, createdAt, updatedAt
            FROM ops_note
            WHERE title LIKE ? OR bodyMarkdown LIKE ? OR groupName LIKE ?
            ORDER BY updatedAt DESC, id
            """, [.text(pattern), .text(pattern), .text(pattern)], map: Self.note)
    }

    func upsert(_ note: OpsNote) throws {
        try db.run("""
            INSERT INTO ops_note (id, title, bodyMarkdown, groupName, createdAt, updatedAt)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title, bodyMarkdown = excluded.bodyMarkdown,
                groupName = excluded.groupName, updatedAt = excluded.updatedAt
            """, [
                .text(note.id.uuidString), .text(note.title), .text(note.bodyMarkdown),
                .text(note.group), .real(note.createdAt.timeIntervalSince1970),
                .real(note.updatedAt.timeIntervalSince1970),
            ])
    }

    func deleteNote(id: UUID) throws {
        try db.run("DELETE FROM ops_note WHERE id = ?", [.text(id.uuidString)])
        try db.run("DELETE FROM ops_note_host WHERE noteID = ?", [.text(id.uuidString)])
        try db.run("DELETE FROM ops_note_tag WHERE noteID = ?", [.text(id.uuidString)])
    }

    func noteHosts(noteID: UUID) throws -> [UUID] {
        try db.query("SELECT sessionID FROM ops_note_host WHERE noteID = ?",
                     [.text(noteID.uuidString)], map: { $0.text(0) })
            .compactMap { UUID(uuidString: $0) }
    }

    func noteIDs(forHostID sessionID: UUID) throws -> [UUID] {
        try db.query("SELECT noteID FROM ops_note_host WHERE sessionID = ?",
                     [.text(sessionID.uuidString)], map: { $0.text(0) })
            .compactMap { UUID(uuidString: $0) }
    }

    func setNoteHosts(noteID: UUID, sessionIDs: [UUID]) throws {
        try db.exec("BEGIN IMMEDIATE")
        do {
            try db.run("DELETE FROM ops_note_host WHERE noteID = ?", [.text(noteID.uuidString)])
            for sessionID in sessionIDs {
                try db.run("INSERT INTO ops_note_host (noteID, sessionID) VALUES (?, ?)",
                           [.text(noteID.uuidString), .text(sessionID.uuidString)])
            }
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
    }

    func removeHostLinks(sessionID: UUID) throws {
        try db.run("DELETE FROM ops_note_host WHERE sessionID = ?", [.text(sessionID.uuidString)])
        try db.run("DELETE FROM ops_monitor_panel_host WHERE sessionID = ?", [.text(sessionID.uuidString)])
    }

    func tags(noteID: UUID) throws -> [String] {
        try db.query("SELECT tag FROM ops_note_tag WHERE noteID = ? ORDER BY tag COLLATE NOCASE",
                     [.text(noteID.uuidString)], map: { $0.text(0) })
    }

    /// 全部标签（去重、按名称排序）：标签筛选栏与标签补全用。
    func allNoteTags() throws -> [String] {
        try db.query("SELECT DISTINCT tag FROM ops_note_tag ORDER BY tag COLLATE NOCASE",
                     map: { $0.text(0) })
    }

    /// 一次取回全部「笔记 → 标签」关系，避免列表逐行查询。
    func noteTagMap() throws -> [UUID: [String]] {
        let rows = try db.query("""
            SELECT noteID, tag FROM ops_note_tag ORDER BY tag COLLATE NOCASE
            """, map: { ($0.text(0), $0.text(1)) })
        var map: [UUID: [String]] = [:]
        for (noteID, tag) in rows {
            guard let id = UUID(uuidString: noteID) else { continue }
            map[id, default: []].append(tag)
        }
        return map
    }

    /// 按标签筛选笔记（任一标签命中即返回，与 UI 多选筛选语义一致）。
    func notes(taggedAnyOf tags: [String]) throws -> [OpsNote] {
        let normalized = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !normalized.isEmpty else { return try notes() }
        let placeholders = Array(repeating: "?", count: normalized.count).joined(separator: ",")
        return try db.query("""
            SELECT id, title, bodyMarkdown, groupName, createdAt, updatedAt
            FROM ops_note
            WHERE id IN (SELECT noteID FROM ops_note_tag WHERE tag IN (\(placeholders)))
            ORDER BY updatedAt DESC, id
            """, normalized.map { .text($0) }, map: Self.note)
    }

    func setTags(noteID: UUID, tags: [String]) throws {
        let normalized = Array(Set(tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty })).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        try db.exec("BEGIN IMMEDIATE")
        do {
            try db.run("DELETE FROM ops_note_tag WHERE noteID = ?", [.text(noteID.uuidString)])
            for tag in normalized {
                try db.run("INSERT INTO ops_note_tag (noteID, tag) VALUES (?, ?)",
                           [.text(noteID.uuidString), .text(tag)])
            }
            try db.exec("COMMIT")
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
    }

    // MARK: - 引用查询（删除保护）

    func sessionsReferencing(identityID: UUID) throws -> [UUID] {
        try sessionIDs("SELECT id FROM session WHERE identityID = ?", identityID)
    }

    func sessionsReferencing(proxyProfileID: UUID) throws -> [UUID] {
        try sessionIDs("SELECT id FROM session WHERE proxyProfileID = ?", proxyProfileID)
    }

    func sessionsReferencing(rdpCredentialID: UUID) throws -> [UUID] {
        try sessionIDs("SELECT id FROM session WHERE rdpCredentialID = ?", rdpCredentialID)
    }

    func identitiesReferencing(keyID: UUID) throws -> [UUID] {
        try idList("SELECT id FROM ops_identity WHERE keyID = ?", keyID)
    }

    func identitiesReferencing(credentialID: UUID) throws -> [UUID] {
        try idList("SELECT id FROM ops_identity WHERE credentialID = ?", credentialID)
    }

    func proxyProfilesReferencing(credentialID: UUID) throws -> [UUID] {
        try idList("SELECT id FROM ops_proxy_profile WHERE credentialID = ?", credentialID)
    }

    func panelIDs(forHostID sessionID: UUID) throws -> [UUID] {
        try idList("SELECT panelID FROM ops_monitor_panel_host WHERE sessionID = ?", sessionID)
    }

    private func sessionIDs(_ sql: String, _ id: UUID) throws -> [UUID] {
        // session.id 是 TEXT；这里复用 idList 的映射逻辑。
        try idList(sql, id)
    }

    private func idList(_ sql: String, _ id: UUID) throws -> [UUID] {
        try db.query(sql, [.text(id.uuidString)], map: { $0.text(0) })
            .compactMap { UUID(uuidString: $0) }
    }

    // MARK: - 行映射

    private static func identity(_ row: SQLRow) -> OpsIdentity {
        OpsIdentity(
            id: UUID(uuidString: row.text(0)) ?? UUID(),
            name: row.text(1),
            username: row.text(2),
            authType: OpsIdentityAuthType(rawValue: row.text(3)) ?? .password,
            keyID: UUID(uuidString: row.text(4)),
            credentialID: UUID(uuidString: row.text(5)),
            certificateID: UUID(uuidString: row.text(6)),
            agentMode: row.text(7),
            agentIdentity: row.text(8),
            createdAt: Date(timeIntervalSince1970: row.double(9)),
            updatedAt: Date(timeIntervalSince1970: row.double(10))
        )
    }

    private static func sshKey(_ row: SQLRow) -> OpsSSHKey {
        OpsSSHKey(
            id: UUID(uuidString: row.text(0)) ?? UUID(),
            name: row.text(1),
            algorithm: OpsSSHKeyAlgorithm(rawValue: row.text(2)) ?? .ed25519,
            publicKey: row.text(3),
            fingerprintSHA256: row.text(4),
            comment: row.text(5),
            secretAccount: row.text(6),
            hasPassphrase: row.int(7) != 0,
            managedFilePath: row.text(8).isEmpty ? nil : row.text(8),
            source: OpsSSHKeySource(rawValue: row.text(9)) ?? .generated,
            createdAt: Date(timeIntervalSince1970: row.double(10)),
            updatedAt: Date(timeIntervalSince1970: row.double(11))
        )
    }

    private static func credential(_ row: SQLRow) -> OpsCredential {
        OpsCredential(
            id: UUID(uuidString: row.text(0)) ?? UUID(),
            name: row.text(1),
            kind: OpsCredentialKind(rawValue: row.text(2)) ?? .sshPassword,
            username: row.text(3).isEmpty ? nil : row.text(3),
            secretAccount: row.text(4),
            createdAt: Date(timeIntervalSince1970: row.double(5)),
            updatedAt: Date(timeIntervalSince1970: row.double(6))
        )
    }

    private static func certificate(_ row: SQLRow) -> OpsSSHCertificate {
        let principals = (try? JSONDecoder().decode([String].self,
                                                    from: Data(row.text(7).utf8))) ?? []
        let validAfter = row.double(8)
        let validBefore = row.double(9)
        return OpsSSHCertificate(
            id: UUID(uuidString: row.text(0)) ?? UUID(),
            name: row.text(1),
            certificateText: row.text(2),
            publicCertPath: row.text(3),
            keyType: row.text(4),
            baseAlgorithm: row.text(5),
            keyID: row.text(6),
            principals: principals,
            validAfter: validAfter > 0 ? Date(timeIntervalSince1970: validAfter) : nil,
            validBefore: validBefore > 0 ? Date(timeIntervalSince1970: validBefore) : nil,
            caFingerprintSHA256: row.text(10),
            publicKeyFingerprintSHA256: row.text(11),
            createdAt: Date(timeIntervalSince1970: row.double(12)),
            updatedAt: Date(timeIntervalSince1970: row.double(13))
        )
    }

    private static func proxyProfile(_ row: SQLRow) -> OpsProxyProfile {
        OpsProxyProfile(
            id: UUID(uuidString: row.text(0)) ?? UUID(),
            name: row.text(1),
            kind: OpsProxyKind(rawValue: row.text(2)) ?? .socks5,
            host: row.text(3),
            port: Int(row.int(4)),
            username: row.text(5),
            credentialID: UUID(uuidString: row.text(6)),
            command: row.text(7),
            enabled: row.int(8) != 0,
            createdAt: Date(timeIntervalSince1970: row.double(9)),
            updatedAt: Date(timeIntervalSince1970: row.double(10))
        )
    }

    private static func forwardRule(_ row: SQLRow) -> OpsForwardRule {
        OpsForwardRule(
            id: UUID(uuidString: row.text(0)) ?? UUID(),
            name: row.text(1),
            kind: OpsForwardKind(rawValue: row.text(2)) ?? .local,
            sessionID: UUID(uuidString: row.text(3)) ?? UUID(),
            localHost: row.text(4),
            localPort: Int(row.int(5)),
            remoteHost: row.text(6),
            remotePort: Int(row.int(7)),
            autoStart: row.int(8) != 0,
            autoResume: row.int(9) != 0,
            enabled: row.int(10) != 0,
            socksAuthEnabled: row.int(11) != 0,
            socksUsername: row.text(12),
            socksCredentialID: row.text(13).isEmpty ? nil : UUID(uuidString: row.text(13)),
            createdAt: Date(timeIntervalSince1970: row.double(14)),
            updatedAt: Date(timeIntervalSince1970: row.double(15))
        )
    }

    private static func monitorPanel(_ row: SQLRow) -> OpsMonitorPanel {
        OpsMonitorPanel(
            id: UUID(uuidString: row.text(0)) ?? UUID(),
            name: row.text(1),
            refreshInterval: row.double(2),
            layout: OpsMonitorPanelLayout(rawValue: row.text(3)) ?? .list,
            metrics: decodeMetrics(row.text(4)),
            createdAt: Date(timeIntervalSince1970: row.double(5)),
            updatedAt: Date(timeIntervalSince1970: row.double(6))
        )
    }

    private static func note(_ row: SQLRow) -> OpsNote {
        OpsNote(
            id: UUID(uuidString: row.text(0)) ?? UUID(),
            title: row.text(1),
            bodyMarkdown: row.text(2),
            group: row.text(3),
            createdAt: Date(timeIntervalSince1970: row.double(4)),
            updatedAt: Date(timeIntervalSince1970: row.double(5))
        )
    }

    private static func encodeMetrics(_ metrics: [String]) -> String {
        guard let data = try? JSONEncoder().encode(metrics),
              let text = String(data: data, encoding: .utf8) else { return "[]" }
        return text
    }

    private static func decodeMetrics(_ text: String) -> [String] {
        guard let data = text.data(using: .utf8),
              let metrics = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return metrics
    }
}
