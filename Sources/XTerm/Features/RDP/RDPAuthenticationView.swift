import SwiftUI
import AppKit

// MARK: - RDP 原生认证（P1：TermFlow 自有认证界面，替代 NSAlert 密码框与 SDL 英文窗）
//
// 架构（Phase 0 审计方案 A 落地）：
//   RDPAuthenticationWindow（NSWindow 控制器，VNCWindowController 同模式）
//     └─ RDPAuthenticationView（SwiftUI 居中卡片：品牌规范深浅色）
//          └─ RDPAuthFormModel（表单状态机：预填/校验/错误分类/重试语义，独立可测）
//   编排方 AppState.openRDPWindow：
//     已存凭据 → 直连；失败(onOutcome) → 弹卡（带错误分类）
//     无凭据   → 直接弹卡 → 提交 → 保存(勾选) → 重启进程 → 连接中
//               → 失败回卡（保留用户名/域、清空密码、聚焦密码）
//               → 10s 无失败 → 视为已连上自动关卡（SDL 桌面窗已出现）
//
// 安全语义（P0 决策延续）：
// - 密码仅经子进程 stdin（/from-stdin）；卡片提交后即出作用域，不持久化到视图层
// - 勾选「记住凭据」→ CredentialStoring（SecretStore）保存；未勾选提交 → 删除已存
//   （需求 3.2：用户取消保存时不得擅自保留）
// - 用户名/域为非机密配置项：提交时写回会话配置（需求 六：支持修改用户名、域）

// MARK: - 表单状态机

@MainActor
final class RDPAuthFormModel: ObservableObject {

    enum Phase: Equatable {
        case form
        case connecting
    }

    /// 错误呈现（分类标题 + 指导文案；不回放 stderr 原文——P0 决策：TermFlow 侧日志
    /// 与 UI 均不透传上游原文，纵深防御）
    struct AuthError: Equatable {
        let title: String
        let message: String
    }

    let hostDisplay: String

    @Published var username: String
    @Published var domain: String
    @Published var domainExpanded: Bool
    /// 需求 7.2：密码字段默认清空——认证失败重试时绝不意外重复提交旧密码
    @Published var password: String
    @Published var rememberCredential: Bool
    @Published var phase: Phase = .form
    @Published var error: AuthError?

    init(config: SessionConfig, savedCredentialExists: Bool, initialOutcome: RDPConnectionOutcome? = nil) {
        let port = config.port == 0 ? 3389 : config.port
        hostDisplay = "\(config.host):\(port)"
        username = config.username
        domain = config.protoSettings.domain
        // 有预填域则展开；空则折叠（需求 3.1：Domain 可选，默认折叠）
        domainExpanded = !config.protoSettings.domain.isEmpty
        password = ""
        // 曾主动保存过凭据 → 默认勾选；首连未勾选（用户主动决定，需求 3.2）
        rememberCredential = savedCredentialExists
        if let initialOutcome {
            error = Self.errorPresentation(for: initialOutcome, hostDisplay: hostDisplay)
        }
    }

    /// 需求 3.1.3：用户名为空不能提交（密码允许为空——空行密码照常送达 NLA，
    /// 由服务器裁决并回执错误，即需求 3.1.4 的「合理提示」）
    var canSubmit: Bool {
        phase == .form && !username.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// 需求 7.2.1：已有用户名时优先聚焦密码，否则聚焦用户名
    var preferPasswordFocus: Bool {
        !username.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// P0 退出分类 → 用户可见错误（需求 3.4：不把所有失败归因密码错误）
    static func errorPresentation(for outcome: RDPConnectionOutcome, hostDisplay: String) -> AuthError? {
        switch outcome {
        case .credentialsRejected:
            return AuthError(
                title: "无法验证登录凭据",
                message: "请检查用户名、密码或域信息，然后重试。"
            )
        case .securityNegotiationFailed:
            return AuthError(
                title: "安全协商失败",
                message: "无法与 \(hostDisplay) 建立安全连接（TLS/证书）。请确认服务器安全设置或联系管理员。"
            )
        case .connectFailed:
            return AuthError(
                title: "连接失败",
                message: "无法连接 \(hostDisplay)。请检查网络、端口与服务器状态后重试。"
            )
        case .exitedCleanly, .cancelled:
            return nil
        }
    }
}

// MARK: - 认证卡（SwiftUI）

struct RDPAuthenticationView: View {
    @ObservedObject var model: RDPAuthFormModel
    /// 提交（用户名/域/密码/记住凭据）
    var onSubmit: () -> Void
    var onCancel: () -> Void

    private enum FieldFocus: Hashable {
        case username, domain, password
    }
    @FocusState private var focus: FieldFocus?

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            form
            errorCard
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
            footer
        }
        .frame(width: 460)
        .background(TermFlowPalette.windowBackground)
        .preferredColorScheme(nil)
        .onAppear {
            // 需求 7.2：首次自动聚焦（有用户名 → 密码；否则用户名）
            focus = model.preferPasswordFocus ? .password : .username
        }
        .onChange(of: model.error) { _, _ in
            // 失败回卡：聚焦密码（用户名/域已保留，直接改密重试）
            if model.error != nil { focus = .password }
        }
    }

