import AppKit
import Combine
import os

// MARK: - 补全控制器（P2/P3）：输入上下文 → 候选 → 显示策略 → 键盘/鼠标交互
//
// 每个终端格（RealTerminalPane）一个实例，随视图生命周期存在——
// 分屏与多服务器天然隔离（任务书验收：多终端各自维护上下文）。
//
// 输入来源（Phase 0 审计选型）：
//   L1 精确：vendored SwiftTerm 的 OSC 133 输入重建（termFlowInputContext）
//   L0 降级：光标行启发式（termFlowCursorLineSnapshot + prompt 检测 + 输出空闲检查）
//   ——两条路径都失败/不可信 → 不显示（宁可不出，不出错弹）
//
// 键盘原则（任务书 §3.3 / §9.2）：
//   Enter/Tab 只填入不执行；光标不在行尾不接管；IME 合成期不接管；
//   Esc 关闭且同 token 内不再打扰；↑↓ 默认接管候选（可设置还原历史导航）。

@MainActor
final class SuggestionController: ObservableObject {

    enum InputMode: Hashable {
        case integrated   // OSC 133（shell integration 已激活）
        case heuristic    // 光标行启发式（默认 bash/zsh 无集成时）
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
    private weak var view: TermFlowTerminalView?
    private weak var session: TerminalSession?
    private let settings = TerminalSettings.shared
    private var cancellables: Set<AnyCancellable> = []
    private static let log = Logger(subsystem: "com.xterm.mac", category: "suggestion")

    /// 集成状态收集（P3：OSC 133 vs 启发式；P6 设置页展示用）
    let integration = ShellIntegrationManager()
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
        // 集成状态跟踪（heuristic→integrated 只升不降）
        $inputMode
            .dropFirst()
            .sink { [weak self] mode in self?.integration.observe(mode) }
            .store(in: &cancellables)
        // 关键设置变化即时刷新（候选上限 / 总开关 / 最少字符数）
        Publishers.CombineLatest3(settings.$maxSuggestions,
                                  settings.$suggestionEnabled,
                                  settings.$suggestionMinChars)
            .dropFirst()
            .debounce(for: .milliseconds(120), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.refresh() }
            .store(in: &cancellables)
    }

    /// 视图挂载后接线（RealTerminalSurface.makeNSView 调用）
    func attach(view: TermFlowTerminalView, session: TerminalSession) {
        self.view = view
        self.session = session
        // P5：远程补全 provider（exec 代理每次调用时实时读取——连接重连后自动指向新连接）
        remoteProvider = RemoteCompletionProvider(exec: { [weak session] command in
            guard let proxy = session?.remoteExecProxy else { return nil }
            return await proxy(command)
        })
    }

