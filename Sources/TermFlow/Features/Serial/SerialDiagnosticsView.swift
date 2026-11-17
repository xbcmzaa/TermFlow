import SwiftUI
import AppKit

// MARK: - 串口诊断面板（v0.34.0）
//
// 展示三块事实：设备与芯片识别、链路通信状态、可执行的诊断建议。
// 只显示系统真实上报的信息，缺失即「未知」，不推断、不伪造。

/// 兼容性风险徽标（编辑页与诊断面板共用）
struct SerialRiskBadge: View {
    let risk: SerialCompatibilityRisk
    var compact = false

    var body: some View {
        Text(risk.label)
            .font(.system(size: compact ? 8 : 9, weight: .semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 5)
            .padding(.vertical, compact ? 0.5 : 1.5)
            .background(Capsule().fill(color.opacity(0.12)))
            .overlay(Capsule().stroke(color.opacity(0.35), lineWidth: 0.5))
            .help(risk.label)
    }

    private var color: Color {
        switch risk {
        case .normal: return TermFlowPalette.statusOK
        case .unverified: return TermFlowPalette.textSecondary
        case .compatibilityRisk: return TermFlowPalette.statusWarn
        case .communicationFailure, .deviceUnavailable: return TermFlowPalette.statusError
        }
    }
}

/// 编辑页串口路径下方的芯片信息（异步查询，失败不阻塞输入）
struct SerialPortChipLine: View {
    let path: String
    @State private var snapshot: SerialDeviceSnapshot?

    var body: some View {
        Group {
            if let snapshot {
                let chip = snapshot.chip
                HStack(spacing: 5) {
                    Text(chip.displayName)
                        .font(.system(size: 9))
                        .foregroundStyle(TermFlowPalette.textSecondary)
                        .lineLimit(1)
                    if chip.confidence != .confirmed {
                        Text(chip.confidence.label)
                            .font(.system(size: 8))
                            .foregroundStyle(TermFlowPalette.textTertiary)
                    }
                    if chip.isPL2303Family {
                        SerialRiskBadge(risk: .compatibilityRisk, compact: true)
                    }
                    Spacer(minLength: 0)
                }
                .help(chip.detail ?? "由 USB VID/PID 识别")
            }
        }
        .task(id: path) {
            let target = path.trimmingCharacters(in: .whitespaces)
            guard !target.isEmpty, FileManager.default.fileExists(atPath: target) else {
                snapshot = nil
                return
            }
            let result = await Task.detached(priority: .utility) {
                SerialDeviceInspector.inspect(path: target)
            }.value
            guard !Task.isCancelled else { return }
            snapshot = result
        }
    }
}

struct SerialDiagnosticsPanel: View {
    @ObservedObject var serial: SerialSession
    let snapshot: SerialDeviceSnapshot?
    @Binding var settings: SerialDiagnosticsSettings
    let onRefresh: () -> Void
    /// 明确的数据链路探测（发送 CR 并开始等待回应）
    let onSendProbe: () -> Void

    @State private var copied = false
    @State private var probeSucceeded = false

