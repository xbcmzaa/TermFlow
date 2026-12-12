import AppKit
import Combine
import os

// MARK: - 补全控制器（P2/P3）：输入上下文 → 候选 → 显示策略 → 键盘/鼠标交互
//
// 每个终端格（RealTerminalPane）一个实例，随视图生命周期存在——
// 分屏与多服务器天然隔离（任务书验收：多终端各自维护上下文）。
//
// 输入来源：光标行启发式（termFlowCursorLineSnapshot + prompt 检测 + 输出空闲检查）
//   ——不依赖远端 Shell Integration / OSC 133；不可信 → 不显示（宁可不出，不出错弹）
//
// 键盘原则（任务书 §3.3 / §9.2）：
//   Enter/Tab 只填入不执行；光标不在行尾不接管；IME 合成期不接管；
//   Esc 关闭且同 token 内不再打扰；↑↓ 默认接管候选（可设置还原历史导航）。
//
// v0.32.0 网络设备 CLI 模式（技术方案 §2.3）：
//   attach 时经 CompletionEngineRouter 分派——网络环境（network.*）挂
//   NetworkCLICompletionEngine + PromptModeDetector；Shell 路径零改动。
//   网络键盘语义（NetworkKeyboardPolicy）：Tab 与 ? 恒直通设备；
//   ↑↓ 仅弹窗可见且有候选时接管（否则保留设备原生命令历史）；
//   Enter 仅弹窗激活时接受候选（填入不发送）。

@MainActor
final class SuggestionController: ObservableObject {

    enum InputMode: Hashable {
        /// 光标行启发式（唯一输入重建路径，不依赖远端 Shell Integration）
        case heuristic
        case none
    }

    // MARK: - 供弹窗渲染的状态

    @Published private(set) var candidates: [SuggestionCandidate] = []
    @Published private(set) var selectedIndex: Int = 0
    @Published private(set) var isVisible = false
    /// 弹窗锚点（TerminalView 坐标，左上原点；光标行左下角）
    @Published private(set) var anchor: CGPoint = .zero
    /// 光标贴近底部时向上翻转
    @Published private(set) var flippedUp = false
    /// 当前生效的输入模式（P3 集成状态指示用）
    @Published private(set) var inputMode: InputMode = .none
    /// 当前解析出的命令上下文（供填入逻辑与 P2 子命令分派）
    private(set) var context: CommandContext?

    // MARK: - 协作对象

    private let engine: CommandSuggestionEngine
    /// 命令补全管理（自定命令 / 使用频次 / 置顶 / 隐藏；变更后经指纹即时刷新）
    private let management = CommandCompletionStore.shared
    private weak var view: TermFlowTerminalView?
    /// 会话适配（SSH/Raw；候选刷新/发送/远程通道统一入口）
    private var sessionAdapter: (any SuggestionSessionAdapter)?
    private let settings = TerminalSettings.shared
    private var cancellables: Set<AnyCancellable> = []
    private static let log = Logger(subsystem: "com.termflow.mac", category: "suggestion")

    // MARK: - 网络设备 CLI 模式（v0.32.0；nil = Shell 模式，SSH 路径零改动）

    /// 网络引擎（attach 时按设备画像分派；仅 network.* 环境非 nil）
    private var networkEngine: NetworkCLICompletionEngine?
    /// 设备画像（网络模式下被提示符检测器回写 cliMode）
    private var activeProfile: CompletionDeviceProfile?
    /// 提示符被动检测器（会话级；代次由 noteOutput 打点驱动）
    private var promptDetector = PromptModeDetector()
    /// SSH 连接状态订阅（断开/重连沿 → resetDetectionState）
    private var phaseSubscription: AnyCancellable?
    /// TF-COMPLETION-02：远端 Shell 类型（参数知识库/原生补全用；unknown = 未识别）
    private var activeShellType: ShellType = .unknown

    /// 是否处于网络设备 CLI 模式（键盘行为参数化依据）
    var isNetworkMode: Bool { networkEngine != nil }

    /// v0.32.0 补充审计：清理提示符检测状态与画像模式（断开/重连/重新挂载时调用）。
    /// 旧代次（outputGeneration）、旧提示符证据（lastMatch）与旧 CLI 模式
    /// （confirmedMode / profile.cliMode）不得污染新会话——重连后从
    /// unknown 重新开始跨代次确认；指纹一并清除（旧输入状态的短路结论作废）。
    func resetDetectionState() {
        if promptDetector.outputGeneration > 0 || promptDetector.currentMode != .unknown {
            promptDetector = PromptModeDetector()
        }
        if activeProfile?.cliMode != .unknown {
            activeProfile?.cliMode = .unknown
        }
        // B3-C：断开 / 重连时清除旁路观察值 —— 新会话必须从 unknown 重新观察，
        // 旧会话的模式不得被当作当前事实（否则面板会按过期模式过滤命令）。
        if let sessionID = sessionAdapter?.config.id {
            ObservedCLIModeStore.shared.clear(sessionID: sessionID)
        }
        activeFingerprint = nil
        // TF-COMPLETION-02：断开/重连清空服务/容器/分支/路径缓存，避免跨连接复用旧候选
        remoteGeneration += 1
        remoteDebounceTask?.cancel()
        if let provider = remoteProvider {
            Task { await provider.invalidateAll() }
        }
        hide()
    }

