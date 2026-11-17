import SwiftUI

// MARK: - 预置命令参数填写面板（v0.31.0）
//
// 带占位符的预置命令发送前的参数填写：类型白名单实时校验、必填未填禁止发送；
// 校验通过后才由 PresetCommand.render 生成最终命令，不做原始拼接。

struct CommandParameterSheet: View {
    @Environment(\.dismiss) private var dismiss
    let preset: PresetCommand
    /// 参数全部校验通过后回调已渲染的命令文本（不含换行，插入语义由调用方决定）
    let onRendered: (String) -> Void

    @State private var values: [String: String] = [:]

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(TermFlowPalette.accent)
                    Text(preset.name)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                }
                Text(preset.commandTemplate)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(.leading, 23)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 13)

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(preset.parameters, id: \.placeholder) { parameter in
                        parameterField(parameter)
                    }
                }
                .padding(20)
            }

            Rectangle().fill(TermFlowPalette.divider).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.large)
                    .clickableCursor()
                Button("插入终端") {
                    // 交给模型渲染（内部再次全量校验），失败则不回调
                    if let command = preset.render(arguments: values) {
                        onRendered(command)
                        dismiss()
                    }
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                .tint(TermFlowPalette.accent)
                .controlSize(.large)
                .disabled(!allValid)
                .clickableCursor()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
        }
        .frame(width: 440)
        .background(TermFlowPalette.windowBackground)
        .onAppear {
            for parameter in preset.parameters where parameter.defaultValue != nil {
                values[parameter.placeholder] = parameter.defaultValue
            }
        }
    }

    // MARK: 参数行

    @ViewBuilder
    private func parameterField(_ parameter: CommandParameter) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Text(parameter.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                Text("（\(parameter.type.label)）")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
                if parameter.isRequired {
                    Text("*")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.statusError)
                }
            }
            TextField(parameter.description, text: binding(for: parameter))
                .textFieldStyle(.plain)
                .font(.system(size: 12, design: .monospaced))
                .padding(.horizontal, 9)
                .frame(minHeight: 32)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(TermFlowPalette.panelBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(fieldBorder(parameter), lineWidth: 1)
                )
            if let error = validationError(parameter) {
                Text(error)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.statusError)
            }
        }
    }

    private func binding(for parameter: CommandParameter) -> Binding<String> {
        Binding(
            get: { values[parameter.placeholder] ?? "" },
            set: { values[parameter.placeholder] = $0 }
        )
    }

    // MARK: 校验

    private func rawValue(_ parameter: CommandParameter) -> String {
        values[parameter.placeholder]?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    private func validationError(_ parameter: CommandParameter) -> String? {
        let raw = rawValue(parameter)
        if raw.isEmpty {
            return parameter.isRequired ? "必填项，填写后才能发送" : nil
        }
        guard CommandSanitizer.sanitize(raw, type: parameter.type) != nil else {
            switch parameter.type {
            case .ip:
                return "IP 地址格式不正确，仅支持 IPv4 / IPv6"
            case .host:
                return "主机名含不支持的字符（仅字母数字、点、下划线、连字符）"
            case .serviceName:
                return "服务名含不支持的字符（仅字母数字、点、下划线、@、连字符）"
            case .path:
                return "路径需以 / 或 ~ 开头，且不含空格、引号、Shell 特殊字符"
            case .port:
                return "端口为 1–65535 的数字"
            case .text:
                return "输入含不支持的字符"
            }
        }
        return nil
    }

    private var allValid: Bool {
        preset.parameters.allSatisfy { parameter in
            let raw = rawValue(parameter)
            if parameter.isRequired, raw.isEmpty { return false }
            if !raw.isEmpty, CommandSanitizer.sanitize(raw, type: parameter.type) == nil {
                return false
            }
            return true
        }
    }

    private func fieldBorder(_ parameter: CommandParameter) -> SwiftUI.Color {
        validationError(parameter) == nil ? TermFlowPalette.divider : TermFlowPalette.statusError
    }
}
