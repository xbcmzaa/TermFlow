import Testing
import Foundation
import AppKit
@testable import TermFlow

// MARK: - RDP 原生认证 P1：表单状态机 / 窗口控制器 / onOutcome 回调

@MainActor
struct RDPAuthP1Tests {

    private func makeConfig() -> SessionConfig {
        var config = SessionConfig()
        config.name = "P1 认证机"
        config.host = "192.0.2.10"
        config.port = 3389
        config.username = "Administrator"
        config.proto = .rdp
        return config
    }

    // MARK: 表单状态机

    @Test("认证表单：预填与默认态（用户名/域展开/密码清空/记住默认）")
    func formModelPrefillDefaults() {
        var config = makeConfig()
        config.protoSettings.domain = "WORKGROUP"

        // 有保存凭据 + 有域
        let model = RDPAuthFormModel(config: config, savedCredentialExists: true)
        #expect(model.username == "Administrator")
        #expect(model.domain == "WORKGROUP")
        #expect(model.domainExpanded, "有预填域应自动展开")
        #expect(model.password.isEmpty, "密码字段默认清空（需求 7.2.3）")
        #expect(model.rememberCredential, "曾保存过凭据 → 默认勾选记住")
        #expect(model.hostDisplay == "192.0.2.10:3389")
        #expect(model.phase == .form)
        #expect(model.error == nil)

        // 无保存凭据 + 无域 → 折叠 + 默认不勾选
        let model2 = RDPAuthFormModel(config: makeConfig(), savedCredentialExists: false)
        #expect(!model2.domainExpanded, "无预填域应默认折叠")
        #expect(!model2.rememberCredential, "未保存过 → 默认不勾选（用户主动决定）")
    }

    @Test("认证表单：用户名为空不能提交；密码允许为空（空行送达 NLA）")
    func formModelSubmitRules() {
        let model = RDPAuthFormModel(config: makeConfig(), savedCredentialExists: false)
        #expect(model.canSubmit, "有用户名即可提交")

        model.username = "   "
        #expect(!model.canSubmit, "空白用户名视同空（需求 3.1.3）")

        model.username = "admin"
        model.password = ""
        #expect(model.canSubmit, "密码为空允许提交（空行密码照常送达，服务器裁决）")

        model.phase = .connecting
        #expect(!model.canSubmit, "连接中防重复提交（需求 3.1.8）")
    }

    @Test("认证表单：焦点策略——有用户名聚焦密码，否则用户名")
    func formModelFocusStrategy() {
        var config = makeConfig()
        config.username = ""
        let model = RDPAuthFormModel(config: config, savedCredentialExists: false)
        #expect(!model.preferPasswordFocus)

        let model2 = RDPAuthFormModel(config: makeConfig(), savedCredentialExists: false)
        #expect(model2.preferPasswordFocus)
    }

    @Test("认证表单：退出分类 → 错误文案（不把所有失败归因密码）")
    func formModelErrorMapping() {
        // 凭据被拒（需求 3.4 样例文案）
        let rejected = RDPAuthFormModel.errorPresentation(for: .credentialsRejected, hostDisplay: "h:3389")
        #expect(rejected?.title == "无法验证登录凭据")
        #expect(rejected?.message.contains("用户名、密码或域") == true)

        // 安全协商 / 连接失败各自独立文案
        #expect(RDPAuthFormModel.errorPresentation(for: .securityNegotiationFailed, hostDisplay: "h")?.title == "安全协商失败")
        #expect(RDPAuthFormModel.errorPresentation(for: .connectFailed, hostDisplay: "h")?.title == "连接失败")

        // 正常退出/主动取消不产生错误
        #expect(RDPAuthFormModel.errorPresentation(for: .exitedCleanly, hostDisplay: "h") == nil)
        #expect(RDPAuthFormModel.errorPresentation(for: .cancelled, hostDisplay: "h") == nil)
    }

    // MARK: 窗口控制器（重试/取消/成功路径）

    private func makeController(config: SessionConfig,
                                initialOutcome: RDPConnectionOutcome? = nil,
                                onSubmit: @escaping @MainActor (String, String, String, Bool) -> Void = { _, _, _, _ in }) -> RDPAuthenticationWindow {
        RDPAuthenticationWindow(
            config: config,
            savedCredentialExists: false,
            initialOutcome: initialOutcome,
            onSubmitRequest: onSubmit,
            onCancelRequest: { },
            onClosed: { }
        )
    }

    @Test("控制器：失败回卡保留用户名/域、清空密码、回表单态")
    func controllerPresentFailureSemantics() {
        let config = makeConfig()
        let window = makeController(config: config)
        // 模拟用户已填表单进入连接中
        window.model.username = "Administrator"
        window.model.domain = "WORKGROUP"
        window.model.domainExpanded = true
        window.model.password = "P1-wrong-password"
        window.model.phase = .connecting

        // 失败回执（相当于提交错误密码后 onOutcome 转发）
        window.presentFailure(.credentialsRejected)

        // 需求 7.2.3：保留用户名和域，密码清空，回表单态可重试
        #expect(window.model.username == "Administrator")
        #expect(window.model.domain == "WORKGROUP")
        #expect(window.model.password.isEmpty, "重试时密码必须清空")
        #expect(window.model.phase == .form)
        #expect(window.model.error?.title == "无法验证登录凭据")
        #expect(window.model.error?.message.contains("用户名、密码或域") == true)

        // 幂等：连续失败回执稳定
        window.presentFailure(.connectFailed)
        #expect(window.model.error?.title == "连接失败")
        #expect(!window.isClosed)
    }

