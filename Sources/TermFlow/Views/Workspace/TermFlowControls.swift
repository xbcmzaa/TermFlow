import SwiftUI
import AppKit
import TermFlowOpticalGlass

/// 统一滚动条样式：覆盖式（只显示滑块，不绘制轨道）。
/// 系统若设置为「始终显示滚动条」，TextEditor 会出现整条轨道；在窗口内递归切换为 overlay。
enum TermFlowScrollStyle {
    static func applyOverlayScrollers(in window: NSWindow?) {
        guard let root = window?.contentView else { return }
        apply(in: root)
    }

    private static func apply(in view: NSView) {
        if let scroll = view as? NSScrollView, scroll.scrollerStyle != .overlay {
            scroll.scrollerStyle = .overlay
        }
        for subview in view.subviews {
            apply(in: subview)
        }
    }
}

/// 视图挂载后对所在窗口应用一次覆盖式滚动条（用于启动后才创建的滚动视图）。
/// 只在 makeNSView 时执行，避免输入时每次更新都遍历视图树。
struct TermFlowOverlayScrollerAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            TermFlowScrollStyle.applyOverlayScrollers(in: view.window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// 禁用目标 NSScrollView 的纵向橡皮筋回弹（到顶/到底即停）。
/// SwiftUI 的 `.scrollBounceBehavior` 在 macOS 上对越界拉动不可靠，需 AppKit 层关闭。
/// 关键事实（TERMFLOW_SCROLL_DUMP=1 实测）：SwiftUI 把 representable 托管在与
/// NSScrollView **平级**的 AppKitPlatformViewHost 里，不在 documentView 子树内，
/// 从探针向上遍历永远找不到滚动视图。因此用窗口级帧匹配：探针作为 ScrollView
/// 自身的 background 铺满其 frame，取窗口内与探针相交面积最大的 NSScrollView 命中。
/// updateNSView 反复执行：SwiftUI 重建底层 NSScrollView 后仍保持无回弹。
struct TermFlowNoBounceAnchor: NSViewRepresentable {
    /// 具名子类：诊断转储（TERMFLOW_SCROLL_DUMP=1）可确认探针挂载。
    /// 实测 SwiftUI 会在自身同步周期把手动设置的 elasticity 重置回 auto，
    /// 因此探针用低频定时器持续再断言（窗口树极小，开销可忽略）。
    final class ProbeView: NSView {
        private var pollTask: Task<Void, Never>?

        func startPolling() {
            guard pollTask == nil else { return }
            // 轮询再断言：SwiftUI 会在自身同步周期把手动设置重置回 auto。
            // [weak self]：self 释放后循环自然退出，任务结束，无泄漏。
            pollTask = Task { [weak self] in
                while let view = self, !Task.isCancelled {
                    if let window = view.window, let root = window.contentView {
                        Self.apply(from: view, root: root)
                    }
                    try? await Task.sleep(for: .seconds(0.25))
                }
            }
        }

        static func apply(from view: NSView, root: NSView) {
            let anchorFrame = view.convert(view.bounds, to: nil)
            guard anchorFrame.width > 1, anchorFrame.height > 1 else { return }
            var best: (scroll: NSScrollView, area: CGFloat, exact: Bool)?
            // 可见性过滤：AI 页与监控页常驻同一 ZStack（只切 opacity），监控页的
            // NSScrollView 仍在视图树里且 frame 与 AI 面板重叠。不按可见性过滤，
            // 帧匹配会命中监控页的滚动视图，AI 会话区的橡皮筋永远关不掉（v0.39.1）。
            func isVisible(_ node: NSView) -> Bool {
                var current: NSView? = node
                while let n = current {
                    if n.isHidden || n.alphaValue < 0.02 { return false }
                    current = n.superview
                }
                return true
            }
            func walk(_ node: NSView) {
                if let scroll = node as? NSScrollView {
                    let frame = scroll.convert(scroll.bounds, to: nil)
                    let intersection = anchorFrame.intersection(frame)
                    if !intersection.isEmpty, isVisible(scroll) {
                        let area = intersection.width * intersection.height
                        // 等帧候选优先：探针铺在目标 ScrollView 自身 frame 上，
                        // 等帧即命中本体；避免把覆盖整个面板的滚动视图误当目标
                        let exact = abs(frame.width - anchorFrame.width) < 2
                            && abs(frame.height - anchorFrame.height) < 2
                        if best == nil || (exact && !best!.exact) || area > best!.area {
                            best = (scroll, area, exact)
                        }
                    }
                }
                node.subviews.forEach(walk)
            }
            walk(root)
            guard let hit = best?.scroll else { return }
            if hit.verticalScrollElasticity != .none {
                hit.verticalScrollElasticity = .none
                hit.horizontalScrollElasticity = .none
            }
            // 越界偏移自愈：内容高度收缩（章节自动折叠 / 思考块收起）后，SwiftUI
            // 不一定把滚动偏移夹回文档范围，documentView 底部残留一段滚不回去的
            // 空白（顶上内容被顶出视口、底部空一大截）。轮询顺带校验，偏移超过
            // 文档合法范围就夹回（SwiftUI 托管的 documentView 是 flipped 坐标）。
            if let doc = hit.documentView, doc.isFlipped {
                let clip = hit.contentView
                let visible = hit.documentVisibleRect
                let maxOriginY = max(0, doc.bounds.height - visible.height
                                       + hit.contentInsets.top)
                let minOriginY = -hit.contentInsets.top
                let originY = clip.bounds.origin.y
                if originY > maxOriginY + 1 {
                    clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: maxOriginY))
                } else if originY < minOriginY - 1 {
                    clip.setBoundsOrigin(NSPoint(x: clip.bounds.origin.x, y: minOriginY))
                }
            }
        }
    }

    func makeNSView(context: Context) -> NSView {
        let view = ProbeView()
        DispatchQueue.main.async {
            view.startPolling()
            if let root = view.window?.contentView {
                ProbeView.apply(from: view, root: root)
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? ProbeView)?.startPolling()
    }
}

extension View {
    func termFlowOverlayScrollers() -> some View {
        background(
            TermFlowOverlayScrollerAnchor()
                .allowsHitTesting(false)
                .frame(width: 0, height: 0)
        )
    }

    /// 挂在 ScrollView 本体（非内容层）：探针铺满其 frame，
    /// 通过窗口级帧匹配命中包裹它的 NSScrollView 并关闭纵向橡皮筋
    func termFlowScrollViewNoBounce() -> some View {
        background(
            TermFlowNoBounceAnchor()
                .allowsHitTesting(false)
        )
    }
}

/// 键盘焦点可见性。
/// 默认可见（键盘优先、不破坏离屏渲染测试）；一旦发生鼠标按下就隐藏，
/// 直到再次按键。用来避免「点过的按钮永远套着蓝色焦点环」被误读为选中态。
final class TermFlowFocusVisibility: ObservableObject, @unchecked Sendable {
    // 单例只在主线程读写（NSEvent 本地监听回调与 DispatchQueue.main 更新）
    nonisolated(unsafe) static let shared = TermFlowFocusVisibility()
    /// 是否通过键盘操作获得/保留焦点。
    /// 默认 false：窗口/面板打开时首个可聚焦控件自动获得焦点，
    /// 若默认可见就会出现「一进来就带蓝框」的假选中态。
    @Published private(set) var keyboardActive = false
    private var monitor: Any?

    private init() {
        // 本地事件监听回调在主线程执行，直接更新即可
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            let keyboard = event.type == .keyDown
            if self.keyboardActive != keyboard {
                self.keyboardActive = keyboard
            }
            return event
        }
    }
}

/// 页面文字按钮统一视觉（v0.28.82 紧凑型规范）：
/// 标准 29pt / 主要 30pt、13pt 字、左右 11pt 内边距、7.5pt 连续圆角。
/// 主次层级靠颜色与字重区分，不靠放大尺寸。
/// 三种语义共用一个样式，避免各页面自行压缩高度。
struct TermFlowPageButtonStyle: ButtonStyle {
    enum Kind: Equatable { case standard, primary, destructive }

    var kind: Kind = .standard

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: TermFlowControlTokens.pageButtonRadius,
                                     style: .continuous)
        return configuration.label
            .font(.system(size: TermFlowControlTokens.pageButtonFont, weight: .medium))
            .padding(.horizontal, TermFlowControlTokens.pageButtonPaddingH)
            .padding(.vertical, TermFlowControlTokens.pageButtonPaddingV)
            .frame(minHeight: height)
            .foregroundStyle(foreground(isPressed: configuration.isPressed))
            .background(shape.fill(fill(isPressed: configuration.isPressed)))
            .overlay {
                shape.strokeBorder(strokeWidth > 0
                                   ? strokeColor.opacity(contrast == .increased ? 1 : 0.7)
                                   : .clear,
                                   lineWidth: strokeWidth)
            }
            .contentShape(shape)
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.12), value: hovering)
    }

    private var strokeWidth: CGFloat { kind == .primary ? 0 : 1 }

    private var height: CGFloat {
        kind == .primary
            ? TermFlowControlTokens.pageButtonHeightPrimary
            : TermFlowControlTokens.pageButtonHeight
    }

    private var strokeColor: Color {
        kind == .destructive ? TermFlowPalette.statusError.opacity(0.55) : TermFlowPalette.divider
    }

    private func foreground(isPressed: Bool) -> Color {
        switch kind {
        case .primary:
            return .white
        case .destructive:
            return TermFlowPalette.statusError
        case .standard:
            return TermFlowPalette.textPrimary
        }
    }

    private func fill(isPressed: Bool) -> Color {
        switch kind {
        case .primary:
            return TermFlowPalette.accent.opacity(isPressed ? 0.82 : (hovering ? 0.92 : 1))
        case .destructive:
            if isPressed { return TermFlowPalette.statusError.opacity(0.18) }
            return hovering ? TermFlowPalette.statusError.opacity(0.10)
                            : TermFlowPalette.segmentTrack
        case .standard:
            if isPressed { return TermFlowPalette.textPrimary.opacity(0.14) }
            return hovering ? TermFlowPalette.textPrimary.opacity(0.08)
                            : TermFlowPalette.segmentTrack
        }
    }
}

