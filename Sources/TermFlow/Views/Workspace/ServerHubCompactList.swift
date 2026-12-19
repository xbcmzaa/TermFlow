import SwiftUI
import TermFlowOpticalGlass

// MARK: - 服务器工作台：紧凑列表（v0.28.116 Phase 1）
//
// 只做展示层：所有数据来自 SessionConfig / ServerReachability / MonitorManager，
// 不发起探测、不启动监控、不写库。
//
// 数据语义（必须保持）：
//  - 配置规格：cpuCores / memTotalBytes，来自监控采集后的历史缓存，不代表当前使用率；
//  - 实时使用率：只读 MonitorEntry 的 metrics，且必须通过 MonitorTierFreshness 的
//    isValid && !isExpired 校验；暂停/断开/过期一律不展示为实时；
//  - 两者互不冒充：实时槽位是彩色进度条，规格槽位是灰字数值。

/// 服务器工作台视图模式（v0.28.124：列表与表格合并为同一套行式视图，
/// 表格独有的端口/标签/备注信息并入列表行，不再维护两套渲染）
enum ServerHubViewMode: String, CaseIterable, Hashable {
    case list
    case card

    var title: String {
        switch self {
        case .list: return "列表"
        case .card: return "卡片"
        }
    }

    var icon: String {
        switch self {
        case .list: return "list.bullet"
        case .card: return "square.grid.2x2"
        }
    }
}

/// 排序键：名称 / 协议 / 状态（收藏始终置顶，方向仅作用于组内）
enum ServerHubSortKey: String, CaseIterable, Hashable {
    case name
    case proto
    case status

    var title: String {
        switch self {
        case .name: return "名称"
        case .proto: return "协议"
        case .status: return "状态"
        }
    }
}

/// 运行状态：在线 / 离线 / 探测中 / 未知
/// 不引入「异常」口径——凭证失败、身份冲突等连接期错误不归入服务器状态。
enum ServerRuntimeStatus: Hashable {
    case online
    case offline
    case probing
    case unknown

    var text: String {
        switch self {
        case .online: return "在线"
        case .offline: return "离线"
        case .probing: return "探测中"
        case .unknown: return "未知"
        }
    }

    var color: Color {
        switch self {
        case .online: return TermFlowPalette.statusOK
        case .offline: return TermFlowPalette.textTertiary
        case .probing: return TermFlowPalette.textTertiary
        case .unknown: return TermFlowPalette.textTertiary
        }
    }

    static func resolve(config: SessionConfig, isLive: Bool, reachable: Bool?) -> ServerRuntimeStatus {
        if isLive { return .online }
        if let reachable { return reachable ? .online : .offline }
        // 串口无 host、或 host 为空：没有可探测的端点，如实显示未知
        if config.proto == .serial || config.host.isEmpty { return .unknown }
        return .probing
    }

    /// 排序权重：在线 → 探测中 → 离线 → 未知（升序）
    var sortRank: Int {
        switch self {
        case .online: return 0
        case .probing: return 1
        case .offline: return 2
        case .unknown: return 3
        }
    }
}

/// 状态标记：列表与卡片共用同一套口径与配色
struct ServerStatusPill: View {
    let status: ServerRuntimeStatus

    var body: some View {
        HStack(spacing: 4) {
            if status == .probing {
                ProgressView().controlSize(.mini).frame(width: 6)
            } else {
                Circle().fill(status.color).frame(width: 6, height: 6)
            }
            Text(status.text)
                .font(.system(size: 10.5))
                .foregroundStyle(status == .online ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary)
        }
    }
}

// MARK: - 筛选/排序工具条按钮

/// 下拉筛选块：label 显示当前选择，选中时为强文本，未选为次要文本。
struct ServerHubFilterMenu<Item: Hashable>: View {
    let label: String
    let icon: String
    let items: [Item]
    let selection: Item?
    let allTitle: String
    let title: (Item) -> String
    var onSelect: (Item?) -> Void

