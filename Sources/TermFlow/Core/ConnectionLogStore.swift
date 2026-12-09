import AppKit
import Foundation

/// 连接日志 / 录屏文件的落盘规则（对齐 Netcatty 的组织方式）。
///
/// - 根目录默认 `~/Library/Application Support/TermFlow/ConnectionLogs`，可在设置中修改；
/// - SSH 文本日志：`SSH/<会话名>-<会话ID前8>/<yyyy-MM-ddTHH-mm-ss>.log`；
/// - RDP 录像：`RDP/<会话名>-<会话ID前8>/<yyyy-MM-ddTHH-mm-ss>.mp4`；
/// - 目录 0700、文件 0600；写入中的录像使用 `.mp4.part`，完成后原子改名；
/// - 按保留天数与总容量清理，永不删除仍在写入的文件。
@MainActor
final class ConnectionLogStore {
    static let shared = ConnectionLogStore()

    enum Kind: String {
        case ssh = "SSH"
        case rdp = "RDP"
        case local = "Local"
    }

    private var activePaths: Set<String> = []

    private init() {}

    // MARK: - 路径

    /// 根目录：用户显式设置 > 应用支持目录。
    func baseDirectory() -> URL {
        let configured = TerminalSettings.shared.connectionLogsDirectory
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty {
            return URL(fileURLWithPath: (configured as NSString).expandingTildeInPath,
                       isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                               in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        return support
            .appendingPathComponent("TermFlow", isDirectory: true)
            .appendingPathComponent("ConnectionLogs", isDirectory: true)
    }

    /// 单个会话的子目录：`<Kind>/<会话名>-<ID前8>`。
    func sessionDirectory(kind: Kind, config: SessionConfig) -> URL {
        let name = Self.safeSegment(config.displayName, fallback: "session")
        let suffix = String(config.id.uuidString.prefix(8)).lowercased()
        return baseDirectory()
            .appendingPathComponent(kind.rawValue, isDirectory: true)
            .appendingPathComponent("\(name)-\(suffix)", isDirectory: true)
    }

    /// 新日志文件 URL（时间戳命名，同秒冲突时追加序号）。
    func newLogURL(kind: Kind, config: SessionConfig, ext: String) -> URL {
        newLogURL(kind: kind,
                  displayName: config.displayName,
                  sessionID: config.id,
                  ext: ext)
    }

    /// 无 SessionConfig 的会话（本机终端）同样按「会话名-ID」分目录。
    func newLogURL(kind: Kind, displayName: String, sessionID: UUID, ext: String) -> URL {
        let name = Self.safeSegment(displayName, fallback: "session")
        let suffix = String(sessionID.uuidString.prefix(8)).lowercased()
        let directory = baseDirectory()
            .appendingPathComponent(kind.rawValue, isDirectory: true)
            .appendingPathComponent("\(name)-\(suffix)", isDirectory: true)
        let stamp = Self.timestamp(Date())
        var candidate = directory.appendingPathComponent("\(stamp).\(ext)")
        var index = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(stamp)-\(index).\(ext)")
            index += 1
        }
        return candidate
    }

    /// 截图默认目录（用户仍可在保存面板中改位置）。
    func screenshotsDirectory() -> URL {
        let configured = TerminalSettings.shared.screenshotDirectory
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if !configured.isEmpty {
            return URL(fileURLWithPath: (configured as NSString).expandingTildeInPath,
                       isDirectory: true)
        }
        return Self.defaultScreenshotsDirectory()
    }

    nonisolated static func defaultScreenshotsDirectory() -> URL {
        let pictures = FileManager.default.urls(for: .picturesDirectory,
                                                in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Pictures", isDirectory: true)
        return pictures.appendingPathComponent("TermFlow Screenshots", isDirectory: true)
    }

    func screenshotURL(config: SessionConfig, date: Date = Date()) -> URL {
        let name = Self.safeSegment(config.displayName, fallback: "RDP")
        let ext = TerminalSettings.shared.screenshotFormat == "jpeg" ? "jpg" : "png"
        return screenshotsDirectory()
            .appendingPathComponent("\(name)-\(Self.fileTimestamp(date)).\(ext)")
    }

    /// 创建父目录（0700）。返回目录 URL。
    @discardableResult
    func ensureDirectory(_ url: URL) throws -> URL {
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        return url
    }

    // MARK: - 活跃文件保护

    func registerActive(_ url: URL) {
        activePaths.insert(url.standardizedFileURL.path)
    }

    func unregisterActive(_ url: URL) {
        activePaths.remove(url.standardizedFileURL.path)
    }

    func isActive(_ url: URL) -> Bool {
        activePaths.contains(url.standardizedFileURL.path)
    }

    // MARK: - 清理（保留天数 + 总容量）

    /// 后台执行清理；返回删除文件数。活跃文件不会被删除。
    func pruneInBackground(completion: (@Sendable (Int) -> Void)? = nil) {
        let settings = TerminalSettings.shared
        let directory = baseDirectory()
        let retentionDays = max(0, settings.connectionLogsRetentionDays)
        let maxBytes = Int64(max(0, settings.connectionLogsMaxMB)) * 1024 * 1024
        let active = activePaths
        DispatchQueue.global(qos: .utility).async {
            let deleted = Self.prune(directory: directory,
                                     retentionDays: retentionDays,
                                     maxBytes: maxBytes,
                                     activePaths: active)
            if let completion {
                DispatchQueue.main.async { completion(deleted) }
            }
        }
    }

    /// 同步清理（测试/设置页“立即清理”）。
    @discardableResult
    func pruneNow() -> Int {
        let settings = TerminalSettings.shared
        return Self.prune(directory: baseDirectory(),
                          retentionDays: max(0, settings.connectionLogsRetentionDays),
                          maxBytes: Int64(max(0, settings.connectionLogsMaxMB)) * 1024 * 1024,
                          activePaths: activePaths)
    }

    nonisolated static func prune(directory: URL,
                                  retentionDays: Int,
                                  maxBytes: Int64,
                                  activePaths: Set<String>,
                                  now: Date = Date()) -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]) else { return 0 }

