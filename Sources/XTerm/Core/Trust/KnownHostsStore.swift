import Foundation

/// 已信任主机密钥记录（TOFU 模型，SQLite known_host 表）
/// 同一 host:port 只保留最近一次信任的密钥
struct KnownHost: Codable, Identifiable, Equatable {
    let host: String
    let port: Int
    let keyType: String
    /// OpenSSH wire 格式密钥的 base64——比对以 blob 全量精确匹配为准
    let blobBase64: String
    let fingerprint: String
    let firstTrustedAt: Date

    var id: String { "\(host):\(port)" }

    var blob: Data? { Data(base64Encoded: blobBase64) }
}

/// 主机密钥信任库：SQLite known_host 表读写（路径可注入，方便测试）
@MainActor
final class KnownHostsStore: ObservableObject {

    @Published private(set) var hosts: [KnownHost] = []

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

    func known(host: String, port: Int) -> KnownHost? {
        hosts.first { $0.host == host && $0.port == port }
    }

    /// 记录中密钥与挑战是否精确匹配
    func matches(record: KnownHost, challenge: HostKeyChallenge) -> Bool {
        guard let blob = record.blob else { return false }
        return blob == challenge.blob && record.keyType == challenge.keyType
    }

    /// 信任并保存（首次或覆盖）
    func trust(host: String, port: Int, challenge: HostKeyChallenge) {
        let record = KnownHost(
            host: host,
            port: port,
            keyType: challenge.keyType,
            blobBase64: challenge.blob.base64EncodedString(),
            fingerprint: challenge.fingerprint,
            firstTrustedAt: Date()
        )
        if let idx = hosts.firstIndex(where: { $0.host == host && $0.port == port }) {
            hosts[idx] = record
        } else {
            hosts.append(record)
        }
        try? db.run(
            """
            INSERT INTO known_host (host, port, keyType, blobBase64, fingerprint, firstTrustedAt)
            VALUES (?, ?, ?, ?, ?, ?)
            ON CONFLICT(host, port) DO UPDATE SET
                keyType = excluded.keyType, blobBase64 = excluded.blobBase64,
                fingerprint = excluded.fingerprint, firstTrustedAt = excluded.firstTrustedAt
            """,
            [
                .text(host),
                .int(Int64(port)),
                .text(challenge.keyType),
                .text(challenge.blob.base64EncodedString()),
                .text(challenge.fingerprint),
                .real(record.firstTrustedAt.timeIntervalSince1970),
            ]
        )
    }

    func remove(host: String, port: Int) {
        hosts.removeAll { $0.host == host && $0.port == port }
        try? db.run("DELETE FROM known_host WHERE host = ? AND port = ?", [.text(host), .int(Int64(port))])
    }

    // MARK: - SQLite 读写

    private func load() {
        hosts = (try? db.query(
            "SELECT host, port, keyType, blobBase64, fingerprint, firstTrustedAt FROM known_host ORDER BY host, port",
            map: KnownHostsStore.rowToKnownHost
        )) ?? []
    }

    nonisolated static func rowToKnownHost(_ row: SQLRow) -> KnownHost {
        KnownHost(
            host: row.text(0),
            port: Int(row.int(1)),
            keyType: row.text(2),
            blobBase64: row.text(3),
            fingerprint: row.text(4),
            firstTrustedAt: Date(timeIntervalSince1970: row.double(5))
        )
    }

    // MARK: - 旧 JSON 数据导入

    /// known_host 表为空且 dir 下存在旧 known_hosts.json 时导入，并把原文件改名归档
    nonisolated static func importLegacyJSON(db: SQLiteDatabase, dir: URL) {
        let legacy = dir.appendingPathComponent("known_hosts.json")
        guard let count = try? db.scalarInt("SELECT COUNT(*) FROM known_host"), count == 0,
              let data = try? Data(contentsOf: legacy) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let imported = try? decoder.decode([KnownHost].self, from: data) else { return }
        for record in imported {
            try? db.run(
                """
                INSERT INTO known_host (host, port, keyType, blobBase64, fingerprint, firstTrustedAt)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(host, port) DO NOTHING
                """,
                [
                    .text(record.host),
                    .int(Int64(record.port)),
                    .text(record.keyType),
                    .text(record.blobBase64),
                    .text(record.fingerprint),
                    .real(record.firstTrustedAt.timeIntervalSince1970),
                ]
            )
        }
        archiveLegacyFile(legacy, imported: imported.count, label: "已信任主机")
    }
}
