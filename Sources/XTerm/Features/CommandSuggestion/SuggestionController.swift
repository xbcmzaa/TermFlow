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

    enum InputMode: Equatable {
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
    /// 降级判活：最近一次收到 PTY 输出的时间（150ms 内视为 shell 忙，不弹窗）
    private var lastOutputAt = Date.distantPast
    /// Esc 抑制：被用户显式关闭后，同一 token 不再自动弹出
    private var dismissedToken: String?
    /// 输出打点节流：refresh 由 rangeChanged 驱动，输出高峰期限频
    private var lastRefreshAt = Date.distantPast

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
    }

    /// PTY 输出打点（降级模式的 shell 空闲判定）
    func noteOutput() {
        lastOutputAt = Date()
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
            return
        }
        context = parsed.context
        inputMode = parsed.mode

        // P2 范围：仅命令名位置出候选（P4 扩展子命令/参数，P5 扩展远程路径）
        guard parsed.context.isAtCommandPosition else {
            hide()
            return
        }
        let token = parsed.context.leadingToken
        // 最少触发字符（任务书 §8.3：至少 1 个有效字符后显示）
        guard token.count >= settings.suggestionMinChars else {
            hide()
            return
        }
        // 用户已对该 token 按 Esc：换 token 前不再自动弹出
        guard token != dismissedToken else {
            hide()
            return
        }
        // 最大候选数走实时设置（engine 只提供知识库）
        let suggestions = CommandMatcher.candidates(
            for: token,
            in: engine.catalog,
            maxCount: settings.maxSuggestions
        )
        guard !suggestions.isEmpty else {
            hide()
            return
        }

        let changed = suggestions.map(\.id) != candidates.map(\.id)
        candidates = suggestions
        if changed { selectedIndex = 0 }
        isVisible = true
        updateAnchor()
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
    private func accept(_ candidate: SuggestionCandidate, trailingSpace: Bool) {
        guard let context, let session else { return }
        let bytes = Self.acceptPayload(leading: context.leadingToken,
                                       target: candidate.spec.effectiveInsertText,
                                       trailingSpace: trailingSpace)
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
    nonisolated static func acceptPayload(leading: String, target: String, trailingSpace: Bool) -> [UInt8] {
        var payload = ""
        if target.hasPrefix(leading) {
            payload += String(target.dropFirst(leading.utf16.count))
        } else {
            payload += String(repeating: "\u{7f}", count: leading.utf16.count)
            payload += target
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