/// 唯一主按钮包装：页面主操作按钮（30pt / 13pt，见 TermFlowControlTokens.pageButton*）
struct TermFlowPrimaryButton: View {
    let title: String
    var systemImage: String? = nil
    var isLoading = false
    /// 保留参数以兼容历史调用；页面按钮尺寸统一由 TermFlowPageButtonStyle 决定
    var controlSize: ControlSize = .regular
    let action: () -> Void

    init(_ title: String,
         systemImage: String? = nil,
         isLoading: Bool = false,
         controlSize: ControlSize = .regular,
         action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.isLoading = isLoading
        self.controlSize = controlSize
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: TermFlowControlTokens.pageButtonIconGap) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: TermFlowControlTokens.pageButtonIconFont,
                                      weight: .semibold))
                }
                Text(title)
                    .font(.system(size: TermFlowControlTokens.pageButtonFont, weight: .semibold))
            }
        }
        .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
        .disabled(isLoading)
        .clickableCursor()
    }
}

/// 紧凑工具栏图标按钮。除此类原生系统没有完全等价物外，不新增自绘按钮样式。
struct TermFlowIconButton: View {
    enum Size { case compact, regular, toolbar }
    enum Role { case normal, destructive }

    let systemImage: String
    var size: Size = .regular
    var isActive = false
    var role: Role = .normal
    var help: String
    let action: () -> Void

    @FocusState private var isFocused: Bool
    @ObservedObject private var focusVisibility = TermFlowFocusVisibility.shared

