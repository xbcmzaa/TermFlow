import Foundation

// MARK: - RDP 服务器证书信任库（P2：TermFlow 自有信任决策，替代 FreeRDP 侧 TOFU 自动信任）
//
// 语义（需求 §3.5「保存服务器身份与证书指纹」+ 用户 P0 决策「必须移除 /cert:ignore 改为
// 明确证书策略」）：
// - 键为 host:port（服务器身份字面语义；与 SSH KnownHosts 同模式）
// - 值为证书 DER 的 SHA256 指纹（小写十六进制无分隔符——与 /cert:fingerprint:sha256:
//   <hex> 参数格式一致，compare_fingerprint_all 大小写/分隔符不敏感但本方统一规范形）
// - 同一 host:port 只保留最近一次信任的指纹（覆盖式，与 KnownHostsStore 一致）
// - 真实会话经 /cert:fingerprint:sha256:<指纹>,deny 钉死：命中即穿透 deny 静默放行
//   （tls.c is_accepted_fingerprint 在 deny 判定之前）；未命中被 deny 干净拒绝，
//   不再出现英文 SDL 证书窗
//
// 存储模式参照 KnownHostsStore（SQLite 表 + Codable 记录 + upsert，路径可注入便于测试）。

/// 已信任 RDP 服务器证书记录
struct RDPCertTrustRecord: Codable, Identifiable, Equatable {
    let host: String
    let port: Int
    /// 证书 DER 的 SHA256 指纹（小写十六进制、无分隔符）
    let fingerprintSHA256: String
    /// 证书主体摘要（变更对比展示；CN 或 SubjectSummary）
    let subjectSummary: String
    let firstTrustedAt: Date

    var id: String { "\(host):\(port)" }
}

@MainActor
final class RDPCertificateTrustStore: ObservableObject {

    @Published private(set) var records: [RDPCertTrustRecord] = []

    private let db: SQLiteDatabase

    init(database: SQLiteDatabase? = nil) {
        if let database {
            self.db = database
        } else if let shared = try? AppDatabase.shared() {
            self.db = shared
        } else if let memory = try? SQLiteDatabase(path: ":memory:") {
            self.db = memory
        } else {
            fatalError("SQLite 内存库无法初始化")
        }
        load()
    }

    // MARK: - 查询与写入

    func trusted(host: String, port: Int) -> RDPCertTrustRecord? {
        records.first { $0.host == host && $0.port == port }
    }

    /// 信任并保存（首次或覆盖）
    func trust(host: String, port: Int, fingerprintSHA256: String, subjectSummary: String) {
        let record = RDPCertTrustRecord(
            host: host,
            port: port,
            fingerprintSHA256: fingerprintSHA256.lowercased(),
            subjectSummary: subjectSummary,
            firstTrustedAt: Date()
        )
        if let idx = records.firstIndex(where: { $0.host == host && $0.port == port }) {
            records[idx] = record
        } else {
            records.append(record)
        }
        try? db.run(
            """
            INSERT INTO rdp_trusted_cert (host, port, fingerprintSHA256, subjectSummary, firstTrustedAt)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(host, port) DO UPDATE SET
                fingerprintSHA256 = excluded.fingerprintSHA256,
                subjectSummary = excluded.subjectSummary,
                firstTrustedAt = excluded.firstTrustedAt
            """,
            [
                .text(host),
                .int(Int64(port)),
                .text(record.fingerprintSHA256),
                .text(record.subjectSummary),
                .real(record.firstTrustedAt.timeIntervalSince1970),
            ]
        )
    }

    func remove(host: String, port: Int) {
        records.removeAll { $0.host == host && $0.port == port }
        try? db.run(
            "DELETE FROM rdp_trusted_cert WHERE host = ? AND port = ?",
            [.text(host), .int(Int64(port))]
        )
    }

    // MARK: - SQLite 读写

    private func load() {
        records = (try? db.query(
            """
            SELECT host, port, fingerprintSHA256, subjectSummary, firstTrustedAt
            FROM rdp_trusted_cert ORDER BY host, port
            """,
            map: Self.rowToRecord
        )) ?? []
    }

    nonisolated static func rowToRecord(_ row: SQLRow) -> RDPCertTrustRecord {
        RDPCertTrustRecord(
            host: row.text(0),
            port: Int(row.int(1)),
            fingerprintSHA256: row.text(2),
            subjectSummary: row.text(3),
            firstTrustedAt: Date(timeIntervalSince1970: row.double(4))
        )
    }
}
