import Testing
import SwiftUI
import AppKit
@testable import TermFlow

/// UI 一致性审计 · 离屏渲染证据。
///
/// 输出目录：`docs/audit/assets/ui-audit/`（可用环境变量 `TF_UI_AUDIT_TAG` 覆盖子目录）。
/// 仅产出截图，不改变任何业务语义。
@Suite(.serialized)
@MainActor
struct UIAuditSnapshotTests {

    private static var windowKeepAlive: [NSWindow] = []

    private static var outputDir: URL {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("docs/audit/assets/ui-audit", isDirectory: true)
        let tag = ProcessInfo.processInfo.environment["TF_UI_AUDIT_TAG"] ?? "final"
        return root.appendingPathComponent(tag, isDirectory: true)
    }

    @Test("设置页 · 终端外观（现行筛选条与玻璃分段页签）")
    func renderTerminalAppearance() throws {
        #if DEBUG
        SettingsView.debugInitialSection = .terminal
        SettingsView.debugInitialTerminalTab = .appearance
        #endif
        defer {
            #if DEBUG
            SettingsView.debugInitialSection = nil
            SettingsView.debugInitialTerminalTab = nil
            #endif
        }
        try renderBoth(SettingsView(),
                       size: CGSize(width: 1040, height: 1700),
                       name: "settings-terminal-appearance")
    }

    @Test("设置页 · 应用（通用）分组")
    func renderGeneral() throws {
        #if DEBUG
        SettingsView.debugInitialSection = .general
        SettingsView.debugInitialTerminalTab = nil
        #endif
        defer {
            #if DEBUG
            SettingsView.debugInitialSection = nil
            #endif
        }
        try renderBoth(SettingsView(),
                       size: CGSize(width: 1040, height: 820),
                       name: "settings-general")
    }

    @Test("分段控件 · 窄宽度长文案（修复后：按内容测量）")
    func renderNarrowSegmented() throws {
        try renderBoth(SegmentedGallery(width: 300),
                       size: CGSize(width: 360, height: 280),
                       name: "segmented-narrow")
        try renderBoth(SegmentedGallery(width: 220),
                       size: CGSize(width: 280, height: 280),
                       name: "segmented-compact")
    }

    @Test("分段控件 · 旧几何 vs 新几何（SSH 密钥 窄栏）")
    func renderLegacyVersusFixed() throws {
        try renderBoth(LegacySegmentedDemo(width: 272),
                       size: CGSize(width: 320, height: 120),
                       name: "segmented-before")
        try renderBoth(SegmentedGallery.SamplePicker(width: 272),
                       size: CGSize(width: 320, height: 120),
                       name: "segmented-after")
    }

    @Test("分段控件 · 垂直 ScrollView 内布局（已知限制复现）")
    func renderSegmentedInsideScrollView() throws {
        try renderBoth(SegmentedInScrollView(),
                       size: CGSize(width: 420, height: 360),
                       name: "segmented-in-scrollview")
    }

    @Test("RDP 工具栏 · 宽/窄窗口真实渲染")
    func renderRDPToolbar() throws {
        _ = NSApplication.shared
        let appState = try makeIsolatedAppState()
        // IPv6 字面量：验证身份区在长地址下不会无限撑宽
        let rdp = makeConnectedRDPSession(host: "2001:db8:85a3::8a2e:370:7334",
                                          size: CGSize(width: 3840, height: 2160))
        defer { rdp.close() }

        for width in [1200.0, 900.0, 760.0, 620.0, 560.0] {
            try renderBoth(RDPWorkspaceView(session: rdp).environmentObject(appState),
                           size: CGSize(width: width, height: 220),
                           name: "rdp-toolbar-\(Int(width))")
        }
    }