    var body: some View {
        Button {
            action()
            // 鼠标点击不清空焦点会让焦点环常驻，看起来像「一直选中」；
            // 键盘焦点（Tab / 全键盘控制）仍保留焦点环，辅助功能不受影响
            if let type = NSApp.currentEvent?.type,
               type == .leftMouseDown || type == .leftMouseUp {
                DispatchQueue.main.async { isFocused = false }
            }
        } label: {
            Image(systemName: systemImage)
                .font(.system(size: glyphSize, weight: .medium))
                .frame(width: hitSize, height: hitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(TermFlowIconButtonStyle(isActive: isActive, role: role))
        // 视觉容器之外补足目标点击区域（负 inset 不会被布局裁切）
        .contentShape(Rectangle().inset(by: -hitInset))
        .focusable()
        .focused($isFocused)
        .focusEffectDisabled(!focusVisibility.keyboardActive)
        .overlay {
            RoundedRectangle(cornerRadius: TermFlowControlTokens.radiusMD)
                .strokeBorder(TermFlowPalette.accent, lineWidth: 2)
                .opacity(isFocused && focusVisibility.keyboardActive ? 1 : 0)
                .allowsHitTesting(false)
        }
        .accessibilityLabel(Text(help))
        .help(help)
        .clickableCursor()
    }

    private var hitSize: CGFloat {
        switch size {
        case .compact: return TermFlowControlTokens.hitCompact
        case .regular: return TermFlowControlTokens.hitStandard
        case .toolbar: return TermFlowControlTokens.hitToolbar
        }
    }

    private var glyphSize: CGFloat {
        switch size {
        case .compact: return TermFlowControlTokens.iconInline
        case .regular: return TermFlowControlTokens.iconRegular
        case .toolbar: return TermFlowControlTokens.iconToolbar
        }
    }

    /// 点击区域补足量：视觉容器小于 44pt 时向外扩展
    private var hitInset: CGFloat {
        max(0, (TermFlowControlTokens.hitTarget - hitSize) / 2)
    }
}

/// 透镜玻璃泡相对闲置灰块的外扩量
private let termFlowLensBubbleGrow: CGFloat = 6.5

/// 透镜圆角：与页签栏玻璃形状使用同一个比例，保证形状与着色器的 SDF 完全一致
private func termFlowLensCornerRadius(for rect: CGRect) -> CGFloat {
    max(min(rect.height * 0.46, rect.width / 2), 0.5)
}

/// 玻璃模式下分段内容的横向内边距：透镜内缩 2.5pt 后仍能包住文字
private let termFlowSegmentContentPadding: CGFloat = 5

/// 分段项的展示数据：保留旧调用点的数据描述，实际渲染统一走 TermFlowSegmentedPicker。
struct TermFlowSegment<Item: Hashable> {
    let item: Item
    let title: String
    var systemImage: String? = nil
    var badge: String? = nil
    var tint: Color? = nil
    var isEnabled: Bool = true
    /// 窄栏用短标题时，tooltip 仍展示完整名称
    var helpText: String? = nil
}

/// 兼容层：v0.40.2 起全站分段选择统一为钥匙串页样式（TermFlowSegmentedPicker）。
/// 这里只做数据到 items/closures 的映射，不再保留独立的玻璃胶囊实现。
struct TermFlowStandardSegmentedPicker<Item: Hashable>: View {
    let segments: [TermFlowSegment<Item>]
    @Binding var selection: Item

    init(segments: [TermFlowSegment<Item>], selection: Binding<Item>) {
        self.segments = segments
        self._selection = selection
    }

    var body: some View {
        TermFlowSegmentedPicker(
            items: segments.map(\.item),
            selection: $selection,
            title: { item in segment(item)?.title ?? "" },
            icon: { item in segment(item)?.systemImage ?? "" },
            selectedTint: { item in segment(item)?.tint },
            compact: false,
            glass: true,
            badge: { item in segment(item)?.badge },
            disabled: { item in !(segment(item)?.isEnabled ?? true) },
            help: { item in segment(item)?.helpText }
        )
    }

    private func segment(_ item: Item) -> TermFlowSegment<Item>? {
        segments.first { $0.item == item }
    }
}

/// 分段选择器（v0.28.62）：图标 + 文字的 macOS 27 风格分段控件。
/// 系统 Picker(.segmented) 不显示图标，故自绘；轨道/滑块/选中态统一走 palette token。
struct TermFlowSegmentedPicker<Item: Hashable>: View {
    let items: [Item]
    @Binding var selection: Item
    let title: (Item) -> String
    let icon: (Item) -> String
    /// 可选的选中态着色（默认 accent；批量删除等破坏性页签可传红色）
    let selectedTint: (Item) -> Color?
    /// v0.28.95：紧凑模式（窄面板）——只显示图标，文字进 tooltip，避免页签撑满面板
    let compact: Bool
    /// v0.28.136：Liquid Glass 外观（白底栏 + 可拖动的玻璃透镜），全站分段选择的标准样式
    let glass: Bool
    /// 可选计数徽标（日志/传输筛选等）
    let badge: (Item) -> String?
    /// 单项禁用（如多显示器选项在屏幕数量不足时）
    let disabled: (Item) -> Bool
    /// 可选的悬停提示（窄栏显示短标题时保留完整名称）
    let help: (Item) -> String?

    /// v0.28.142：实测每个页签的真实 frame（不假设等宽）；窗口缩放后自动重算
    @State private var tabFrames: [Int: CGRect] = [:]
    /// TF-LIQUID-GLASS-02 修复：实测每个分段的真实内容 frame（图标 + 文字 + 内边距）
    @State private var tabContentFrames: [Int: CGRect] = [:]
    /// Phase 9：选中玻璃位置逐帧跟随（尺寸恒定，不做形态变形）
    @StateObject private var liquidSelection = LiquidSelectionAnimator()
    /// Reduce Motion 分支：不做逐帧动画，只做简化的位置过渡
    @State private var simpleSelection: LiquidSelectionGeometry?
    /// 拖动玻璃透镜：起点页签、按下时透镜中心与拖动状态
    @State private var isDraggingLens = false
    @State private var dragStartIndex: Int?
    @State private var dragStartCenterX: CGFloat?
    /// 最后一次拖动事件时刻：手势被打断（mouseUp 被系统吞掉 / 窗口失焦）时 onEnded 不会来，
    /// 靠它判定拖动已失效，否则 isDraggingLens 永久为真、点页签透镜再也不动
    @State private var lastDragUpdate = Date.distantPast
    private static var staleDragInterval: TimeInterval { 1.0 }
    /// 青音液态玻璃：按下 / 拖动轨迹（只预览，松手确认一次）
    @State private var isPressingLens = false
    @State private var dragStartPointerX: CGFloat?
    @State private var pointerLocation: CGPoint?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    init(items: [Item], selection: Binding<Item>,
         title: @escaping (Item) -> String,
         // 可选：不传就不画图标，文字获得全部横向空间（窄侧栏下避免标签被截断）
         icon: @escaping (Item) -> String = { _ in "" },
         selectedTint: @escaping (Item) -> Color? = { _ in nil },
         compact: Bool = false,
         glass: Bool = true,
         badge: @escaping (Item) -> String? = { _ in nil },
         disabled: @escaping (Item) -> Bool = { _ in false },
         help: @escaping (Item) -> String? = { _ in nil }) {
        self.items = items
        self._selection = selection
        self.title = title
        self.icon = icon
        self.selectedTint = selectedTint
        self.compact = compact
        self.glass = glass
        self.badge = badge
        self.disabled = disabled
        self.help = help
    }

    var body: some View {
        if glass {
            glassBody
        } else {
            segments
                .padding(2)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(TermFlowPalette.segmentTrack)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(TermFlowPalette.divider, lineWidth: 1)
                )
        }
    }

    private var segments: some View {
        HStack(spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.element) { index, item in
                SegmentButton(
                    title: title(item),
                    icon: icon(item),
                    badge: badge(item),
                    helpText: help(item),
                    isSelected: item == selection,
                    isEnabled: !disabled(item),
                    tint: selectedTint(item),
                    compact: compact,
                    glass: glass,
                    // 玻璃模式：把真实内容（图标 + 文字 + 内边距）的 frame 报给选中透镜，
                    // 避免"胶囊比文字窄"
                    contentIndex: glass ? index : nil,
                    // 玻璃泡浮起时屏蔽 hover 底色：否则透镜旁边会多出一块灰，看起来像两个选中项
                    suppressHover: isGlassActive
                ) {
                    selection = item
                }
                .background {
                    // 玻璃模式：实测每个按钮的 frame，供选中玻璃精确定位（不假设等宽）
                    if glass {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: TabFramesPreferenceKey.self,
                                value: [index: proxy.frame(in: .named(Self.glassSpaceName))]
                            )
                        }
                    }
                }            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.86), value: selection)
    }

    private static var glassSpaceName: String { tabBarSpaceName }

    /// Liquid Glass 页签栏（Phase 9）
    /// 白色页签栏上没有灰色轨道：只有一块独立的玻璃透镜随选中页签横向滑动。
    /// 透镜尺寸全程恒定（不拉伸、不挤压），可以被指针按住自由拖动，松手落到指针下的页签。
    private var glassBody: some View {
        GeometryReader { _ in
            barTimeline
                .coordinateSpace(name: Self.glassSpaceName)
                .onPreferenceChange(TabFramesPreferenceKey.self) { frames in
                    tabFrames = frames
                    // 页签宽度会随选中态字重变化（semibold 更宽）：选中切换的同一轮里
                    // frame 也会变。运动中被「直接落位」会硬切成瞬移，所以运动中只重新瞄准。
                    applySelection(animated: liquidSelection.isAnimating)
                }
                .onPreferenceChange(TabContentFramesPreferenceKey.self) { frames in
                    // 内容宽度随文案/语言/字号变化：透镜按真实内容重新瞄准
                    tabContentFrames = frames
                    applySelection(animated: liquidSelection.isAnimating)
                }
                .onChange(of: selection) { _, _ in applySelection(animated: true) }
                .onChange(of: reduceMotion) { _, on in
                    // 运行中切换「减弱动态效果」：简化分支不能沿用旧位置
                    guard on else { return }
                    simpleSelection = liquidSelection.geometry
                }
                .contentShape(Rectangle())
                // 与页签按钮的点击并行：轻点由按钮提交一次；按住 / 横向拖动只预览玻璃泡，
                // 松手在有效范围内找最近可用项确认一次（青音 tabs 语义）
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !isPressingLens {
                                beginLensPress(at: value.startLocation)
                            }
                            pointerLocation = value.location
                            lastDragUpdate = Date()
                            let dx = value.translation.width
                            let dy = value.translation.height
                            // 横向拖动超过阈值才进入拖动
                            if !isDraggingLens, abs(dx) >= 6, abs(dx) > abs(dy) {
                                isDraggingLens = true
                                let geometry = liquidSelection.geometry
                                dragStartCenterX = geometry.width >= 4
                                    ? geometry.midX
                                    : (tabFrames[selectedIndex]?.midX ?? value.startLocation.x)
                                dragStartPointerX = value.location.x
                            }
                            guard isDraggingLens else { return }
                            updateLensDrag(pointerX: value.location.x)
                        }
                        .onEnded { value in
                            endPress(at: value.location,
                                     startLocation: value.startLocation)
                        }
                )
        }
        .frame(height: barHeight)
        .opacity(isEnabled ? 1 : 0.45)
    }

    /// 整条页签栏都在时间线里：折射着色器必须每帧拿到透镜位置，
    /// 而位置只能在 body 求值时算出来（不能每帧写 @State 再触发一次重排）。
    private var barTimeline: some View {
        TimelineView(.animation(minimumInterval: glassFrameInterval,
                                paused: !liquidSelection.isAnimating)) { _ in
            barLayers(geometry: currentLensGeometry)
        }
    }

    /// 当前透镜几何：减弱动态效果时用简化分支的位置（不逐帧推进）
    private var currentLensGeometry: LiquidSelectionGeometry {
        reduceMotion ? (simpleSelection ?? liquidSelection.geometry)
                     : liquidSelection.advance(parameters: opticalParameters)
    }

    /// 青音 2.0 项目配置（单一事实来源：自然融合 / 柔和反光 / 页签常驻）
    private var qyinConfiguration: QyinGlassConfiguration {
        QyinGlassProject.resolve(component: .tabs, isDark: colorScheme == .dark)
    }

    /// 明暗两套光学参数 + 青音反光档位映射
    private var opticalParameters: OpticalGlassParameters {
        let isDark = colorScheme == .dark
        return (isDark ? OpticalGlassParameters.dark : OpticalGlassParameters.light)
            .applying(qyin: qyinConfiguration, isDark: isDark)
    }

    /// 当前形变量：速度驱动的拉伸 / 回弹；青音 tabs 走独立引擎，不再叠加旧形变
    private var currentStretch: OpticalGlassStretch {
        reduceMotion ? .neutral : liquidSelection.stretch
    }

    /// 玻璃所处状态
    private var opticalPhase: OpticalGlassPhase {
        if isDraggingLens { return .dragging }
        if isPressingLens || liquidSelection.qyinPressAmount > 0.05 { return .pressed }
        return .resting
    }

    /// 一帧的玻璃几何：青音引擎直接给出含按压鼓起与速度拉伸的视觉矩形；
    /// 圆角与着色器的 SDF 共用同一个比例，保证轮廓与光学严格对齐。
    private func lensGeometry(for geometry: LiquidSelectionGeometry) -> OpticalGlassGeometry {
        if !reduceMotion, let visualRect = liquidSelection.qyinVisualRect, visualRect.width > 1 {
            return OpticalGlassGeometry(rect: visualRect,
                                        cornerRadius: termFlowLensCornerRadius(for: visualRect))
        }
        let base = isGlassActive
            ? geometry.expanded(dx: termFlowLensBubbleGrow, dy: termFlowLensBubbleGrow)
            : geometry
        let rect = currentStretch.applied(to: base.cgRect)
        return OpticalGlassGeometry(rect: rect, cornerRadius: termFlowLensCornerRadius(for: rect))
    }

    /// 触点（0…1，相对透镜矩形）：按住时用于柔和反光的局部提亮
    private func contactPoint(for lens: OpticalGlassGeometry) -> UnitPoint? {
        guard isPressingLens, !reduceMotion, let location = pointerLocation,
              lens.rect.width > 1, lens.rect.height > 1 else { return nil }
        let x = min(1, max(0, (location.x - lens.rect.minX) / lens.rect.width))
        let y = min(1, max(0, (location.y - lens.rect.minY) / lens.rect.height))
        return UnitPoint(x: x, y: y)
    }

    /// 内容层 + 选中玻璃。
    /// 底板描边与页签文字都要被透镜**折射**，所以各自挂一次着色器，玻璃夹在两者之间：
    /// 文字仍在玻璃之上（选中文字保持清晰），但经过透镜时会跟着弯折。
    private func barLayers(geometry: LiquidSelectionGeometry) -> some View {
        let lens = lensGeometry(for: geometry)
        // 折射只在系统辅助功能允许时启用；静止态也保留，透镜才有持续的光学存在感
        let refracting = !reduceTransparency && !reduceMotion
        return ZStack(alignment: .topLeading) {
            barBackground
                .opticalGlassRefraction(geometry: lens,
                                        parameters: opticalParameters,
                                        isEnabled: refracting)
            glassLayers(lens: lens)
            // 标签必须在玻璃容器之外：容器会把自己的内容当作玻璃素材一起合成，
            // 放在里面会让文字被玻璃的前景效果糊掉
            segments
                .padding(2)
                .opticalGlassRefraction(geometry: lens,
                                        parameters: opticalParameters,
                                        isEnabled: refracting)
        }
    }

    /// 选中玻璃。底板不在这一层：它要参与折射，必须沉到玻璃下面。
    /// 玻璃必须经由容器渲染才会落到内容层之后（否则会盖住页签文字）。
    private func glassLayers(lens: OpticalGlassGeometry) -> some View {
        ZStack(alignment: .topLeading) {
            OpticalGlassContainer(spacing: 0) { liquidGlassChrome(lens: lens) }
        }
        .allowsHitTesting(false)
    }

    // MARK: - 选中玻璃（液态滑动）

    private var selectedIndex: Int { items.firstIndex(of: selection) ?? 0 }

    /// 页签栏高度：与页签自身高度 + 上下 2pt 内边距一致（不改变原有布局尺寸）
    private var barHeight: CGFloat { compact ? 38 : 34 }

    /// 当前屏幕的刷新上限（60…120Hz）
    private var glassFrameInterval: Double {
        let fps = min(120, max(60, NSScreen.main?.maximumFramesPerSecond ?? 60))
        return 1.0 / Double(fps)
    }

    /// 选中玻璃本体。
    ///
    /// 材质全部交给 `TermFlowOpticalGlass`：系统玻璃负责透射，Metal 着色器负责折射与边缘厚度，
    /// 形变由速度驱动。这里不再叠加任何灰色/白色填充——那正是"半透明灰色圆角矩形"的来源。
    @ViewBuilder
    private func liquidGlassChrome(lens: OpticalGlassGeometry) -> some View {
        if glassEnabled {
            let sheenShift = liquidSelection.qyinVisualRect != nil && !reduceMotion
                ? liquidSelection.qyinSheenShiftValue
                : currentStretch.sheenShift
            OpticalGlassLens(geometry: lens,
                             parameters: opticalParameters,
                             phase: opticalPhase,
                             reduceTransparency: reduceTransparency,
                             sheenShift: sheenShift,
                             contactPoint: contactPoint(for: lens),
                             contactStrength: Double(liquidSelection.qyinPressAmount),
                             appearance: qyinConfiguration.appearance,
                             reduceMotion: reduceMotion)
        } else {
            // 降低透明度 / 提高对比度：退回实心选中块，保证可读性
            OpticalGlassShape(geometry: lens)
                .fill(solidSelectionFill)
        }
    }

    /// 是否处于"操作中"（按住或拖动）
    private var isGlassActive: Bool {
        isDraggingLens || isPressingLens
    }

    /// Reduce Motion：不改变形态，只用胶囊做简化的位置/尺寸过渡
    @ViewBuilder
    private var reducedMotionSelectionGlass: some View {
        if let geometry = simpleSelection, geometry.width >= 4 {
            let width = geometry.width
            let height = max(geometry.height, 2)
            simpleGlassChrome(width: width, height: height)
                .position(x: geometry.left + width / 2, y: geometry.top + height / 2)
                .animation(.easeOut(duration: 0.16), value: geometry)
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private func simpleGlassChrome(width: CGFloat, height: CGFloat) -> some View {
        // 减弱动态效果：胶囊 + 系统玻璃，不做折射、不做形变
        let lens = OpticalGlassGeometry(rect: CGRect(x: 0, y: 0, width: width, height: height),
                                        cornerRadius: height / 2)
        ZStack {
            if glassEnabled {
                OpticalGlassLens(geometry: lens,
                                 parameters: opticalParameters,
                                 phase: opticalPhase,
                                 reduceTransparency: reduceTransparency,
                                 sheenShift: 0,
                                 appearance: qyinConfiguration.appearance,
                                 reduceMotion: reduceMotion)
            } else {
                Capsule(style: .continuous).fill(solidSelectionFill)
            }
        }
        .frame(width: width, height: height)
        .allowsHitTesting(false)
    }

    /// 降级选中底色（仅在辅助功能要求降低透明度 / 提高对比度时使用）
    private var solidSelectionFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.165)
    }

    /// 是否可以绘制真正的玻璃：降低透明度或提高对比度时退回实心块
    private var glassEnabled: Bool {
        !reduceTransparency && colorSchemeContrast == .standard
    }

    /// 闲置态：透镜比页签略收 2.5pt（参考图里灰块小于底栏高度）
    private var lensInset: CGFloat { 2.5 }

    /// 全部页签的右缘 + 内边距：透镜轨道的右边界
    private var globalTrackRight: CGFloat {
        (tabFrames.values.map(\.maxX).max() ?? 0) + lensInset
    }

    /// 某个页签对应的透镜目标（实测 frame + 真实内容宽度）
    private func target(for index: Int, trackRight: CGFloat? = nil) -> LiquidSelectionTarget? {
        guard items.indices.contains(index), let frame = tabFrames[index], frame.width > 1 else {
            return nil
        }
        let inset = lensInset
        // 透镜宽度以**真实内容**为准：长文案（"SSH 密钥"）在窄面板下会比
        // 「页签矩形内缩 2.5pt」更宽，用固定内缩就会出现文字溢出胶囊。
        let bounds = OpticalSegmentedLens.horizontalBounds(
            itemRect: frame,
            contentRect: tabContentFrames[index],
            inset: inset
        )
        let right = trackRight ?? ((tabFrames.values.map(\.maxX).max() ?? frame.maxX) + inset)
        return LiquidSelectionTarget(
            left: bounds.left,
            right: bounds.right,
            top: frame.minY + inset,
            height: max(frame.height - inset * 2, 2),
            trackLeft: 0,
            trackRight: right
        )
    }

    /// 把选中区指向当前页签（青音 tabs：松手弹簧滑入，按压缩放由引擎驱动）
    private func applySelection(animated: Bool) {
        // 拖动中由指针接管位置，不能被选中项变化拉回某个页签的矩形。
        // 但手势被打断时 onEnded 不会来：超过 1s 没有任何拖动事件就当拖动已结束，
        // 否则 isDraggingLens 永久为真 —— 之后点页签选中项变了、透镜却卡住不动。
        if isDraggingLens, Date().timeIntervalSince(lastDragUpdate) > Self.staleDragInterval {
            abortStaleDrag()
        }
        guard !isDraggingLens else { return }
        guard let target = target(for: selectedIndex) else { return }
        guard animated, !reduceMotion else {
            liquidSelection.qyinSnap(to: target,
                                     configuration: qyinConfiguration,
                                     reduceMotion: reduceMotion)
            simpleSelection = liquidSelection.geometry
            return
        }
        liquidSelection.qyinGlide(to: target,
                                  configuration: qyinConfiguration,
                                  reduceMotion: false)
    }

    /// 页签栏底：白底 + 极轻渐变 + 发丝描边（不放玻璃，也没有灰色轨道）。
    /// 渐变是给玻璃折射用的输入——纯色平面上折射没有可弯折的东西。
    private var barBackground: some View {
        let shape = Capsule(style: .continuous)
        return ZStack {
            shape.fill(
                LinearGradient(
                    colors: colorScheme == .dark
                        ? [Color.white.opacity(0.09), Color.white.opacity(0.04)]
                        : [Color(white: 0.976), Color.white],
                    startPoint: .top, endPoint: .bottom
                )
            )
            shape.strokeBorder(TermFlowPalette.divider.opacity(colorScheme == .dark ? 0.85 : 0.55),
                               lineWidth: 1)
        }
        .frame(height: barHeight)
    }

    /// 指针 x → 页签下标（实测 frame，页签不等宽也正确）
    private func hitIndex(at x: CGFloat) -> Int? {
        tabFrames.sorted { $0.key < $1.key }
            .first { x >= $0.value.minX && x <= $0.value.maxX }?.key
    }

    // MARK: - 青音 tabs 手势（按压 / 拖动预览 / 松手确认）

    /// 指针 x 最近的可启用页签（距离相同优先当前选中项）
    private func nearestEnabledIndex(to x: CGFloat) -> Int? {
        var best: Int?
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for index in items.indices where !disabled(items[index]) {
            guard let frame = tabFrames[index] else { continue }
            let distance = abs(frame.midX - x)
            if distance < bestDistance - 0.01
                || (abs(distance - bestDistance) <= 0.01 && index == selectedIndex) {
                best = index
                bestDistance = distance
            }
        }
        return best
    }

    /// 按下：玻璃泡朝按下位置最近的可用页签起步并鼓起（不提交选中）
    private func beginLensPress(at location: CGPoint) {
        isPressingLens = true
        pointerLocation = location
        lastDragUpdate = Date()
        dragStartIndex = nearestEnabledIndex(to: location.x) ?? selectedIndex
        guard let index = dragStartIndex, let preview = target(for: index) else { return }
        if reduceMotion {
            simpleSelection = LiquidSelectionGeometry(left: preview.left, right: preview.right,
                                                      top: preview.top, height: preview.height)
            return
        }
        liquidSelection.qyinPress(from: liquidSelection.geometry,
                                  to: preview,
                                  configuration: qyinConfiguration,
                                  reduceMotion: false)
    }

    /// 拖动：玻璃泡只预览指针位置（可折返），松手才确认选中
    private func updateLensDrag(pointerX: CGFloat) {
        lastDragUpdate = Date()
        let trackRight = max(globalTrackRight, 2)
        let originCenter = dragStartCenterX ?? liquidSelection.geometry.midX
        let startPointer = dragStartPointerX ?? pointerX
        let rawCenter = originCenter + (pointerX - startPointer)
        // 青音 tabs：宽度目标跟随最近可用页签，拖动中按速度拉伸
        let previewIndex = nearestEnabledIndex(to: rawCenter) ?? selectedIndex
        guard let preview = target(for: previewIndex, trackRight: trackRight) else { return }
        let previewWidth = max(preview.right - preview.left, 2)
        let center = QyinTabsMotion.resistedCenter(rawCenter: rawCenter,
                                                   width: previewWidth,
                                                   trackLeft: 0,
                                                   trackRight: trackRight)
        let left = center - previewWidth / 2
        let geometry = LiquidSelectionGeometry(left: left,
                                               right: left + previewWidth,
                                               top: preview.top,
                                               height: preview.height)
        guard !reduceMotion else {
            simpleSelection = geometry
            return
        }
        liquidSelection.qyinDrag(to: LiquidSelectionTarget(left: geometry.left, right: geometry.right,
                                                           top: geometry.top, height: geometry.height,
                                                           trackLeft: 0, trackRight: trackRight),
                                 configuration: qyinConfiguration,
                                 reduceMotion: false)
    }

    /// 松手：有效范围内找最近可用项确认一次；无效 / 取消用 tabsCancel 回弹
    private func endPress(at location: CGPoint, startLocation: CGPoint) {
        let wasDragging = isDraggingLens
        let wasPressing = isPressingLens
        let verticalLimit: CGFloat = 72
        let releasedInside = location.y >= -verticalLimit && location.y <= barHeight + verticalLimit
        var acceptedIndex: Int?
        if wasDragging {
            if releasedInside {
                let originCenter = dragStartCenterX ?? liquidSelection.geometry.midX
                let startPointer = dragStartPointerX ?? location.x
                let rawCenter = originCenter + (location.x - startPointer)
                acceptedIndex = nearestEnabledIndex(to: rawCenter)
            }
        } else if wasPressing, releasedInside,
                  let startHit = hitIndex(at: startLocation.x),
                  items.indices.contains(startHit), !disabled(items[startHit]) {
            acceptedIndex = startHit
        }
        let accepted = acceptedIndex != nil
        let finalIndex = acceptedIndex ?? selectedIndex
        let trackRight = globalTrackRight
        let releaseTarget = target(for: finalIndex, trackRight: trackRight)
        if let index = acceptedIndex, items.indices.contains(index), items[index] != selection {
            selection = items[index]
        }
        if let releaseTarget {
            if reduceMotion {
                simpleSelection = LiquidSelectionGeometry(left: releaseTarget.left,
                                                          right: releaseTarget.right,
                                                          top: releaseTarget.top,
                                                          height: releaseTarget.height)
                liquidSelection.qyinSnap(to: releaseTarget,
                                         configuration: qyinConfiguration,
                                         reduceMotion: true)
            } else if wasPressing || wasDragging {
                liquidSelection.qyinRelease(to: releaseTarget,
                                            accepted: accepted,
                                            configuration: qyinConfiguration,
                                            reduceMotion: false)
            } else {
                applySelection(animated: true)
            }
        }
        isDraggingLens = false
        isPressingLens = false
        dragStartIndex = nil
        dragStartCenterX = nil
        dragStartPointerX = nil
        pointerLocation = nil
    }

    /// 手势被打断后的恢复：清掉整套按压/拖动状态，让下一条路径（点击切页签）重新生效
    private func abortStaleDrag() {
        isDraggingLens = false
        isPressingLens = false
        dragStartIndex = nil
        dragStartCenterX = nil
        dragStartPointerX = nil
        pointerLocation = nil
    }

    private struct SegmentButton: View {
        let title: String
        let icon: String
        let badge: String?
        let helpText: String?
        let isSelected: Bool
        let isEnabled: Bool
        let tint: Color?
        let compact: Bool
        let glass: Bool
        /// 玻璃模式下的分段下标；非玻璃为 nil（不上报内容 frame）
        let contentIndex: Int?
        /// 拖动透镜时屏蔽页签的 hover 底色，避免玻璃下面出现第二块灰
        let suppressHover: Bool
        let action: () -> Void
        @State private var hovering = false


        var body: some View {
            Button(action: action) {
                Group {
                    if compact {
                        // v0.28.98：窄面板改为「图标 + 小字」上下排，保留页签名又不撑宽
                        VStack(spacing: icon.isEmpty ? 0 : 1) {
                            if !icon.isEmpty {
                                Image(systemName: icon)
                                    .font(.system(size: 11, weight: .medium))
                            }
                            Text(title)
                                .font(.system(size: 9, weight: isSelected ? .semibold : .regular))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    } else {
                        HStack(spacing: icon.isEmpty ? 0 : 4) {
                            if !icon.isEmpty {
                                Image(systemName: icon)
                                    .font(.system(size: 12, weight: .medium))
                            }
                            Text(title)
                                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                            if let badge {
                                Text(badge)
                                    .font(.system(size: 9, weight: .medium, design: .monospaced))
                                    .lineLimit(1)
                                    .foregroundStyle(isSelected
                                                     ? TermFlowPalette.textPrimary.opacity(0.65)
                                                     : TermFlowPalette.textTertiary)
                            }
                        }
                    }
                }
                // 选中项默认用主文字色（黑），靠灰胶囊/玻璃透镜表达选中；
                // 只有破坏性分段（如批量删除）才显式传红
                .foregroundStyle(isSelected ? (tint ?? TermFlowPalette.textPrimary)
                                            : TermFlowPalette.textSecondary)
                .opacity(isEnabled ? 1 : 0.4)
                // 玻璃模式：给内容留出横向内边距，保证透镜内缩后仍然包住文字；
                // 同时把真实内容 frame 上报给选中透镜（测量与渲染是同一份布局，字号必然一致）
                .padding(.horizontal, contentIndex == nil ? 0 : termFlowSegmentContentPadding)
                .background {
                    if let contentIndex {
                        GeometryReader { proxy in
                            Color.clear.preference(
                                key: TabContentFramesPreferenceKey.self,
                                value: [contentIndex: proxy.frame(in: .named(tabBarSpaceName))]
                            )
                        }
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: compact ? 34 : 30)
                .background {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(background)
                        .shadow(color: isSelected && !glass ? .black.opacity(0.12) : .clear,
                                radius: 2, x: 0, y: 1)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            .accessibilityLabel(title)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .clickableCursor()
            .help(helpText ?? title)
            .onHover { hovering = $0 }
        }

        private var background: Color {
            guard isEnabled else { return .clear }
            if isSelected {
                // 玻璃模式由独立选中玻璃承载选中态，按钮自身不再铺底色
                return glass ? .clear : TermFlowPalette.segmentSelected
            }
            return hovering && !suppressHover ? TermFlowPalette.textPrimary.opacity(0.05) : .clear
        }
    }
}

/// 下拉控件标签（v0.28.63）：与输入框同高同框，右侧统一 chevron。
/// 用于 Menu 的 label，替换原先的小号白底胶囊，所有下拉列表复用。
struct TermFlowMenuLabel: View {
    let title: String
    /// 可选的最大文本宽度。设置后取消弹性 Spacer、文字按需截断，避免用户自定义长名称撑爆窄栏。
    var maxWidth: CGFloat? = nil
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.system(size: 13))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: maxWidth, alignment: .leading)
            if maxWidth == nil {
                Spacer(minLength: 8)
            }
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .foregroundStyle(TermFlowPalette.textPrimary)
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(TermFlowPalette.controlBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(hovering ? TermFlowPalette.accent.opacity(0.55) : TermFlowPalette.divider)
        )
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// 带勾选态的菜单选择器：Menu + inline Picker，选中项显示系统勾选。
struct TermFlowMenuPicker<Item: Hashable>: View {
    let items: [Item]
    @Binding var selection: Item
    let title: (Item) -> String

    var body: some View {
        Menu {
            Picker("", selection: $selection) {
                ForEach(items, id: \.self) { item in
                    Text(title(item)).tag(item)
                }
            }
            .labelsHidden()
            .pickerStyle(.inline)
        } label: {
            TermFlowMenuLabel(title: title(selection))
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .clickableCursor()
    }
}

/// 全局统一搜索框（v0.28.69）：放大镜 + 12pt 输入 + 清空按钮。
/// 统一高度 30 / 圆角 7，配色走 controlBackground + divider，聚焦时 accent 描边；
/// 替换此前各处 `.roundedBorder + .controlSize(.small)` 造成的 22pt 小搜索框。
struct TermFlowSearchField: View {
    let placeholder: String
    @Binding var text: String
    /// nil = 撑满可用宽度；列表工具条传固定宽度
    var width: CGFloat?
    var height: CGFloat

    @FocusState private var isFocused: Bool

    init(_ placeholder: String,
         text: Binding<String>,
         width: CGFloat? = nil,
         height: CGFloat = 30) {
        self.placeholder = placeholder
        self._text = text
        self.width = width
        self.height = height
    }

    var body: some View {
        HStack(spacing: TermFlowControlTokens.gapSM) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: TermFlowControlTokens.iconRegular, weight: .medium))
                .foregroundStyle(TermFlowPalette.textTertiary)

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .focused($isFocused)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: TermFlowControlTokens.iconRegular))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .buttonStyle(.plain)
                .clickableCursor()
                .help("清除搜索")
            }
        }
        .padding(.horizontal, 9)
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(TermFlowPalette.controlBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isFocused ? TermFlowPalette.accent.opacity(0.55)
                                        : TermFlowPalette.divider)
        )
    }
}

