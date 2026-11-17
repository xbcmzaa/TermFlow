import SwiftUI

/// 可编辑串口路径选择：保留 TextField 手动输入，右侧入口打开可搜索设备列表。
/// 设备列表只做选择；状态（可用/不可访问/未连接）不写入 SessionConfig。
struct SerialPortPicker: View {
    @Binding var path: String

    @State private var devices: [SerialPortInfo] = []
    @State private var query = ""
    @State private var showPicker = false
    @State private var state: SerialPortState = .missing

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField("/dev/cu.usbserial-0001", text: $path)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .font(.system(size: 12, design: .monospaced))
                Button {
                    reloadDevices()
                    showPicker = true
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                }
                .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                .controlSize(.large)
                .help("从发现的串口设备中选择")
                .popover(isPresented: $showPicker, arrowEdge: .bottom) {
                    SerialPortDevicePanel(devices: devices, query: $query, onRefresh: reloadDevices) { device in
                        path = device.path
                        showPicker = false
                    }
                }
            }
            statusLine
            if !path.trimmingCharacters(in: .whitespaces).isEmpty {
                SerialPortChipLine(path: path)
            }
        }
        .task(id: path) { await refreshState() }
    }

    // MARK: - 状态（仅提示，不改配置）

    @ViewBuilder
    private var statusLine: some View {
        if !path.trimmingCharacters(in: .whitespaces).isEmpty {
            HStack(spacing: 4) {
                Image(systemName: statusIcon)
                    .font(.system(size: 9))
                Text(statusText)
                    .font(.system(size: 9))
            }
            .foregroundStyle(statusColor)
        }
    }

    private var statusIcon: String {
        switch state {
        case .available: return "checkmark.circle.fill"
        case .inaccessible: return "exclamationmark.triangle.fill"
        case .missing: return "minus.circle"
        }
    }

    private var statusText: String {
        switch state {
        case .available: return "可用"
        case .inaccessible: return "设备存在，但无法访问（权限不足或被占用）"
        case .missing: return "未连接：保存的路径当前不存在"
        }
    }

    private var statusColor: Color {
        switch state {
        case .available: return TermFlowPalette.statusOK
        case .inaccessible: return TermFlowPalette.statusWarn
        case .missing: return TermFlowPalette.textTertiary
        }
    }

    private func refreshState() async {
        let target = path.trimmingCharacters(in: .whitespaces)
        guard !target.isEmpty else { state = .missing; return }
        // 输入过程中防抖，避免每敲一个字符就打开一次设备节点
        try? await Task.sleep(for: .milliseconds(150))
        guard !Task.isCancelled else { return }
        let result = await Task.detached(priority: .utility) {
            SerialPortEnumerator.state(for: target)
        }.value
        guard !Task.isCancelled else { return }
        state = result
    }

    // MARK: - 设备刷新

    private func reloadDevices() {
        Task {
            let list = await Task.detached(priority: .userInitiated) {
                SerialPortEnumerator.enumerate()
            }.value
            devices = list
        }
    }
}

/// 设备选择面板（popover 内容；独立成视图便于离屏截图回归）
struct SerialPortDevicePanel: View {
    let devices: [SerialPortInfo]
    @Binding var query: String
    let onRefresh: () -> Void
    let onSelect: (SerialPortInfo) -> Void

    private var filtered: [SerialPortInfo] {
        let keyword = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !keyword.isEmpty else { return devices }
        return devices.filter {
            $0.path.lowercased().contains(keyword)
                || $0.displayName.lowercased().contains(keyword)
                || ($0.vendorName?.lowercased().contains(keyword) ?? false)
                || ($0.productName?.lowercased().contains(keyword) ?? false)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                TermFlowSearchField("搜索名称或路径", text: $query)
                TermFlowIconButton(systemImage: "arrow.clockwise", help: "刷新设备列表",
                                   action: onRefresh)
            }

            Divider()

            if filtered.isEmpty {
                VStack(spacing: 5) {
                    Image(systemName: "cable.connector.slash")
                        .font(.system(size: 18))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                    Text(devices.isEmpty ? "未检测到串口设备" : "没有匹配的设备")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                    Text("可直接输入 /dev/cu.* 或自定义路径")
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 110)
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(filtered) { device in
                            deviceRow(device)
                        }
                    }
                }
                .frame(maxHeight: 240)
            }
        }
        .padding(10)
        .frame(width: 380)
    }

    private func deviceRow(_ device: SerialPortInfo) -> some View {
        Button {
            onSelect(device)
        } label: {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "cable.connector")
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(device.displayName)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(TermFlowPalette.textPrimary)
                            .lineLimit(1)
                        if device.isUSB {
                            Text("USB")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(TermFlowPalette.textSecondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 0.5)
                                .background(Capsule().fill(TermFlowPalette.panelSubBackground))
                        }
                    }
                    Text(device.path)
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .lineLimit(1)
                    if let vendor = device.vendorName, vendor != device.displayName {
                        Text(vendor)
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .clickableCursor()
    }
}