    @Test("RDP 身份区 · IPv4 常规与 IPv6 超长（IP/分辨率间距）")
    func renderRDPIdentitySpacing() throws {
        _ = NSApplication.shared
        let appState = try makeIsolatedAppState()
        let cases: [(name: String, host: String, width: CGFloat)] = [
            ("ipv4-1200", "192.168.100.100", 1200),
            ("ipv4-760", "192.168.100.100", 760),
            ("ipv6-1200", "2001:db8:85a3::8a2e:370:7334", 1200),
            ("ipv6-900", "2001:db8:85a3::8a2e:370:7334", 900),
            ("ipv6-620", "2001:db8:85a3::8a2e:370:7334", 620)
        ]
        for item in cases {
            let rdp = makeConnectedRDPSession(host: item.host,
                                              size: CGSize(width: 3020, height: 1748))
            try renderBoth(RDPWorkspaceView(session: rdp).environmentObject(appState),
                           size: CGSize(width: item.width, height: 60),
                           name: "rdp-identity-\(item.name)")
            rdp.close()
        }
    }

    @Test("VNC 工具栏 · 与 RDP 同尺寸并排对照（宽 / 紧凑 / 窄）")
    func renderVNCToolbar() throws {
        _ = NSApplication.shared
        let model = makeVNCModel(host: "192.168.100.20", environment: "desktop.windows")
        // 已连接态的真实展示数据（无 VNC 服务端时用等价状态离屏渲染）
        let connected = VNCToolbarPresentation(
            status: .connected,
            endpoint: "192.168.100.20:5900",
            resolutionText: "3840×2160",
            platformSymbol: "pc",
            platformHelp: "目标系统：Windows 桌面",
            environmentTitle: "Windows 桌面",
            environmentHelp: "桌面环境决定可见动作集合",
            fileLink: .linked(name: "文件服务器", endpoint: "10.0.0.8:22"),
            isPerformancePanelVisible: false,
            canTakeScreenshot: true)

        // 与 RDP 用例相同的窗口尺寸与主题，便于并排对比
        for width in [1200.0, 900.0, 760.0, 620.0, 560.0] {
            try renderBoth(
                VStack(spacing: 0) {
                    VNCQuickActionsBar(model: model, presentationOverride: connected)
                    Color.black
                },
                size: CGSize(width: width, height: 220),
                name: "vnc-toolbar-\(Int(width))")
        }
    }

    @Test("VNC 工具栏 · 连接中 / 失败 / 已断开")
    func renderVNCToolbarStates() throws {
        _ = NSApplication.shared
        let model = makeVNCModel(host: "vnc-lab.local", environment: "desktop.linux")
        let states: [(name: String, status: VNCToolbarPresentation.Status)] = [
            ("connecting", .connecting(stage: "RFB 握手与认证")),
            ("failed", .failed("Authentication failed")),
            ("disconnected", .disconnected)
        ]
        for state in states {
            var presentation = VNCToolbarPresentation()
            presentation.status = state.status
            presentation.endpoint = "vnc-lab.local:5900"
            presentation.platformSymbol = "terminal"
            presentation.environmentTitle = "Linux 桌面"
            try renderBoth(
                VStack(spacing: 0) {
                    VNCQuickActionsBar(model: model, presentationOverride: presentation)
                    Color.black
                },
                size: CGSize(width: 900, height: 120),
                name: "vnc-toolbar-\(state.name)")
        }
    }

    @Test("VNC 浮层 · 显示与画质 / 文件传输")
    func renderVNCPanels() throws {
        _ = NSApplication.shared
        let model = makeVNCModel(host: "192.168.100.20", environment: "desktop.windows")
        // 浮层是内容驱动尺寸：按 fittingSize 渲染，避免固定高度裁剪造成误判
        try renderFitted(VNCDisplaySettingsPanel(model: model),
                         width: 340, name: "vnc-display-panel")
        try renderFitted(VNCFileTransferPanel(model: model),
                         width: 340, name: "vnc-file-panel")
    }

