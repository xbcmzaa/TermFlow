import SwiftUI

// MARK: - 服务器工作台：卡片视图（v0.28.119 Phase 3）
//
// 只消费 ServerHubView 已处理好的数据（displayList、selectedIDs、状态口径），
// 不在卡片内部重复实现搜索/筛选/排序/状态判定/监控新鲜度规则。
// 卡片自身只持有悬停视觉状态，不持有任何选择或业务状态。

struct ServerHubCard: View {
    let config: SessionConfig
    let isLive: Bool
    let reachable: Bool?
    let monitorEntry: MonitorEntry?
    let picked: Bool

    var onTogglePick: () -> Void
    var onConnect: () -> Void
    var onEdit: () -> Void
    var onDuplicate: () -> Void
    var onDelete: () -> Void
    var onToggleFavorite: () -> Void

    @State private var hovering = false

    private var status: ServerRuntimeStatus {
        ServerRuntimeStatus.resolve(config: config, isLive: isLive, reachable: reachable)
    }

    /// 实时数据是否存在，复用列表同一套新鲜度判定
    private var hasLiveMetrics: Bool {
        guard let monitorEntry else { return false }
        return ServerLiveMetrics.liveValues(for: monitorEntry) != nil
    }

    private var brand: OSBrand {
        OSBrand.detect(osName: config.osName, proto: config.proto)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            identityRow
            addressRow
            HStack(spacing: 6) {
                ServerStatusPill(status: status)
                Spacer(minLength: 0)
                if config.isFavorite {
                    Label("收藏", systemImage: "star.fill")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                        .help("已收藏（始终置顶）")
                }
            }
            if !config.note.isEmpty {
                Text(config.note)
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .help("备注：\(config.note)")
            }
            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(height: 1)
            metricsBlock
            actionRow
        }
        .padding(12)
        .frame(minWidth: 264, maxWidth: .infinity, minHeight: 172, alignment: .topLeading)
        .background(cardBackground)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .onHover { hovering = $0 }
        .clickableCursor()
        .contextMenu {
            Button("连接") { onConnect() }
            Button("编辑…") { onEdit() }
            Button(config.isFavorite ? "取消收藏" : "收藏") { onToggleFavorite() }
            Button("复制会话…") { onDuplicate() }
            Divider()
            Button("删除", role: .destructive) { onDelete() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(config.displayName)，\(status.text)")
    }

    // MARK: 身份

    private var identityRow: some View {
        HStack(spacing: 7) {
            checkBox
            OSBrandBadge(kind: brand)
                .help(config.osName ?? brand.label)
            Text(config.displayName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .lineLimit(1)
                .help(config.displayName)
            Spacer(minLength: 4)
            moreMenu
        }
    }

    private var addressRow: some View {
        VStack(alignment: .leading, spacing: 3) {
            // 端口按原始数字显示（Text 直接插值 Int 会带千分位，如 3,389）
            Text(config.host.isEmpty ? "—" : "\(config.host):\(String(config.port))")
                .font(.system(size: 10.5))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .lineLimit(1)
                .help(config.host.isEmpty ? "无地址" : "\(config.host):\(String(config.port))")
            HStack(spacing: 5) {
                Text(config.proto.label)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(TermFlowPalette.accent.opacity(0.10)))
                Text(config.username.isEmpty ? "—" : config.username)
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                Text("·")
                    .font(.system(size: 9.5))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                // 未分组也要显式显示，避免看起来像缺少信息
                Text(config.group.isEmpty ? "未分组" : config.group)
                    .font(.system(size: 9.5))
                    .foregroundStyle(config.group.isEmpty
                                     ? TermFlowPalette.textTertiary
                                     : TermFlowPalette.accent.opacity(0.85))
                    .lineLimit(1)
            }
        }
    }

    // MARK: 指标

    @ViewBuilder
    private var metricsBlock: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let monitorEntry {
                ServerLiveMetrics(entry: monitorEntry, config: config)
            } else {
                ServerSpecMetrics(config: config)
            }
        }
    }

    /// 数据语义说明与连接操作同排：无实时数据时显示操作系统，未知则明确写「未知」
    private var actionRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 9))
                Text(osText)
                    .font(.system(size: 9.5))
                    .lineLimit(1)
            }
            .foregroundStyle(TermFlowPalette.textTertiary)
            .help(hasLiveMetrics ? "实时数据（按新鲜度判定）" : "操作系统")
            Spacer(minLength: 6)
            ServerConnectButton(action: onConnect,
                                help: "连接「\(config.displayName)」，已打开则切到已有标签")
        }
    }

    private var osText: String {
        let name = config.osName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "未知" : name
    }

    // MARK: 控件

    private var checkBox: some View {
        Button(action: onTogglePick) {
            Image(systemName: picked ? "checkmark.square.fill" : "square")
                .font(.system(size: 12))
                .foregroundStyle(picked ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .accessibilityLabel(picked ? "取消勾选批量操作" : "勾选加入批量操作")
        .help("勾选加入批量操作（跨筛选保留）")
    }

    private var moreMenu: some View {
        Menu {
            Button("编辑…") { onEdit() }
            Button(config.isFavorite ? "取消收藏" : "收藏") { onToggleFavorite() }
            Button("复制会话…") { onDuplicate() }
            Divider()
            Button("删除", role: .destructive) { onDelete() }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("更多操作")
    }

    private var cardBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        // 选中效果只由左侧勾选触发（picked），悬停仅提升描边
        let border: Color = picked
            ? TermFlowPalette.accent.opacity(0.9)
            : (hovering ? TermFlowPalette.textTertiary.opacity(0.35) : TermFlowPalette.divider)
        return shape
            .fill(picked ? TermFlowPalette.accent.opacity(0.08) : TermFlowPalette.cardBackground)
            .overlay(shape.stroke(border, lineWidth: picked ? 1.5 : 1))
            .shadow(color: .black.opacity(hovering ? 0.10 : 0), radius: 6, y: 2)
    }
}