    var body: some View {
        Menu {
            Button {
                onSelect(nil)
            } label: {
                if selection == nil {
                    Label(allTitle, systemImage: "checkmark")
                } else {
                    Text(allTitle)
                }
            }
            Divider()
            ForEach(items, id: \.self) { item in
                Button {
                    onSelect(item)
                } label: {
                    if selection == item {
                        Label(title(item), systemImage: "checkmark")
                    } else {
                        Text(title(item))
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .medium))
                Text(selection.map(title) ?? label)
                    .font(.system(size: 11))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(selection == nil ? TermFlowPalette.textSecondary : TermFlowPalette.accent)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(selection == nil
                          ? TermFlowPalette.segmentTrack
                          : TermFlowPalette.accent.opacity(0.12))
            )
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(selection == nil ? label : "\(label)：\(selection.map(title) ?? "")")
    }
}

// MARK: - 指标区（配置规格 vs 实时使用率）

/// 实时值；nil 表示该档位无有效数据，退回配置规格
/// Phase 4：中间区域只展示 CPU / 内存，磁盘展示移除（右侧监控与小票数据不受影响）
struct ServerLiveValues {
    var cpu: Double?
    var memory: Double?
}

struct ServerLiveMetrics: View {
    @ObservedObject var entry: MonitorEntry
    let config: SessionConfig

    var body: some View {
        let values = liveValues
        HStack(spacing: 10) {
            metricSlot(label: "CPU", percent: values?.cpu,
                       specText: config.cpuCores.map { "\($0) 核" })
            metricSlot(label: "内存", percent: values?.memory,
                       specText: config.memTotalBytes.map { MonitorFormatting.bytesText($0) })
        }
        .help("彩色进度条 = 实时采集（按快/慢档新鲜度判定）；灰字 = 配置规格，非当前使用率")
    }

    private var liveValues: ServerLiveValues? {
        Self.liveValues(for: entry)
    }

    /// 只读判定：连接态 + 未暂停 + 无 Stale + 对应档位未过期
    /// 列表与卡片共用，禁止在别处复制这套阈值判断。
    static func liveValues(for entry: MonitorEntry) -> ServerLiveValues? {
        let freshness = entry.freshness()
        guard freshness.phaseConnected,
              !freshness.isUserPaused,
              freshness.staleReason == nil else { return nil }
        let metrics = entry.session.metrics
        let cpu = (freshness.fast.isValid && !freshness.fast.isExpired) ? metrics.cpuPercent : nil
        let memory: Double? = {
            guard freshness.slow.isValid, !freshness.slow.isExpired,
                  let used = metrics.memUsedBytes,
                  let total = metrics.memTotalBytes, total > 0 else { return nil }
            return Double(used) / Double(total) * 100
        }()
        guard cpu != nil || memory != nil else { return nil }
        return ServerLiveValues(cpu: cpu, memory: memory)
    }

    @ViewBuilder
    private func metricSlot(label: String, percent: Double?, specText: String?) -> some View {
        if let percent {
            MiniGauge(label: label, percent: percent)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(label)
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(specText ?? "未知")
                    .font(.system(size: 10.5))
                    .foregroundStyle(specText == nil ? TermFlowPalette.textTertiary : TermFlowPalette.textSecondary)
                    .lineLimit(1)
            }
            .frame(width: 52, alignment: .leading)
        }
    }
}

/// 无监控条目时的规格展示（明确标注「规格」，不与实时使用率混淆）
struct ServerSpecMetrics: View {
    let config: SessionConfig

    var body: some View {
        HStack(spacing: 10) {
            specSlot(label: "CPU", value: config.cpuCores.map { "\($0) 核" })
            specSlot(label: "内存", value: config.memTotalBytes.map { MonitorFormatting.bytesText($0) })
        }
        .help("配置规格来自最近一次监控采集的缓存，不是当前使用率；未采集过则显示未知")
    }

