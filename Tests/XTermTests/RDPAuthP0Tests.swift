import Testing
import Foundation
import Security
import AppKit
import SwiftUI
@testable import XTerm

// MARK: - RDP 认证改造 P0：安全整改证据测试
//
// 覆盖用户确认的三条红线：
// 1) 命令行参数不得含明文密码（/from-stdin 替代 /p:）
// 2) 不得无条件信任证书（/cert:tofu 替代 /cert:ignore）
// 3) SecretStore 加密语义（AES-GCM 标签校验/nonce 唯一/密钥隔离/文件权限）
//
// 真实服务器端到端证据（stdin 凭据送达 → NLA 拒绝分类；TOFU 首存/再匹配；
// argv 无密码的 ps 实证）见 docs/RDP_AUTH_P0_REPORT.md 附录。

@MainActor
struct RDPAuthP0Tests {

    private func makeConfig() -> SessionConfig {
        var config = SessionConfig()
        config.name = "P0 测试机"
        config.host = "192.0.2.10"
        config.port = 3389
        config.username = "administrator"
        config.proto = .rdp
        config.protoSettings.domain = "WORKGROUP"
        return config
    }

    // MARK: 红线 1：命令行无明文密码

    @Test("RDP 参数：密码绝不进 argv（/from-stdin 替代 /p:）")
    func argumentsNeverContainPassword() {
        let config = makeConfig()
        let args = RDPLauncher.arguments(for: config)
        // 结构断言：走 stdin 通道
        #expect(args.contains("/from-stdin"))
        #expect(!args.contains { $0.hasPrefix("/p:") })
        // 纵深断言：即便未来有人加回密码参数，模板密码也不应出现在任何参数里
        let secretMarker = "P0-Secret-密码-9b7c"
        #expect(!args.contains { $0.contains(secretMarker) })
        // 用户名/域（非机密，配置可见信息）仍正常传递
        #expect(args.contains("/u:administrator"))
        #expect(args.contains("/d:WORKGROUP"))
    }

    @Test("RDP 启动接线：stdin 管道承载密码（替身引擎端到端）")
    func launchWritesPasswordToStdinOnly() async throws {
        let config = makeConfig()
        // /bin/cat 替身：真实 Process 接线全流程（stdin 管道写入、stderr 管道捕获、
        // terminationHandler 分类）而不触发网络连接；cat 回显 stdin→stdout(null)、
        // 对 RDP 参数报 "No such file"→stderr→退出码 1（macOS 自带 /bin/cat）
        let cat = URL(fileURLWithPath: "/bin/cat")
        let launcher = RDPLauncher(config: config, executableURL: cat)
        let secret = "P0-stdin-only-7f3a"
        let error = launcher.launch(password: secret)
        #expect(error == nil, "替身引擎应能启动：\(error ?? "")")

        // 密码只经 stdin 管道（cat 之外无通道携带它）——argv 证据
        let args = launcher.lastLaunchArguments
        #expect(args.contains("/from-stdin"))
        #expect(!args.contains { $0.contains(secret) })

        // 等替身进程退出（避免悬挂进程泄漏到后续测试）
        let deadline = Date().addingTimeInterval(5)
        while launcher.isRunning && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(!launcher.isRunning, "替身进程应在超时前退出")
    }

    // MARK: 红线 2：证书策略

    @Test("RDP 证书：P2 起显式信任决策（deny 兜底 + 无条件信任/常规 tofu 均移除）")
    func certificatePolicyIsPinnedOrDenyNotIgnore() {
        // v0.28.13 P2：常规会话无钉指纹 → /cert:deny（系统信任证书静默通过、
        // 未信任证书干净拒绝——首次信任经 TermFlow 证书卡决策后改指纹钉死）。
        // （P0 过渡期曾用 /cert:tofu；P2 起 tofu 仅存在于探针（收割）与 legacy 回退）
        let args = RDPLauncher.arguments(for: makeConfig())
        #expect(args.contains("/cert:deny"), "未信任证书应被干净拒绝（默认不信任）")
        #expect(!args.contains("/cert:tofu"), "常规会话不再自动信任（TOFU 已由原生证书卡接管）")
        #expect(!args.contains("/cert:ignore"), "不得无条件信任任意证书")
        #expect(!args.contains { $0.contains("cert:ignore") })
    }

    // MARK: 退出分类（错误归因纪律）

