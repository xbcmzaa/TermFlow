import SwiftUI

// MARK: - 新建 / 编辑命令

struct CommandEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: SnippetStore
    @State var snippet: Snippet
    @FocusState private var nameFocused: Bool

    // v0.31.0 适用范围（三列全空 = 旧命令，仅在 SSH 快捷栏显示）
    @State private var selectedProtocols: Set<SessionProtocol> = []
    @State private var selectedEnvironment: TargetEnvironment?
    @State private var selectedVendor: DeviceVendor?

    private var isNew: Bool { store.snippets.allSatisfy { $0.id != snippet.id } }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Image(systemName: isNew ? "plus" : "pencil")
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(TermFlowPalette.accent)
                    Text(isNew ? "新建命令" : "编辑命令")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(TermFlowPalette.textPrimary)
                }
                Text("填写名称、命令与分类")
                    .font(.system(size: 10))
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
                    field("名称", required: true) {
                        TextField("如：重启 nginx", text: $snippet.name)
                            .focused($nameFocused)
                    }
                    field("命令", required: true) {
                        TextField("如：sudo systemctl restart nginx",
                                  text: $snippet.content, axis: .vertical)
                            .font(.system(size: 12, design: .monospaced))
                            .lineLimit(2...5)
                    }
                    field("描述") {
                        TextField("选填，命令说明", text: $snippet.note, axis: .vertical)
                            .lineLimit(1...3)
                    }
                    field("分类") {
                        Menu {
                            ForEach(Snippet.categories, id: \.self) { name in
                                Button {
                                    snippet.category = name
                                } label: {
                                    if snippet.category == name {
                                        Label(name, systemImage: "checkmark")
                                    } else {
                                        Text(name)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: categoryIcon(snippet.category))
                                    .font(.system(size: 11, weight: .medium))
                                Text(snippet.category)
                                    .font(.system(size: 12))
                                Spacer()
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(TermFlowPalette.textSecondary)
                            }
                            .foregroundStyle(TermFlowPalette.textPrimary)
                        }
                        .menuStyle(.button)
                        .menuIndicator(.hidden)
                        .buttonStyle(.plain)
                        .clickableCursor()
                    }

                    Toggle(isOn: $snippet.showInQuickBar) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("显示在底部快捷栏")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(TermFlowPalette.textPrimary)
                            Text("关闭后此处仍可在管理窗口使用")
                                .font(.system(size: 10))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                        }
                    }
                    .toggleStyle(.switch)
                    .tint(TermFlowPalette.accent)

                    scopeSection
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
                Button("确定") {
                    snippet.protocolsRaw = selectedProtocols.isEmpty
                        ? nil
                        : selectedProtocols.map(\.rawValue).sorted().joined(separator: ",")
                    snippet.environmentsRaw = selectedEnvironment?.rawValue
                    snippet.vendorsRaw = selectedVendor?.rawValue
                    _ = store.upsert(snippet)
                    dismiss()
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .primary))
                .tint(TermFlowPalette.accent)
                .controlSize(.large)
                .disabled(!snippet.isValid)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 13)
        }
        .frame(width: 480, height: 700)
        .background(TermFlowPalette.windowBackground)
        .onAppear {
            nameFocused = true
            selectedProtocols = snippet.appliesToProtocols
            selectedEnvironment = snippet.appliesToEnvironments.first
            selectedVendor = snippet.appliesToVendors.first
        }
    }

    // MARK: 适用范围（v0.31.0）

    private var scopeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 2) {
                Text("适用范围")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    ForEach([SessionProtocol.ssh, .telnet, .serial], id: \.self) { proto in
                        protocolChip(proto)
                    }
                }
                HStack(spacing: 10) {
                    scopeMenu(title: "环境", selection: $selectedEnvironment,
                              options: environmentOptions)
                    scopeMenu(title: "厂商", selection: $selectedVendor,
                              options: vendorOptions)
                }
                Text("三项均不选 = 旧规则：仅在 SSH 终端快捷栏显示，点击即发送")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textTertiary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(TermFlowPalette.panelSubBackground)
            )
        }
    }

    private func protocolChip(_ proto: SessionProtocol) -> some View {
        let selected = selectedProtocols.contains(proto)
        return Button {
            if selected {
                selectedProtocols.remove(proto)
            } else {
                selectedProtocols.insert(proto)
            }
        } label: {
            Text(proto.label)
                .font(.system(size: 11, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? TermFlowPalette.accent : TermFlowPalette.textSecondary)
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(selected ? TermFlowPalette.accent.opacity(0.12) : TermFlowPalette.panelBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(selected ? TermFlowPalette.accent.opacity(0.4) : TermFlowPalette.divider)
                )
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }

    private var environmentOptions: [TargetEnvironment?] {
        [nil, .linuxPosix, .linuxBusybox, .ciscoIOS, .huaweiVRP, .h3cComware, .ruijieRGOS]
    }

    private var vendorOptions: [DeviceVendor?] {
        [nil, .linux, .cisco, .huawei, .h3c, .ruijie]
    }

    private func scopeMenu<T: Hashable & Sendable>(title: String,
                                                    selection: Binding<T?>,
                                                    options: [T?]) -> some View where T: RawRepresentable, T.RawValue == String {
        Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                Button {
                    selection.wrappedValue = option
                } label: {
                    if option == nil {
                        Text("不限")
                    } else if let value = option {
                        if let env = value as? TargetEnvironment {
                            Text(env.label)
                        } else if let vendor = value as? DeviceVendor {
                            Text(vendor.label)
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text("\(title)：\(menuLabel(selection.wrappedValue))")
                    .font(.system(size: 11))
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(TermFlowPalette.textPrimary)
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(TermFlowPalette.panelBackground)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TermFlowPalette.divider)
            )
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .clickableCursor()
    }

    private func menuLabel(_ value: (any RawRepresentable & Sendable)?) -> String {
        guard let value else { return "不限" }
        if let env = value as? TargetEnvironment { return env.label }
        if let vendor = value as? DeviceVendor { return vendor.label }
        return "不限"
    }

    @ViewBuilder
    private func field<Content: View>(_ label: String, required: Bool = false,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 2) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                if required {
                    Text("*")
                        .font(.system(size: 11))
                        .foregroundStyle(TermFlowPalette.statusError)
                }
            }
            content()
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .padding(.horizontal, 9)
                .frame(minHeight: 32)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(TermFlowPalette.panelBackground)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(TermFlowPalette.divider)
                )
        }
    }

    private func categoryIcon(_ name: String) -> String {
        switch name {
        case "运维": return "wrench.and.screwdriver"
        case "部署": return "shippingbox"
        case "监控": return "waveform.path.ecg"
        case "网络": return "network"
        default: return "folder"
        }
    }
}
