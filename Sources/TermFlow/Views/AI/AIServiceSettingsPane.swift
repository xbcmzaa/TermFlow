import SwiftUI
import AppKit

// MARK: - 设置 › AI 助手 › AI 服务
//
// v0.28.112：彻底放弃「服务提供方 / 连接信息 / 凭据」这套独立管理逻辑——
// 服务商、Endpoint、密钥、模型全部由「模型管理」承担；本页只保留启用开关、
// 上下文行为、命令规则与隐私。底层 Provider 数据仍作为模型的归属与凭据载体保留。

struct AIServiceSettingsPane: View {
    @ObservedObject var store: AIProviderStore
    @ObservedObject private var settings = TerminalSettings.shared

    @State private var savedMessage: String?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            SettingsGroup("基础") {
                SettingsRow("启用 AI 助手",
                            subtitle: "关闭后右侧 AI 面板不显示",
                            showsDivider: false) {
                    Toggle("", isOn: $settings.aiAssistantEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .tint(TermFlowPalette.accent)
                }
            }

            // v0.28.112：模型管理是唯一的服务商/密钥/模型入口
            AIModelManagementPane(store: store)

            SettingsGroup("上下文与行为") {
                SettingsRow("上下文窗口",
                            subtitle: "对话超过该 token 预算时从最早消息开始压缩") {
                    HStack(spacing: 8) {
                        TermFlowTextField("", text: contextWindowBinding,
                                          width: 90, monospaced: true)
                        Text("tokens")
                            .font(.system(size: 11))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                }
                SettingsRow("摘要辅助模型",
                            subtitle: "上下文压缩使用的小模型；当前版本尚未启用") {
                    HStack(spacing: 6) {
                        Text("即将支持")
                            .font(.system(size: 9))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(TermFlowPalette.segmentTrack))
                        TermFlowTextField("留空使用主模型",
                                          text: .constant(""),
                                          width: 220)
                            .disabled(true)
                    }
                }
                SettingsRow("启动时全屏打开 AI 面板",
                            subtitle: "打开应用时自动展开 AI 面板并进入全屏模式",
                            showsDivider: true) {
                    Toggle("", isOn: .constant(false))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(true)
                        .help("即将支持")
                }
                SettingsRow("显示上下文导出按钮",
                            subtitle: "在 AI 面板顶部显示导出入口，可导出对话上下文与工具结果",
                            showsDivider: false) {
                    Toggle("", isOn: .constant(false))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .disabled(true)
                        .help("即将支持")
                }
            }

            SettingsGroup("隐私") {
                SettingsRow("本地存储", showsDivider: false) {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark.shield.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.statusOK)
                        Text("密钥加密保存在本机凭据库，审计与安全策略保存在本地")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.statusOK)
                    }
                }
            }

            HStack(spacing: 10) {
                if let savedMessage {
                    Text(savedMessage)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.statusOK)
                }
                if let errorMessage {
                    Text(errorMessage)
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.statusError)
                }
                Spacer()
                TermFlowSecondaryButton("重置默认",
                                        systemImage: "arrow.counterclockwise",
                                        controlSize: .small) {
                    resetDefaults()
                }
            }
            .padding(.horizontal, 2)
        }
        .onAppear {
            savedMessage = nil
            errorMessage = nil
        }
    }

    // MARK: 绑定与动作

    private var contextWindowBinding: Binding<String> {
        Binding(
            get: { String(settings.aiContextWindowTokens) },
            set: { value in
                guard let tokens = Int(value.trimmingCharacters(in: .whitespaces)),
                      tokens > 0 else { return }
                settings.aiContextWindowTokens = max(512, tokens)
            }
        )
    }

    private func resetDefaults() {
        savedMessage = nil
        errorMessage = nil
        if let provider = store.activeProvider {
            store.addModel(AIModelConfig(providerID: provider.id, modelID: "gpt-4o-mini"))
            store.selectModel("\(provider.id.uuidString):gpt-4o-mini")
        }
        settings.aiContextWindowTokens = 8_000
        settings.aiAssistantEnabled = true
        savedMessage = "已重置为默认设置"
    }
}