    /// PTY 输出打点（降级模式的 shell 空闲判定）。
    /// - Parameter byteCount: 本包字节数；击键回显/短行重绘（≤32 字节）视为输入活动
    ///   不重置计时，命令输出级大包才视为 shell 忙（150ms 内不出候选）。
    func noteOutput(byteCount: Int = .max) {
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
              let view, let session,
              session.phase == .connected,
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

        // 输入指纹短路：同输入状态（上下文/设置/抑制）重复驱动时不再重建——
        // 输出高峰（tail -f / htop 刷屏）下每包 rangeChanged 只剩一次哈希比较，
        // 不再占用主线程（侧栏点击卡顿的主因）。无候选的输入同样短路（结论已定）。
        let fingerprint = Self.inputFingerprint(context: parsed.context,
                                               mode: parsed.mode,
                                               dismissedToken: dismissedToken,
                                               suggestionEnabled: settings.suggestionEnabled,
                                               minChars: settings.suggestionMinChars,
                                               maxSuggestions: settings.maxSuggestions,
                                               remoteEnabled: settings.remotePathCompletionEnabled)
        if fingerprint == activeFingerprint { return }
        activeFingerprint = fingerprint

        let token = parsed.context.leadingToken
        // 最少触发字符（任务书 §8.3：至少 1 个有效字符后显示）+ Esc 同 token 抑制
        guard token.count >= settings.suggestionMinChars, token != dismissedToken else {
            hide()
            return
        }

        // 命令存在性验证（后台惰性一次，5 分钟 TTL）
        scheduleRemoteCommandValidation()

        // P4：引擎三级分派（命令 / 子命令 / 参数）
        let local = engine.suggestions(for: parsed.context, maxCount: settings.maxSuggestions)
        if !local.isEmpty {
            present(filterByRemoteExistence(local))
            return
        }

        // P5：远程/本地扩展候选（路径/进程/SSH 主机；深位置由 valueType 驱动）
        guard settings.remotePathCompletionEnabled,
              let kind = RemoteCompletionTrigger.kind(for: parsed.context, catalog: engine.catalog) else {
            hide()
            return
        }
        requestRemote(kind: kind, context: parsed.context)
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
            Self.log.notice("补全弹窗呈现 \(suggestions.count) 条（模式 \(self.inputMode == .integrated ? "集成" : "启发式", privacy: .public)）")
        }
        updateAnchor()
    }

    /// 收起弹窗但保留 context/集成状态（远程查询过渡态；完整 refresh 会重建）
    private func hideCandidates() {
        isVisible = false
        candidates = []
        selectedIndex = 0
    }

    // MARK: - 远程候选（P5：防抖 + 代次号 + 回填前重验）

    private func requestRemote(kind: RemoteCandidate.Kind, context: CommandContext) {
        hideCandidates()
        remoteGeneration += 1
        let generation = remoteGeneration
        remoteDebounceTask?.cancel()
        // 防抖 150ms：连续击键合并为一次远程查询（不每键一次 SSH，红线 §9.3）
        remoteDebounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            await self.performRemoteQuery(kind: kind, context: context, generation: generation)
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
                                             remoteEnabled: Bool) -> Int {
        var hasher = Hasher()
        hasher.combine(context)          // fullLine + cursorOffset + tokens + 引号形式
        hasher.combine(mode)
        hasher.combine(dismissedToken)
        hasher.combine(suggestionEnabled)
        hasher.combine(minChars)
        hasher.combine(maxSuggestions)
        hasher.combine(remoteEnabled)
        return hasher.finalize()
    }

    private func performRemoteQuery(kind: RemoteCandidate.Kind,
                                     context: CommandContext, generation: Int) async {
        guard let session, let provider = remoteProvider,
              generation == remoteGeneration else { return }
        let token = context.leadingToken
        let result: [RemoteCandidate]?
        switch kind {
        case .path:
            result = await provider.paths(token: token, workingDirectory: session.currentDirectory)
        case .process:
            result = await provider.processes(fillPID: context.completedTokens.first == "kill")
        case .host:
            result = await provider.sshHosts()
        }
        // 代次号：期间发生了新查询/新输入 → 旧结果丢弃，不覆盖更新的输入
        guard generation == remoteGeneration else { return }
        guard let result, !result.isEmpty else { return }
        // 回填前重取活上下文：token 未变且仍是同一种远程位置才显示
        guard let parsed = resolveInputContext(),
              parsed.context.leadingToken == token,
              RemoteCompletionTrigger.kind(for: parsed.context, catalog: engine.catalog) == kind else { return }
        present(result.prefix(settings.maxSuggestions).map {
            SuggestionCandidate.makeRemote($0, token: token,
                                           parentCommand: context.completedTokens.first)
        })
    }

    // MARK: - 命令存在性验证（requires_remote_validation）

    /// 惰性批量验证一次（后台）：远端存在的命令集合用于过滤知识库标记项。
    /// 验证失败/未验证 → 不过滤（降级不阻断，可用性优先）。
    private func scheduleRemoteCommandValidation() {
        guard session?.remoteExecProxy != nil,
              remoteValidationTask == nil,
              Date().timeIntervalSince(remoteValidationAt) > RemoteCompletionProvider.validatedCommandTTL else { return }
        let pending = engine.catalog.filter(\.requiresRemoteValidation).map(\.name)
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

    /// 解析当前输入上下文：L1 精确 → L0 启发式 → nil
    private func resolveInputContext() -> (context: CommandContext, mode: InputMode)? {
        guard let view else { return nil }
        // L1：OSC 133 已激活（shell 发过 133 序列）
        if view.termFlowSemanticInputActive,
           let input = view.termFlowInputContext(),
           !input.commandLine.isEmpty || input.cursorOffset > 0 {
            let context = CommandContextParser.parse(line: input.commandLine,
                                                      cursorOffset: input.cursorOffset)
            return (context, .integrated)
        }
        // L0：光标行启发式（无 shell 集成）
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
            cursorOffset: snapshot.cursorColumn - promptEnd
        )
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
        guard isVisible, !candidates.isEmpty, let view, let session else { return false }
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
        guard atLineEnd else { return false }
        let candidate = candidates[selectedIndex]
        // 候选与已输入完全一致：用户意图是执行，放行
        if candidate.remote?.insertText == context.leadingToken { return false }
        if candidate.spec.name == context.leadingToken { return false }
        accept(candidate, trailingSpace: true)
        return true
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

    /// 向 PTY 发送把 leading token 替换为候选文本所需的字节。
    /// 候选是 leading 的前缀延伸 → 只追加差异；否则先发送 N 个退格清空再插入全名。
    /// 光标不在行尾时不会走到这里（handleEnter 已拦截；Tab 同样只在行尾场景可靠）。
    /// 引号上下文：候选按裸文本填入（用户的引号继续有效）；无引号时含特殊字符候选自动包裹。
    private func accept(_ candidate: SuggestionCandidate, trailingSpace: Bool) {
        guard let context, let session else { return }
        let bytes = Self.acceptPayload(leading: context.leadingToken,
                                       target: candidate.effectiveInsertText,
                                       trailingSpace: trailingSpace,
                                       quotedContext: context.leadingQuoteForm != .none)
        guard !bytes.isEmpty else { return }
        session.send(bytes)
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
    nonisolated static func acceptPayload(leading: String, target: String,
                                          trailingSpace: Bool, quotedContext: Bool = false) -> [UInt8] {
        let insert: String
        if quotedContext {
            insert = target                                   // 用户引号继续有效，填裸文本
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