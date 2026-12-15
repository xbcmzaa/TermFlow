import SwiftUI

// MARK: - VNC 显示与画质浮层（TF-VNC-UI-01）
//
// 与 RDP 显示面板同一套标题 / 分组 / 说明层级；所有状态都来自协议真实回读：
// 「用户选择值」「实际生效值」「请求中 / 失败原因」分开表达，绝不把未成功的设置显示成已生效。

struct VNCDisplaySettingsPanel: View {
    @ObservedObject var model: VNCWindowModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            resolutionSection
            Divider()
            screenSection
            Divider()
            scaleSection
            Divider()
            qualitySection
            Divider()
            performanceSection
        }
        .modifier(RemoteDesktopPopoverSurface(width: 340))
    }

    private var header: some View {
        RemoteDesktopPopoverHeader("显示与画质", systemImage: "display") {
            Text(model.resolutionText == "—" ? "等待分辨率" : model.resolutionText)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .help(model.resolutionText == "—"
                      ? "尚未拿到服务端 Framebuffer 尺寸"
                      : "远端实际分辨率（服务端回读，不是本地窗口尺寸）")
        }
    }

    // MARK: 远端分辨率

    private var resolutionSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            RemoteDesktopPopoverSectionTitle("远端分辨率") {
                Text(model.canAdjustRemoteResolution ? "可主动调整" : "由服务端决定")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }

            RemoteDesktopPopoverGroup {
                choiceRow("保持远端原始分辨率",
                          detail: "窗口缩放只做本地等比缩放",
                          selected: model.resolutionPolicy == .keepRemote,
                          enabled: true) {
                    model.setResolutionPolicy(.keepRemote)
                }

                ForEach(model.availableResolutions) { option in
                    choiceRow(option.title,
                              detail: option.detail,
                              selected: model.resolutionPolicy == .fixed(width: option.width,
                                                                         height: option.height),
                              enabled: model.canAdjustRemoteResolution) {
                        model.setResolutionPolicy(.fixed(width: option.width, height: option.height))
                    }
                }

                if let notice = model.resolutionRequestNotice {
                    Divider()
                    Label(notice, systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if model.availableResolutions.isEmpty {
                RemoteDesktopPopoverFooter(text: "尚无服务端尺寸信息：连接成功后会列出真实可用的尺寸。")
            }
            if !model.canAdjustRemoteResolution {
                RemoteDesktopPopoverFooter(
                    text: model.screenLayout.isMultiMonitor
                        ? "多屏布局下改写单屏尺寸会破坏服务端排列，因此不提供单屏尺寸调整。"
                        : "当前服务端未声明 ExtendedDesktopSize 能力，无法主动调整远端分辨率。")
            }
        }
    }

    // MARK: 显示器

    private var screenSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            RemoteDesktopPopoverSectionTitle("显示器") {
                Text(model.screenMenuTitle)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }

            RemoteDesktopPopoverGroup {
                choiceRow("整个桌面",
                          detail: "显示服务端完整 Framebuffer",
                          selected: model.selectedScreenID == nil,
                          enabled: true) {
                    model.selectScreen(nil)
                }

                if let reason = model.screenLayout.untrustedReason {
                    Divider()
                    Label("布局不可信：\(reason)", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("已按单一 Framebuffer 显示，不提供单屏切换")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                } else if model.screenLayout.isMultiMonitor {
                    Divider()
                    ForEach(Array(model.screenLayout.screens.enumerated()), id: \.element.id) { index, screen in
                        choiceRow("屏幕 \(index + 1)",
                                  detail: "\(screen.sizeText) · 位置 \(screen.positionText)",
                                  selected: model.selectedScreenID == screen.id,
                                  enabled: true) {
                            model.selectScreen(screen.id)
                        }
                    }
                    if model.screenLayout.hasGaps {
                        Text("服务端屏幕之间存在间隙，整屏查看时会出现黑区")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                } else {
                    Divider()
                    Text("服务端未声明多显示器布局")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
            }
        }
    }

    // MARK: 本地缩放

    private var scaleSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            RemoteDesktopPopoverSectionTitle("本地缩放")
            TermFlowStandardSegmentedPicker(
                segments: VNCDisplayScaleMode.allCases.map {
                    TermFlowSegment(item: $0.rawValue, title: $0.title)
                },
                selection: displayScaleBinding)
            RemoteDesktopPopoverFooter(text: "只改变画面在本窗口的适配方式，不修改远端分辨率。")
        }
    }

    private var displayScaleBinding: Binding<String> {
        Binding(get: { model.displayScaleMode },
                set: { model.setDisplayScaleMode($0) })
    }

    // MARK: 画质

    private var qualitySection: some View {
        VStack(alignment: .leading, spacing: 7) {
            RemoteDesktopPopoverSectionTitle("画质") {
                Text(model.qualityLabel)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            TermFlowStandardSegmentedPicker(
                segments: Self.qualityOptions.map {
                    TermFlowSegment(item: $0.id, title: $0.title)
                },
                selection: qualityBinding)
            RemoteDesktopPopoverFooter(text: "切换画质会重新连接以应用编码配置；像素格式与压缩参数随档位一起生效。")
        }
    }

    private var qualityBinding: Binding<String> {
        Binding(get: { model.quality },
                set: { model.setQuality($0) })
    }

    private static let qualityOptions: [(id: String, title: String)] = [
        ("high", "高质量"), ("balanced", "均衡"), ("low", "低带宽")
    ]

    // MARK: 性能信息

    private var performanceSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            RemoteDesktopPopoverGroup {
                RemoteDesktopPopoverControlRow("显示性能信息", systemImage: "speedometer") {
                    // 复选框样式：与 TermFlow 各面板开关一致（系统 switch 在离屏渲染下不可栅格化）
                    Button {
                        model.isPerformancePanelVisible.toggle()
                    } label: {
                        Image(systemName: model.isPerformancePanelVisible
                              ? "checkmark.square.fill" : "square")
                            .font(.system(size: 13))
                            .foregroundStyle(model.isPerformancePanelVisible
                                             ? TermFlowPalette.accent
                                             : TermFlowPalette.textTertiary)
                            .frame(minWidth: 18, minHeight: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .clickableCursor()
                    .help(model.isPerformancePanelVisible ? "隐藏性能信息面板" : "显示性能信息面板")
                    .accessibilityLabel("显示性能信息")
                }
            }
            RemoteDesktopPopoverFooter(text: "性能面板只展示真实采集到的指标；RFB 没有 RTT 通道等不可测项会明确标注。")
        }
    }

    // MARK: 选择行

    private func choiceRow(_ title: String, detail: String?, selected: Bool, enabled: Bool,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 10))
                    .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 11))
                        .foregroundStyle(enabled ? TermFlowPalette.textPrimary
                                                 : TermFlowPalette.textTertiary)
                    if let detail {
                        Text(detail)
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
                Spacer(minLength: 6)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .clickableCursor()
    }
}