    private func specSlot(label: String, value: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.system(size: 9.5))
                .foregroundStyle(TermFlowPalette.textTertiary)
            Text(value ?? "未知")
                .font(.system(size: 10.5))
                .foregroundStyle(value == nil ? TermFlowPalette.textTertiary : TermFlowPalette.textSecondary)
                .lineLimit(1)
        }
        .frame(width: 52, alignment: .leading)
    }
}

private struct ServerMetricsCluster: View {
    let config: SessionConfig
    let entry: MonitorEntry?

    var body: some View {
        Group {
            if let entry {
                ServerLiveMetrics(entry: entry, config: config)
            } else {
                ServerSpecMetrics(config: config)
            }
        }
        .frame(width: ServerMetricsCluster.width, alignment: .leading)
    }

    /// Phase 4：移除磁盘槽位后从 164 收窄到 114，把宽度还给名称/地址
    static let width: CGFloat = 114
}

private struct MiniGauge: View {
    let label: String
    let percent: Double

    private var value: Double { min(100, max(0, percent)) }

    private var tint: Color {
        if value >= 90 { return TermFlowPalette.statusError }
        if value >= 75 { return TermFlowPalette.statusWarn }
        return TermFlowPalette.statusOK
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 3) {
                Text(label)
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                Text(String(format: "%.0f%%", value))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(TermFlowPalette.segmentTrack)
                    Capsule()
                        .fill(tint)
                        .frame(width: max(2, geo.size.width * value / 100))
                }
            }
            .frame(width: 48, height: 3)
        }
        .frame(width: 52, alignment: .leading)
    }
}

// MARK: - 连接按钮（列表 / 卡片共用）

/// 服务器「连接」主操作：青音 2.0 常驻柔和胶囊玻璃 + 按压/拖动弹簧；
/// 保留原生 Button 的键盘、读屏与单次动作语义，拖出或明显拖动时取消点击。
struct ServerConnectButton: View {
    var action: () -> Void
    var help: String

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @StateObject private var pressAnimator = QyinPressAnimator()
    @State private var buttonWidth: CGFloat = 44
    @State private var pointerLocation: CGPoint?
    @State private var isPressing = false
    @State private var didDrag = false
    @State private var suppressClickUntil = Date.distantPast

    private var qyinConfiguration: QyinGlassConfiguration {
        QyinGlassProject.resolve(component: .button, isDark: colorScheme == .dark)
    }

    private var connectOpticalParameters: OpticalGlassParameters {
        let isDark = colorScheme == .dark
        var params = (isDark ? OpticalGlassParameters.dark : OpticalGlassParameters.light)
            .applying(qyin: qyinConfiguration, isDark: isDark)
        params.shadowOpacity = isDark ? 0.26 : 0.15
        params.shadowRadius = 3
        params.shadowOffsetY = 1
        return params
    }

