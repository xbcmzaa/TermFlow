import Testing
import Foundation
import AppKit
import CryptoKit
import SwiftUI
@testable import TermFlow

// MARK: - RDP 认证改造 P2：探针 / 证书信任库 / askpass 通道 / 指纹钉死
//
// 覆盖（对应需求 §3.5 证书确认、§7.3 多认证请求、验收表「成功判定事件化」「无明文密码」
// 「原 SDL 方案回退」）：
// 1) RDPCertificateTrustStore：host:port → SHA256 指纹（增/查/删/覆盖/小写归一）
// 2) probe 参数：+auth-only /from-stdin:force /cert:tofu 无头三件套（密码不进 argv）
// 3) session 参数证书三态：钉指纹穿透 deny / 干净 deny / legacy 回退 tofu
// 4) askpass 行协议 + UDS 服务器端到端（首答预置密码、二次经 MainActor 决策、停止后拒绝）
// 5) RDPServerCertificate：PEM 解析（openssl 生成的自签名夹具，指纹与 openssl 实算一致）
// 6) ASN.1 有效期解析（UTCTime 2 位年 / GeneralizedTime 4 位年 / 非法输入）
// 7) 启动器接线：session 模式挂 FREERDP_ASKPASS、probe 模式无头（/bin/cat 替身端到端）
// 8) 重认证卡变体（隐藏记住凭据、目标标注）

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
        #expect(try db.scalarInt("PRAGMA user_version") == 23, "schema 应升到 v23（transfer_job 增加协议与工作区归属列）")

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

    // MARK: 2) probe 参数

    @Test("探针参数：+auth-only / from-stdin:force / tofu 三件套，无头无窗口参数")
    func probeArgumentsAreForceAndHeadless() {
        let args = RDPLauncher.probeArguments(for: makeConfig())
        #expect(args.contains("+auth-only"), "auth-only：认证即退出（探测凭据真伪）")
        #expect(args.contains("/from-stdin:force"), ":force 解析期写 settings 密码（pre_connect 检查必需）")
        #expect(args.contains("/cert:tofu"), "tofu + 全新临时 XDG：首用必写 PEM（收割点）")
        #expect(args.contains("/v:192.0.2.10"))
        #expect(args.contains("/u:Administrator"))
        #expect(args.contains("/d:WORKGROUP"))
        #expect(!args.contains { $0.hasPrefix("/p:") }, "密码绝不进 argv")
        #expect(!args.contains { $0.hasPrefix("/w:") || $0.hasPrefix("/h:") || $0.hasPrefix("/bpp:") },
                "探针不拼桌面参数（auth-only 不创建窗口）")
        #expect(!args.contains("/clipboard") && !args.contains("+auto-reconnect"),
                "探针不带会话增强参数")
    }

    // MARK: 3) session 证书三态

    @Test("会话证书三态：钉指纹穿透 deny / 干净 deny / legacy 回退 tofu")
    func sessionCertPolicyThreeStates() {
        // 无钉指纹（探针判定系统信任证书）→ /cert:deny：未信任证书干净拒绝
        let denyArgs = RDPLauncher.sessionArguments(for: makeConfig(),
                                                    pinnedFingerprintSHA256: nil, legacy: false)
        #expect(denyArgs.contains("/cert:deny"))
        #expect(!denyArgs.contains("/cert:tofu"), "常规会话不再用 tofu（TermFlow 侧显式信任决策）")

        // 已信任指纹 → 钉死（tls.c:1812 is_accepted_fingerprint 在 deny 之前，命中穿透）
        let pinnedArgs = RDPLauncher.sessionArguments(
            for: makeConfig(),
            pinnedFingerprintSHA256: "ABCDEF0123456789", legacy: false)
        #expect(pinnedArgs.contains("/cert:fingerprint:sha256:abcdef0123456789,deny"),
                "指纹参数小写规范形 + deny 兜底（未命中即拒）")

        // 回退开关（验收表「原 SDL 方案回退」）→ 恢复 P0 行为
        let legacyArgs = RDPLauncher.sessionArguments(for: makeConfig(),
                                                       pinnedFingerprintSHA256: nil, legacy: true)
        #expect(legacyArgs.contains("/cert:tofu"))
        #expect(!legacyArgs.contains("/cert:deny"))

        // 任何路径不得无条件信任
        for args in [denyArgs, pinnedArgs, legacyArgs, RDPLauncher.probeArguments(for: makeConfig())] {
            #expect(!args.contains { $0.contains("cert:ignore") })
        }
    }

    // MARK: 4) askpass 行协议

    @Test("askpass 协议：base64 往返（prompt 内嵌真实换行）+ 目标提取")
    func askpassProtocolRoundtrip() {
        // FreeRDP popen 契约：prompt 含真实换行（单引号内多行参数）
        let prompt = "FreeRDP authentication\nCredentials required for gw.example.com"
        let line = RDPAskpassProtocol.requestLine(prompt: prompt)
        #expect(line.hasSuffix("\n"))
        #expect(!line.contains("\nCredentials"), "内嵌换行必须经 base64 转义（单行协议）")
        #expect(RDPAskpassProtocol.parseRequest(line) == prompt, "请求往返无损")

        let response = RDPAskpassProtocol.responseLine(password: "P2-pass-密码\n尾")
        #expect(RDPAskpassProtocol.parseResponse(response) == .password("P2-pass-密码\n尾"),
                "应答往返无损（密码可含换行/中文）")
        #expect(RDPAskpassProtocol.parseResponse(RDPAskpassProtocol.denyLine) == .deny)
        #expect(RDPAskpassProtocol.parseResponse("GARBAGE") == .deny, "格式不符按拒绝处理")

        // 目标提取（§7.3 区分网关/主机）
        #expect(RDPAskpassProtocol.target(from: prompt) == "gw.example.com")
        #expect(RDPAskpassProtocol.target(from: "裸提示") == "裸提示", "无标记时回退原文本")
    }

    @Test("askpass helper 参数解析：popen 形态识别 / 非 helper 形态放行")
    func askpassHelperSpecParsing() {
        let argv = ["/Applications/TermFlow.app/Contents/MacOS/TermFlow",
                    "--askpass", "--socket", "/var/folders/tfrdp-ask-Ab12Cd/s",
                    "FreeRDP authentication\nCredentials required for 192.0.2.10"]
        let spec = RDPAskpassHelper.parseSpec(from: argv)
        #expect(spec?.socketPath == "/var/folders/tfrdp-ask-Ab12Cd/s")
        #expect(spec?.prompt.contains("Credentials required for 192.0.2.10") == true)

        // 正常启动（无 --askpass）→ 必须放行（nil）
        #expect(RDPAskpassHelper.parseSpec(from: ["/Applications/TermFlow.app/Contents/MacOS/TermFlow"]) == nil)
        #expect(RDPAskpassHelper.parseSpec(from: ["--askpass"]) == nil, "缺 --socket 不视为 helper")
        #expect(RDPAskpassHelper.parseSpec(from: ["TermFlow", "--socket", "/x/y"]) == nil,
                "缺 --askpass 不视为 helper")
    }

    // MARK: 5) askpass UDS 服务器端到端（真实套接字 + helper 线上行为）

    @Test("askpass 服务器端到端：首答预置密码 → 二次 MainActor 决策 → 停止后拒绝")
    func askpassServerEndToEnd() async throws {
        let firstPassword = "P2-first-secret"
        let server = try RDPAskpassServer(firstPassword: firstPassword)
        let socketPath = server.socketPath
        server.onReauthRequest = { prompt in
            // 第 2+ 次请求：标注来源决策（生产路径走原生重认证卡）
            #expect(prompt.contains("192.0.2.10"))
            return .password("P2-reauth-secret")
        }
        server.start()

        // 模拟 FreeRDP popen 出的 helper（exchange 与真实 helper 进程同一线上行为）。
        // 必须在后台线程执行——服务器二次请求要跳 MainActor，主线程须保持可调度
        func helperExchange(prompt: String) async -> RDPAskpassDecision {
            await withCheckedContinuation { (cont: CheckedContinuation<RDPAskpassDecision, Never>) in
                DispatchQueue.global(qos: .userInitiated).async {
                    cont.resume(returning: RDPAskpassHelper.exchange(
                        socketPath: socketPath, prompt: prompt))
                }
            }
        }

        let prompt = "FreeRDP authentication\nCredentials required for 192.0.2.10"
        // 第 1 次：预置密码（启动时已知——探针/认证卡提交来源，无 UI 交互）
        let first = await helperExchange(prompt: prompt)
        #expect(first == .password(firstPassword))

        // 第 2 次：经 onReauthRequest MainActor 决策（重认证语义）
        let second = await helperExchange(prompt: prompt)
        #expect(second == .password("P2-reauth-secret"))

        // 停止（launcher 终止/退出）：连接拒绝 → helper DENY → freerdp 回落 stdin 兜底
        server.stop()
        let third = await helperExchange(prompt: prompt)
        #expect(third == .deny)
        #expect(!FileManager.default.fileExists(atPath: socketPath), "停止后套接字清理")
    }

    // MARK: 6) 证书解析（openssl 夹具）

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
        // GeneralizedTime（YYYYMMDDHHMMSSZ——FreeRDP PEM 写盘格式）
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

    // MARK: 7) 启动器接线（/bin/cat 替身）

    @Test("启动器接线：session 模式挂 FREERDP_ASKPASS + XDG 钉死；probe 模式无头临时 XDG")
    func launcherWiresAskpassAndProbeEnvironments() async throws {
        let cat = URL(fileURLWithPath: "/bin/cat")

        // session 模式：askpass 通道 + stdin 兜底
        let sessionLauncher = RDPLauncher(config: makeConfig(), executableURL: cat)
        #expect(sessionLauncher.launch(password: "P2-stdin-7f3a", mode: .session(pinnedFingerprintSHA256: nil)) == nil)
        let socketPath = try #require(sessionLauncher.askpassServer).socketPath
        #expect(sessionLauncher.lastLaunchEnvironment["FREERDP_ASKPASS"]?.contains("--askpass") == true)
        #expect(sessionLauncher.lastLaunchEnvironment["FREERDP_ASKPASS"]?.contains(socketPath) == true,
                "env 指向本进程套接字")
        #expect(sessionLauncher.lastLaunchEnvironment["XDG_CONFIG_HOME"]
                == RDPLauncher.rdpConfigHome.path, "证书存储钉死 App Support/TermFlow/rdp")
        #expect(sessionLauncher.lastLaunchEnvironment["SDL_VIDEODRIVER"] == "",
                "真实会话不设无头驱动（要 SDL 桌面窗）")
        // argv 无密码（askpass/env/stdin 三通道都不进 argv）
        #expect(!sessionLauncher.lastLaunchArguments.contains { $0.contains("P2-stdin-7f3a") })
        // 终止 → askpass 服务器随之停止、套接字清理
        sessionLauncher.terminate()
        #expect(sessionLauncher.askpassServer == nil)
        #expect(!FileManager.default.fileExists(atPath: socketPath), "terminate 后套接字清理")

        // probe 模式：无头 + 临时 XDG + 不挂 askpass
        let probeLauncher = RDPLauncher(config: makeConfig(), executableURL: cat)
        let result = await probeLauncher.runProbe(password: "P2-probe-9d2e")
        #expect(probeLauncher.lastLaunchEnvironment["SDL_VIDEODRIVER"] == "dummy")
        #expect(probeLauncher.lastLaunchEnvironment["FREERDP_ASKPASS"] == "",
                "探针不挂 askpass（密码经 :force 解析期读入 settings）")
        #expect(probeLauncher.lastLaunchEnvironment["XDG_CONFIG_HOME"] != RDPLauncher.rdpConfigHome.path,
                "探针用全新临时 XDG（保证 TOFU 首用必写 PEM）")
        // cat 退出码 1（参数被当文件名）→ v0.28.16 白名单 DISCONNECT=1 属良性结束；
        // 无 PEM 收割（替身引擎不产生证书）
        #expect(result.outcome == .exitedCleanly)
        #expect(result.harvestedPEM == nil, "替身引擎不产生证书")
    }

    @Test("探针 XDG 目录树：freerdp/server 预建 0700（真机实证 tofu 缺树即 TLS abort）")
    func probeXDGPrecreatesStoreTree() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("tfrdp-probe-tree-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        RDPLauncher.ensureCertificateStoreTree(at: root)

        let store = root.appendingPathComponent("freerdp/server", isDirectory: true)
        var isDir: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: store.path, isDirectory: &isDir) && isDir.boolValue,
                "freerdp/server 子树必须预建（FreeRDP 3.33.0 /cert:tofu 首用要求；缺树时 PEM 写不进、TLS 即 abort——192.0.2.10 真机整合验证实证）")
        let storePerms = try FileManager.default.attributesOfItem(atPath: store.path)[.posixPermissions] as? Int
        #expect(storePerms == 0o700, "证书材料目录须 0700")
        let rootPerms = try FileManager.default.attributesOfItem(atPath: root.path)[.posixPermissions] as? Int
        #expect(rootPerms == 0o700, "探针 XDG 根须 0700")

        // 幂等：重复应用不报错、不改权限、不破坏结构
        RDPLauncher.ensureCertificateStoreTree(at: root)
        #expect(FileManager.default.fileExists(atPath: store.path, isDirectory: &isDir) && isDir.boolValue)
        let storePerms2 = try FileManager.default.attributesOfItem(atPath: store.path)[.posixPermissions] as? Int
        #expect(storePerms2 == 0o700)
    }

    @Test("探针退出分类：auth-only 标记行归入既有凭据/失败分类")
    func probeOutcomeClassification() {
        // 错误密码（真实服务器实证的 auth-only stderr 形态：sdl_context.cpp:714）
        let rejected = [
            "[ERROR][com.freerdp.client.SDL] - Authentication only, ERRCONNECT_LOGON_FAILURE [0x00020014] Logon failed.",
        ]
        #expect(RDPLauncher.classify(terminationReason: .uncaughtSignal, exitStatus: 134,
                                     stderrLines: rejected, isProbe: true) == .credentialsRejected)
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 134,
                                     stderrLines: rejected, isProbe: true) == .credentialsRejected)
        // 成功（v0.28.16 修正为源码实证的真实形态）：auth-only 成功时
        // exitCode()=SUCCESS(0) 不覆盖 main 的 sdl_run rc——进程以 **1** 退出（不能只认
        // exit==0）；判据改用 thread_connect 的 WLOG_ERROR 定论行（cleanup 的 INFO 行
        // 在 Homebrew 构建中实证被过滤，不可依赖；"exit status 0" 核心行成败均出现，
        // 不可作判据）
        let succeeded = [
            "[ERROR][com.freerdp.core] - [freerdp_connect_begin]: Authentication only, exit status 0",
            "[ERROR][com.freerdp.client.SDL] - [sdl_client_thread_connect]: Authentication only, ERRCONNECT_SUCCESS [0x00000000] Success",
        ]
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 1,
                                     stderrLines: succeeded, isProbe: true) == .exitedCleanly)
        // 成功定论行优先于残留凭据标记（成功为最终状态定论）
        #expect(RDPLauncher.classify(
            terminationReason: .exit, exitStatus: 1,
            stderrLines: succeeded + ["[ERROR] ... ERRCONNECT_LOGON_FAILURE [0x00020014]"],
            isProbe: true
        ) == .exitedCleanly)
        // 证书被拒（错误指纹 + deny 的 TLS 阶段失败形态）
        let denied = ["[ERROR] ... ERRCONNECT_SECURITY_NEGO_CONNECT_FAILED [0x0000000C]"]
        #expect(RDPLauncher.classify(terminationReason: .uncaughtSignal, exitStatus: 134,
                                     stderrLines: denied, isProbe: true) == .securityNegotiationFailed)
    }

    @Test("会话良性结束白名单：正常断开不弹失败卡（v0.28.16/17，sdl::error 枚举实证）")
    func classifySessionBenignEnds() {
        // 本地关窗/干净结束：error_info==0 → exitCode()=0 → main 返回 sdl_run rc=1
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 1,
                                     stderrLines: [], isProbe: false) == .exitedCleanly)
        // 用户注销：ERRINFO_LOGOFF_BY_USER → DISCONNECT_BY_USER(11)
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 11,
                                     stderrLines: [], isProbe: false) == .exitedCleanly)
        // LOGOFF 特例（上游 XP 断言修正路径）→ 2
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 2,
                                     stderrLines: [], isProbe: false) == .exitedCleanly)
        // v0.28.17：关窗中止 CONNECT_CANCELLED=145（client.c "Connection aborted by
        // user" 真机实证关窗路径）——**同码异义**按 isProbe 区分：
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 145,
                                     stderrLines: [], isProbe: false) == .exitedCleanly)
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 145,
                                     stderrLines: [], isProbe: true) == .connectFailed,
                "探针语义下 145=中止未验证，必须失败（凭据未验证不得当成功）")
        // 探针成功标记优先于 145 时序竞态（abort 唤醒等待 → 145 退出但定论行已在）
        #expect(RDPLauncher.classify(
            terminationReason: .exit, exitStatus: 145,
            stderrLines: ["[ERROR] ... Authentication only, ERRCONNECT_SUCCESS [0x00000000] Success"],
            isProbe: true
        ) == .exitedCleanly)
        // 失败码不得进白名单：CONN_FAILED=131（未映射错误缺省）、
        // CONNECT_TRANSPORT_FAILED=147、LOGON_FAILURE=134（探针实证）
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 131,
                                     stderrLines: [], isProbe: false) == .connectFailed)
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 147,
                                     stderrLines: [], isProbe: false) == .connectFailed)
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 134,
                                     stderrLines: ["ERRCONNECT_LOGON_FAILURE [0x00020014]"],
                                     isProbe: false) == .credentialsRejected)
        // 白名单不吞信号崩溃（.uncaughtSignal 仍按标记归因）
        #expect(RDPLauncher.classify(terminationReason: .uncaughtSignal, exitStatus: 11,
                                     stderrLines: [], isProbe: false) == .connectFailed)
    }

    // MARK: 8) 证书卡模型 + 重认证卡变体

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