    @Test("VNC 独立窗口顶部条 / 性能面板")
    func renderVNCChrome() throws {
        _ = NSApplication.shared

        // 独立窗口顶部条：38pt 隐藏标题栏规范（深浅色）
        try renderBoth(VStack(spacing: 0) {
            VNCDetachedHeader(title: "研发测试机 · Windows 11")
            Color.black
        }, size: CGSize(width: 900, height: 140), name: "vnc-detached-header")

        // 性能面板：基础视图（真实采集指标，未连接时显示采样占位）
        let model = makeVNCModel(host: "192.168.100.20", environment: "desktop.windows")
        try renderFitted(VNCPerformancePanel(model: model), width: 264,
                         name: "vnc-performance-panel")
    }

    private func makeVNCModel(host: String, environment: String) -> VNCWindowModel {
        var config = SessionConfig()
        config.proto = .vnc
        config.host = host
        config.port = 5900
        config.protoSettings.commandEnvironment = environment
        return VNCWindowModel(config: config, password: "")
    }

    @Test("弹出层操作按钮 · 原生 bordered(small) 与页面按钮基准实测")
    func renderPopoverActionButtonBaseline() throws {
        try renderBoth(PopoverActionButtonGallery(),
                       size: CGSize(width: 580, height: 400),
                       name: "popover-action-buttons")
    }

    @Test("RDP 共享文件夹弹层头部 · 修复前 / 修复后")
    func renderDrivePanelHeader() throws {
        try renderBoth(DrivePanelHeaderDemo(usesPageButton: false),
                       size: CGSize(width: 372, height: 132),
                       name: "rdp-drive-header-before")
        try renderBoth(DrivePanelHeaderDemo(usesPageButton: true),
                       size: CGSize(width: 372, height: 132),
                       name: "rdp-drive-header-after")
    }

    private func makeConnectedRDPSession(host: String, size: CGSize) -> RDPNativeSession {
        var config = SessionConfig()
        config.proto = .rdp
        config.host = host
        config.port = 3389
        let rdp = RDPNativeSession(config: config, username: "Administrator", domain: nil,
                                   password: "", fingerprint: nil,
                                   initialSize: size, deferredStart: true)
        rdp.engine.handleState(0, lastError: 0)
        rdp.engine.handleState(4, lastError: 0)
        rdp.engine.handleResize(Int32(size.width), Int32(size.height))
        rdp.engine.handleState(1, lastError: 0)
        return rdp
    }

    private func makeIsolatedAppState() throws -> AppState {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("termflow-ui-audit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try #require(try? AppDatabase.openDatabase(at: dir.appendingPathComponent("audit.sqlite").path))
        return AppState(store: SessionStore(database: db))
    }

    // MARK: - 渲染

    private func renderBoth<V: View>(_ view: V, size: CGSize, name: String) throws {
        let light = try #require(renderPNG(view, size: size, scheme: .light), "浅色渲染失败")
        let dark = try #require(renderPNG(view, size: size, scheme: .dark), "深色渲染失败")
        #expect(light.count > 3_000)
        #expect(dark.count > 3_000)
        try FileManager.default.createDirectory(at: Self.outputDir, withIntermediateDirectories: true)
        try light.write(to: Self.outputDir.appendingPathComponent("\(name)-light.png"))
        try dark.write(to: Self.outputDir.appendingPathComponent("\(name)-dark.png"))
    }

    /// 内容驱动尺寸的视图（浮层）：按 NSHostingView.fittingSize 渲染，避免固定高度裁剪。
    private func renderFitted<V: View>(_ view: V, width: CGFloat, name: String) throws {
        let light = try #require(renderFittedPNG(view, width: width, scheme: .light), "浅色渲染失败")
        let dark = try #require(renderFittedPNG(view, width: width, scheme: .dark), "深色渲染失败")
        #expect(light.count > 3_000)
        #expect(dark.count > 3_000)
        try FileManager.default.createDirectory(at: Self.outputDir, withIntermediateDirectories: true)
        try light.write(to: Self.outputDir.appendingPathComponent("\(name)-light.png"))
        try dark.write(to: Self.outputDir.appendingPathComponent("\(name)-dark.png"))
    }

    private func renderFittedPNG<V: View>(_ view: V, width: CGFloat, scheme: ColorScheme) -> Data? {
        _ = NSApplication.shared
        #if DEBUG
        let savedOverride = TerminalSettings.debugAppearanceOverride
        TerminalSettings.debugAppearanceOverride = scheme == .dark ? "dark" : "light"
        defer { TerminalSettings.debugAppearanceOverride = savedOverride }
        #endif
        // 浮层是内容驱动尺寸：ImageRenderer 按自然高度一次栅格化（真实窗口路径会只截到部分区域）；
        // 因此浮层内不放 AppKit 支持的控件（开关用复选框样式，纯 SwiftUI 绘制）。
        let renderer = ImageRenderer(content: view
            .frame(width: width)
            .environment(\.colorScheme, scheme))
        renderer.scale = 2
        renderer.proposedSize = ProposedViewSize(width: width, height: nil)
        guard let image = renderer.nsImage,
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff) else { return nil }
        return rep.representation(using: .png, properties: [:])
    }

