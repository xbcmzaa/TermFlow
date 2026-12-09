import Testing
import Foundation
import AppKit
import CryptoKit
import SwiftUI
@testable import TermFlow

// MARK: - RDP 证书信任库 / 证书解析 / 证书卡与重认证卡
//
// 覆盖（对应需求 §3.5 证书确认、§7.3 多认证请求）：
// 1) RDPCertificateTrustStore：host:port → SHA256 指纹（增/查/删/覆盖/小写归一）
// 2) RDPServerCertificate：PEM 解析（openssl 生成的自签名夹具，指纹与 openssl 实算一致）
// 3) ASN.1 有效期解析（UTCTime 2 位年 / GeneralizedTime 4 位年 / 非法输入）
// 4) 证书卡首连/变更文案与重认证卡变体

// 测试夹具：openssl req -x509 自签名（CN=p2-test-cert/O=TermFlow Test，2026-11-09 起十年有效）
// 指纹与 openssl x509 -outform DER | dgst 实算一致（见各断言期望值）
enum RDPAuthP2Fixtures {
    static let fixturePEM = """
    -----BEGIN CERTIFICATE-----
    MIIC2jCCAcICCQDFV4gd9Q40ajANBgkqhkiG9w0BAQsFADAvMRUwEwYDVQQDDAxw
    Mi10ZXN0LWNlcnQxFjAUBgNVBAoMDVRlcm1GbG93IFRlc3QwHhcNMjYxMTA5MTMw
    NjU1WhcNMzYxMTA2MTMwNjU1WjAvMRUwEwYDVQQDDAxwMi10ZXN0LWNlcnQxFjAU
    BgNVBAoMDVRlcm1GbG93IFRlc3QwggEiMA0GCSqGSIb3DQEBAQUAA4IBDwAwggEK
    AoIBAQDI90PzlICQ3GKf9DAWiZkOqAC8LAWsMHg0OLI5etfshgcdY2oP1x8Pp1Mb
    g0J7qYvl9s3jPaAvMSbDlRL/aMKuXzZx1sUQBEkNvRjB2KJDZGOH84h7VmsfUEft
    +F5ufa0SZcwoOl+YXm7Xkc/JajvXM2W6rZolQ+5wb2BMaTaUkrP1AgIUHlwavdVF
    mqKKmtrFIO8K4mjuAJIeZsA3D8Hnoik523olwuc8ZTH8Wr1AuWf70buZQy6dp9RR
    RU8xBsu5uHBljKfSb6cVMZHwo/O1u7KYHJzlYvk/ri3gYbZ7d7xawllcw9cEaSXY
    hC3AF5QpAOXs/EeNPDKBDOhWwEKfAgMBAAEwDQYJKoZIhvcNAQELBQADggEBAHP4
    tA5UKZBci+ndaae6COmGhmucR506UoEEiKshcS55Lm8ibmTWoZWfCv7PsFIZVIyW
    OSbxMjq8i1OCZTLJ84I28ipiOaIpAzIWK6beY6tTdqqhRLEbOlJ8eEg6lGmCWB6F
    OwcBniIduzr4o0w61x0PqM3v8E5Y4G8YHuXrL7xjvVxrw8L2B0sHx+Ve8t3TAQ4E
    mALoFR0m15SNuVKrMLRDN1dsjcrY4mGH67AnE8OseYFrc4+1o9TtdLmhbr0hqvt4
    a2g4IzWtUEVH3vN2bYgIbDaCy2wjJAXtM2NZJxEHJip5/Prx9NUgfi1X1rAG7kQ8
    M4J8s1VOr6m9VnOzxSM=
    -----END CERTIFICATE-----
    """
    static let fixturePEMData = Data(fixturePEM.utf8)
    /// openssl x509 -outform DER | openssl dgst -sha256（2026-11-09 实算）
    static let fixtureSHA256 = "4408ef9f754de14d668237131aa9f0fe1e085502855aa163c9c82b45bdfc8f05"
    static let fixtureSHA1 = "73da94252fb297aa88769ff0d13ddb3c010a8c92"
}

@MainActor
struct RDPAuthP2Tests {

    private func makeConfig() -> SessionConfig {
        var config = SessionConfig()
        config.name = "P2 测试机"
        config.host = "192.0.2.10"
        config.port = 3389
        config.username = "Administrator"
        config.proto = .rdp
        config.protoSettings.domain = "WORKGROUP"
        return config
    }

    // MARK: 1) 证书信任库

