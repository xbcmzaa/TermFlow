import Foundation
import AppKit
import UniformTypeIdentifiers

// MARK: - TF-DIAGNOSTIC-LOGGING 导出协调
//
// 导出链路：读取日志快照 → 逐行二次脱敏（无法确认的行直接丢弃）→ 生成临时目录
// → 写入 diagnostic.log / app-info.json / README.txt → 系统 ditto 打包 ZIP
// → macOS 原生保存面板由用户选择保存位置。
//
// 安全红线：导出包内绝不允许出现未脱敏原文；脱敏失败不降级、不回退。

struct DiagnosticLogExportPayload: Sendable {
    let archiveURL: URL
    let logFileCount: Int
    let logTotalBytes: Int64
    let redactedLineCount: Int
    let droppedLineCount: Int
}

enum DiagnosticLogExportError: LocalizedError {
    case archiveFailed(Int32)
    case noWritableLocation
    case moveFailed(String)

    var errorDescription: String? {
        switch self {
        case .archiveFailed(let status):
            return "生成 ZIP 压缩包失败（ditto 退出码 \(status)）"
        case .noWritableLocation:
            return "无法创建临时导出目录"
        case .moveFailed(let message):
            return "保存导出文件失败：\(message)"
        }
    }
}

struct DiagnosticLogExporter {
    let manager: DiagnosticLogManager

    init(manager: DiagnosticLogManager = .shared) {
        self.manager = manager
    }

    /// 生成脱敏 ZIP（临时目录内），返回压缩包位置与统计。
    func makeRedactedArchive() async throws -> DiagnosticLogExportPayload {
        let snapshots = await manager.snapshotFiles()
        let redactor = DiagnosticLogRedactor()

        var redactedLines: [String] = []
        var redactedCount = 0
        var droppedCount = 0

        for snapshot in snapshots {
            guard let text = String(data: snapshot.data, encoding: .utf8) else {
                // 非 UTF-8 内容整体丢弃，绝不原样复制
                droppedCount += 1
                continue
            }
            for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let raw = String(line)
                if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                if let redacted = redactor.redactLine(raw) {
                    redactedLines.append(redacted)
                    redactedCount += 1
                } else {
                    droppedCount += 1
                }
            }
        }

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TermFlow-Diagnostic-Export-\(UUID().uuidString)",
                                    isDirectory: true)
        let folder = root.appendingPathComponent("TermFlow-Diagnostic-Logs", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            throw DiagnosticLogExportError.noWritableLocation
        }

        let logText = redactedLines.joined(separator: "\n")
        try write(logText + (logText.isEmpty ? "" : "\n"),
                  to: folder.appendingPathComponent("diagnostic.log"))
        try write(appInfoJSON(redactedCount: redactedCount,
                              droppedCount: droppedCount,
                              fileCount: snapshots.count),
                  to: folder.appendingPathComponent("app-info.json"))
        try write(readmeText(),
                  to: folder.appendingPathComponent("README.txt"))

        let archiveURL = root.appendingPathComponent("TermFlow-Diagnostic-Logs.zip")
        try await zip(folder: folder, to: archiveURL)
        try? FileManager.default.removeItem(at: folder)

        let totalBytes = snapshots.reduce(Int64(0)) { $0 + Int64($1.data.count) }
        return DiagnosticLogExportPayload(archiveURL: archiveURL,
                                          logFileCount: snapshots.count,
                                          logTotalBytes: totalBytes,
                                          redactedLineCount: redactedCount,
                                          droppedLineCount: droppedCount)
    }

    /// 原生保存面板；用户取消返回 nil。
    @MainActor
    func exportWithSavePanel() async throws -> URL? {
        let payload = try await makeRedactedArchive()
        let root = payload.archiveURL.deletingLastPathComponent()

        let panel = NSSavePanel()
        panel.title = "导出脱敏诊断日志"
        panel.prompt = "导出"
        panel.nameFieldStringValue = "TermFlow-Diagnostic-Logs-\(Self.dateStamp()).zip"
        panel.allowedContentTypes = [.zip]
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false

        guard panel.runModal() == .OK, let destination = panel.url else {
            try? FileManager.default.removeItem(at: root)
            return nil
        }

        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: payload.archiveURL, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw DiagnosticLogExportError.moveFailed(error.localizedDescription)
        }
        try? FileManager.default.removeItem(at: root)
        return destination
    }

    // MARK: - 内部

    private func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    private func appInfoJSON(redactedCount: Int,
                             droppedCount: Int,
                             fileCount: Int) -> String {
        let object: [String: Any] = [
            "app": "TermFlow",
            "app_version": manager.config.appVersion,
            "os_version": manager.config.osVersion,
            "exported_at": Self.iso8601Now(),
            "log_file_count": fileCount,
            "redacted_line_count": redactedCount,
            "dropped_line_count": droppedCount,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object,
                                                     options: [.sortedKeys, .prettyPrinted]),
              let text = String(data: data, encoding: .utf8) else {
            return "{\"app\":\"TermFlow\"}\n"
        }
        return text + "\n"
    }

    private func readmeText() -> String {
        """
        TermFlow 脱敏诊断日志
        ==========================

        本压缩包由 TermFlow 导出，用于排查应用运行与协议连接问题。

        包含文件：
        - diagnostic.log：经过脱敏的结构化诊断日志（JSON Lines，每行一条）
        - app-info.json：应用版本、macOS 版本与导出时间等基础信息
        - README.txt：本说明

        隐私说明：
        - 日志不包含密码、私钥、Token、API Key、剪贴板内容、文件正文、
          终端命令与输出、AI 提示词。
        - 导出前已对邮箱、IP、主机名、用户名、路径、文件名等做脱敏处理。
        - 无法确认安全的日志行已被直接丢弃。
        - 日志仅保存在本机；TermFlow 不会自动上传。

        如需反馈问题，请仅提供本压缩包，并告知问题发生的大致时间。
        """
    }

    private func zip(folder: URL, to destination: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            process.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent",
                                 folder.path, destination.path]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { finished in
                if finished.terminationStatus == 0 {
                    continuation.resume()
                } else {
                    continuation.resume(throwing: DiagnosticLogExportError
                        .archiveFailed(finished.terminationStatus))
                }
            }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
    }

    private static func iso8601Now() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    private static func dateStamp() -> String {
        let components = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d%02d%02d",
                      components.year ?? 0, components.month ?? 0, components.day ?? 0)
    }
}