    // MARK: 头部（图标 + 标题 + 服务器地址；左上角留红绿灯关闭按钮位）

    private var header: some View {
        VStack(spacing: 6) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .scaledToFit()
                .frame(width: 44, height: 44)
            Text("连接远程桌面")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text(model.hostDisplay)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .padding(.top, 30)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity)
    }

    // MARK: 表单

    private var form: some View {
        VStack(alignment: .leading, spacing: 10) {
            fieldLabel("用户名")
            AuthTextField(text: $model.username, placeholder: "Administrator")
                .focused($focus, equals: .username)
                .disabled(model.phase == .connecting)

            domainSection

            fieldLabel("密码")
            AuthSecureField(text: $model.password, placeholder: "密码")
                .focused($focus, equals: .password)
                .disabled(model.phase == .connecting)
                .onSubmit(model.canSubmit ? onSubmit : {})

            rememberToggle
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 16)
    }

    /// 域（可选）：默认折叠；有预填值自动展开；折叠时展示展开入口
    @ViewBuilder
    private var domainSection: some View {
        if model.domainExpanded {
            fieldLabel("域（可选）")
            HStack(spacing: 6) {
                AuthTextField(text: $model.domain, placeholder: "WORKGROUP")
                    .focused($focus, equals: .domain)
                    .disabled(model.phase == .connecting)
                // 域清空后允许折叠回去
                if model.domain.isEmpty {
                    collapseDomainButton
                }
            }
        } else {
            HStack(spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
                Text("域（可选）")
                    .font(.system(size: 10))
            }
            .foregroundStyle(TermFlowPalette.textTertiary)
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.15)) { model.domainExpanded = true }
                focus = .domain
            }
            .help("展开域输入框（多数连接可留空）")
        }
    }

    private var collapseDomainButton: some View {
        Button {
            model.domainExpanded = false
        } label: {
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .help("折叠域输入框")
    }

    private var rememberToggle: some View {
        Toggle(isOn: $model.rememberCredential) {
            Text("记住凭据（保存到 TermFlow 凭据库）")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .toggleStyle(.checkbox)
        .disabled(model.phase == .connecting)
    }

    // MARK: 错误卡（需求 3.4：窗口内部展示）

    @ViewBuilder
    private var errorCard: some View {
        if let error = model.error {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.statusError)
                VStack(alignment: .leading, spacing: 3) {
                    Text(error.title)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.statusError)
                    Text(error.message)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(TermFlowPalette.statusError.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(TermFlowPalette.statusError.opacity(0.25), lineWidth: 0.5)
            )
            .padding(.horizontal, 22)
            .padding(.bottom, 14)
        }
    }

    // MARK: 底部按钮

    private var footer: some View {
        HStack(spacing: 10) {
            Spacer()
            // 取消（Esc；连接中也可取消 = 终止本次连接）
            Button {
                onCancel()
            } label: {
                Text(model.phase == .connecting ? "取消连接" : "取消")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .frame(minWidth: 68, minHeight: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(TermFlowPalette.divider, lineWidth: 0.5)
                    )
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)

            // 连接（Enter；连接中转 Loading 并禁用——需求 3.1.7/3.1.8）
            Button {
                guard model.canSubmit else { return }
                onSubmit()
            } label: {
                HStack(spacing: 6) {
                    if model.phase == .connecting {
                        ProgressView()
                            .controlSize(.small)
                        Text("连接中…")
                    } else {
                        Text("连接")
                    }
                }
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(minWidth: 84, minHeight: 26)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(canSubmitFill)
                )
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canSubmit)
            .opacity(model.canSubmit || model.phase == .connecting ? 1 : 0.55)
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 14)
    }

    private var canSubmitFill: Color {
        if model.phase == .connecting { return TermFlowPalette.accent.opacity(0.6) }
        return model.canSubmit ? TermFlowPalette.accent : TermFlowPalette.accent.opacity(0.5)
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(TermFlowPalette.textSecondary)
    }
}

// MARK: - 字段样式（TermFlow 品牌观感：panelSubBackground 底 + 分区描边）

private struct AuthTextField: View {
    @Binding var text: String
    let placeholder: String

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 12, design: .default))
            .foregroundStyle(TermFlowPalette.textPrimary)
            .padding(.horizontal, 9)
            .frame(height: 27)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(TermFlowPalette.panelSubBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(TermFlowPalette.divider, lineWidth: 0.5)
            )
    }
}

private struct AuthSecureField: View {
    @Binding var text: String
    let placeholder: String