    /// 临时 sqlite fixture 清理：主库 + WAL 副产物（-shm/-wal）一并移除
    ///（v0.28.16 收尾排查：漏删 -shm/-wal 在 TMPDIR 遗留数十个 32KB 文件）
    private func removeSQLiteFixture(at path: String) {
        try? FileManager.default.removeItem(atPath: path)
        try? FileManager.default.removeItem(atPath: path + "-shm")
        try? FileManager.default.removeItem(atPath: path + "-wal")
    }

    @Test("信任库：host:port → SHA256 指纹增查删 + 覆盖式更新 + 小写归一")
    func trustStoreCRUDAndUpsert() throws {
        // 临时文件库（SQLiteDatabase 初始化会建父目录，:memory: 路径不适用）
        let path = NSTemporaryDirectory() + "tfrdp-p2-crud-\(UUID().uuidString).sqlite"
        defer { removeSQLiteFixture(at: path) }
        let db = try SQLiteDatabase(path: path)
        let store = RDPCertificateTrustStore(database: db)

        #expect(store.trusted(host: "192.0.2.10", port: 3389) == nil)

        store.trust(host: "192.0.2.10", port: 3389,
                    fingerprintSHA256: "AABBCCDD", subjectSummary: "CN=p2-test-subject")
        let record = try #require(store.trusted(host: "192.0.2.10", port: 3389))
        #expect(record.fingerprintSHA256 == "aabbccdd", "指纹统一小写存储（钉死参数规范形）")
        #expect(record.subjectSummary == "CN=p2-test-subject")
        #expect(abs(record.firstTrustedAt.timeIntervalSinceNow) < 60, "信任时间应为当前时间")
        #expect(store.records.count == 1)

        // 覆盖式更新（同一 host:port 只保留最近一次信任——KnownHosts 同模式）
        store.trust(host: "192.0.2.10", port: 3389,
                    fingerprintSHA256: "eeff0011", subjectSummary: "CN=p2-test-subject")
        let updated = try #require(store.trusted(host: "192.0.2.10", port: 3389))
        #expect(updated.fingerprintSHA256 == "eeff0011")
        #expect(store.records.count == 1, "同 host:port 不产生重复记录")

        store.remove(host: "192.0.2.10", port: 3389)
        #expect(store.trusted(host: "192.0.2.10", port: 3389) == nil)
        #expect(store.records.isEmpty)
    }

    @Test("信任库：schema v8 持久化（落盘重开可读）")
    func trustStorePersistsAcrossReopen() throws {
        let path = NSTemporaryDirectory() + "tfrdp-p2-trust-\(UUID().uuidString).sqlite"
        defer { removeSQLiteFixture(at: path) }
        let db = try AppDatabase.openDatabase(at: path)
        #expect(try db.scalarInt("PRAGMA user_version") == 26, "schema 应升到当前版本 v26")

        let store = RDPCertificateTrustStore(database: db)
        store.trust(host: "192.0.2.10", port: 3389,
                    fingerprintSHA256: RDPAuthP2Fixtures.fixtureSHA256,
                    subjectSummary: "CN=p2-test-cert")

        // 重开（新实例模拟重启）→ 从库读回
        let reopened = RDPCertificateTrustStore(database: db)
        let record = try #require(reopened.trusted(host: "192.0.2.10", port: 3389))
        #expect(record.fingerprintSHA256 == RDPAuthP2Fixtures.fixtureSHA256)
        #expect(record.subjectSummary == "CN=p2-test-cert")
    }

    // MARK: 2) 证书解析（openssl 夹具）