// MARK: - VNC 文件传输浮层（SFTP 备用连接）
//
// VNC（RFB）本身没有标准文件传输通道：文件实际经过用户显式关联的 SSH/SFTP 会话，
// 这里只负责显示关联状态与提供入口，不伪装成 VNC 原生能力。

struct VNCFileTransferPanel: View {
    @ObservedObject var model: VNCWindowModel
    /// 打开关联配置的文件工作区
    var onOpenFallback: ((UUID) -> Void)? = nil

    private var resolution: VNCFallbackResolver.Resolution { model.fileFallbackResolution }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RemoteDesktopPopoverHeader("文件传输", systemImage: "folder.badge.gearshape") {
                statusBadge
            }

            RemoteDesktopPopoverSectionTitle("当前关联")
            RemoteDesktopPopoverGroup {
                if let session = resolution.session {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: "externaldrive.connected.to.line.below")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.accent)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(session.displayName)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                                .lineLimit(1)
                            Text("\(session.host):\(String(session.port == 0 ? 22 : session.port))")
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                        Spacer(minLength: 6)
                    }
                    Button {
                        onOpenFallback?(session.id)
                    } label: {
                        Label("打开文件传输", systemImage: "arrow.up.forward.app")
                            .font(.system(size: 11, weight: .medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                    .clickableCursor()
                    .disabled(onOpenFallback == nil)
                    .help("在新窗口打开该 SSH/SFTP 会话的文件传输")
                } else if resolution.brokenLink {
                    Label("已关联的 SSH/SFTP 配置不存在", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                    RemoteDesktopPopoverFooter(text: "配置可能已被删除；请重新选择一台可用的 SSH/SFTP 服务器。")
                } else {
                    RemoteDesktopPopoverEmptyState(
                        title: "未关联 SSH/SFTP",
                        systemImage: "link.badge.plus",
                        message: "VNC 协议没有文件通道；选择下方一台服务器即可经 SSH/SFTP 传文件。")
                }
            }

            RemoteDesktopPopoverSectionTitle("选择 SSH/SFTP 配置") {
                Text("\(model.linkableFallbackSessions.count) 个可用")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            RemoteDesktopPopoverGroup {
                if model.linkableFallbackSessions.isEmpty {
                    Text("没有可用的 SSH/SFTP 配置")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                } else {
                    ForEach(model.linkableFallbackSessions) { session in
                        choiceRow(session)
                    }
                }
            }

            if model.fileFallbackSessionID != nil {
                Button {
                    model.linkFileFallbackSession(nil)
                } label: {
                    Label("取消关联", systemImage: "link.badge.minus")
                        .font(.system(size: 11))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .clickableCursor()
            }

            RemoteDesktopPopoverFooter(
                text: "文件经关联的 SSH/SFTP 通道传输，不经过 VNC 连接；目标机需同时开启 SSH/SFTP。")
        }
        .modifier(RemoteDesktopPopoverSurface(width: 340))
    }

    private var statusBadge: some View {
        let text: String
        let color: Color
        switch resolution {
        case _ where resolution.session != nil:
            text = "已关联"; color = TermFlowPalette.statusOK
        case _ where resolution.brokenLink:
            text = "关联失效"; color = TermFlowPalette.statusWarn
        default:
            text = "未关联"; color = TermFlowPalette.textTertiary
        }
        return Text(text)
            .font(.system(size: 10, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.16)))
    }

    private func choiceRow(_ session: SessionConfig) -> some View {
        let selected = session.id == model.fileFallbackSessionID
        return Button {
            model.linkFileFallbackSession(session.id)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 10))
                    .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textTertiary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(session.displayName)
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                        .lineLimit(1)
                    Text("\(session.host):\(String(session.port == 0 ? 22 : session.port))")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                Spacer(minLength: 6)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }
}