    private func renderPNG<V: View>(_ view: V, size: CGSize, scheme: ColorScheme) -> Data? {
        _ = NSApplication.shared
        #if DEBUG
        let savedOverride = TerminalSettings.debugAppearanceOverride
        TerminalSettings.debugAppearanceOverride = scheme == .dark ? "dark" : "light"
        defer { TerminalSettings.debugAppearanceOverride = savedOverride }
        #endif
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(
            rootView: view
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, scheme)
        )
        window.contentView = hosting
        window.setFrame(NSRect(origin: .zero, size: size), display: true)
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.6))

        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                         pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        Self.windowKeepAlive.append(window)
        return rep.representation(using: .png, properties: [:])
    }
}

// MARK: - 窄栏分段控件

private struct SegmentedGallery: View {
    let width: CGFloat
    @State private var selection = Sample.keys

    enum Sample: String, CaseIterable, Hashable {
        case keys = "SSH 密钥"
        case identities = "身份"
        case certificates = "证书"
        case credentials = "凭据"
    }

    /// 只含一个标准分段控件，供对比新旧几何。
    struct SamplePicker: View {
        let width: CGFloat
        @State private var selection = Sample.keys
        var body: some View {
            TermFlowSegmentedPicker(
                items: Sample.allCases,
                selection: $selection,
                title: { $0.rawValue },
                icon: { _ in "key.fill" }
            )
            .frame(width: width)
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(TermFlowPalette.windowBackground)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("标准（宽 \(Int(width))pt）")
                .font(.system(size: 11))
                .foregroundStyle(TermFlowPalette.textSecondary)
            TermFlowSegmentedPicker(
                items: Sample.allCases,
                selection: $selection,
                title: { $0.rawValue },
                icon: { _ in "key.fill" }
            )
            .frame(width: width)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(TermFlowPalette.windowBackground)
    }
}

/// 旧几何模拟：等宽分段 + 选中块固定内缩 2.5pt，不测量内容。
/// 窄栏下长文案会超出选中块并与相邻分段重叠（修复前的形态）。
private struct LegacySegmentedDemo: View {
    let width: CGFloat
    private let selected = 1
    private let items = ["身份", "SSH 密钥", "证书", "凭据"]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, title in
                HStack(spacing: 5) {
                    Image(systemName: "key.fill")
                        .font(.system(size: 12, weight: .medium))
                    Text(title)
                        .font(.system(size: 12, weight: index == selected ? .semibold : .regular))
                        .lineLimit(1)
                }
                .foregroundStyle(index == selected ? TermFlowPalette.textPrimary
                                                   : TermFlowPalette.textSecondary)
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background {
                    if index == selected {
                        RoundedRectangle(cornerRadius: 8)
                            .fill(TermFlowPalette.segmentSelected)
                            .padding(.horizontal, 2.5)
                    }
                }
            }
        }
        .padding(2)
        .frame(width: width)
        .background(Capsule().fill(TermFlowPalette.segmentTrack))
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(TermFlowPalette.windowBackground)
    }
}

// MARK: - 垂直 ScrollView 复现

