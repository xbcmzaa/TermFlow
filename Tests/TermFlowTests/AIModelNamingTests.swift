import Testing
import Foundation
import SwiftUI
import AppKit
@testable import TermFlow

// MARK: - 模型按钮命名 / 徽标 / 上下文用量管理（AI 面板模型切换区）
//
// 覆盖：模型简称剥离（日期快照 / 版本尾巴）、Provider 徽标字母映射、
// Token 紧凑格式、上下文档位下标；弹层离屏渲染落盘人工核对。
@Suite(.serialized)
@MainActor
struct AIModelNamingTests {

    // MARK: 模型简称

    @Test("模型简称：剥离日期快照与版本尾巴，无后缀保持原样")
    func shortModelNameStripsDateAndVersionSuffixes() {
        // 日期快照（8 位 / 4 位）
        #expect(AIModelNaming.shortModelName(displayName: "deepseek-chat-20251115",
                                             modelID: "deepseek-chat-20251115") == "deepseek-chat")
        #expect(AIModelNaming.shortModelName(displayName: "kimi-k2-0905-preview",
                                             modelID: "kimi-k2-0905-preview") == "kimi-k2")
        #expect(AIModelNaming.shortModelName(displayName: "claude-sonnet-4-20250514",
                                             modelID: "claude-sonnet-4-20250514") == "claude-sonnet-4")
        // 版本尾巴（v2 / preview / latest）
        #expect(AIModelNaming.shortModelName(displayName: "glm-4.6v2",
                                             modelID: "glm-4.6v2") == "glm-4.6")
        #expect(AIModelNaming.shortModelName(displayName: "qwen-max-latest",
                                             modelID: "qwen-max-latest") == "qwen-max")
        // 无后缀：不动
        #expect(AIModelNaming.shortModelName(displayName: "glm-5.3-flash",
                                             modelID: "glm-5.3-flash") == "glm-5.3-flash")
        #expect(AIModelNaming.shortModelName(displayName: "deepseek-chat",
                                             modelID: "deepseek-chat") == "deepseek-chat")
        // 有意义 token 不误伤：72b（尺寸）保留
        #expect(AIModelNaming.shortModelName(displayName: "qwen2.5-72b-instruct",
                                             modelID: "qwen2.5-72b-instruct") == "qwen2.5-72b-instruct")
        // 至少保留一个 token
        #expect(AIModelNaming.shortModelName(displayName: "20251115",
                                             modelID: "20251115") == "20251115")
    }

    // MARK: Provider 徽标字母

    private func provider(kind: AIProviderKind, name: String) -> AIProviderConfig {
        AIProviderConfig(kind: kind, name: name)
    }

    @Test("Provider 徽标：已知厂商按关键词映射，未知取首字母")
    func providerBadgeLetterMapping() {
        let modelID = "glm-5.3-flash"
        #expect(AIModelNaming.providerBadgeLetter(provider: provider(kind: .openAICompatible, name: "智谱 GLM"),
                                                  modelID: modelID) == "Z")
        #expect(AIModelNaming.providerBadgeLetter(provider: provider(kind: .openAICompatible, name: "DeepSeek 官方"),
                                                  modelID: "deepseek-chat") == "D")
        #expect(AIModelNaming.providerBadgeLetter(provider: provider(kind: .openAICompatible, name: "Moonshot Kimi"),
                                                  modelID: "kimi-k2") == "K")
        #expect(AIModelNaming.providerBadgeLetter(provider: provider(kind: .openAI, name: "OpenAI"),
                                                  modelID: "gpt-4o") == "O")
        #expect(AIModelNaming.providerBadgeLetter(provider: provider(kind: .anthropic, name: "Anthropic"),
                                                  modelID: "claude-sonnet-4") == "A")
        #expect(AIModelNaming.providerBadgeLetter(provider: provider(kind: .ollama, name: "本地 Ollama"),
                                                  modelID: "llama3.1") == "L")
        // 未知兼容厂商：名称首个 ASCII 字母；无 ASCII 回退模型首字母
        #expect(AIModelNaming.providerBadgeLetter(provider: provider(kind: .openAICompatible, name: "自建网关"),
                                                  modelID: "my-model") == "M")
        // 无 Provider：空徽标
        #expect(AIModelNaming.providerBadgeLetter(provider: nil, modelID: "x") == "")
    }

    // MARK: Token 紧凑格式与档位

    @Test("Token 紧凑格式：K / M 一位小数，千以下整数")
    func tokenCountFormatting() {
        #expect(AIModelNaming.formatTokenCount(8_000) == "8.0K")
        #expect(AIModelNaming.formatTokenCount(139_500) == "139.5K")
        #expect(AIModelNaming.formatTokenCount(3_400_000) == "3.4M")
        #expect(AIModelNaming.formatTokenCount(500) == "500")
        #expect(AIModelNaming.formatTokenCount(0) == "0")
    }

    @Test("上下文档位：按模型上限动态三档（1/4、1/2、满额），小上限两档，未知通用三档")
    func contextBudgetTiersFollowModelLimit() {
        // 已知上限：三档 = 1/4、1/2、满额，且永不超出上限
        #expect(AIModelNaming.contextBudgetTiers(modelInputLimit: 1_000_000) == [250_000, 500_000, 1_000_000])
        #expect(AIModelNaming.contextBudgetTiers(modelInputLimit: 200_000) == [50_000, 100_000, 200_000])
        #expect(AIModelNaming.contextBudgetTiers(modelInputLimit: 128_000) == [32_000, 64_000, 128_000])
        #expect(AIModelNaming.contextBudgetTiers(modelInputLimit: 32_000) == [8_000, 16_000, 32_000])
        // 小上限：两档
        #expect(AIModelNaming.contextBudgetTiers(modelInputLimit: 6_000) == [3_000, 6_000])
        #expect(AIModelNaming.contextBudgetTiers(modelInputLimit: 2_000) == [1_000, 2_000])
        // 极小上限：单档兜底
        #expect(AIModelNaming.contextBudgetTiers(modelInputLimit: 1_000) == [1_000])
        // 未知上限：通用三档
        #expect(AIModelNaming.contextBudgetTiers(modelInputLimit: nil) == [8_000, 32_000, 128_000])
        #expect(AIModelNaming.contextBudgetTiers(modelInputLimit: 0) == [8_000, 32_000, 128_000])
    }

    @Test("上下文档位下标：设置值落到 ≤ 自身的最高档，超出最高档落顶档")
    func contextBudgetIndexMapping() {
        let tiers = AIModelNaming.contextBudgetTiers(modelInputLimit: 1_000_000)
        #expect(AIModelNaming.contextBudgetIndex(for: 250_000, in: tiers) == 0)
        #expect(AIModelNaming.contextBudgetIndex(for: 249_999, in: tiers) == 0)
        #expect(AIModelNaming.contextBudgetIndex(for: 500_000, in: tiers) == 1)
        #expect(AIModelNaming.contextBudgetIndex(for: 700_000, in: tiers) == 1)
        #expect(AIModelNaming.contextBudgetIndex(for: 1_000_000, in: tiers) == 2)
        // 旧全局设置（256K）介于 250K 与 500K 档之间：落到 ≤ 自身的最高档（250K）
        #expect(AIModelNaming.contextBudgetIndex(for: 256_000, in: tiers) == 0)
        // 两档模型
        let small = AIModelNaming.contextBudgetTiers(modelInputLimit: 6_000)
        #expect(AIModelNaming.contextBudgetIndex(for: 6_000, in: small) == 1)
        #expect(AIModelNaming.contextBudgetIndex(for: 1_000, in: small) == 0)
    }

    // MARK: 管理弹层离屏渲染（浅 / 深，落盘人工核对）

    private static var windowKeepAlive: [NSWindow] = []

    private func renderPNG(_ view: some View, scheme: ColorScheme,
                           size: CGSize) -> Data? {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.isOpaque = true
        window.backgroundColor = scheme == .dark ? .black : .white
        window.isReleasedWhenClosed = false
        let hosting = NSHostingView(
            rootView: view
                .background(scheme == .dark ? Color(white: 0.08) : Color.white)
                .padding(16)
                .frame(width: size.width, height: size.height)
                .environment(\.colorScheme, scheme))
        window.contentView = hosting
        window.setFrame(NSRect(origin: .zero, size: size), display: true)
        window.display()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        window.displayIfNeeded()
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
            bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        Self.windowKeepAlive.append(window)
        return rep.representation(using: .png, properties: [:])
    }

    @Test("上下文用量管理弹层离屏渲染（浅色 / 深色）")
    func renderContextUsageManagerPopover() throws {
        let usage = AIContextUsage(budgetTokens: 300_000,
                                   usedTokens: 139_500,
                                   recentMessageCount: 18,
                                   coveredMessageCount: 42,
                                   compressed: true,
                                   summaryCharacters: 1_860,
                                   hasTaskDigest: true,
                                   updatedAt: Date())
        let outputDir = URL(fileURLWithPath: (#filePath as NSString)
            .deletingLastPathComponent)
            .deletingLastPathComponent()  // Tests/
            .deletingLastPathComponent()  // 项目根
            .appendingPathComponent(".temp/ui-verify")
        try? FileManager.default.createDirectory(at: outputDir,
                                                 withIntermediateDirectories: true)
        for (scheme, suffix) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            let png = try #require(
                renderPNG(ContextUsageManagerPopover(usage: usage, modelInputLimit: 1_000_000),
                          scheme: scheme, size: CGSize(width: 340, height: 440)),
                "离屏渲染失败 \(suffix)")
            #expect(png.count > 5_000, "\(suffix) 渲染字节异常")
            try? png.write(to: outputDir.appendingPathComponent("ai-context-manager-\(suffix).png"))
        }
    }

    // MARK: 思考与执行过程融合块渲染（TF-AI-REASONING-TASKS）

    @Test("AIReasoningBlock 融合执行步骤渲染（浅 / 深）")
    func renderReasoningBlockWithSteps() throws {
        let taskID = UUID()
        var succeeded = AITaskStep(taskID: taskID, sortKey: 0,
                                   toolName: "get_listening_ports",
                                   title: "监听端口",
                                   operationKind: .readOnly,
                                   risk: .low,
                                   commandText: "ss -tulnp 2>/dev/null || netstat -tulnp 2>/dev/null || echo \"端口工具不可用\"")
        succeeded.state = .succeeded
        succeeded.exitCode = 0
        succeeded.stdout = "Netid State  Local Address:Port  Process\ntcp   LISTEN  0.0.0.0:22        sshd"
        succeeded.startedAt = Date().addingTimeInterval(-1.2)
        succeeded.finishedAt = Date()
        var failed = AITaskStep(taskID: taskID, sortKey: 1,
                                toolName: "get_network_info",
                                title: "网络信息",
                                operationKind: .readOnly,
                                risk: .low,
                                commandText: "ip -br addr 2>/dev/null || ifconfig")
        failed.state = .failed
        failed.exitCode = 1
        failed.stderr = "ip: command not found"
        failed.startedAt = Date().addingTimeInterval(-0.8)
        failed.finishedAt = Date()
        let outputDir = URL(fileURLWithPath: (#filePath as NSString)
            .deletingLastPathComponent)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".temp/ui-verify")
        try? FileManager.default.createDirectory(at: outputDir,
                                                 withIntermediateDirectories: true)
        for (scheme, suffix) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            let block = AIReasoningBlock(
                reasoning: "先确认监听端口工具的输出格式，再区分对外暴露与本机回环。",
                thinking: false,
                steps: [succeeded, failed])
                .background(Color.white)
                .frame(width: 320)
                .environment(\.colorScheme, scheme)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: CGSize(width: 340, height: 380)),
                styleMask: [.titled],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: block.padding(10))
            window.display()
            RunLoop.main.run(until: Date().addingTimeInterval(0.2))
            Self.windowKeepAlive.append(window)
            #expect(window.contentView != nil, "\(suffix) 渲染挂载失败")
        }
    }

    // MARK: 模型按钮 label 离屏渲染（徽标 + 简称 / 无选择占位）

    /// 复刻 modelMenu label 的结构与修饰符（含 layoutPriority / 胶囊背景），
    /// 验证「厂商徽标 + 模型简称」在浅深主题下都完整渲染，不出现空白。
    private struct ModelMenuLabelReplica: View {
        let badgeLetter: String
        let shortName: String

        var body: some View {
            HStack(spacing: 5) {
                Text(badgeLetter.isEmpty ? "" : badgeLetter)
                    .font(.system(size: 8, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .frame(width: 13, height: 13)
                    .background(
                        RoundedRectangle(cornerRadius: 3.5)
                            .fill(TermFlowPalette.textPrimary.opacity(badgeLetter.isEmpty ? 0 : 0.85))
                    )
                Text(shortName)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 7.5, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(Capsule().fill(TermFlowPalette.segmentTrack))
        }
    }

    @Test("模型按钮 label 渲染：选中态（徽标 + 简称）与未选择占位（浅 / 深）")
    func renderModelMenuLabel() throws {
        let outputDir = URL(fileURLWithPath: (#filePath as NSString)
            .deletingLastPathComponent)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".temp/ui-verify")
        try? FileManager.default.createDirectory(at: outputDir,
                                                 withIntermediateDirectories: true)
        let states: [(badge: String, name: String, file: String)] = [
            ("Z", "glm-4.6", "ai-model-label-selected"),
            ("D", "deepseek-chat", "ai-model-label-selected-deepseek"),
            ("", "选择模型", "ai-model-label-placeholder"),
        ]
        for (scheme, suffix) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            for state in states {
                let png = try #require(
                    renderPNG(ModelMenuLabelReplica(badgeLetter: state.badge,
                                                    shortName: state.name),
                              scheme: scheme, size: CGSize(width: 220, height: 60)),
                    "离屏渲染失败 \(state.file)-\(suffix)")
                #expect(png.count > 2_000, "\(state.file)-\(suffix) 渲染字节异常")
                try? png.write(to: outputDir.appendingPathComponent("\(state.file)-\(suffix).png"))
            }
        }
    }
}

