import SwiftUI

// MARK: - TF-DIAGNOSTIC-LOGGING 「关于」页本地诊断日志区域
//
// 只读展示 + 两个操作，不新增导航分组、不引入日志管理页面。
// 文案保持简短，技术细节不外露。

struct DiagnosticLogPane: View {
    @State private var statistics: DiagnosticLogStatistics = .empty
    @State private var isExporting = false
    @State private var statusMessage: String?
    @State private var statusIsError = false

    var body: some View {
        SettingsGroup("本地诊断日志") {
            SettingsRow("日志文件", subtitle: fileSummary) {
                EmptyView()
            }
            SettingsRow("隐私说明",
                        subtitle: "本地记录应用运行及协议诊断信息，不保存密码、密钥、授权令牌和用户内容；导出时自动脱敏敏感信息。",
                        showsDivider: false) {
                EmptyView()
            }
            SettingsRow("操作",
                        subtitle: statusMessage,
                        subtitleColor: statusIsError ? TermFlowPalette.statusError : TermFlowPalette.textSecondary,
                        showsDivider: false) {
                HStack(spacing: 8) {
                    Button {
                        Task { await exportLogs() }
                    } label: {
                        Label("导出脱敏诊断日志", systemImage: "square.and.arrow.up")
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.regular)
                    .clickableCursor()
                    .disabled(isExporting)

                    Button {
                        Task { await openLogDirectory() }
                    } label: {
                        Label("打开日志目录", systemImage: "folder")
                    }
                    .buttonStyle(TermFlowPageButtonStyle(kind: .standard))
                    .controlSize(.regular)
                    .clickableCursor()
                }
            }
        }
        .task { await refreshStatistics() }
    }

    private var fileSummary: String {
        "\(statistics.fileCount) 个文件 · \(formattedSize)"
    }

    private var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: statistics.totalBytes, countStyle: .file)
    }

    @MainActor
    private func refreshStatistics() async {
        statistics = await DiagnosticLog.manager.statistics()
    }

    @MainActor
    private func exportLogs() async {
        guard !isExporting else { return }
        isExporting = true
        statusMessage = nil
        statusIsError = false
        defer { isExporting = false }

        do {
            let exporter = DiagnosticLogExporter()
            if let url = try await exporter.exportWithSavePanel() {
                statusMessage = "已导出到 \(url.lastPathComponent)"
                statusIsError = false
            }
        } catch {
            statusMessage = "导出失败：\(error.localizedDescription)"
            statusIsError = true
        }
        await refreshStatistics()
    }

    @MainActor
    private func openLogDirectory() async {
        await DiagnosticLog.manager.openLogDirectory()
        statusMessage = nil
    }
}