/// 全局统一表单输入框（v0.28.73）：与搜索框同高、同圆角、同聚焦描边，
/// 替代系统 `.roundedBorder`（其高度/圆角/聚焦态与全局控件不一致）。
struct TermFlowTextField: View {
    let placeholder: String
    @Binding var text: String
    var width: CGFloat?
    var height: CGFloat = 30
    var monospaced = false
    var isSecure = false
    var onSubmit: (() -> Void)?

    @FocusState private var isFocused: Bool

    init(_ placeholder: String,
         text: Binding<String>,
         width: CGFloat? = nil,
         height: CGFloat = 30,
         monospaced: Bool = false,
         isSecure: Bool = false,
         onSubmit: (() -> Void)? = nil) {
        self.placeholder = placeholder
        self._text = text
        self.width = width
        self.height = height
        self.monospaced = monospaced
        self.isSecure = isSecure
        self.onSubmit = onSubmit
    }

    var body: some View {
        Group {
            if isSecure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
            }
        }
        .textFieldStyle(.plain)
        .font(.system(size: 12, design: monospaced ? .monospaced : .default))
        .foregroundStyle(TermFlowPalette.textPrimary)
        .focused($isFocused)
        .onSubmit { onSubmit?() }
        .padding(.horizontal, 9)
        .frame(width: width, height: height)
        .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(TermFlowPalette.controlBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isFocused ? TermFlowPalette.accent.opacity(0.55)
                                        : TermFlowPalette.divider)
        )
    }
}