    private var input: SerialLinkInput { serial.linkInput(settings: settings) }
    private var link: SerialLinkState { SerialLinkDiagnostics.resolve(input) }
    private var chip: SerialChipIdentity {
        snapshot?.chip ?? SerialChipDatabase.identify(vid: nil, pid: nil, vendorName: nil, productName: nil)
    }
    private var nodeExists: Bool {
        snapshot?.nodeExists ?? FileManager.default.fileExists(atPath: serial.config.protoSettings.serialPath)
    }
    private var assessment: SerialCompatibilityAssessment {
        SerialCompatibilityAssessor.assess(chip: chip, nodeExists: nodeExists, linkState: link,
                                           rxBytes: serial.receivedByteCount,
                                           txBytes: serial.transmittedByteCount)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            section("设备信息") {
                row("芯片", chip.displayName)
                row("识别可信度", chip.confidence.label)
                if let detail = chip.detail {
                    note(detail)
                }
                row("VID / PID", vidPIDText)
                row("设备节点", serial.config.protoSettings.serialPath)
                row("驱动", snapshot?.driverDisplayName ?? "无法获取")
                if let reason = snapshot?.failureReason {
                    note(reason)
                }
                HStack(spacing: 6) {
                    Text("兼容性")
                        .font(.system(size: 10))
                        .foregroundStyle(TermFlowPalette.textTertiary)
                        .frame(width: 62, alignment: .leading)
                    SerialRiskBadge(risk: assessment.risk)
                    Spacer()
                }
            }
            section("通信状态") {
                row("链路状态", link.label)
                row("线路参数", serial.lineConfiguration.summary)
                row("接收 / 发送", "\(byteText(serial.receivedByteCount)) / \(byteText(serial.transmittedByteCount))")
                row("最近收发", "RX \(relative(serial.lastReceiveAt)) · TX \(relative(serial.lastTransmitAt))")
                row("连接时长", durationText(SerialLinkDiagnostics.connectionDuration(input)))
                if let failure = serial.lastWriteFailure {
                    note("写入异常：\(failure)", error: true)
                }
            }
            section("诊断") {
                Text(assessment.headline)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(TermFlowPalette.textPrimary)
                Text(assessment.detail)
                    .font(.system(size: 10))
                    .foregroundStyle(TermFlowPalette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !assessment.actions.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(assessment.actions.enumerated()), id: \.offset) { index, action in
                            Text("\(index + 1). \(action)")
                                .font(.system(size: 10))
                                .foregroundStyle(TermFlowPalette.textTertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            settingsRow
            actions
        }
        .padding(12)
        .frame(width: 430)
        .onChange(of: settings) { _, newValue in
            newValue.save()
        }
        .onChange(of: serial.receivedByteCount) { _, count in
            if count > 0 {
                probeSucceeded = true
            }
        }
    }

    // MARK: - 组件

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "stethoscope")
                .font(.system(size: 12))
                .foregroundStyle(TermFlowPalette.accent)
            Text("串口诊断")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textPrimary)
            Spacer()
            Button(action: onRefresh) {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 10, weight: .semibold))
            }
            .buttonStyle(.borderless)
            .help("重新读取 USB 与驱动信息")
        }
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(TermFlowPalette.textSecondary)
            content()
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 7).fill(TermFlowPalette.panelSubBackground))
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(TermFlowPalette.textTertiary)
                .frame(width: 62, alignment: .leading)
            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(TermFlowPalette.textPrimary)
                .textSelection(.enabled)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
    }

    private func note(_ text: String, error: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 9))
            .foregroundStyle(error ? TermFlowPalette.statusError : TermFlowPalette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 68)
    }

    private var settingsRow: some View {
        HStack(spacing: 8) {
            Toggle("零接收提醒", isOn: $settings.enabled)
                .toggleStyle(.checkbox)
                .font(.system(size: 10))
            Spacer()
            Menu {
                ForEach(SerialDiagnosticsSettings.observationChoices, id: \.self) { choice in
                    Button("\(Int(choice)) 秒") { settings.observationSeconds = choice }
                }
            } label: {
                Text("观察 \(Int(settings.observationSeconds))s")
                    .font(.system(size: 10))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("连接后持续静默多久给出提醒")
            Menu {
                ForEach(SerialDiagnosticsSettings.responseTimeoutChoices, id: \.self) { choice in
                    Button("\(Int(choice)) 秒") { settings.responseTimeoutSeconds = choice }
                }
            } label: {
                Text("应答超时 \(Int(settings.responseTimeoutSeconds))s")
                    .font(.system(size: 10))
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("发送测试后等待回应的时间")
        }
    }

    private var actions: some View {
        HStack(spacing: 8) {
            Button {
                probeSucceeded = false
                onSendProbe()
            } label: {
                Label("发送测试 (CR)", systemImage: "paperplane")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)
            .help("发送回车并开始等待设备回应")

            Button {
                copyReport()
            } label: {
                Label(copied ? "已复制" : "复制诊断报告", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.small)

            Spacer()
            if probeSucceeded && serial.hasReceivedData {
                Label("链路已验证", systemImage: "checkmark.seal.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(TermFlowPalette.statusOK)
            }
        }
    }

    // MARK: - 报告

    private func copyReport() {
        let text = SerialDiagnosticReport.render(
            device: snapshot,
            link: link,
            input: input,
            configuration: serial.lineConfiguration,
            assessment: assessment,
            settings: settings
        )
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { copied = false }
    }

    // MARK: - 文案

    private var vidPIDText: String {
        guard let vid = snapshot?.usbVID, let pid = snapshot?.usbPID else { return "未知" }
        return String(format: "0x%04X / 0x%04X", vid, pid)
    }

    private func byteText(_ count: Int) -> String {
        if count < 1024 { return "\(count) B" }
        return String(format: "%.1f KB", Double(count) / 1024)
    }

    private func relative(_ date: Date?) -> String {
        guard let date else { return "无" }
        let seconds = max(0, Int(Date().timeIntervalSince(date).rounded()))
        if seconds < 60 { return "\(seconds)s 前" }
        if seconds < 3600 { return "\(seconds / 60)m 前" }
        return "\(seconds / 3600)h 前"
    }

    private func durationText(_ interval: TimeInterval?) -> String {
        guard let interval else { return "无" }
        let seconds = Int(interval.rounded())
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m \(seconds % 60)s" }
        return "\(seconds / 3600)h \(seconds % 3600 / 60)m"
    }
}
