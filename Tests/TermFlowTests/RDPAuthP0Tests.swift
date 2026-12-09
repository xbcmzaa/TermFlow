import Testing
import Foundation
import Security
import AppKit
import SwiftUI
@testable import TermFlow

// MARK: - v0.28.14 设置窗口 macOS 27 系统设置形态（真实 AppDelegate 链路）

@MainActor
struct SettingsWindowNativeTitleBarTests {

    /// 设置窗口形态三路应用（视图挂接 SettingsWindowTreatment / 标题识别 / applySettingsWindowForm）
    /// 之标题识别路径经 didFinishLaunching → applyFusedTitleBar 全链路：
    /// 设置窗（标题「设置」/"Settings"）＝透明标题栏（侧栏材质通顶）+ 标题可见悬浮
    /// （free-floating）+ 补齐被场景默认禁用的最小化/缩放（实测 rawValue 32771 缺
    /// .miniaturizable/.resizable，按钮灰色不可用——用户要求检查项）；
    /// 主工作台窗口仍为旧融合形态；无关窗口不受影响。
    @Test("设置窗口 macOS 27 形态（侧栏通顶+标题悬浮+三键可用）；主工作台仍融合")
    func settingsWindowGetsMacOS27Form() {
        let delegate = TermFlowAppDelegate()

        // ① 模拟 Settings 场景窗口：标题「设置」+ NSHostingView<SettingsView>
        //    （styleMask 按场景窗口实测 rawValue 32771：.titled/.closable/.fullSizeContentView，
        //    无 .miniaturizable/.resizable）
        let settingsWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        settingsWindow.title = TermFlowAppDelegate.settingsWindowTitle
        settingsWindow.contentView = NSHostingView(rootView: SettingsView())
        settingsWindow.isReleasedWhenClosed = false

        // ② 主工作台窗口（v0.28.11 起融合，应保持）
        let mainWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        mainWindow.title = TermFlowAppDelegate.mainWindowTitle
        mainWindow.isReleasedWhenClosed = false

        // ③ 无关窗口（不得误伤）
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

        // 设置窗口：macOS 27 系统设置形态
        #expect(settingsWindow.titlebarAppearsTransparent, "标题栏应透明（侧栏材质通顶、无标题栏横带）")
        #expect(settingsWindow.titleVisibility == .hidden, "标题由自定义头部承担，系统标题应隐藏")
        #expect(settingsWindow.styleMask.contains(.fullSizeContentView), "内容应铺满标题栏区（侧栏通顶）")
        #expect(settingsWindow.styleMask.contains(.miniaturizable),
                "最小化能力应补齐（SwiftUI Settings 场景默认禁用——实测 32771）")
        #expect(settingsWindow.styleMask.contains(.resizable),
                "缩放能力应补齐（SwiftUI Settings 场景默认禁用——实测 32771）")

        // 原生红绿灯三键齐全且启用（不自绘、不隐藏、不禁用）
        guard let close = settingsWindow.standardWindowButton(.closeButton),
              let miniaturize = settingsWindow.standardWindowButton(.miniaturizeButton),
              let zoom = settingsWindow.standardWindowButton(.zoomButton) else {
            Issue.record("红绿灯三键（关闭/最小化/缩放）应齐全——系统标准标题栏")
            return
        }
        #expect(close.isEnabled, "关闭按钮应启用")
        #expect(miniaturize.isEnabled, "最小化按钮应启用")
        #expect(zoom.isEnabled, "缩放按钮应启用")

        // 主工作台仍为旧融合形态（隐藏标题，行为不回退）
        #expect(mainWindow.styleMask.contains(.fullSizeContentView), "主工作台应保持融合式标题栏")
        #expect(mainWindow.titleVisibility == .hidden, "主工作台标题应保持隐藏")
        #expect(mainWindow.styleMask.contains(.miniaturizable), "主工作台最小化能力不应受影响")

        // 无关窗口保持原生（不被误伤）
        #expect(otherWindow.titlebarAppearsTransparent == false, "无关窗口标题栏不应被改透明")
        #expect(otherWindow.titleVisibility != .hidden, "无关窗口标题保持原生")

        // ④ 英文环境回退标题 Settings 同样应用 macOS 27 形态
        settingsWindow.title = "Settings"
        delegate.applicationDidFinishLaunching(
            Notification(name: NSApplication.didFinishLaunchingNotification, object: nil)
        )
        #expect(settingsWindow.titleVisibility == .hidden, "英文标题同样由自定义头部承担，系统标题隐藏")
        #expect(settingsWindow.styleMask.contains(.miniaturizable), "英文标题也应补齐三键能力")
    }

    /// applySettingsWindowForm 直测（幂等：重复应用不产生副作用）
    @Test("applySettingsWindowForm 幂等（重复应用不副作用）")
    func applySettingsWindowFormIsIdempotent() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 680),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        TermFlowAppDelegate.applySettingsWindowForm(window)
        TermFlowAppDelegate.applySettingsWindowForm(window)   // 三路互备意味着可能多次应用
        #expect(window.titleVisibility == .hidden)
        #expect(window.titlebarAppearsTransparent)
        #expect(window.styleMask.contains(.miniaturizable))
        #expect(window.styleMask.contains(.resizable))
        #expect(window.styleMask.contains(.fullSizeContentView))
    }
}