/// 次要操作按钮：原生 bordered Push Button，尺寸不低于 regular，
/// 避免历史调用点的 `.small` 把按钮压成细条。
// MARK: - 页面按钮尺寸

/// HIG：页面内标准 Push Button 不低于常规尺寸。
/// 历史调用点里的 `.small` / `.mini` 统一提升为 `.regular`，避免按钮被压成细条；
/// 真正的工具栏/列表紧凑场景请各自使用原生 ToolbarItem 或图标按钮。
func termFlowPageControlSize(_ size: ControlSize) -> ControlSize {
    (size == .small || size == .mini) ? .regular : size
}

/// 页面标准按钮：与主按钮同尺寸（40pt），靠填充/描边区分层级。
struct TermFlowSecondaryButton: View {
    let title: String
    var systemImage: String? = nil
    /// 保留参数以兼容历史调用；页面按钮尺寸统一由 TermFlowPageButtonStyle 决定
    var controlSize: ControlSize = .regular
    let action: () -> Void

    init(_ title: String,
         systemImage: String? = nil,
         controlSize: ControlSize = .regular,
         action: @escaping () -> Void) {
        self.title = title
        self.systemImage = systemImage
        self.controlSize = controlSize
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: TermFlowControlTokens.pageButtonIconGap) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: TermFlowControlTokens.pageButtonIconFont,
                                      weight: .medium))
                }
                Text(title)
                    .font(.system(size: TermFlowControlTokens.pageButtonFont, weight: .medium))
            }
        }
        .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
        .clickableCursor()
    }
}

