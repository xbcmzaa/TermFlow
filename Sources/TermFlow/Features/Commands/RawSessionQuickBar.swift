import SwiftUI
import AppKit

// MARK: - Telnet / 串口工作区快捷命令栏（v0.31.0；v0.33.0 随会话迁入主工作区标签）
//
// 与 SSH 工作区底部快捷栏同一套过滤规则（协议 ∩ 环境 ∩ 厂商 ∩ 已启用 ∩ 已连接），
// 目标为当前窗口会话：预置命令插入到该会话终端（回车执行），自定义命令点击即发送。
// 断开后不展示预置命令，也不向失效会话发送任何命令。

struct RawSessionQuickBar<Session: RawTerminalSession & ObservableObject>: View {
    @ObservedObject var session: Session
    let store: SnippetStore
    let context: CommandCenterContext
    @ObservedObject private var presetStates = CommandPresetStateStore.shared

    @State private var parameterPreset: PresetCommand?
    @State private var detailPreset: PresetCommand?
    @State private var showManage = false

    private var isConnected: Bool { session.statusText == "已连接" }

    /// 自定义命令：旧命令三列为空 → 仅 SSH 显示（Telnet/串口窗口不显示旧命令）；
    /// 新命令按协议/环境/厂商过滤
    var commands: [Snippet] {
        store.snippets.filter { $0.showInQuickBar && $0.isVisible(in: context) }
    }