    var body: some View {
        SecureField(placeholder, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(TermFlowPalette.textPrimary)
            .padding(.horizontal, 9)
            .frame(height: 27)
            .background(
                RoundedRectangle(cornerRadius: 7)
                    .fill(TermFlowPalette.panelSubBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(TermFlowPalette.divider, lineWidth: 0.5)
            )
    }
}

// MARK: - 认证窗口控制器（NSWindow；VNCWindowController 同模式）

@MainActor
final class RDPAuthenticationWindow: NSWindowController, NSWindowDelegate {

    /// 提交成功（连接无失败回执）后自动关卡的启发式时限：NLA 拒绝在真实服务器
    /// 实测 <2s 返回；超时仍存活 → 视为已连上（SDL 桌面窗已出现），关卡退场
    static let successAutoCloseDelay: TimeInterval = 10

    /// 表单模型（internal：测试直接断言重试语义——保留用户名/域、清空密码）
    let model: RDPAuthFormModel
    private let config: SessionConfig
    private let onSubmitRequest: (String, String, String, Bool) -> Void
    private let onCancelRequest: () -> Void
    private let onClosed: () -> Void
    private var successCloseTask: Task<Void, Never>?
    /// 程序化关闭（成功超时/取消流程内部）不再触发 windowShouldClose 的用户取消路径
    private var suppressCancelOnClose = false
    private(set) var isClosed = false

    init(config: SessionConfig,
         savedCredentialExists: Bool,
         initialOutcome: RDPConnectionOutcome? = nil,
         onSubmitRequest: @escaping (String, String, String, Bool) -> Void,
         onCancelRequest: @escaping () -> Void,
         onClosed: @escaping () -> Void) {
        self.config = config
        self.model = RDPAuthFormModel(
            config: config,
            savedCredentialExists: savedCredentialExists,
            initialOutcome: initialOutcome
        )
        self.onSubmitRequest = onSubmitRequest
        self.onCancelRequest = onCancelRequest
        self.onClosed = onClosed

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 396),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "连接远程桌面"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true
        window.contentView = NSHostingView(rootView: Color.clear.frame(width: 460, height: 396))
        window.center()
        super.init(window: window)
        // 装载真实内容（闭包捕获 self，须在 super.init 之后）
        window.contentView = NSHostingView(rootView: RDPAuthenticationView(
            model: model,
            onSubmit: { [weak self] in
                self?.handleSubmit()
            },
            onCancel: { [weak self] in
                self?.performUserCancel()
            }
        ))
        window.delegate = self
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) 未支持") }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: 提交 / 失败回执 / 成功

    private func handleSubmit() {
        guard model.canSubmit else { return }
        // 需求 3.1.7/3.1.8：连接中 Loading + 防重复提交
        model.phase = .connecting
        model.error = nil
        onSubmitRequest(model.username.trimmingCharacters(in: .whitespaces),
                        model.domain.trimmingCharacters(in: .whitespaces),
                        model.password,
                        model.rememberCredential)
        scheduleSuccessAutoClose()
    }

    /// 提交后调用（进程已拉起）：超时仍无失败回执 → 视为成功关卡
    func noteConnecting() {
        guard model.phase == .connecting else { return }
        scheduleSuccessAutoClose()
    }

    private func scheduleSuccessAutoClose() {
        successCloseTask?.cancel()
        successCloseTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.successAutoCloseDelay))
            guard !Task.isCancelled, let self, self.model.phase == .connecting else { return }
            self.closeAsSuccess()
        }
    }

    /// 失败回执（onOutcome → AppState 转发）：错误上卡、回表单态；
    /// 需求 7.2.3：保留用户名和域、密码清空；视图层 onChange(error) 聚焦密码
    func presentFailure(_ outcome: RDPConnectionOutcome) {
        successCloseTask?.cancel()
        model.phase = .form
        model.password = ""
        model.error = RDPAuthFormModel.errorPresentation(for: outcome, hostDisplay: model.hostDisplay)
        show()
    }

    // MARK: 关闭路径

    /// 用户取消（按钮 / Esc / 红绿灯关闭 / Cmd-W）：终止本次连接（AppState 杀进程）
    private func performUserCancel() {
        guard !isClosed else { return }
        suppressCancelOnClose = true
        onCancelRequest()
        finishClose()
    }

    /// 连接成功（超时启发式）关卡退场——不触发取消语义
    func closeAsSuccess() {
        guard !isClosed else { return }
        suppressCancelOnClose = true
        finishClose()
    }

    private func finishClose() {
        guard !isClosed else { return }
        isClosed = true
        successCloseTask?.cancel()
        window?.close()
        onClosed()
    }

    // MARK: NSWindowDelegate

    nonisolated func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender !== window { return true }
        var allow = true
        MainActor.assumeIsolated {
            if suppressCancelOnClose || isClosed {
                allow = true
            } else {
                performUserCancel()
            }
        }
        return allow
    }
}