/// 紧凑纯图标按钮的统一悬停/选中反馈（不改变按钮尺寸）。
///
/// 视觉规则与 `TermFlowIconButton` 保持一致：
/// - 悬停：中性浅底 + 前景提亮（与选中态明显区分）；
/// - 选中：强调色浅底 + 强调色前景；
/// - 提示：调用方仍需 `.help(...)`，由系统在悬停停留后按原生延迟显示。
struct TermFlowIconHoverModifier: ViewModifier {
    var isActive: Bool = false
    var tint: Color = TermFlowPalette.textSecondary
    var activeTint: Color = TermFlowPalette.accent
    var cornerRadius: CGFloat = 5

    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .foregroundStyle(isActive ? activeTint : (hovering ? TermFlowPalette.textPrimary : tint))
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(isActive ? activeTint.opacity(0.14)
                          : (hovering ? TermFlowPalette.textPrimary.opacity(0.06) : Color.clear))
            )
            .onHover { hovering = $0 }
            .animation(.easeOut(duration: 0.1), value: hovering)
    }
}

extension View {
    /// 见 `TermFlowIconHoverModifier`：纯图标按钮的悬停/选中态。
    func termFlowIconHover(isActive: Bool = false,
                           tint: Color = TermFlowPalette.textSecondary,
                           activeTint: Color = TermFlowPalette.accent,
                           cornerRadius: CGFloat = 5) -> some View {
        modifier(TermFlowIconHoverModifier(isActive: isActive, tint: tint,
                                           activeTint: activeTint, cornerRadius: cornerRadius))
    }
}

private struct TermFlowIconButtonStyle: ButtonStyle {    let isActive: Bool
    let role: TermFlowIconButton.Role

    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(foreground)
            .background(
                RoundedRectangle(cornerRadius: TermFlowControlTokens.radiusMD)
                    .fill(background(isPressed: configuration.isPressed))
            )
            .overlay {
                if colorSchemeContrast == .increased {
                    RoundedRectangle(cornerRadius: TermFlowControlTokens.radiusMD)
                        .strokeBorder(foreground.opacity(isActive || hovering ? 0.8 : 0.35), lineWidth: 1)
                }
            }
            .opacity(isEnabled ? 1 : 0.45)
            .onHover { hovering = $0 }
    }

    private var foreground: Color {
        if role == .destructive { return TermFlowPalette.statusError }
        // 方向 B：图标始终单色，激活态只靠极浅填充表达，不把图标染成 accent
        return hovering ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary
    }

    private func background(isPressed: Bool) -> Color {
        if isPressed { return TermFlowPalette.textPrimary.opacity(0.14) }
        if isActive { return TermFlowPalette.accent.opacity(0.10) }
        return hovering ? TermFlowPalette.textPrimary.opacity(0.06) : Color.clear
    }
}

/// 终端与文件会话共用的紧凑状态卡。
struct TermFlowStateCard: View {
    let icon: String
    var tint: Color = TermFlowPalette.textTertiary
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: TermFlowControlTokens.gapSM) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .light))
                .foregroundStyle(tint)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Text(detail)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: TermFlowControlTokens.radiusLG)
                .fill(TermFlowPalette.panelBackground.opacity(0.92))
        )
        .overlay(
            RoundedRectangle(cornerRadius: TermFlowControlTokens.radiusLG)
                .strokeBorder(TermFlowPalette.divider)
        )
        .padding(10)
    }
}

/// 一级会话与二级终端共用的标签。切换与关闭始终是两个并列 Button。
struct TermFlowTab<MenuContent: View>: View {
    enum Leading {
        case none
        case dot(Color)
        case symbol(String, Color)
        /// 状态点 + 协议图标（一级会话标签：在线状态 + 终端类型）
        case dotSymbol(dot: Color, symbol: String, tint: Color)
    }

    let title: String
    var detail: String? = nil
    var leading: Leading = .none
    /// 一级会话标签的拖动排序手柄（⠿）；二级标签不显示
    var showsDragHandle: Bool = false
    /// 拖动手柄的载荷（形如 termflow-tab:<uuid>；由标签行接收落点）
    var dragPayload: String? = nil
    /// 右侧数量徽标（一级会话标签的分屏数量）
    var badge: String? = nil
    /// 附着在标题后的状态图标（如广播输入开启时的广播图标）
    var accessorySymbol: String? = nil
    var accessoryTint: Color = TermFlowPalette.textTertiary
    var accessoryHelp: String = ""
    let isActive: Bool
    var help: String
    var closeHelp: String = "关闭"
    let onSelect: () -> Void
    let onClose: (() -> Void)?
    @ViewBuilder let menu: () -> MenuContent

    @State private var hovering = false
    @ObservedObject private var focusVisibility = TermFlowFocusVisibility.shared
    @FocusState private var isSelectFocused: Bool
    @FocusState private var isCloseFocused: Bool

    init(title: String,
         detail: String? = nil,
         leading: Leading = .none,
         showsDragHandle: Bool = false,
         dragPayload: String? = nil,
         badge: String? = nil,
         accessorySymbol: String? = nil,
         accessoryTint: Color = TermFlowPalette.textTertiary,
         accessoryHelp: String = "",
         isActive: Bool,
         help: String,
         closeHelp: String = "关闭",
         onSelect: @escaping () -> Void,
         onClose: (() -> Void)?,
         @ViewBuilder menu: @escaping () -> MenuContent) {
        self.title = title
        self.detail = detail
        self.leading = leading
        self.showsDragHandle = showsDragHandle
        self.dragPayload = dragPayload
        self.badge = badge
        self.accessorySymbol = accessorySymbol
        self.accessoryTint = accessoryTint
        self.accessoryHelp = accessoryHelp
        self.isActive = isActive
        self.help = help
        self.closeHelp = closeHelp
        self.onSelect = onSelect
        self.onClose = onClose
        self.menu = menu
    }

    var body: some View {
        HStack(spacing: TermFlowControlTokens.gapXS) {
            if showsDragHandle {
                dragHandle
            }
            Button(action: onSelect) {
                HStack(spacing: TermFlowControlTokens.gapSM) {
                    leadingView
                    Text(title)
                        .font(.system(size: 11, weight: isActive ? .semibold : .regular))
                        .lineLimit(1)
                    if let detail {
                        Text(detail)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .lineLimit(1)
                    }
                    if let badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 14, minHeight: 14)
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(TermFlowPalette.panelSubBackground)
                            )
                    }
                    if let accessorySymbol {
                        Image(systemName: accessorySymbol)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(accessoryTint)
                            .help(accessoryHelp)
                    }
                }
                .foregroundStyle(isActive ? TermFlowPalette.textPrimary : TermFlowPalette.textSecondary)
                .padding(.leading, showsDragHandle ? 2 : 10)
                .frame(height: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable()
            .focused($isSelectFocused)
            .focusEffectDisabled(!focusVisibility.keyboardActive)
            .clickableCursor()

            if let onClose {
                TermFlowIconButton(
                    systemImage: "xmark",
                    size: .compact,
                    help: closeHelp,
                    action: onClose
                )
                .focused($isCloseFocused)
                .opacity(isActive || hovering || isSelectFocused || isCloseFocused ? 1 : 0)
                .padding(.trailing, 4)
            }
        }
        .frame(height: 28)
        .background(
            // v0.28.96：会话标签改为胶囊（四周全半圆），与面板圆角语言统一
            Capsule(style: .continuous)
                .fill(isActive
                      ? TermFlowPalette.accent.opacity(TermFlowControlTokens.fillAlpha)
                      : (hovering ? TermFlowPalette.rowHover : Color.clear))
        )
        .onHover { hovering = $0 }
        .help(help)
        .contextMenu { menu() }
    }

    /// 自绘 6 点拖动手柄（系统无 circle.grid.3x2 符号，避免手柄渲染为空）
    @ViewBuilder
    private var dragHandle: some View {
        let dots = VStack(spacing: 1.5) {
            ForEach(0..<2, id: \.self) { _ in
                HStack(spacing: 1.5) {
                    ForEach(0..<3, id: \.self) { _ in
                        Circle()
                            .fill(TermFlowPalette.textTertiary.opacity(isActive ? 0.9 : 0.55))
                            .frame(width: 1.8, height: 1.8)
                    }
                }
            }
        }
        .frame(width: 9, height: 10)

        if let dragPayload {
            // 用 AppKit 拖拽源：标签行与透明标题栏重叠，SwiftUI draggable 会被窗口拖动抢走
            TabDragHandleView(payload: dragPayload)
                .frame(width: 10, height: 18)
                .padding(.leading, 6)
                .help("拖动调整标签顺序")
        } else {
            dots
                .padding(.leading, 6)
                .help("拖动调整标签顺序")
        }
    }

    @ViewBuilder
    private var leadingView: some View {
        switch leading {
        case .none:
            EmptyView()
        case .dot(let color):
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
        case .symbol(let name, let color):
            Image(systemName: name)
                .font(.system(size: 10))
                .foregroundStyle(color)
        case .dotSymbol(let dot, let symbol, let tint):
            HStack(spacing: 4) {
                Circle()
                    .fill(dot)
                    .frame(width: 6, height: 6)
                Image(systemName: symbol)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(tint)
            }
        }
    }
}