    private var glassEnabled: Bool {
        if #available(macOS 26.0, *) {
            return !reduceTransparency && colorSchemeContrast == .standard
        }
        return false
    }

    private var frameInterval: Double {
        let fps = min(120, max(60, NSScreen.main?.maximumFramesPerSecond ?? 60))
        return 1.0 / Double(fps)
    }

    var body: some View {
        Button(action: performAction) {
            TimelineView(.animation(minimumInterval: frameInterval,
                                    paused: reduceMotion || !pressAnimator.isAnimating)) { _ in
                connectLabel
            }
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(help)
        .accessibilityLabel(Text(help))
        .simultaneousGesture(pressGesture)
    }

    private func performAction() {
        if didDrag || Date() < suppressClickUntil { return }
        action()
    }

    private var connectLabel: some View {
        let geometry = pressAnimator.currentGeometry()
        let width = max(buttonWidth, 1)
        let phase: OpticalGlassPhase = isPressing ? (didDrag ? .dragging : .pressed) : .resting
        let sheenShift = min(1, max(-1, geometry.offsetX * 5.26))
        return Text("连接")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(TermFlowPalette.accent)
            .padding(.horizontal, 7)
            .frame(height: 22)
            .background {
                GeometryReader { proxy in
                    let rect = CGRect(origin: .zero, size: proxy.size)
                    connectBackground(rect: rect,
                                      geometry: geometry,
                                      phase: phase,
                                      sheenShift: sheenShift)
                        .preference(key: ServerConnectWidthKey.self, value: proxy.size.width)
                }
            }
            .contentShape(Capsule())
            .offset(x: geometry.offsetX * width, y: geometry.offsetY * width)
            .scaleEffect(x: geometry.scaleX, y: geometry.scaleY)
    }

    @ViewBuilder
    private func connectBackground(rect: CGRect,
                                   geometry: QyinSpring.PressGeometry,
                                   phase: OpticalGlassPhase,
                                   sheenShift: CGFloat) -> some View {
        if glassEnabled {
            OpticalGlassLens(
                geometry: OpticalGlassGeometry(rect: rect, cornerRadius: rect.height / 2),
                parameters: connectOpticalParameters,
                phase: phase,
                reduceTransparency: reduceTransparency,
                sheenShift: sheenShift,
                contactPoint: contactPoint(in: rect),
                contactStrength: Double(geometry.press),
                appearance: qyinConfiguration.appearance,
                reduceMotion: reduceMotion
            )
        } else {
            Capsule().fill(TermFlowPalette.segmentTrack)
            Capsule().strokeBorder(TermFlowPalette.divider, lineWidth: 0.5)
        }
    }

    private func contactPoint(in rect: CGRect) -> UnitPoint? {
        guard isPressing, !reduceMotion,
              let location = pointerLocation,
              rect.width > 1, rect.height > 1 else { return nil }
        let x = min(1, max(0, (location.x - rect.minX) / rect.width))
        let y = min(1, max(0, (location.y - rect.minY) / rect.height))
        return UnitPoint(x: x, y: y)
    }

    private var pressGesture: some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .local)
            .onChanged { value in
                let width = max(buttonWidth, 1)
                if !isPressing {
                    isPressing = true
                    didDrag = false
                    suppressClickUntil = .distantPast
                    pressAnimator.touch(configuration: qyinConfiguration,
                                        reduceMotion: reduceMotion)
                }
                pointerLocation = value.location
                if !reduceMotion {
                    pressAnimator.move(dx: value.translation.width,
                                       dy: value.translation.height,
                                       width: width)
                }
                if abs(value.translation.width) > 5 || abs(value.translation.height) > 5 {
                    didDrag = true
                }
            }
            .onEnded { value in
                let width = max(buttonWidth, 1)
                let inside = value.location.x >= 0 && value.location.x <= width
                    && value.location.y >= 0 && value.location.y <= 22
                let tap = inside && !didDrag
                pointerLocation = nil
                isPressing = false
                pressAnimator.lift(tap: tap)
                if tap {
                    didDrag = false
                } else {
                    suppressClickUntil = Date().addingTimeInterval(0.12)
                    let resetToken = Date()
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(160))
                        if !isPressing, suppressClickUntil <= resetToken {
                            didDrag = false
                        }
                    }
                }
            }
    }
}

private struct ServerConnectWidthKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

// MARK: - 紧凑列表行

struct ServerCompactRow: View {
    let config: SessionConfig
    let isLive: Bool
    let reachable: Bool?
    let monitorEntry: MonitorEntry?
    let picked: Bool
    let hovering: Bool

    var onHoverChange: (Bool) -> Void
    var onTogglePick: () -> Void
    var onConnect: () -> Void
    var onEdit: () -> Void
    var onDuplicate: () -> Void
    var onDelete: () -> Void
    var onToggleFavorite: () -> Void