private struct SegmentedInScrollView: View {
    @State private var selection = 0
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("TOP：分段控件上方的兄弟视图")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                TermFlowSegmentedPicker(
                    items: [0, 1, 2],
                    selection: $selection,
                    title: { ["全部", "深色", "浅色"][$0] },
                    icon: { _ in "circle.grid.2x2" }
                )
                Text("BOTTOM：分段控件下方的兄弟视图")
                    .font(.system(size: 12))
                    .foregroundStyle(TermFlowPalette.textPrimary)
            }
            .padding(16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(TermFlowPalette.windowBackground)
    }
}

// MARK: - 弹层操作按钮基准（原生 bordered vs 页面按钮）

private struct ButtonSizePreferenceKey: PreferenceKey {
    static let defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}

/// 把按钮的实测尺寸标在右侧，用像素级数字支撑「上下内边距不一致」的结论。
private struct MeasuredButtonRow<Content: View>: View {
    let caption: String
    private let content: Content
    @State private var size: CGSize = .zero

    init(_ caption: String, @ViewBuilder content: () -> Content) {
        self.caption = caption
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(caption)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: 214, alignment: .leading)
            content
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: ButtonSizePreferenceKey.self,
                                               value: proxy.size)
                    }
                )
            Spacer(minLength: 6)
            Text(size == .zero ? "…" : String(format: "%.1f×%.1f", size.width, size.height))
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textTertiary)
        }
        .onPreferenceChange(ButtonSizePreferenceKey.self) { size = $0 }
    }
}

private struct PopoverActionButtonGallery: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("修复前：原生 bordered / borderedProminent + controlSize(.small)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            MeasuredButtonRow("旧 · 标准（.bordered .small）") {
                Button("添加文件夹") {}
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            MeasuredButtonRow("旧 · 带图标（.bordered .small）") {
                Button {} label: {
                    Label("添加文件夹", systemImage: "folder.badge.plus")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            MeasuredButtonRow("旧 · 主按钮（.borderedProminent）") {
                Button("重新连接") {}
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
            MeasuredButtonRow("旧 · 禁用（.bordered .small）") {
                Button("应用") {}
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(true)
            }

            Divider().overlay(TermFlowPalette.divider)
                .padding(.vertical, 2)

            Text("修复后：页面按钮基准（TermFlowControlTokens.pageButton*）")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)

            MeasuredButtonRow("新 · 标准（TermFlowPageButtonStyle）") {
                Button("添加文件夹") {}
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
            }
            MeasuredButtonRow("新 · 带图标（TermFlowSecondaryButton）") {
                TermFlowSecondaryButton("添加文件夹", systemImage: "folder.badge.plus") {}
            }
            MeasuredButtonRow("新 · 主按钮（TermFlowPrimaryButton）") {
                TermFlowPrimaryButton("重新连接") {}
            }
            MeasuredButtonRow("新 · 禁用（TermFlowPageButtonStyle）") {
                Button("应用") {}
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .disabled(true)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(TermFlowPalette.windowBackground)
    }
}

/// 复刻 RDP 共享文件夹弹层头部（`RDPPopoverSurface` 340pt + 16pt 内边距 + 标题行），
/// 用于对比「添加文件夹」修复前后的高度基准；上下两种状态都直接使用真实控件。
private struct DrivePanelHeaderDemo: View {
    let usesPageButton: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(TermFlowPalette.accent)
                    .frame(width: 18, alignment: .leading)
                Text("共享文件夹 (RDPDR)")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Spacer(minLength: 8)
                if usesPageButton {
                    TermFlowSecondaryButton("添加文件夹", systemImage: "folder.badge.plus") {}
                } else {
                    Button {} label: {
                        Label("添加文件夹", systemImage: "folder.badge.plus")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            Divider().overlay(TermFlowPalette.divider)
            Text(usesPageButton
                 ? "修复后：29pt 高 / 13pt 字 / 左右 11pt / 7.5 圆角 / 图标间距 5.5"
                 : "修复前：原生 bordered + small，视觉高度约 20pt，上下内边距明显更窄")
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textSecondary)
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
        .background(TermFlowPalette.windowBackground)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