// MARK: - 浮层卡片底板（v0.28.86：会话 / 服务器 / 监控面板）

extension View {
    /// 四周 14pt 连续圆角、不描边。面板与窗口上/下边缘统留 10pt 间隙，
    /// 之前四角描边会在面板之间形成一条细线，已去掉。
    ///
    /// radius <= 0 时**不添加裁切**：`clipShape` 会为整棵子树建立离屏遮罩，
    /// 子树里有 CAMetalLayer（VNC/RDP 画面）时，窗口最小化/启动动画会逐层刷新。
    @ViewBuilder
    func termFlowPanelCard(radius: CGFloat = 14) -> some View {
        if radius > 0 {
            clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        } else {
            self
        }
    }
}

// MARK: - 页签 frame 采集（Liquid Glass 选中区定位，v0.28.138）

/// 玻璃页签栏的命名坐标空间（静态存储属性不能放在泛型类型里）
private let tabBarSpaceName = "termflow.glass.tabbar"

/// 逐个页签上报自己的真实 frame：不假设等宽、不写死坐标，窗口缩放后自动重算
private struct TabFramesPreferenceKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] { [:] }

    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// TF-LIQUID-GLASS-02 修复：分段内容（图标 + 文字 + 内边距）的真实 frame。
/// 选中透镜按它测量宽度，长文案 / 其他语言 / 窄面板都不会再出现文字溢出胶囊。
private struct TabContentFramesPreferenceKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] { [:] }

    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

// MARK: - 会话标签拖动手柄（AppKit 拖拽源）
//
// 标签行位于窗口透明标题栏区域，SwiftUI 的 .draggable / .onDrag 手势会被
// 系统的窗口拖动抢走（用户实测：一拖整个窗口移动）。这里用 NSView 直接开启
// NSDraggingSession，并覆写 mouseDownCanMoveWindow = false，彻底避免窗口被拖走。

struct TabDragHandleView: NSViewRepresentable {
    let payload: String

    func makeNSView(context: Context) -> DragHandleNSView {
        let view = DragHandleNSView()
        view.payload = payload
        return view
    }

    func updateNSView(_ nsView: DragHandleNSView, context: Context) {
        nsView.payload = payload
    }
}

final class DragHandleNSView: NSView, NSDraggingSource {
    var payload = ""
    private var pressedEvent: NSEvent?

    override var mouseDownCanMoveWindow: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .openHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        NSColor.tertiaryLabelColor.setFill()
        let center = NSPoint(x: bounds.midX, y: bounds.midY)
        for row in 0..<2 {
            for column in 0..<3 {
                let x = center.x - 3.6 + CGFloat(column) * 3.6 - 0.9
                let y = center.y + 1.8 - CGFloat(row) * 3.6 - 0.9
                NSBezierPath(ovalIn: NSRect(x: x, y: y, width: 1.8, height: 1.8)).fill()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        pressedEvent = event
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = pressedEvent else { return }
        let dx = event.locationInWindow.x - start.locationInWindow.x
        let dy = event.locationInWindow.y - start.locationInWindow.y
        guard abs(dx) + abs(dy) > 3 else { return }
        pressedEvent = nil

        let item = NSPasteboardItem()
        item.setString(payload, forType: .string)
        let draggingItem = NSDraggingItem(pasteboardWriter: item)
        let image = makeDragImage()
        draggingItem.setDraggingFrame(
            NSRect(origin: convert(event.locationInWindow, from: nil),
                   size: image.size),
            contents: image
        )
        beginDraggingSession(with: [draggingItem], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .move
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    private func makeDragImage() -> NSImage {
        let size = NSSize(width: 36, height: 22)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.controlBackgroundColor.setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 5, yRadius: 5).fill()
        NSColor.secondaryLabelColor.setFill()
        for row in 0..<2 {
            for column in 0..<3 {
                let x = 12 + CGFloat(column) * 5
                let y = 12 - CGFloat(row) * 5
                NSBezierPath(ovalIn: NSRect(x: x, y: y, width: 2.4, height: 2.4)).fill()
            }
        }
        image.unlockFocus()
        return image
    }
}

// MARK: - 设置页连续滑轨（系统 Slider 的 step 会绘制密集刻度线）
//
// 统一的 macOS 原生风格：细胶囊轨道 + 克制的强调色进度 + 玻璃/白色圆钮。
// 保留原有取值范围、步进、实时绑定、方向键与辅助功能（可调节）语义；
// 不使用系统 Slider 的刻度渲染，因此不会再出现一长串竖向刻度。

struct TermFlowSlider<Value: BinaryFloatingPoint>: View {
    @Binding var value: Value
    let range: ClosedRange<Value>
    let step: Value
    let label: String
    var trackWidth: CGFloat = 180
    /// 在轨道上按 step 画出全部档位点（含未选中档位），用于档位含义需要外显的滑轨
    var showsStepMarkers: Bool = false
    /// 拖动开始/结束回调（与系统 Slider 的 `onEditingChanged` 语义一致）；
    /// 用于“拖动时只回显、松手后再落地”的场景。
    var onEditingChanged: ((Bool) -> Void)?
    let valueText: (Value) -> String

    /// 与系统 Slider 一致的 `in:` 参数名，调用点语义不变
    init(value: Binding<Value>,
         in range: ClosedRange<Value>,
         step: Value,
         label: String,
         trackWidth: CGFloat = 180,
         showsStepMarkers: Bool = false,
         onEditingChanged: ((Bool) -> Void)? = nil,
         valueText: @escaping (Value) -> String) {
        _value = value
        self.range = range
        self.step = step
        self.label = label
        self.trackWidth = trackWidth
        self.showsStepMarkers = showsStepMarkers
        self.onEditingChanged = onEditingChanged
        self.valueText = valueText
    }

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var isFocused: Bool
    @State private var isHovering = false
    @State private var isDraggingThumb = false
    /// 焦点是否由指针拖拽产生：鼠标交互结束后悬停/聚焦都不再让档位点常驻
    @State private var focusCameFromPointer = false
    /// 青音滑块：按压鼓起 / 速度拉伸的逐帧驱动（纯逻辑在 TermFlowOpticalGlass）
    @StateObject private var thumbMotion = QyinSliderAnimator()
    @State private var pointerLocation: CGPoint?

    private let thumbSize: CGFloat = 18

    private var lower: Double { Double(range.lowerBound) }
    private var upper: Double { Double(range.upperBound) }
    private var spacing: Double { max(Double(step), .ulpOfOne) }
    private var current: Double { Double(value) }

    private var fraction: CGFloat {
        let span = upper - lower
        guard span > 0 else { return 0 }
        return CGFloat(min(max((current - lower) / span, 0), 1))
    }

    var body: some View {
        HStack(spacing: 10) {
            GeometryReader { proxy in
                trackTimeline(width: max(1, proxy.size.width))
            }
            .frame(width: trackWidth, height: 22)

            Text(valueText(value))
                .font(.system(size: 12, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(minWidth: 52, alignment: .trailing)
        }
        .opacity(isEnabled ? 1 : 0.45)
        .focusable(isEnabled)
        .focused($isFocused)
        .onAppear {
            thumbMotion.sync(fraction: fraction,
                             configuration: qyinConfiguration,
                             reduceMotion: reduceMotion,
                             animated: false)
        }
        .onChange(of: value) { _, _ in
            thumbMotion.sync(fraction: fraction,
                             configuration: qyinConfiguration,
                             reduceMotion: reduceMotion,
                             animated: true)
        }
        .onChange(of: reduceMotion) { _, on in
            if on {
                thumbMotion.sync(fraction: fraction,
                                 configuration: qyinConfiguration,
                                 reduceMotion: true,
                                 animated: false)
            }
        }
        .onChange(of: isFocused) { _, focused in
            if !focused { focusCameFromPointer = false }
        }
        .focusEffectDisabled()
        .onKeyPress(.leftArrow) { adjust(-1); return .handled }
        .onKeyPress(.downArrow) { adjust(-1); return .handled }
        .onKeyPress(.rightArrow) { adjust(1); return .handled }
        .onKeyPress(.upArrow) { adjust(1); return .handled }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(valueText(value)))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: adjust(1)
            case .decrement: adjust(-1)
            @unknown default: break
            }
        }
    }

    /// 青音 2.0 项目配置（自然融合 / 柔和反光 / 滑块常驻）
    private var qyinConfiguration: QyinGlassConfiguration {
        QyinGlassProject.resolve(component: .slider, isDark: colorScheme == .dark)
    }

    /// 滑块透镜光学参数：沿用明暗两套基准 + 青音映射，
    /// 仅把阴影收小到 18pt 圆钮的尺度（不改反光、折射、厚度）。
    private var sliderOpticalParameters: OpticalGlassParameters {
        let isDark = colorScheme == .dark
        var params = (isDark ? OpticalGlassParameters.dark : OpticalGlassParameters.light)
            .applying(qyin: qyinConfiguration, isDark: isDark)
        params.shadowOpacity = isDark ? 0.28 : 0.18
        params.shadowRadius = 3
        params.shadowOffsetY = 1
        return params
    }

    private var sliderGlassEnabled: Bool {
        if #available(macOS 26.0, *) {
            return !reduceTransparency && colorSchemeContrast == .standard
        }
        return false
    }