    private var status: ServerRuntimeStatus {
        ServerRuntimeStatus.resolve(config: config, isLive: isLive, reachable: reachable)
    }

    var body: some View {
        HStack(spacing: 8) {
            checkBox
            OSBrandBadge(kind: OSBrand.detect(osName: config.osName, proto: config.proto))
                .help(config.osName ?? OSBrand.detect(osName: config.osName, proto: config.proto).label)
            identity
                .layoutPriority(1)
            statusView
                .frame(width: 48, alignment: .leading)
            ServerMetricsCluster(config: config, entry: monitorEntry)
            connectButton
        }
        .padding(.horizontal, 12)
        .frame(height: 54)
        .background(ServerRowStyles.background(picked: picked, selected: false, hovering: hovering))
        .overlay(alignment: .bottom) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
                .padding(.leading, 56)
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { onConnect() }
        .clickableCursor()
        .onHover(perform: onHoverChange)
        .contextMenu {
            Button("连接") { onConnect() }
            Button("编辑…") { onEdit() }
            Button(config.isFavorite ? "取消收藏" : "收藏") { onToggleFavorite() }
            Button("复制会话…") { onDuplicate() }
            Divider()
            Button("删除", role: .destructive) { onDelete() }
        }
        .help("双击连接；左侧勾选可批量操作；右键更多操作")
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Text(config.displayName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                    .lineLimit(1)
                if config.isFavorite {
                    Image(systemName: "star.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                }
            }
            // v0.28.124：原「表格」视图的端口与备注并入列表行，避免信息只存在于已删除的表格列
            HStack(spacing: 4) {
                Text(config.host.isEmpty ? "—" : "\(config.host):\(String(config.port))")
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    // 地址优先保留宽度，用户名/分组在窄窗口下先截断
                    .layoutPriority(1)
                Text("·").foregroundStyle(TermFlowPalette.textTertiary)
                Text(config.proto.label)
                    .foregroundStyle(TermFlowPalette.accent)
                Text("·").foregroundStyle(TermFlowPalette.textTertiary)
                Text(config.username.isEmpty ? "—" : config.username)
                    .foregroundStyle(TermFlowPalette.textSecondary)
                // 未分组的服务器也明确标注，避免与「分组名恰好为空」混淆
                Text("·").foregroundStyle(TermFlowPalette.textTertiary)
                Text(config.group.isEmpty ? "未分组" : config.group)
                    .foregroundStyle(config.group.isEmpty
                                     ? TermFlowPalette.textTertiary
                                     : TermFlowPalette.accent.opacity(0.85))
                if !config.note.isEmpty {
                    Text("·").foregroundStyle(TermFlowPalette.textTertiary)
                    Text(config.note)
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .layoutPriority(-1)
                }
            }
            .font(.system(size: 9.5))
            .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(config.note.isEmpty ? identitySummary : "\(identitySummary)\n备注：\(config.note)")
    }

    /// 窄窗口下用户名/分组会截断，悬停显示完整信息
    private var identitySummary: String {
        let address = config.host.isEmpty ? "—" : "\(config.host):\(String(config.port))"
        let group = config.group.isEmpty ? "未分组" : config.group
        return "\(address) · \(config.proto.label) · \(config.username.isEmpty ? "—" : config.username) · \(group)"
    }

    private var statusView: some View {
        ServerStatusPill(status: status)
    }

    private var checkBox: some View {
        Button(action: onTogglePick) {
            Image(systemName: picked ? "checkmark.square.fill" : "square")
                .font(.system(size: 13))
                .foregroundStyle(picked ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .frame(width: 24)
        .accessibilityLabel(picked ? "取消勾选批量连接" : "勾选加入批量连接")
        .help("勾选加入批量连接")
    }

    private var connectButton: some View {
        ServerConnectButton(action: onConnect, help: "连接「\(config.displayName)」")
            .frame(width: 38, alignment: .trailing)
    }
}