    @Test("控制器：红绿灯关闭 = 用户取消（触发 onCancelRequest）")
    func controllerTrafficLightCloseCancels() {
        var cancellations = 0
        let window = RDPAuthenticationWindow(
            config: makeConfig(),
            savedCredentialExists: false,
            onSubmitRequest: { _, _, _, _ in },
            onCancelRequest: { cancellations += 1 },
            onClosed: { }
        )
        guard let nsWindow = window.window else {
            Issue.record("窗口应存在")
            return
        }
        // 红绿灯路径：windowShouldClose（未置抑制标志）→ 用户取消
        let shouldClose = window.windowShouldClose(nsWindow)
        #expect(shouldClose, "取消路径应允许关闭")
        #expect(window.isClosed, "取消后窗口关闭")
        #expect(cancellations == 1, "红绿灯关闭应走用户取消（杀进程语义）")
    }

    @Test("控制器：成功关卡不触发取消语义")
    func controllerSuccessCloseSkipsCancel() {
        var cancellations = 0
        let window = RDPAuthenticationWindow(
            config: makeConfig(),
            savedCredentialExists: false,
            onSubmitRequest: { _, _, _, _ in },
            onCancelRequest: { cancellations += 1 },
            onClosed: { }
        )
        window.closeAsSuccess()
        #expect(window.isClosed)
        #expect(cancellations == 0, "成功退场不得触发取消（不杀连接进程）")
    }

    // MARK: 启动器 onOutcome 回调（替身引擎端到端）

    @Test("启动器：进程退出触发 onOutcome 回调（替身引擎端到端）")
    func launcherOutcomeCallbackFires() async throws {
        // v0.28.16：退出码 1（DISCONNECT）归入良性白名单——/bin/cat 将命中 exitedCleanly，
        // 改用临时脚本以 CONN_FAILED=131（未映射错误缺省码）退出，保持「失败回执通路」原意
        let stubDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tfrdp-stub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stubDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stubDir) }
        let stub = stubDir.appendingPathComponent("fail-stub")
        try "#!/bin/sh\nexit 131\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        let config = makeConfig()
        let launcher = RDPLauncher(config: config, executableURL: stub)

        var outcomes: [RDPConnectionOutcome] = []
        launcher.onOutcome = { outcome in
            outcomes.append(outcome)
        }

        let error = launcher.launch(password: "P1-callback-probe")
        #expect(error == nil, "替身应能启动")

        // 等退出 + MainActor 回调 Task 排空（超时 5s）
        let deadline = Date().addingTimeInterval(5)
        while (launcher.isRunning || outcomes.isEmpty) && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(30))
        }
        #expect(!launcher.isRunning, "替身应已退出")
        #expect(outcomes == [.connectFailed], "脚本退出码 131 → connectFailed（失败回执通路）")
    }

    @Test("启动器：会话建立宽限后结束不上报失败（v0.28.17 关窗弹卡修复）")
    func launcherSuppressesOutcomeAfterEstablishedGrace() async throws {
        // 替身：睡 1.2s 后以 CONN_FAILED=131 退出（模拟"已建立会话后的异常结束"）
        let stubDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tfrdp-stub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stubDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stubDir) }
        let stub = stubDir.appendingPathComponent("grace-stub")
        try "#!/bin/sh\nsleep 1.2\nexit 131\n".write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)

        let launcher = RDPLauncher(config: makeConfig(), executableURL: stub)
        // 实例级宽限覆盖（默认 30s；此处 0.5s 触发"已建立"判定）
        launcher.sessionEstablishedGrace = 0.5

        var outcomes: [RDPConnectionOutcome] = []
        launcher.onOutcome = { outcome in outcomes.append(outcome) }

        #expect(launcher.launch(password: "P1-grace-probe") == nil, "替身应能启动")

        let deadline = Date().addingTimeInterval(8)
        while (launcher.isRunning || outcomes.isEmpty) && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(!launcher.isRunning, "替身应已退出")
        #expect(outcomes == [.exitedCleanly],
                "已建立会话（≥宽限）的结束不得上报失败——编排方收 exitedCleanly 静默，不弹失败卡")
        #expect(launcher.lastOutcome == .connectFailed,
                "真实分类保留在 lastOutcome（诊断数据不因静默丢失）")
    }

    @Test("启动器参数：原生 UI 接管后关闭 SDL 连接窗")
    func launcherDisablesSDLConnectionDialog() {
        let args = RDPLauncher.arguments(for: makeConfig())
        #expect(args.contains("-sdl-connection-dialog"), "SDL 英文进度/错误窗关闭（原生卡接管）")
        #expect(args.contains("/from-stdin"))
        #expect(!args.contains { $0.hasPrefix("/p:") })
    }
}