    /// 当前屏幕的刷新上限（60…120Hz）
    private var glassFrameInterval: Double {
        let fps = min(120, max(60, NSScreen.main?.maximumFramesPerSecond ?? 60))
        return 1.0 / Double(fps)
    }

    private func trackTimeline(width: CGFloat) -> some View {
        TimelineView(.animation(minimumInterval: glassFrameInterval,
                                paused: reduceMotion || !thumbMotion.isAnimating)) { _ in
            track(width: width)
        }
    }

    /// 当前帧圆钮位置与按压/速度几何
    private func currentThumbState(width: CGFloat) -> (offset: CGFloat, geometry: QyinThumbGeometry) {
        let usable = max(1, width - thumbSize)
        if reduceMotion || !thumbMotion.isReady {
            return (usable * fraction,
                    QyinThumbGeometry(press: 0, scaleX: 1, scaleY: 1, stretch: 0))
        }
        if !thumbMotion.isAnimating {
            return (usable * thumbMotion.fraction, thumbMotion.thumbGeometry)
        }
        let state = thumbMotion.advance()
        return (usable * state.fraction, state.geometry)
    }

    private func track(width: CGFloat) -> some View {
        let usable = max(1, width - thumbSize)
        let state = currentThumbState(width: width)
        let offset = state.offset
        return ZStack(alignment: .leading) {
            Capsule()
                .fill(TermFlowPalette.gaugeTrack.opacity(colorScheme == .dark ? 0.7 : 0.65))
                .frame(height: 4)
                .overlay(
                    Capsule()
                        .strokeBorder(TermFlowPalette.divider.opacity(0.35), lineWidth: 0.5)
                )

            Capsule()
                .fill(TermFlowPalette.accent.opacity(0.9))
                .frame(width: thumbSize / 2 + offset, height: 4)

            if showsStepMarkers {
                stepMarkers(width: width)
                    .opacity(isMarkerRowVisible ? 1 : 0)
                    .animation(.easeOut(duration: 0.14), value: isMarkerRowVisible)
            }

            thumb(offset: offset, geometry: state.geometry)
                .offset(x: offset)
        }
        .frame(width: width, height: 22)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { gesture in
                    guard isEnabled else { return }
                    let started = !isDraggingThumb
                    if started {
                        isDraggingThumb = true
                        focusCameFromPointer = true
                        onEditingChanged?(true)
                    }
                    isFocused = true
                    pointerLocation = gesture.location
                    setValue(at: gesture.location.x, width: width)
                    let newFraction = fractionForLocation(gesture.location.x, width: width)
                    if started {
                        thumbMotion.beginDrag(fraction: newFraction,
                                              configuration: qyinConfiguration,
                                              reduceMotion: reduceMotion)
                    } else {
                        thumbMotion.drag(fraction: newFraction)
                    }
                }
                .onEnded { gesture in
                    guard isDraggingThumb else { return }
                    isDraggingThumb = false
                    pointerLocation = nil
                    setValue(at: gesture.location.x, width: width)
                    thumbMotion.endDrag(fraction: fractionForLocation(gesture.location.x, width: width))
                    onEditingChanged?(false)
                }
        )
    }

    /// 仅在拖动/点击选档或键盘聚焦时显示档位点；静止与单纯悬停不显示
    private var isMarkerRowVisible: Bool {
        isDraggingThumb || (isFocused && !focusCameFromPointer)
    }

    private var stepMarkerCount: Int {
        guard showsStepMarkers, upper > lower, spacing > 0 else { return 0 }
        let steps = ((upper - lower) / spacing).rounded()
        guard steps >= 1, steps <= 30 else { return 0 }
        return Int(steps) + 1
    }

    /// 叠在轨道上的档位点：未选中档位可见，选中档位由滑块圆钮覆盖
    @ViewBuilder
    private func stepMarkers(width: CGFloat) -> some View {
        let count = stepMarkerCount
        if count > 1 {
            let usable = max(1, width - thumbSize)
            ForEach(Array(0..<count), id: \.self) { index in
                Circle()
                    .fill(TermFlowPalette.textSecondary.opacity(0.8))
                    .frame(width: 4, height: 4)
                    .offset(x: thumbSize / 2
                            + usable * CGFloat(index) / CGFloat(count - 1)
                            - 2)
            }
        }
    }

    @ViewBuilder
    private func thumb(offset: CGFloat, geometry: QyinThumbGeometry) -> some View {
        let borderColor: Color = isFocused
            ? TermFlowPalette.accent.opacity(0.9)
            : Color.black.opacity(colorSchemeContrast == .increased ? 0.28 : 0.12)
        let borderWidth: CGFloat = isFocused ? 2 : 0.8
        let hoverScale: CGFloat = isHovering ? 1.04 : 1
        let scaleX = CGFloat(geometry.scaleX) * hoverScale
        let scaleY = CGFloat(geometry.scaleY) * hoverScale

        ZStack {
            if sliderGlassEnabled && !reduceMotion {
                // 极淡底衬保证浅色设置页上仍读得清圆钮；光学与反光由共享透镜承担
                Circle()
                    .fill(Color.white.opacity(colorScheme == .dark ? 0.10 : 0.38))
                OpticalGlassLens(geometry: OpticalGlassGeometry(
                                    rect: CGRect(x: 0, y: 0, width: thumbSize, height: thumbSize),
                                    cornerRadius: thumbSize / 2),
                                 parameters: sliderOpticalParameters,
                                 phase: isDraggingThumb ? .dragging : (isHovering ? .hovering : .resting),
                                 reduceTransparency: reduceTransparency,
                                 sheenShift: 0,
                                 contactPoint: sliderContactPoint(offset: offset),
                                 contactStrength: Double(geometry.press),
                                 appearance: qyinConfiguration.appearance,
                                 reduceMotion: reduceMotion)
            } else {
                Circle()
                    .fill(TermFlowPalette.controlBackground)
                    .overlay(Circle().strokeBorder(borderColor, lineWidth: borderWidth))
                    .shadow(color: .black.opacity(0.16), radius: 2, y: 0.7)
            }
        }
        .frame(width: thumbSize, height: thumbSize)
        .overlay {
            if sliderGlassEnabled && !reduceMotion {
                Circle().strokeBorder(borderColor, lineWidth: borderWidth)
            }
        }
        .scaleEffect(x: scaleX, y: scaleY)
    }

    private func sliderContactPoint(offset: CGFloat) -> UnitPoint? {
        guard isDraggingThumb, !reduceMotion, let location = pointerLocation else { return nil }
        let rect = CGRect(x: offset, y: (22 - thumbSize) / 2, width: thumbSize, height: thumbSize)
        let x = min(1, max(0, (location.x - rect.minX) / rect.width))
        let y = min(1, max(0, (location.y - rect.minY) / rect.height))
        return UnitPoint(x: x, y: y)
    }

    private func fractionForLocation(_ x: CGFloat, width: CGFloat) -> CGFloat {
        let usable = max(1, width - thumbSize)
        let position = min(max((x - thumbSize / 2) / usable, 0), 1)
        let raw = lower + Double(position) * (upper - lower)
        let snapped = (raw / spacing).rounded() * spacing
        let clamped = min(max(snapped, lower), upper)
        let span = upper - lower
        guard span > 0 else { return 0 }
        return CGFloat(min(max((clamped - lower) / span, 0), 1))
    }

    private func setValue(at x: CGFloat, width: CGFloat) {
        let usable = max(1, width - thumbSize)
        let position = min(max((x - thumbSize / 2) / usable, 0), 1)
        setValue(lower + Double(position) * (upper - lower))
    }

    private func adjust(_ direction: Int) {
        guard isEnabled else { return }
        if setValue(current + Double(direction) * spacing) {
            onEditingChanged?(false)
        }
    }

    /// 按原有 step 吸附并夹在范围内，保持设置语义不变
    @discardableResult
    private func setValue(_ raw: Double) -> Bool {
        let snapped = (raw / spacing).rounded() * spacing
        let clamped = min(max(snapped, lower), upper)
        guard abs(clamped - current) > 1e-9 else { return false }
        value = Value(clamped)
        return true
    }
}