    /// 降级判活：最近一次「命令输出级」PTY 输出的时间（150ms 内视为 shell 忙，不弹窗）。
    /// 击键回显（小包）不重置——否则打字回显会永远把自己挡在 150ms 守卫外
    /// （v0.27.2 修复：回显即输出，输出即触发 refresh，守卫必然失败且停手后无后续驱动，
    /// 启发式模式候选永远出不来）。
    private var lastOutputAt = Date.distantPast
    /// 忙时延迟重查：rangeChanged 只在输出时驱动，命令输出期间刷新被守卫拦下后，
    /// 停止输出将无任何后续驱动——补一个定时重查让候选在输出停止后出现。
    private var busyRecheckTask: Task<Void, Never>?
    /// Esc 抑制：被用户显式关闭后，同一 token 不再自动弹出
    private var dismissedToken: String?
    /// 输出打点节流：refresh 由 rangeChanged 驱动，输出高峰期限频
    private var lastRefreshAt = Date.distantPast

    // MARK: - 远程补全状态（P5）

    /// 远程候选查询代次号：新查询作度旧结果（旧结果回来时丢弃，不覆盖更新的输入）
    private var remoteGeneration = 0
    /// 防抖 + 查询任务（150ms：不每键一次 SSH，红线 §9.3）
    private var remoteDebounceTask: Task<Void, Never>?
    /// 会话级 provider（缓存与 exec 代理绑定）
    private var remoteProvider: RemoteCompletionProvider?
    /// 远程已验证存在的命令（requires_remote_validation 过滤；nil = 未验证（降级全展示））
    private var validatedRemoteCommands: Set<String>?
    private var remoteValidationAt = Date.distantPast
    private var remoteValidationTask: Task<Void, Never>?

    /// 输入指纹（性能：输出高峰时 rangeChanged 每包驱动 refresh；指纹未变则跳过全部重建——
    /// 上下文/设置/抑制状态全量参与，光标移动必然变指纹）。
    /// 同指纹且已有远程查询在途时也不会重复发起（防抖不会被高频输出不断推迟）。
    private var activeFingerprint: Int?

    // MARK: - 生命周期