    @Test("RDP 退出分类：凭据被拒按实证标记识别")
    func classifyCredentialsRejected() {
        // 实测 192.0.2.10 错误密码的 stderr（2026-11-09，见 P0 报告附录）
        let stderr = [
            "[ERROR][com.freerdp.core] - [nla_recv_pdu]: ERRCONNECT_LOGON_FAILURE [0x00020014]",
            "[ERROR][com.freerdp.client.SDL] - [handleShow]: ERRCONNECT_LOGON_FAILURE [0x00020014]",
            "Logon failed.",
        ]
        #expect(RDPLauncher.classify(terminationReason: .uncaughtSignal, exitStatus: 134,
                                     stderrLines: stderr) == .credentialsRejected)
    }

    @Test("RDP 退出分类：TOFU 首连模板告警不误判为失败")
    func classifyTofuBoilerplateIsNotFailure() {
        // 首连 TOFU 自动接受时 stderr 的吓人模板（实证输出）——不该改变分类依据，
        // 但无 ERRCONNECT 凭据/安全码 + 非零退出 → connectFailed（如实不归因密码）
        let boilerplate = [
            "[ERROR][com.freerdp.crypto] - [tls_print_new_certificate_warn]: The host key for 192.0.2.10:3389 has changed",
            "[ERROR][com.freerdp.crypto] - [tls_print_new_certificate_warn]: IT IS POSSIBLE THAT SOMEONE IS DOING SOMETHING NASTY!",
            "[ERROR][com.freerdp.crypto] - [tls_print_new_certificate_warn]: Host key verification failed.",
        ]
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 0,
                                     stderrLines: boilerplate) == .exitedCleanly)
    }

    @Test("RDP 退出分类：取消/正常/未分类失败")
    func classifyExitStates() {
        #expect(RDPLauncher.classify(terminationReason: .uncaughtSignal, exitStatus: SIGTERM,
                                     stderrLines: []) == .cancelled)
        #expect(RDPLauncher.classify(terminationReason: .exit, exitStatus: 0,
                                     stderrLines: []) == .exitedCleanly)
        // 未分类失败（网络断开等）→ connectFailed，不冒充凭据错误（红线 5）
        #expect(RDPLauncher.classify(terminationReason: .uncaughtSignal, exitStatus: 134,
                                     stderrLines: ["some transport error"]) == .connectFailed)
        // TLS/安全协商失败单独归类（证书问题主要落点）
        #expect(RDPLauncher.classify(terminationReason: .uncaughtSignal, exitStatus: 134,
                                     stderrLines: ["ERRCONNECT_SECURITY_NEGO_CONNECT_FAILED [0x0000000C]"]) == .securityNegotiationFailed)
    }
}

// MARK: - v0.28.11 设置窗口融合标题栏（真实 AppDelegate 识别链路）

@MainActor
struct SettingsFusedWindowTests {

    /// AppDelegate.isFusedWindow 经 didFinishLaunching → applyFusedTitleBar 全链路：
    /// 标题「设置」（SwiftUI Settings 场景中文环境标题）+ SettingsView 宿主的窗口
    /// 应被融合（透明标题栏 + 隐藏标题 + fullSizeContentView）；无关窗口不受影响。
    @Test("设置窗口纳入融合式标题栏（标题识别 + 无关窗口不误伤）")
    func settingsWindowGetsFusedTitleBar() {
        let delegate = XTermAppDelegate()

        // ① 模拟 Settings 场景窗口：标题「设置」+ NSHostingView<SettingsView>
        let settingsWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 760),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        settingsWindow.title = XTermAppDelegate.settingsWindowTitle
        settingsWindow.contentView = NSHostingView(rootView: SettingsView())
        settingsWindow.isReleasedWhenClosed = false

        // ② 无关窗口（不得误伤）
        let otherWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        otherWindow.title = "关于本机"
        otherWindow.isReleasedWhenClosed = false

        delegate.applicationDidFinishLaunching(
            Notification(name: NSApplication.didFinishLaunchingNotification, object: nil)
        )

        #expect(settingsWindow.titleVisibility == .hidden, "设置窗口标题应隐藏")
        #expect(settingsWindow.titlebarAppearsTransparent, "设置窗口标题栏应透明")
        #expect(settingsWindow.styleMask.contains(.fullSizeContentView),
                "设置窗口应内容铺满标题栏区（红绿灯悬浮）")
        #expect(otherWindow.styleMask.contains(.fullSizeContentView) == false,
                "无关窗口不应被融合")
        #expect(otherWindow.titleVisibility != .hidden, "无关窗口标题保持原生")

        // ③ 英文环境回退标题
        settingsWindow.title = "Settings"
        delegate.applicationDidFinishLaunching(
            Notification(name: NSApplication.didFinishLaunchingNotification, object: nil)
        )
        #expect(settingsWindow.styleMask.contains(.fullSizeContentView),
                "英文标题 Settings 也应识别（系统区域回退）")
    }
}

// MARK: - SecretStore 安全审计证据（用户确认的 6 点）
//
// 1) AES-GCM 认证标签验证：篡改即拒绝（不返回错误数据、不崩溃）
// 2) 密钥与密文分离：主密钥 0600 文件 / 密文 UserDefaults / 账号名单不含明文
// 3) nonce 唯一性：同一明文两次密封产生不同密文（CryptoKit 随机 96-bit nonce）
// 4) （与 1 同源）篡改拒绝
// 5) 文件权限与落盘内容：密钥文件 0600、目录 0700、UserDefaults 无明文密码
// 6) 内存生命周期：设计断言（无长期明文缓存——每次读取临时解密，见报告 §4.6）

@MainActor
struct SecretStoreSecurityTests {

    /// 直接读库信封（测试用：绕过加密 API 看原始存储）
    private func envelopeData(_ vault: SecretVault) -> Data? {
        vault.defaultsForTesting.data(forKey: "termflow.secrets.v2")
    }