// MARK: - v0.28.14 通用/连接设置项行为（新增七项：默认值/持久化/接线）

@MainActor
struct GeneralSettingsBehaviorTests {

    /// 新增设置项默认值、didSet 持久化与回读（自定义 defaults 域，不触真实用户数据）
    @Test("新增设置项：默认值与 didSet 持久化（自定义 defaults 域）")
    func newSettingsKeysPersist() throws {
        let suiteName = "termflow-general-settings-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = TerminalSettings(defaults: defaults)
        // 默认值（旧库无新键时的迁移语义）
        #expect(settings.accent == "system")
        #expect(settings.language == "system")
        #expect(settings.quitOnLastWindowClosed == false)
        #expect(settings.scrollbackLines == 500)
        #expect(settings.sshConnectTimeoutSeconds == 30)
        #expect(settings.rdpDefaultResolution == "auto")
        #expect(settings.vncDefaultQuality == "balanced")

        // didSet 写回
        settings.accent = "purple"
        settings.language = "zh-Hans"
        settings.quitOnLastWindowClosed = true
        settings.scrollbackLines = 2000
        settings.sshConnectTimeoutSeconds = 15
        settings.rdpDefaultResolution = "1920x1080"
        settings.vncDefaultQuality = "high"
        #expect(defaults.string(forKey: "app.accent") == "purple")
        #expect(defaults.string(forKey: "app.language") == "zh-Hans")
        #expect(defaults.bool(forKey: "app.quitOnLastWindow") == true)
        #expect(defaults.integer(forKey: "terminal.scrollback") == 2000)
        #expect(defaults.integer(forKey: "app.connections.sshTimeout") == 15)
        #expect(defaults.string(forKey: "app.connections.rdpResolution") == "1920x1080")
        #expect(defaults.string(forKey: "app.connections.vncQuality") == "high")

        // 重新加载回读持久化值（旧键全部不动，新键正常读取）
        let reloaded = TerminalSettings(defaults: defaults)
        #expect(reloaded.accent == "purple")
        #expect(reloaded.language == "zh-Hans")
        #expect(reloaded.quitOnLastWindowClosed == true)
        #expect(reloaded.scrollbackLines == 2000)
        #expect(reloaded.sshConnectTimeoutSeconds == 15)
        #expect(reloaded.rdpDefaultResolution == "1920x1080")
        #expect(reloaded.vncDefaultQuality == "high")

        // tint 语义：跟随系统 → 不覆盖（nil）；预设 → 产生 tint
        #expect(settings.accentTintColor != nil, "预设强调色应产生场景 tint")
        settings.accent = "system"
        #expect(settings.accentTintColor == nil, "跟随系统时不应覆盖系统强调色")
    }