        struct Entry {
            let url: URL
            let size: Int64
            let modified: Date
        }
        var entries: [Entry] = []
        var staleParts: [URL] = []
        let protected = Set(activePaths.map { URL(fileURLWithPath: $0).standardizedFileURL.path })
        let cutoff = retentionDays > 0
            ? now.addingTimeInterval(-Double(retentionDays) * 24 * 60 * 60)
            : nil

        for case let url as URL in enumerator {
            let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            let path = url.standardizedFileURL.path
            if protected.contains(path) { continue }
            let modified = values?.contentModificationDate ?? .distantPast
            let size = Int64(values?.fileSize ?? 0)
            if url.pathExtension == "part" {
                // 无写入者保护的残留 .part：超过 24 小时视为崩溃遗留，删除。
                if now.timeIntervalSince(modified) > 24 * 60 * 60 {
                    staleParts.append(url)
                }
                continue
            }
            guard ["log", "mp4", "json"].contains(url.pathExtension.lowercased()) else { continue }
            entries.append(Entry(url: url, size: size, modified: modified))
        }

        var deleted = 0
        for url in staleParts {
            if (try? fm.removeItem(at: url)) != nil { deleted += 1 }
        }

        var survivors: [Entry] = []
        for entry in entries {
            if let cutoff, entry.modified < cutoff {
                if (try? fm.removeItem(at: entry.url)) != nil {
                    deleted += 1
                    // 同目录同名 sidecar（.json）一并清理
                    let sidecar = entry.url.deletingPathExtension().appendingPathExtension("json")
                    if sidecar.lastPathComponent != entry.url.lastPathComponent,
                       (try? fm.removeItem(at: sidecar)) != nil {
                        deleted += 1
                    }
                    continue
                }
            }
            survivors.append(entry)
        }

        if maxBytes > 0 {
            var total = survivors.reduce(Int64(0)) { $0 + $1.size }
            if total > maxBytes {
                for entry in survivors.sorted(by: { $0.modified < $1.modified }) {
                    guard total > maxBytes else { break }
                    if (try? fm.removeItem(at: entry.url)) != nil {
                        total -= entry.size
                        deleted += 1
                        let sidecar = entry.url.deletingPathExtension().appendingPathExtension("json")
                        if (try? fm.removeItem(at: sidecar)) != nil { deleted += 1 }
                    }
                }
            }
        }
        return deleted
    }

    // MARK: - 打开 / 定位

    func reveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openBaseDirectory() {
        let directory = baseDirectory()
        do {
            try ensureDirectory(directory)
            NSWorkspace.shared.open(directory)
        } catch {
            NSSound.beep()
        }
    }

    func openSessionDirectory(kind: Kind, config: SessionConfig) {
        let directory = sessionDirectory(kind: kind, config: config)
        do {
            try ensureDirectory(directory)
            NSWorkspace.shared.open(directory)
        } catch {
            NSSound.beep()
        }
    }

    // MARK: - 命名工具

    nonisolated static func safeSegment(_ raw: String, fallback: String) -> String {
        let invalid = CharacterSet(charactersIn: "<>:\"/\\|?*")
            .union(.controlCharacters)
        var scalars = String.UnicodeScalarView()
        for scalar in raw.unicodeScalars {
            if invalid.contains(scalar) {
                scalars.append(UnicodeScalar(95)!) // _
            } else {
                scalars.append(scalar)
            }
        }
        var text = String(scalars)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        if text.isEmpty { text = fallback }
        if text.count > 48 { text = String(text.prefix(48)) }
        return text.isEmpty ? fallback : text
    }

    nonisolated static func timestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return formatter.string(from: date)
    }

    nonisolated static func fileTimestamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