    init(engine: CommandSuggestionEngine) {
        self.engine = engine
        // 关键设置变化即时刷新（候选上限 / 总开关 / 最少字符数）
        Publishers.CombineLatest3(settings.$maxSuggestions,
                                  settings.$suggestionEnabled,
                                  settings.$suggestionMinChars)
            .dropFirst()
            .debounce(for: .milliseconds(120), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    /// 视图挂载后接线（RealTerminalSurface.makeNSView 调用）——SSH 会话路径（行为零变化）
    func attach(view: TermFlowTerminalView, session: TerminalSession) {
        purgeObservedModeForPreviousSession(nextSessionID: session.config.id)
        self.view = view
        let adapter = SSHSessionAdapter(session)
        self.sessionAdapter = adapter
        wireCommon(adapter: adapter)
        // v0.32.0 补充审计：连接状态沿监听——断开/重连（restart 经 idle → connected）时
        // 清理检测器与 CLI 模式（旧代次/旧提示符证据/旧模式不得污染新会话）。
        // dropFirst：@Published 订阅会同步回放当前值——挂载瞬间（idle/connecting）
        // 不得当作「断开沿」执行清理（否则会误收起已呈现的弹窗，v0.32.0 补充审计
        // 挂载层级回归测试即由此暴露）；只有真实相位变化才触发。
        phaseSubscription = session.$phase
            .dropFirst()
            .sink { [weak self] phase in
                guard let self, phase != .connected else { return }
                self.resetDetectionState()
            }
    }

    /// v0.32.0：Raw 会话挂载（Phase B，Telnet/Serial；仅门控通过的会话调用）
    func attach(view: TermFlowTerminalView, rawSession: any RawTerminalSession) {
        purgeObservedModeForPreviousSession(nextSessionID: rawSession.config.id)
        self.view = view
        let adapter = RawSessionAdapter(rawSession)
        self.sessionAdapter = adapter
        wireCommon(adapter: adapter)
        // B3-C（生命周期补齐）：Telnet / Serial 与 SSH 同构的断开/重连沿。
        //
        // 为什么必须在这里订阅：SSH 路径早已有 `session.$phase` 订阅（v0.32.0 补充审计），
        // Raw 路径此前没有 —— 于是 Raw 断开/重连时 `resetDetectionState()` 从不触发，
        // 提示符检测器（代次/提示符证据）与 **CLI 模式观察值**会跨连接残留：
        // 重连后设备可能停在 user-view，面板却仍按上一轮的 system-view 过滤命令。
        //
        // `dropFirst()`：`$phase` 订阅会同步回放当前值；挂载瞬间（idle / connecting）
        // 不是「断开沿」，不得触发清理（否则会误收起已呈现的弹窗）。
        if let changes = rawSession.phaseChanges {
            phaseSubscription = changes
                .dropFirst()
                .sink { [weak self] phase in
                    guard let self, phase != .connected else { return }
                    self.resetDetectionState()
                }
        }
    }

    /// 控制器改挂到**另一个会话**时，清掉上一会话的 CLI 模式观察值。
    ///
    /// 场景：同一 pane 的控制器被复用给新会话（标签切换 / 视图重建）。
    /// 不清的话，旧会话的模式会永久留在旁路表里（内存泄漏），且一旦旧会话被重新打开、
    /// 在检测器确认之前，面板会读到上一轮的旧值 —— 这正是「跨连接污染」。
    /// 同一个会话重复 attach 不清（那不是切换，清了会让已确认模式闪回 unknown）。
    private func purgeObservedModeForPreviousSession(nextSessionID: UUID) {
        guard let previous = sessionAdapter?.config.id, previous != nextSessionID else { return }
        ObservedCLIModeStore.shared.clear(sessionID: previous)
    }

    /// 公共接线（两种 attach 共享）：远程 provider、引擎分派、检测器初始化
    private func wireCommon(adapter: any SuggestionSessionAdapter) {        // P5：远程补全 provider（SSH 的 exec 代理是 nonisolated 值——一次捕获即可；
        // 「重连后自动指向新连接」由 TerminalSession.remoteExecProxy 内部的 execHandle
        // 动态保证。Raw 适配器 remoteExecProxy 恒 nil，remote 类候选自然禁用）
        let execProxy = adapter.remoteExecProxy
        remoteProvider = RemoteCompletionProvider(exec: { command in
            guard let proxy = execProxy else { return nil }
            return await proxy(command)
        })
        // v0.32.0：引擎分派（技术方案 §2.2）——网络环境挂网络引擎 + 检测器；
        // SSH/未识别环境维持 Shell 引擎（networkEngine 保持 nil，原路径零改动）
        let profile = CompletionDeviceProfile.resolve(
            for: adapter.config,
            isConnected: adapter.isConnected)
        activeProfile = profile
        // TF-COMPLETION-02：Shell 类型来自命令上下文（手动指定 / 监控探测回写）
        activeShellType = CommandCenterContext.resolve(for: adapter.config,
                                                       isConnected: adapter.isConnected)?.shell
            ?? .unknown
        if case .network(let vendor)? = CompletionEngineRouter.route(profile: profile) {
            networkEngine = NetworkCLICompletionEngine(vendor: vendor)
            promptDetector = PromptModeDetector()
            Self.log.notice("补全引擎分派：网络设备 CLI（\(vendor.label, privacy: .public)）")
        } else {
            networkEngine = nil
        }
    }

    /// PTY 输出打点（降级模式的 shell 空闲判定）。
    /// - Parameter byteCount: 本包字节数；击键回显/短行重绘（≤32 字节）视为输入活动
    ///   不重置计时，命令输出级大包才视为 shell 忙（150ms 内不出候选）。
    func noteOutput(byteCount: Int = .max) {
        // v0.32.0：输出流代次打点（网络模式检测器采样独立性依据，§2.3.3 机制 4）
        promptDetector.noteOutputArrived()
        if byteCount > 32 {
            lastOutputAt = Date()
            // 大输出刚到：现有候选可能已过期（命令已执行等）——定时重查
            scheduleBusyRecheck(after: 0.18)
        }
    }

    /// 忙时延迟重查（一次 pending 即可；新输出重排不叠加）
    private func scheduleBusyRecheck(after delay: TimeInterval) {
        guard busyRecheckTask == nil else { return }
        busyRecheckTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self else { return }
            self.busyRecheckTask = nil
            self.refresh()
        }
    }

    // MARK: - 刷新（buffer 变化 / 键盘输入后由 rangeChanged 驱动）

    func refresh() {
        guard settings.suggestionEnabled,
              let view,
              sessionAdapter?.isConnected == true,
              !view.termFlowIsAlternateScreen else {
            hide()
            return
        }

        // 频控：输出高峰（如 cat 大文件）时限频，避免每包重建
        let now = Date()
        if now.timeIntervalSince(lastRefreshAt) < 0.03 {
            return
        }
        lastRefreshAt = now

        guard let parsed = resolveInputContext() else {
            hide()
            // 忙窗口内（命令输出后 150ms）：安排延迟重查——停手后无新输出就无 rangeChanged 驱动，
            // 不补这一手启发式候选永远出不来
            if Date().timeIntervalSince(lastOutputAt) <= 0.15 {
                scheduleBusyRecheck(after: 0.18)
            }
            return
        }
        context = parsed.context
        if inputMode != parsed.mode { inputMode = parsed.mode }

        // v0.32.0 网络分支：检测器采样 → 模式门查询（Shell 路径零改动，§2.2 分派）
        if let networkEngine, let activeProfile {
            refreshNetworkCandidates(parsed, engine: networkEngine)
            return
        }

        // 输入指纹短路：同输入状态（上下文/设置/抑制）重复驱动时不再重建——
        // 输出高峰（tail -f / htop 刷屏）下每包 rangeChanged 只剩一次哈希比较，
        // 不再占用主线程（侧栏点击卡顿的主因）。无候选的输入同样短路（结论已定）。
        let fingerprint = Self.inputFingerprint(context: parsed.context,
                                               mode: parsed.mode,
                                               dismissedToken: dismissedToken,
                                               suggestionEnabled: settings.suggestionEnabled,
                                               minChars: settings.suggestionMinChars,
                                               maxSuggestions: settings.maxSuggestions,
                                               remoteEnabled: settings.remotePathCompletionEnabled,
                                               managementRevision: management.revision)
        if fingerprint == activeFingerprint { return }
        activeFingerprint = fingerprint

        let token = parsed.context.leadingToken
        // 最少触发字符（任务书 §8.3：至少 1 个有效字符后显示）+ Esc 同 token 抑制
        // 例外：已停在“有静态枚举值”的选项值上（curl -X / netstat -A）——值候选应立即可见
        let allowsEmptyValueToken = engine.hasStaticValueCandidates(for: parsed.context,
                                                                    catalog: management.catalog)
        guard token.count >= settings.suggestionMinChars || allowsEmptyValueToken,
              token != dismissedToken else {
            hide()
            return
        }

        // 命令存在性验证（后台惰性一次，5 分钟 TTL）
        scheduleRemoteCommandValidation()

        // P4：引擎三级分派（命令 / 子命令 / 参数）
        // 命令库 = 内置（去除已删除）+ 自定义 + 历史命令；排序吃管理权重（置顶/频次/加成）
        let local = engine.suggestions(for: parsed.context,
                                       maxCount: settings.maxSuggestions,
                                       catalog: management.catalog,
                                       ranking: management.ranking)
        if !local.isEmpty {
            present(filterByRemoteExistence(local))
            return
        }

        // P5：远程/本地扩展候选（路径/进程/服务/容器/分支/原生；深位置由 valueType 驱动）
        guard settings.remotePathCompletionEnabled else {
            hide()
            return
        }
        if let request = RemoteCompletionTrigger.request(for: parsed.context,
                                                         catalog: management.catalog) {
            requestRemote(request: request, context: parsed.context)
            return
        }
        // TF-COMPLETION-02：命令位置且知识库无候选 → Shell 原生补全（受控、异步、可回退）
        if parsed.context.isAtCommandPosition,
           !parsed.context.leadingToken.isEmpty,
           activeShellType == .bash || activeShellType == .zsh {
            requestNativeCommands(token: parsed.context.leadingToken,
                                  context: parsed.context)
            return
        }
        hide()
    }

    /// 呈现候选（本地/远程共用：变化重置选中、定位锚点）
    private func present(_ suggestions: [SuggestionCandidate]) {
        let changed = suggestions.map(\.id) != candidates.map(\.id)
        candidates = suggestions
        if changed { selectedIndex = 0 }
        isVisible = true
        // 用户侧诊断锚点（v0.27.3）：实机若仍不见弹窗，此日志区分「控制器已呈现」
        //（视图层问题）与「未呈现」（触发链问题）——Console.app 按 subsystem 过滤
        if changed {
            Self.log.notice("补全弹窗呈现 \(suggestions.count) 条（模式 启发式）")
        }
        updateAnchor()
    }

    /// v0.32.0：网络分支候选刷新（§2.3.3 采样 + §2.3 引擎查询 + 模式变化自动切换）
    private func refreshNetworkCandidates(_ parsed: (context: CommandContext, mode: InputMode),
                                          engine: NetworkCLICompletionEngine) {
        guard var profile = activeProfile else { return hide() }
        // 提示符检测器采样（借 refresh 驱动；条件内部判定，代次由 noteOutput 打点）
        let confirmed = samplePromptModeIfReady()
        if let confirmed, confirmed != profile.cliMode {
            profile.cliMode = confirmed
            activeProfile = profile
            // B3-C（ADR-023）：把**已确认**的模式旁路给命令中心（面板据此刻过滤网络命令）。
            // 只写观察值，不改变补全引擎的候选 / 排序 / 键盘行为；
            // 会话 ID 取自会话配置（SSH 与 Raw 适配层都有 `config`）。
            if let sessionID = sessionAdapter?.config.id {
                ObservedCLIModeStore.shared.update(confirmed, for: sessionID)
            }
        }

        // 网络指纹：上下文 + 模式 + 抑制 + 设置（cliMode 参与指纹——模式确认
        // 变化后同一输入状态必须重查，测试映射「模式检测确认变化后候选集自动切换」）
        let fingerprint = Self.networkFingerprint(context: parsed.context,
                                                  mode: parsed.mode,
                                                  cliMode: profile.cliMode,
                                                  dismissedToken: dismissedToken,
                                                  suggestionEnabled: settings.suggestionEnabled,
                                                  minChars: settings.suggestionMinChars,
                                                  maxSuggestions: settings.maxSuggestions)
        if fingerprint == activeFingerprint { return }
        activeFingerprint = fingerprint

        let token = parsed.context.leadingToken
        guard token.count >= settings.suggestionMinChars, token != dismissedToken else {
            hide()
            return
        }
        let suggestions = engine.suggestions(for: parsed.context, cliMode: profile.cliMode)
        guard !suggestions.isEmpty else {
            hide()
            return
        }
        present(suggestions)
    }

    /// v0.32.0：提示符检测器采样。输出空闲/光标行尾/回显校验等条件由检测器内部
    /// 逐项判定（八项可靠性机制，§2.3.3）；采样失败保持现状。
    /// 返回值：本次确认的新模式（nil = 未确认/保持）
    private func samplePromptModeIfReady() -> CLIMode? {
        guard let view else { return nil }
        guard let snapshot = view.termFlowCursorLineSnapshot() else { return nil }
        let outputIdle = Date().timeIntervalSince(lastOutputAt) > 0.15
        let trimmed = snapshot.lineText.trimmingCharacters(in: .whitespaces)
        // 光标位于行尾（尾随空格残影之后即视为行尾——readline 退格痕迹）
        let cursorAtLineEnd = snapshot.cursorColumn >= trimmed.count
        let inputToken = context?.leadingToken ?? ""
        let outcome = promptDetector.sample(lineText: snapshot.lineText,
                                             cursorAtLineEnd: cursorAtLineEnd,
                                             outputIdle: outputIdle,
                                             inputToken: inputToken)
        switch outcome {
        case .confirmed(let mode):
            Self.log.notice("提示符模式确认：\(mode.label, privacy: .public)")
            return mode
        default:
            return nil
        }
    }

    /// 网络分支输入指纹（纯函数，可测）：在 Shell 指纹基础上加入 cliMode——
    /// 模式确认变化后同一输入状态必须重查（候选集自动切换）
    nonisolated static func networkFingerprint(context: CommandContext,
                                                mode: InputMode,
                                                cliMode: CLIMode,
                                                dismissedToken: String?,
                                                suggestionEnabled: Bool,
                                                minChars: Int,
                                                maxSuggestions: Int) -> Int {
        var hasher = Hasher()
        hasher.combine(context)
        hasher.combine(mode)
        hasher.combine(cliMode)
        hasher.combine(dismissedToken)
        hasher.combine(suggestionEnabled)
        hasher.combine(minChars)
        hasher.combine(maxSuggestions)
        return hasher.finalize()
    }

    /// 收起弹窗但保留 context/集成状态（远程查询过渡态；完整 refresh 会重建）
    private func hideCandidates() {
        isVisible = false
        candidates = []
        selectedIndex = 0
    }

    // MARK: - 远程候选（P5：防抖 + 代次号 + 回填前重验）

    private func requestRemote(request: RemoteCompletionRequest, context: CommandContext) {
        hideCandidates()
        remoteGeneration += 1
        let generation = remoteGeneration
        remoteDebounceTask?.cancel()
        // 防抖 150ms：连续击键合并为一次远程查询（不每键一次 SSH，红线 §9.3）
        remoteDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            await self.performRemoteQuery(request: request, context: context, generation: generation)
        }
    }