    var presets: [PresetCommand] {
        guard isConnected else { return [] }
        return PresetCommandLibrary.visible(in: context, isEnabled: { presetStates.isEnabled($0) })
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.statusWarn)
                Text("快捷")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }

            Button {
                showManage = true
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 9, weight: .semibold))
                    Text("管理")
                        .font(.system(size: 10))
                }
                .foregroundStyle(TermFlowPalette.textSecondary)
                .padding(.horizontal, 7)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(TermFlowPalette.panelBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(TermFlowPalette.divider)
                )
            }
            .buttonStyle(.plain)
            .clickableCursor()
            .help("管理命令（新建 / 编辑 / 预置启停）")

            Rectangle()
                .fill(TermFlowPalette.divider)
                .frame(width: 1, height: 14)

            HStack(spacing: 4) {
                Image(systemName: "terminal")
                    .font(.system(size: 9, weight: .medium))
                Text(context.environment.label)
                    .font(.system(size: 10, weight: .medium))
                    .lineLimit(1)
                Circle()
                    .fill(isConnected ? TermFlowPalette.statusOK : TermFlowPalette.textTertiary)
                    .frame(width: 4, height: 4)
            }
            .foregroundStyle(TermFlowPalette.accent)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.accent.opacity(0.10))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.accent.opacity(0.22))
            )
            .help("命令环境：\(context.environment.label)（\(context.detectionSource.label)）")

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    if commands.isEmpty && presets.isEmpty {
                        Text(isConnected ? "当前环境暂无匹配命令" : "连接后可用快捷命令")
                            .font(.system(size: 10))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    ForEach(commands) { command in
                        Button {
                            run(command)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "terminal")
                                    .font(.system(size: 9))
                                Text(command.name)
                                    .font(.system(size: 11))
                                    .lineLimit(1)
                            }
                            .foregroundStyle(TermFlowPalette.textSecondary)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(TermFlowPalette.rowHover)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(TermFlowPalette.divider)
                            )
                        }
                        .buttonStyle(.plain)
                        .clickableCursor()
                        .help(command.content)
                    }
                    ForEach(presets) { preset in
                        presetChip(preset)
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(TermFlowPalette.panelSubBackground)
        .overlay(alignment: .top) {
            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)
        }
        .sheet(item: $parameterPreset) { preset in
            CommandParameterSheet(preset: preset) { command in
                session.send(Array(command.utf8))
            }
        }
        .sheet(item: $detailPreset) { preset in
            PresetDetailSheet(preset: preset, vendor: context.vendor)
        }
        .sheet(isPresented: $showManage) {
            CommandManagerView(store: store)
        }
    }

    // MARK: 预置 chip

    private func presetChip(_ preset: PresetCommand) -> some View {
        Button {
            insertPreset(preset)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "sparkles")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.accent)
                Text(preset.name)
                    .font(.system(size: 11))
                    .lineLimit(1)
                if preset.outputSensitivity == .sensitive {
                    Image(systemName: "exclamationmark.shield.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(TermFlowPalette.statusWarn)
                }
            }
            .foregroundStyle(TermFlowPalette.textSecondary)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.accent.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.accent.opacity(0.25))
            )
        }
        .buttonStyle(.plain)
        .clickableCursor()
        .help(barTooltip(preset))
        .contextMenu {
            Button("插入终端（回车后执行）") { insertPreset(preset) }
            if !preset.requiresParameters, preset.allowsDirectExecution(context: context) {
                Button("直接执行") { executeDirect(preset) }
            }
            Divider()
            Button("查看详情…") { detailPreset = preset }
            Button("复制为自定义命令") { copyAsCustom(preset) }
        }
    }

    private func barTooltip(_ preset: PresetCommand) -> String {
        var text = "\(preset.commandTemplate)（插入终端，回车执行）· 风险：\(preset.risk.label)"
        if preset.outputSensitivity == .sensitive { text += " · 敏感输出" }
        if !preset.verified { text += " · 待验证" }
        if let mode = preset.requiredCLIMode {
            let mapped = context.vendor.cliModeLabels[mode]
            text += "\n需\(mapped?.isEmpty == false ? mapped! : mode.label)"
            text += preset.allowsDirectExecution(context: context)
                ? "（可直接执行）" : "（模式未识别时仅支持插入终端）"
        }
        return text
    }

    func insertPreset(_ preset: PresetCommand) {
        guard isConnected else { return }
        if preset.requiresParameters {
            parameterPreset = preset
        } else if let command = preset.render(arguments: [:]) {
            session.send(Array(command.utf8))
        }
    }

    func executeDirect(_ preset: PresetCommand) {
        guard isConnected else { return }
        guard preset.allowsDirectExecution(context: context) else {
            return   // 模式权限不足（含未识别）：直接执行入口不可用
        }
        guard preset.requiresConfirmation else {
            session.send(Array((preset.commandTemplate + "\n").utf8))
            return
        }
        guard HighRiskConfirmation.confirm(command: preset.commandTemplate,
                                           riskLabel: preset.risk.label) else { return }
        session.send(Array((preset.commandTemplate + "\n").utf8))
    }

    private func copyAsCustom(_ preset: PresetCommand) {
        let snippet = Snippet(
            name: preset.name,
            content: preset.commandTemplate,
            note: preset.description,
            category: preset.category,
            showInQuickBar: true,
            protocolsRaw: preset.protocols.map(\.rawValue).sorted().joined(separator: ","),
            environmentsRaw: preset.environments.map(\.rawValue).sorted().joined(separator: ","),
            vendorsRaw: preset.vendors.map(\.rawValue).sorted().joined(separator: ","),
            riskRaw: preset.risk.rawValue,
            outputSensitivityRaw: preset.outputSensitivity.rawValue
        )
        _ = store.upsert(snippet)
    }

    // MARK: 自定义命令（点击即发送；断开状态不发送，不向失效会话投递）

    func run(_ command: Snippet) {
        guard isConnected, CommandSanitizer.isSafeToSend(command.content) else { return }
        // SEC-B：高风险 Snippet 必须先确认再执行（未标注 / 非高风险保持原行为）
        // B3-F：非法风险标注按 `.high` 交给门控（从严）—— 声明读不懂不等于没有风险。
        // 门控函数本身未改（SEC-B 回归义务）。
        CommandExecutionGate.perform(risk: command.riskForExecution, command: command.content) { content in
            session.send(Array((content + "\n").utf8))
        }
    }
}