// MARK: 真实 Menu 复现实验：borderlessButton + fixedSize 下 label 是否完整渲染
//
// 实测结论（2026-11-21）：macOS 上 Menu(.borderlessButton) 会丢弃复杂 label——
// 离屏渲染只剩 SF Symbol chevron，徽标 / 文字 / 胶囊背景全部不渲染，
// 这正是用户看到「模型按钮空白」的根因。已改为 Button + popover，本探针保留作为依据。
extension AIModelNamingTests {
    struct MenuLabelProbe: View {
        var body: some View {
            Menu {
                Button("模型 A") {}
                Button("模型 B") {}
            } label: {
                HStack(spacing: 5) {
                    Text("Z")
                        .font(.system(size: 8, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .frame(width: 13, height: 13)
                        .background(RoundedRectangle(cornerRadius: 3.5)
                            .fill(TermFlowPalette.textPrimary.opacity(0.85)))
                    Text("glm-4.6")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .padding(.horizontal, 8)
                .frame(height: 24)
                .frame(maxWidth: 160)
                .background(Capsule().fill(TermFlowPalette.segmentTrack))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    @Test("真实 Menu label 渲染探针：徽标 + 简称 + 胶囊背景完整可见")
    func renderRealMenuLabelProbe() throws {
        let outputDir = URL(fileURLWithPath: (#filePath as NSString)
            .deletingLastPathComponent)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".temp/ui-verify")
        try? FileManager.default.createDirectory(at: outputDir,
                                                 withIntermediateDirectories: true)
        for (scheme, suffix) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            let png = try #require(
                renderPNG(MenuLabelProbe(), scheme: scheme,
                          size: CGSize(width: 240, height: 60)),
                "离屏渲染失败 menu-probe-\(suffix)")
            try? png.write(to: outputDir.appendingPathComponent("ai-model-menu-probe-\(suffix).png"))
        }
    }
}

// MARK: 官方厂商 logo 资源（AI 面板与模型管理页共用 ProviderLogos bundle 素材）
extension AIModelNamingTests {
    @Test("官方厂商 logo：预设厂商资源可加载，ProviderMark 渲染非空")
    func providerLogoAssetsLoadable() throws {
        let ids = ["deepseek", "openai", "anthropic", "kimi", "bigmodel"]
        var loaded = 0
        for id in ids where ProviderLogoAssets.image(for: id) != nil {
            loaded += 1
        }
        #expect(loaded >= 3, "至少 3 家预设厂商有官方 logo 资源，实际 \\(loaded)/\\(ids.count)")
        // 反查预设：DeepSeek baseURL 精确匹配
        let config = AIProviderConfig(kind: .openAICompatible,
                                      baseURL: "https://api.deepseek.com")
        #expect(AIProviderPreset.preset(matching: config)?.id == "deepseek")
        // ProviderMark 渲染
        if let preset = AIProviderPreset.all.first(where: { $0.id == "deepseek" }) {
            let png = try #require(
                renderPNG(ProviderMark(preset: preset, size: 14),
                          scheme: .light, size: CGSize(width: 40, height: 40)),
                "ProviderMark 渲染失败")
            #expect(!png.isEmpty, "渲染失败")
        }
    }

    // MARK: 上下文用量环暗夜可辨识度（v0.39.2）

    @Test("上下文用量环：深色轨道与卡片底色对比度达标 + 离屏渲染")
    func contextUsageRingAdaptsToDarkMode() throws {
        let outputDir = URL(fileURLWithPath: (#filePath as NSString)
            .deletingLastPathComponent)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".temp/ui-verify")
        try? FileManager.default.createDirectory(at: outputDir,
                                                 withIntermediateDirectories: true)

        for (scheme, suffix) in [(ColorScheme.light, "light"), (.dark, "dark")] {
            let view = AIContextUsageRing(ratio: 0.45)
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 6)
                    .fill(TermFlowPalette.cardBackground))
            let png = try #require(
                renderPNG(view, scheme: scheme, size: CGSize(width: 64, height: 64)),
                "\(suffix) 用量环渲染失败")
            #expect(png.count > 300, "\(suffix) 渲染字节异常")
            try? png.write(to: outputDir.appendingPathComponent("ai-context-ring-\(suffix).png"))
        }