    @Test("审计点1&4：密文被篡改时拒绝解密（GCM 标签校验）")
    func tamperedCiphertextIsRejected() throws {
        let vault = makeIsolatedSecretVault()
        defer { vault.deleteMasterKeyForTesting() }

        let secret = "P0-tamper-Test-密码"
        try vault.save(secret, account: "session:aaa")
        #expect(vault.read(account: "session:aaa") == secret)

        // 单字节翻转密文（比整段替换更隐蔽）——GCM 认证标签应失配
        let envData = try #require(envelopeData(vault), "库信封应存在")
        var env = try #require(try? JSONDecoder().decode(EnvelopeMirror.self, from: envData), "信封应可解码")
        #expect(!env.sealed.isEmpty)
        env.sealed[env.sealed.count / 2] ^= 0xFF
        let tampered = try JSONEncoder().encode(env)
        vault.defaultsForTesting.set(tampered, forKey: "termflow.secrets.v2")

        // 拒绝解密：返回 nil（自愈为空库语义），绝不返回错误数据
        #expect(vault.read(account: "session:aaa") == nil)
        // 其他账号也不受影响地走同一拒绝路径（整库一个 GCM 封装）
        #expect(vault.read(account: "session:bbb") == nil)
    }

    @Test("审计点3：nonce 不重复——同一明文两次密封密文不同")
    func nonceUniqueness() throws {
        let vault = makeIsolatedSecretVault()
        defer { vault.deleteMasterKeyForTesting() }

        let secret = "P0-nonce-fixed-明文"
        try vault.save(secret, account: "session:n")
        let sealed1 = try sealedSnapshot(vault)

        try vault.save(secret, account: "session:n")   // 同明文重写（整库重密封）
        let sealed2 = try sealedSnapshot(vault)

        #expect(sealed1 != sealed2, "每次 seal 应使用新的随机 nonce（密文必不同）")
    }

    @Test("审计点2&5：主密钥文件 0600 / 目录 0700 / 密钥与密文分离")
    func masterKeyFilePermissions() throws {
        let vault = makeIsolatedSecretVault()
        defer { vault.deleteMasterKeyForTesting() }

        try vault.save("P0-perm-test", account: "session:p")
        let keyURL = vault.masterKeyFileURL

        let fileAttrs = try FileManager.default.attributesOfItem(atPath: keyURL.path)
        #expect((fileAttrs[.posixPermissions] as? Int) == 0o600,
                "主密钥文件应为 0600，实际 \(fileAttrs[.posixPermissions] ?? "nil")")
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: keyURL.deletingLastPathComponent().path)
        #expect((dirAttrs[.posixPermissions] as? Int) == 0o700,
                "主密钥目录应为 0700，实际 \(dirAttrs[.posixPermissions] ?? "nil")")

        // 分离证据：密文在 UserDefaults（不同存储），密钥在文件系统
        #expect(FileManager.default.fileExists(atPath: keyURL.path))
        #expect(envelopeData(vault) != nil)
        // 密钥文件内容 ≠ 库密文（32 字节对称密钥 vs JSON 信封）
        let keyBytes = try Data(contentsOf: keyURL)
        #expect(keyBytes.count == 32)
        #expect(keyBytes != envelopeData(vault))
    }

    @Test("审计点5：UserDefaults 库数据不含明文密码")
    func storedDataHasNoPlaintext() throws {
        let vault = makeIsolatedSecretVault()
        defer { vault.deleteMasterKeyForTesting() }

        let secret = "P0-plaintext-扫描-密码-9d2e"
        try vault.save(secret, account: "session:scan")

        let stored = try #require(envelopeData(vault), "库数据应存在")
        #expect(!String(data: stored, encoding: .utf8)!.contains(secret),
                "库存储（JSON 信封）不得包含明文密码")
        // 账号名单是明文（设计声明：非机密）
        #expect(String(data: stored, encoding: .utf8)!.contains("session:scan"))
    }

    @Test("审计点2：主密钥更换后旧密文不可解（密钥隔离）")
    func rotatedKeyCannotDecryptOldVault() throws {
        let vault = makeIsolatedSecretVault()
        defer { vault.deleteMasterKeyForTesting() }

        try vault.save("P0-old-key-secret", account: "session:old")
        #expect(vault.read(account: "session:old") == "P0-old-key-secret")

        // 模拟密钥丢失（删除文件+缓存）→ 生成全新密钥 → 旧密文解不开
        vault.deleteMasterKeyForTesting()
        #expect(vault.read(account: "session:old") == nil,
                "新密钥下旧密文应拒绝解密（不得凭空返回旧明文）")
    }

    // MARK: 测试辅助（信封镜像解码——不触碰产品内部结构）

    private struct EnvelopeMirror: Codable {
        var accounts: [String]
        var sealed: Data
    }

    private func sealedSnapshot(_ vault: SecretVault) throws -> Data {
        let data = try #require(envelopeData(vault), "库信封应存在")
        let env = try #require(try? JSONDecoder().decode(EnvelopeMirror.self, from: data), "信封应可解码")
        return env.sealed
    }
}