    /// TF-COMPLETION-02：Shell 原生命令名请求（同一代次/防抖/超时通道）
    private func requestNativeCommands(token: String, context: CommandContext) {
        hideCandidates()
        remoteGeneration += 1
        let generation = remoteGeneration
        remoteDebounceTask?.cancel()
        remoteDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            await self.performNativeQuery(token: token, generation: generation)
        }
    }

    // MARK: - 输入指纹（纯函数，可测）

    /// 输入状态指纹：上下文（含光标位置）+ 模式 + Esc 抑制 + 全部影响候选的设置。
    /// 输出高峰下 rangeChanged 每包驱动 refresh，指纹相同即跳过全部重建；
    /// 光标移动/输入变化/设置变化/抑制状态变化必然改变指纹。
    nonisolated static func inputFingerprint(context: CommandContext,
                                             mode: InputMode,
                                             dismissedToken: String?,
                                             suggestionEnabled: Bool,
                                             minChars: Int,
                                             maxSuggestions: Int,
                                             remoteEnabled: Bool,
                                             managementRevision: Int = 0) -> Int {
        var hasher = Hasher()
        hasher.combine(context)          // fullLine + cursorOffset + tokens + 引号形式
        hasher.combine(mode)
        hasher.combine(dismissedToken)
        hasher.combine(suggestionEnabled)
        hasher.combine(minChars)
        hasher.combine(maxSuggestions)
        hasher.combine(remoteEnabled)
        hasher.combine(managementRevision)
        return hasher.finalize()
    }

    private func performRemoteQuery(request: RemoteCompletionRequest,
                                    context: CommandContext, generation: Int) async {
        guard let adapter = sessionAdapter, let provider = remoteProvider,
              generation == remoteGeneration else { return }
        let token = context.leadingToken
        let result: [RemoteCandidate]?
        switch request.kind {
        case .path:
            result = await provider.paths(token: token, workingDirectory: adapter.currentDirectory)
        case .process:
            result = await provider.processes(fillPID: request.command == "kill")
        case .host:
            result = await provider.sshHosts()
        case .service:
            result = await provider.services(command: request.command, prefix: token)
        case .container:
            result = await provider.containers(command: request.command, prefix: token)
        case .image:
            result = await provider.images(command: request.command, prefix: token)
        case .branch:
            result = await provider.branches(workingDirectory: adapter.currentDirectory,
                                              prefix: token)
        case .user:
            result = await provider.users(prefix: token)
        case .port:
            result = provider.ports(prefix: token)
        case .command:
            result = await provider.nativeCommands(shell: activeShellType, prefix: token)
        }
        // 代次号：期间发生了新查询/新输入 → 旧结果丢弃，不覆盖更新的输入
        guard generation == remoteGeneration else { return }
        guard let result, !result.isEmpty else { return }
        // 回填前重取活上下文：token 未变且仍是同一种远程位置才显示
        guard let parsed = resolveInputContext(),
              parsed.context.leadingToken == token,
              let current = RemoteCompletionTrigger.request(for: parsed.context,
                                                            catalog: management.catalog),
              current.kind == request.kind else { return }
        present(result.prefix(settings.maxSuggestions).map {
            SuggestionCandidate.makeRemote($0, token: token,
                                           parentCommand: request.command)
        })
    }

    /// TF-COMPLETION-02：原生命令名回填（仅命令位置；失败静默回退）
    private func performNativeQuery(token: String, generation: Int) async {
        guard let provider = remoteProvider, generation == remoteGeneration else { return }
        guard let result = await provider.nativeCommands(shell: activeShellType, prefix: token),
              !result.isEmpty else { return }
        guard generation == remoteGeneration else { return }
        guard let parsed = resolveInputContext(),
              parsed.context.leadingToken == token,
              parsed.context.isAtCommandPosition else { return }
        present(result.prefix(settings.maxSuggestions).map {
            SuggestionCandidate.makeRemote($0, token: token, parentCommand: nil,
                                           source: .native)
        })
    }

    // MARK: - 命令存在性验证（requires_remote_validation）

    /// 惰性批量验证一次（后台）：远端存在的命令集合用于过滤知识库标记项。
    /// 验证失败/未验证 → 不过滤（降级不阻断，可用性优先）。
    private func scheduleRemoteCommandValidation() {
        guard sessionAdapter?.remoteExecProxy != nil,
              remoteValidationTask == nil,
              Date().timeIntervalSince(remoteValidationAt) > RemoteCompletionProvider.validatedCommandTTL else { return }
        let pending = management.catalog.filter(\.requiresRemoteValidation).map(\.name)
        guard !pending.isEmpty else { return }
        remoteValidationAt = Date()
        remoteValidationTask = Task { [weak self] in
            guard let self, let provider = self.remoteProvider else { return }
            if let found = await provider.validateCommands(pending) {
                self.validatedRemoteCommands = found
            }
            self.remoteValidationTask = nil
        }
    }

    /// 远程存在性过滤：已验证集合存在时，标记命令只保留远端存在的；未验证 → 全保留
    private func filterByRemoteExistence(_ suggestions: [SuggestionCandidate]) -> [SuggestionCandidate] {
        guard let validated = validatedRemoteCommands else { return suggestions }
        return suggestions.filter { candidate in
            !candidate.spec.requiresRemoteValidation || validated.contains(candidate.spec.name)
        }
    }

    /// 解析当前输入上下文：网络分支（提示符形态切分）→ 光标行启发式 → nil
    private func resolveInputContext() -> (context: CommandContext, mode: InputMode)? {
        guard let view else { return nil }
        // v0.32.0 网络分支：网络设备提示符（<主机名> / [主机名] / 主机名>#）由
        // 检测器形态解析切分——Shell 启发式标记（$ % # ➜ ❯）不覆盖网络形态。
        if isNetworkMode {
            return resolveNetworkInputContext()
        }
        // 光标行启发式（唯一 Shell 输入路径；不依赖 Shell Integration）
        // 条件：shell 空闲（150ms 无输出）+ 光标行命中 prompt 标记 + 光标在 prompt 之后
        guard Date().timeIntervalSince(lastOutputAt) > 0.15,
              let snapshot = view.termFlowCursorLineSnapshot(),
              let promptEnd = Self.promptEndColumn(in: snapshot.lineText),
              snapshot.cursorColumn > promptEnd else {
            return nil
        }
        let line = snapshot.lineText
        let inputStartIndex = line.utf16.index(line.startIndex, offsetBy: promptEnd)
        let commandLine = String(line[inputStartIndex...])
        let context = CommandContextParser.parse(
            line: commandLine,
            cursorOffset: snapshot.cursorColumn - promptEnd,
            shellType: activeShellType
        )
        return (context, .heuristic)
    }

    /// v0.32.0：网络分支输入重建——光标行按提示符形态切分。
    /// 切分逻辑在 PromptModeDetector.networkInputContext（生产与 Phase A 验证共用）；
    /// 输出空闲 150ms 守卫与 Shell 启发式同源。
    private func resolveNetworkInputContext() -> (context: CommandContext, mode: InputMode)? {
        guard let view else { return nil }
        guard Date().timeIntervalSince(lastOutputAt) > 0.15,
              let snapshot = view.termFlowCursorLineSnapshot() else { return nil }
        guard let context = PromptModeDetector.networkInputContext(
                  lineText: snapshot.lineText,
                  cursorColumn: snapshot.cursorColumn) else { return nil }
        return (context, .heuristic)
    }

    /// prompt 结束列：行内最后一个「标记符（$ % # ➜ ❯）+ 连续空格」之后的列。
    /// 无 shell 集成时的降级依据；输出行（如 "cost $ 5"）与真 prompt 在行内容上不可分，
    /// 由 refresh 侧的三级守卫兜底：shell 空闲 150ms + 光标行 + 光标在 prompt 之后。
    nonisolated static func promptEndColumn(in line: String) -> Int? {
        let markers: [Character] = ["$", "%", "#", "➜", "❯"]
        let units = Array(line)
        var best: Int?
        for (index, ch) in units.enumerated() where markers.contains(ch) {
            var cursor = index + 1
            // 行尾紧邻标记（无输入）：输入区为空
            if cursor >= units.count {
                best = cursor
                continue
            }
            // 标记后必须至少一个空格，随后吃掉全部连续空格（oh-my-zsh 的 "➜  " 两空格）
            guard units[cursor] == " " else { continue }
            while cursor < units.count, units[cursor] == " " { cursor += 1 }
            best = cursor
        }
        return best
    }

    // MARK: - 弹窗定位

    private func updateAnchor() {
        guard let view else { return }
        let caret = view.caretFrame
        let bounds = view.bounds
        guard bounds.height > 0 else { return }
        // AppKit（左下原点）→ TermFlow 坐标（左上原点）
        let caretTop = bounds.height - caret.maxY
        let caretBottom = caretTop + caret.height

        let rowHeight: CGFloat = 26
        let popupHeight = CGFloat(candidates.count) * rowHeight + 24 + 8
        flippedUp = caretBottom + popupHeight > bounds.height
        anchor = CGPoint(x: caret.minX, y: flippedUp ? caretTop : caretBottom)
    }

    // MARK: - 键盘拦截（TermFlowTerminalView.keyDown 调用；返回 true = 已消费）

    func handleKeyDown(_ event: NSEvent) -> Bool {
        // v0.32.0 网络分支：Tab/? 恒直通、↑↓ 仅弹窗可见有候选时接管、
        // Enter 仅弹窗激活时接受（填入不发送）——Shell 分支代码路径零改动
        if isNetworkMode {
            return handleNetworkKeyDown(event)
        }
        // 真实使用打点：弹窗未接管回车时，回车即执行命令（用于「命令管理」的使用频次排序）
        if event.keyCode == 36, !event.isARepeat, !isVisible,
           !(view?.hasMarkedText() ?? false) {
            recordExecutedCommand()
        }
        guard isVisible, !candidates.isEmpty, let view else { return false }
        // IME 合成期不接管（中文输入法候选/回车属于输入法）
        guard !view.hasMarkedText() else { return false }
        // 带修饰键的组合一律放行（除纯方向/回车/Tab/Esc）
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard flags.isEmpty else { return false }

        switch event.keyCode {
        case 126: // ↑
            guard !settings.arrowKeysNavigateHistory else { return false }
            if event.isARepeat { return true }   // 长按滚动节流：首次处理后不再透传
            moveSelection(-1)
            return true
        case 125: // ↓
            guard !settings.arrowKeysNavigateHistory else { return false }
            if event.isARepeat { return true }
            moveSelection(1)
            return true
        case 53: // Esc
            dismissForCurrentToken()
            return true
        case 48: // Tab
            accept(candidates[selectedIndex], trailingSpace: false)
            return true
        case 36: // Enter / Return
            return handleEnter()
        default:
            return false
        }
    }

    private func handleEnter() -> Bool {
        guard let context else { return false }
        // 光标必须在行尾（填入=追加/退格替换，行中间编辑不接管——不破坏 Shell 行编辑）
        let atLineEnd = context.cursorOffset >= context.fullLine.utf16.count
        guard atLineEnd else {
            recordExecutedCommand()
            return false
        }
        let candidate = candidates[selectedIndex]
        // 候选与已输入完全一致：用户意图是执行，放行
        if candidate.remote?.insertText == context.leadingToken { recordExecutedCommand(); return false }
        if candidate.spec.name == context.leadingToken { recordExecutedCommand(); return false }
        accept(candidate, trailingSpace: true)
        return true
    }

    // MARK: - 网络分支键盘（v0.32.0 §2.3.1；决策矩阵见 NetworkKeyboardPolicy）

    /// 网络分支键盘拦截：Tab 与 ? 恒直通设备；↑↓ 仅弹窗可见且有候选时接管
    /// （否则直通，保留设备原生命令历史导航）；Enter 仅弹窗激活时接受候选
    /// （填入不发送——是否放行执行由 handleEnter 细化）；Esc 关闭弹窗。
    private func handleNetworkKeyDown(_ event: NSEvent) -> Bool {
        // 真实使用打点（与 Shell 分支同源；网络命令多 token，含空格者在
        // CommandCompletionStore.recordUsage 内被保守过滤——如实不入历史）
        if event.keyCode == 36, !event.isARepeat, !isVisible,
           !(view?.hasMarkedText() ?? false) {
            recordExecutedCommand()
        }
        let flags = event.modifierFlags.intersection([.shift, .control, .option, .command])
        let decision = NetworkKeyboardPolicy.decision(
            popupVisible: isVisible,
            hasCandidates: !candidates.isEmpty,
            modifiersEmpty: flags.isEmpty,
            keyCode: Int(event.keyCode),
            isARepeat: event.isARepeat)
        switch decision {
        case .passthrough:
            return false
        case .repeatConsume:
            return true           // 长按节流：首次已处理，不再透传
        case .consume:
            switch event.keyCode {
            case 126: moveSelection(-1); return true
            case 125: moveSelection(1); return true
            case 53: dismissForCurrentToken(); return true
            case 36: return handleEnter()   // 复用：一致→放行设备执行；否则填入不发送
            default: return false          // 不可达（decision 已限定键集）
            }
        }
    }

    private func moveSelection(_ delta: Int) {
        guard !candidates.isEmpty else { return }
        var index = selectedIndex + delta
        if index < 0 { index = candidates.count - 1 }
        if index >= candidates.count { index = 0 }
        selectedIndex = index
    }

    /// 鼠标悬停选中（弹窗行）
    func hoverSelect(index: Int) {
        guard candidates.indices.contains(index) else { return }
        if selectedIndex != index { selectedIndex = index }
    }

    /// 鼠标单击（选择候选）
    func clickSelect(index: Int) {
        guard candidates.indices.contains(index) else { return }
        selectedIndex = index
    }

    /// 鼠标双击 / 点击「填入」：接受当前选中候选
    func acceptClicked(index: Int) {
        guard candidates.indices.contains(index) else { return }
        selectedIndex = index
        accept(candidates[index], trailingSpace: true)
    }

    // MARK: - 接受候选（只填入，绝不执行——任务书红线）

    /// 记录一次真实执行的命令（首 token）——「命令管理」使用频次的唯一来源。
    /// 回车前重新解析当前输入行（弹窗隐藏时 context 已清空，不能复用）。
    /// 只统计已连接会话、非空命令行；过滤逻辑在 Store 内（路径/变量/参数不记）。
    private func recordExecutedCommand() {
        guard sessionAdapter?.isConnected == true,
              let parsed = resolveInputContext() else { return }
        let line = parsed.context.fullLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = line.split(whereSeparator: \.isWhitespace).first else { return }
        management.recordUsage(String(first))
    }

    /// 向 PTY 发送把 leading token 替换为候选文本所需的字节。
    /// 候选是 leading 的前缀延伸 → 只追加差异；否则先发送 N 个退格清空再插入全名。
    /// 光标不在行尾时不会走到这里（handleEnter 已拦截；Tab 同样只在行尾场景可靠）。
    /// 引号上下文：候选按裸文本填入（用户的引号继续有效）；无引号时含特殊字符候选自动包裹。
    private func accept(_ candidate: SuggestionCandidate, trailingSpace: Bool) {
        guard let context, let adapter = sessionAdapter else { return }
        // 自定义命令可以是整条命令行（含空格）：按原样填入，不能整体加引号
        let rawCommandLine = candidate.remote == nil
            && candidate.effectiveInsertText.contains(where: \.isWhitespace)
        let bytes = Self.acceptPayload(leading: context.leadingToken,
                                       target: candidate.effectiveInsertText,
                                       trailingSpace: trailingSpace,
                                       quotedContext: context.leadingQuoteForm != .none,
                                       rawCommandLine: rawCommandLine)
        guard !bytes.isEmpty else { return }
        adapter.send(bytes)
        Self.log.notice("填入候选「\(candidate.spec.name, privacy: .public)」（\(bytes.count, privacy: .public) 字节）")
        // 填入后 shell 回显 → rangeChanged 会再次 refresh；主动隐藏防止旧候选闪现
        hide()
    }

    /// 计算把 leading token 替换为 target 所需的字节（纯函数，可测）：
    /// - 候选是已输入的延伸 → 只追加差异字符（不触碰 Shell 已有编辑内容）
    /// - 候选非前缀延伸（模糊/关键词命中）→ 先发 N 个 DEL 清空再插入全名
    /// - trailingSpace：Enter 填入后补空格（进入下一参数位）；Tab 补全不加
    /// - quotedContext：光标在用户引号内（leading 为引号内内容）→ 填入裸文本；
    ///   否则含空白/元字符的候选按 POSIX 单引号包裹（ShellQuoting.needsQuoting）
    /// - rawCommandLine：自定义命令（整条命令行）→ 原样填入，不做引号包裹
    nonisolated static func acceptPayload(leading: String, target: String,
                                          trailingSpace: Bool, quotedContext: Bool = false,
                                          rawCommandLine: Bool = false) -> [UInt8] {
        let insert: String
        if quotedContext || rawCommandLine {
            insert = target                                   // 用户引号继续有效 / 自定义整条命令
        } else if ShellQuoting.needsQuoting(target) {
            insert = "'" + target + "'"                      // POSIX 单引号包裹（无转义歧义）
        } else {
            insert = target
        }
        var payload = ""
        if insert != target, !quotedContext {
            // 引号包裹改变开头（'…'），不能作为 leading 的前缀延伸 → 整体替换
            payload += String(repeating: "\u{7f}", count: leading.utf16.count)
            payload += insert
        } else if insert.hasPrefix(leading) {
            payload += String(insert.dropFirst(leading.utf16.count))
        } else {
            payload += String(repeating: "\u{7f}", count: leading.utf16.count)
            payload += insert
        }
        if trailingSpace { payload += " " }
        return Array(payload.utf8)
    }

    // MARK: - 显隐

    func hide() {
        guard isVisible || !candidates.isEmpty || inputMode != .none else { return }
        isVisible = false
        candidates = []
        selectedIndex = 0
        context = nil
        inputMode = .none
        // 清除输入指纹：隐藏是终态——同输入再来（如命令执行后重新打同样的字）必须重走
        // 全流程评估，否则「曾呈现过该指纹」的短路会把隐藏状态错误固化（候选再也不出）。
        // 输出高峰的短路收益不受影响：候选呈现期间（present）指纹仍生效。
        activeFingerprint = nil
    }

    /// Esc：关闭且记住当前 token，输入变化前不再自动弹出
    private func dismissForCurrentToken() {
        dismissedToken = context?.leadingToken
        hide()
    }

    // MARK: - 测试支持

    var settingsObserverEnabled: Bool { settings.suggestionEnabled }

    /// v0.32.0 补充审计：SSH 连接状态订阅是否已建立（断开清理接线证据）
    var hasPhaseSubscription: Bool { phaseSubscription != nil }

    /// v0.32.0 补充审计：当前输出流代次（只读，审计与测试证据）
    var detectionGeneration: Int { promptDetector.outputGeneration }
    /// v0.32.0 补充审计：当前检测器确认的模式（unknown = 未确认）
    var detectionMode: CLIMode { promptDetector.currentMode }

    #if DEBUG
    /// 快照测试注入：跳过键盘/SSH 路径直接呈现候选（渲染验证用）
    func debugPresent(candidates: [SuggestionCandidate], anchor: CGPoint, flippedUp: Bool) {
        self.candidates = candidates
        self.selectedIndex = 0
        self.anchor = anchor
        self.flippedUp = flippedUp
        self.inputMode = .heuristic
        self.isVisible = true
    }
    #endif
}