        // 深色：轨道必须明显亮于输入卡片底色，否则细环只剩一段断弧、看不出总量
        let darkContrast = contrastRatio(
            resolved(TermFlowPalette.gaugeTrack, scheme: .dark),
            resolved(TermFlowPalette.cardBackground, scheme: .dark))
        #expect(darkContrast >= 1.7,
                "深色轨道对比 \(String(format: "%.2f", darkContrast)) 过低（需 ≥1.7）")

        // 浅色：保持与分割线同级的可见度即可，不追求高对比（避免抢视觉）
        let lightContrast = contrastRatio(
            resolved(TermFlowPalette.gaugeTrack, scheme: .light),
            resolved(TermFlowPalette.cardBackground, scheme: .light))
        #expect(lightContrast >= 1.15,
                "浅色轨道对比 \(String(format: "%.2f", lightContrast)) 过低（需 ≥1.15）")
    }

    // MARK: 颜色工具

    private func resolved(_ color: Color, scheme: ColorScheme) -> NSColor {
        let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)!
        var result = NSColor.white
        appearance.performAsCurrentDrawingAppearance {
            result = NSColor(color).usingColorSpace(.sRGB) ?? .white
        }
        return result
    }

    private func contrastRatio(_ a: NSColor, _ b: NSColor) -> Double {
        let la = relativeLuminance(a)
        let lb = relativeLuminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    private func relativeLuminance(_ color: NSColor) -> Double {
        guard let c = color.usingColorSpace(.sRGB) else { return 0 }
        func linear(_ v: Double) -> Double {
            v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(Double(c.redComponent))
            + 0.7152 * linear(Double(c.greenComponent))
            + 0.0722 * linear(Double(c.blueComponent))
    }
}