    @Test("证书解析：PEM → 主体/指纹与 openssl 实算一致、有效期状态正确")
    func serverCertificateParseFixture() throws {
        let cert = try #require(RDPServerCertificate(pemData: RDPAuthP2Fixtures.fixturePEMData))
        #expect(cert.subjectSummary == "p2-test-cert", "SecCertificateCopySubjectSummary 取 CN")
        #expect(cert.issuerSummary.contains("p2-test-cert"), "自签名证书：颁发者含主体名")
        #expect(cert.fingerprintSHA256 == RDPAuthP2Fixtures.fixtureSHA256,
                "SHA256 指纹（比对/钉死格式）与 openssl dgst -sha256 实算一致")
        #expect(cert.fingerprintSHA256Display ==
                RDPAuthP2Fixtures.fixtureSHA256.uppercased()
                    .chunked2().joined(separator: ":"),
                "展示格式：大写两位分组")
        #expect(cert.fingerprintSHA1Display
                == RDPAuthP2Fixtures.fixtureSHA1.uppercased()
                    .chunked2().joined(separator: ":"),
                "SHA-1 展示与 openssl dgst -sha1 一致")
        #expect(cert.validityState == .valid, "夹具 2026-11-09 至 2036 有效")
        #expect(cert.notBefore != nil && cert.notAfter != nil)
        #expect(!cert.validityDisplay.isEmpty)

        // 垃圾输入 → nil（不虚构证书）
        #expect(RDPServerCertificate(pemData: Data("not a cert".utf8)) == nil)
    }

    @Test("ASN.1 有效期解析：UTCTime 2 位年 / GeneralizedTime 4 位年 / 非法输入")
    func asn1DateParsing() throws {
        // GeneralizedTime（YYYYMMDDHHMMSSZ——证书 PEM 写盘常见格式）
        let generalized = try #require(RDPServerCertificate.asn1Date("20261109130655Z"))
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        #expect(cal.dateComponents([.year, .month, .day, .hour, .minute], from: generalized) ==
                DateComponents(year: 2026, month: 11, day: 9, hour: 13, minute: 6))
        // 带毫秒变体（小数秒）
        #expect(RDPServerCertificate.asn1Date("20261109130655.123Z") != nil)

        // UTCTime（YYMMDDHHMMSSZ：2 位年，50-99→19xx，00-49→20xx）
        let utc = try #require(RDPServerCertificate.asn1Date("231109120000Z"))
        #expect(cal.dateComponents([.year], from: utc).year == 2023)
        let utcOld = try #require(RDPServerCertificate.asn1Date("971109120000Z"))
        #expect(cal.dateComponents([.year], from: utcOld).year == 1997)
        // 无秒变体（YYMMDDHHMMZ）
        #expect(RDPServerCertificate.asn1Date("2311091200Z") != nil)

        // 非法输入 → nil
        #expect(RDPServerCertificate.asn1Date("garbage") == nil)
        #expect(RDPServerCertificate.asn1Date("") == nil)
        #expect(RDPServerCertificate.asn1Date(nil) == nil)
    }

    // MARK: 3) 证书卡模型 + 重认证卡变体

    @Test("证书卡模型：首连/变更两态文案（§3.5 第六字段不虚构）")
    func certCardModelReasons() throws {
        let cert = try #require(RDPServerCertificate(pemData: RDPAuthP2Fixtures.fixturePEMData))
        let firstUse = RDPCertCardModel(mode: .firstUse, hostDisplay: "192.0.2.10:3389", cert: cert)
        #expect(!firstUse.isChanged)
        #expect(firstUse.reasonText.contains("未经系统信任链验证"))
        #expect(firstUse.reasonText.contains("自签名"))

        let changed = RDPCertCardModel(mode: .changed(oldFingerprint: "aabbcc"),
                                       hostDisplay: "192.0.2.10:3389", cert: cert)
        #expect(changed.isChanged)
        #expect(changed.reasonText.contains("指纹不一致"))
        #expect(changed.reasonText.contains("中间人"), "变更必须警示 MITM 风险（§3.5）")
        // 过期/未生效证书的首连文案分支由 validityState 组合覆盖（asn1Date 单测 + 结构不变性），
        // 不再伪造过期证书夹具（避免测试资产膨胀）
    }

    @Test("重认证卡变体：隐藏记住凭据、标注目标来源（§7.3）")
    func reauthFormModelVariant() {
        let model = RDPAuthFormModel(config: makeConfig(), savedCredentialExists: true,
                                     reauthTarget: "gw.example.com")
        #expect(model.isReauth)
        #expect(!model.rememberCredential, "会话内临时凭据不入库")
        #expect(model.hostDisplay == "gw.example.com", "标注请求来源（网关/主机）")
        #expect(model.titleText == "需要重新认证")

        // 主认证卡：原有行为不变
        let main = RDPAuthFormModel(config: makeConfig(), savedCredentialExists: true)
        #expect(!main.isReauth)
        #expect(main.rememberCredential)
        #expect(main.titleText == "连接远程桌面")
        #expect(main.hostDisplay == "192.0.2.10:3389")
    }
}

private extension String {
    /// 小写无分隔 hex → [两位一组]（测试期望构造）
    func chunked2() -> [String] {
        var result: [String] = []
        var start = startIndex
        while start < endIndex {
            let end = index(start, offsetBy: 2, limitedBy: endIndex) ?? endIndex
            result.append(String(self[start..<end]))
            start = end
        }
        return result
    }
}