    /// createSession 接线：设置「连接」页默认值预填新会话
    ///（测试进程 defaults 域与正式应用相互独立，无 bundle id 的测试宿主）
    @Test("createSession 连接默认值接线（超时/RDP 分辨率/VNC 画质预填）")
    func createSessionAppliesConnectionDefaults() throws {
        let shared = TerminalSettings.shared
        let originalTimeout = shared.sshConnectTimeoutSeconds
        let originalResolution = shared.rdpDefaultResolution
        let originalQuality = shared.vncDefaultQuality
        let originalAccent = shared.accent
        defer {
            shared.sshConnectTimeoutSeconds = originalTimeout
            shared.rdpDefaultResolution = originalResolution
            shared.vncDefaultQuality = originalQuality
            shared.accent = originalAccent
        }

        shared.sshConnectTimeoutSeconds = 15
        shared.rdpDefaultResolution = "1920x1080"
        shared.vncDefaultQuality = "high"

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-createsession-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbPath = dir.appendingPathComponent("snap.sqlite").path
        let db = try #require(try? AppDatabase.openDatabase(at: dbPath), "测试库打开失败")
        let appState = AppState(store: SessionStore(database: db))

        appState.createSession()
        guard case .editor(let model)? = appState.activeSheet else {
            Issue.record("createSession 应打开会话编辑器 sheet")
            return
        }
        #expect(model.config.connectTimeoutSeconds == 15, "新会话应预填 SSH 建连超时")
        #expect(model.config.protoSettings.resolution == "1920x1080", "新会话应预填 RDP 分辨率")
        #expect(model.config.protoSettings.quality == "high", "新会话应预填 VNC 画质")

        // 强调色 tint 联动（shared 与 TermFlowPalette 同读标准 defaults 域）
        shared.accent = "purple"
        #expect(UserDefaults.standard.string(forKey: "app.accent") == "purple",
                "didSet 应写回标准 defaults（TermFlowPalette 直读该键）")
        #expect(shared.accentTintColor != nil, "预设强调色应产生场景 tint")
        shared.accent = "system"
        #expect(shared.accentTintColor == nil, "跟随系统时不应覆盖系统强调色")
    }

    /// RDP 设置合并（原「RDP」「RDP 显示」两组 → 一组）后，全部键位读取/写回保持不变。
    @Test("RDP 合并后全部设置键保持读写（旧配置不失效）")
    func mergedRDPSettingsKeepAllKeys() throws {
        let suiteName = "termflow-rdp-settings-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 旧版本已写入的键值（合并前后键名不变）
        defaults.set("1920x1080", forKey: "app.connections.rdpResolution")
        defaults.set(false, forKey: "app.connections.rdpFileClipboard")
        defaults.set(false, forKey: "app.connections.rdpAudioOutput")
        defaults.set(true, forKey: "app.rdp.readOnly")
        defaults.set(false, forKey: "app.rdp.clipboardSync")
        defaults.set("mac", forKey: "app.rdp.keyboardMode")
        defaults.set("windowsApp", forKey: "app.rdp.openMode")
        defaults.set(true, forKey: "app.rdp.sharesReadOnlyByDefault")
        defaults.set(false, forKey: "app.rdp.autoResolution")
        defaults.set(1280, forKey: "app.rdp.dynamicMaxDimension")
        defaults.set(175, forKey: "app.rdp.uiScale")
        defaults.set("original", forKey: "app.rdp.zoom")

        let settings = TerminalSettings(defaults: defaults)
        #expect(settings.rdpDefaultResolution == "1920x1080")
        #expect(settings.rdpFileClipboardEnabled == false)
        #expect(settings.rdpAudioOutputEnabled == false)
        #expect(settings.rdpReadOnly)
        #expect(settings.rdpClipboardSync == false)
        #expect(settings.rdpKeyboardMode == "mac")
        #expect(settings.rdpOpenMode == "windowsApp")
        #expect(settings.rdpSharesReadOnlyByDefault)
        #expect(settings.rdpAutoResolution == false)
        #expect(settings.rdpDynamicMaxDimension == 1280)
        #expect(settings.rdpUIScalePercent == 175)
        #expect(settings.rdpZoomMode == "original")

        // didSet 仍写回原键
        settings.rdpZoomMode = "fill"
        settings.rdpUIScalePercent = 150
        #expect(defaults.string(forKey: "app.rdp.zoom") == "fill")
        #expect(defaults.integer(forKey: "app.rdp.uiScale") == 150)
    }

    /// 日志默认值：SSH / 本机终端默认记录且会话内无开关；RDP 录屏默认不开启。
    /// 旧用户显式关闭过的键值继续生效（不强行改回开启），两个终端开关相互独立。
    @Test("日志默认行为与旧配置迁移：SSH/本机默认记录，RDP 录屏默认关闭")
    func loggingDefaultsRespectLegacyOptOut() throws {
        let suiteName = "termflow-logging-defaults-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // 新安装 / 未设置过：SSH 与本地终端默认记录，RDP 录屏默认关闭
        let defaultSettings = TerminalSettings(defaults: defaults)
        #expect(defaultSettings.sessionLogsEnabled)
        #expect(defaultSettings.localTerminalLoggingEnabled)
        #expect(defaultSettings.rdpAutoRecord == false)

        // 旧版只有全局开关且显式关闭：迁移为本机终端也关闭，避免升级后擅自记录
        defaults.set(false, forKey: "logs.session.enabled")
        let legacyOptOut = TerminalSettings(defaults: defaults)
        #expect(legacyOptOut.sessionLogsEnabled == false)
        #expect(legacyOptOut.localTerminalLoggingEnabled == false)

        // 两个开关相互独立：只重新开启本机终端时，SSH 仍保持用户的关闭选择
        legacyOptOut.localTerminalLoggingEnabled = true
        #expect(defaults.bool(forKey: "localTerminal.logging"))
        let localOnly = TerminalSettings(defaults: defaults)
        #expect(localOnly.sessionLogsEnabled == false)
        #expect(localOnly.localTerminalLoggingEnabled)

        // 设置页重新开启 SSH 后写回旧键，下次启动继续生效
        localOnly.sessionLogsEnabled = true
        #expect(defaults.bool(forKey: "logs.session.enabled"))
        #expect(TerminalSettings(defaults: defaults).sessionLogsEnabled)

        // 旧版本只关闭本机终端时，SSH 默认值不受影响
        defaults.removeObject(forKey: "logs.session.enabled")
        defaults.set(false, forKey: "localTerminal.logging")
        let localOptOut = TerminalSettings(defaults: defaults)
        #expect(localOptOut.sessionLogsEnabled)
        #expect(localOptOut.localTerminalLoggingEnabled == false)

        // RDP 录屏旧键开启时仍尊重用户选择
        defaults.set(true, forKey: "app.rdp.autoRecord")
        #expect(TerminalSettings(defaults: defaults).rdpAutoRecord)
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
