import Foundation

extension Notification.Name {
    /// 日志开始/结束/收藏/删除后广播，日志工作台据此自动刷新。
    static let connectionLogArchiveDidChange = Notification.Name("termflow.connectionLogArchiveDidChange")
}

/// 连接日志目录的只读索引（复用 ConnectionLogStore 的落盘结构）。
///
/// 列表元数据来自文件旁的 `.json` sidecar；旧版本没有 sidecar 的日志会从
/// 目录名/文件名推导，保证升级后历史记录仍可见。SSH 文本日志与 RDP 录像
/// 统一进同一时间线，与 Netcatty 的日志列表一致。
struct ConnectionLogEntry: Identifiable, Equatable, Sendable {
    enum Kind: String, Sendable {
        case terminal
        case local
        case remoteDesktop

        var title: String {
            switch self {
            case .terminal: return "终端"
            case .local: return "本机终端"
            case .remoteDesktop: return "远程桌面"
            }
        }

        var icon: String {
            switch self {
            case .terminal: return "terminal"
            case .local: return "desktopcomputer"
            case .remoteDesktop: return "video"
            }
        }

        var protocolLabel: String {
            switch self {
            case .terminal: return "SSH"
            case .local: return "本地"
            case .remoteDesktop: return "RDP"
            }
        }
    }

    let id: String
    let kind: Kind
    let fileURL: URL
    let displayName: String
    let host: String
    let username: String
    let localUsername: String
    let localHostname: String
    let startedAt: Date
    let endedAt: Date?
    let byteSize: Int64
    let saved: Bool
    let resolution: String?

    var duration: TimeInterval? {
        guard let endedAt, endedAt > startedAt else { return nil }
        return endedAt.timeIntervalSince(startedAt)
    }

    var day: Date {
        Calendar.current.startOfDay(for: startedAt)
    }

    /// 用户列展示的 `localUser@localHost`。
    var localIdentity: String {
        localUsername.isEmpty ? localHostname : "\(localUsername)@\(localHostname)"
    }

    /// 返回仅修改收藏标记的副本（批量收藏时避免逐条重扫目录）。
    func withSaved(_ saved: Bool) -> ConnectionLogEntry {
        ConnectionLogEntry(id: id, kind: kind, fileURL: fileURL,
                           displayName: displayName, host: host,
                           username: username, localUsername: localUsername,
                           localHostname: localHostname, startedAt: startedAt,
                           endedAt: endedAt, byteSize: byteSize,
                           saved: saved, resolution: resolution)
    }
}

/// sidecar 元数据的进程内缓存：目录重复扫描（收藏、刷新、外部变更）时
/// 只在 sidecar 的 mtime/size 变化后重新读盘与解析 JSON。容量有界，避免无界增长。
private final class SidecarMetadataCache: @unchecked Sendable {
    private struct Entry {
        let modified: Date
        let size: Int
        let meta: [String: Any]?
    }

    private let lock = NSLock()
    private var store: [String: Entry] = [:]
    private var limit = 4096

    func lookup(path: String, modified: Date, size: Int) -> ([String: Any]?, Bool) {
        lock.lock(); defer { lock.unlock() }
        if let entry = store[path], entry.modified == modified, entry.size == size {
            return (entry.meta, true)
        }
        return (nil, false)
    }

    func insert(_ meta: [String: Any]?, path: String, modified: Date, size: Int) {
        lock.lock(); defer { lock.unlock() }
        if store.count >= limit { store.removeAll(keepingCapacity: true) }
        store[path] = Entry(modified: modified, size: size, meta: meta)
    }
}

enum ConnectionLogArchive {
    private static let sidecarCache = SidecarMetadataCache()

    static func sidecarURL(for fileURL: URL) -> URL {
        fileURL.deletingPathExtension().appendingPathExtension("json")
    }

    /// 带缓存的 sidecar 读取：命中且 mtime/size 未变时跳过读盘与 JSON 解析。
    static func cachedMetadata(_ url: URL,
                               fileManager: FileManager = .default) -> [String: Any]? {
        guard let values = try? url.resourceValues(
            forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                      .contentModificationDateKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= 512 * 1024 else {
            return nil
        }
        let modified = values.contentModificationDate ?? .distantPast
        let path = url.path
        let (cached, hit) = sidecarCache.lookup(path: path, modified: modified, size: size)
        if hit { return cached }
        let meta = readMetadata(url, fileManager: fileManager)
        sidecarCache.insert(meta, path: path, modified: modified, size: size)
        return meta
    }

    /// 扫描根目录下的 `.log` / `.mp4`（跳过 `.part` 与 sidecar）。
    static func scan(directory: URL,
                     fileManager: FileManager = .default) -> [ConnectionLogEntry] {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                                         .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }

        let defaultUser = NSUserName()
        let defaultHost = ProcessInfo.processInfo.hostName
        var entries: [ConnectionLogEntry] = []
        for case let url as URL in enumerator {
            if entries.count >= 10_000 { break }
            let ext = url.pathExtension.lowercased()
            guard ext == "log" || ext == "mp4" else { continue }
            let values = try? url.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                          .creationDateKey, .contentModificationDateKey])
            // 符号链接已由 isSymbolicLink 判定，无需再调 destinationOfSymbolicLink（每文件一次多余系统调用）
            guard let values, values.isRegularFile == true, values.isSymbolicLink != true else { continue }

            let meta = cachedMetadata(sidecarURL(for: url), fileManager: fileManager) ?? [:]
            let kind: ConnectionLogEntry.Kind
            if ext == "mp4" {
                kind = .remoteDesktop
            } else if (meta["protocol"] as? String)?.lowercased() == "local"
                        || url.pathComponents.contains("Local") {
                kind = .local
            } else {
                kind = .terminal
            }
            let modDate = values.contentModificationDate ?? Date()
            let creationDate = values.creationDate ?? modDate
            let sessionName = meta["session"] as? String
            let hostName = meta["host"] as? String
            // 只有缺字段的旧日志才做目录名正则推导，避免每条都跑正则
            let fallback: (name: String, host: String)? =
                (sessionName != nil && hostName != nil) ? nil : fallbackName(for: url)

            let startedAt = parseISODate(meta["startedAt"] as? String)
                ?? parseFilenameDate(url.deletingPathExtension().lastPathComponent)
                ?? creationDate
            let endedAt: Date?
            if let raw = parseISODate(meta["endedAt"] as? String) {
                endedAt = raw
            } else if kind == .remoteDesktop,
                      let seconds = meta["durationSeconds"] as? Double, seconds > 0 {
                endedAt = startedAt.addingTimeInterval(seconds)
            } else if kind == .terminal {
                endedAt = modDate > startedAt ? modDate : nil
            } else {
                endedAt = nil
            }

            let resolution: String?
            if let width = meta["width"] as? Int, let height = meta["height"] as? Int {
                resolution = "\(width)×\(height)"
            } else {
                resolution = nil
            }

            entries.append(ConnectionLogEntry(
                id: url.standardizedFileURL.path,
                kind: kind,
                fileURL: url,
                displayName: sessionName ?? fallback?.name ?? "会话",
                host: hostName ?? fallback?.name ?? "会话",
                username: (meta["username"] as? String) ?? "",
                localUsername: (meta["localUsername"] as? String) ?? defaultUser,
                localHostname: (meta["localHostname"] as? String) ?? defaultHost,
                startedAt: startedAt,
                endedAt: endedAt,
                byteSize: Int64(values.fileSize ?? 0),
                saved: (meta["saved"] as? Bool) ?? false,
                resolution: resolution
            ))
        }
        return entries.sorted { $0.startedAt > $1.startedAt }
    }

    static func setSaved(_ saved: Bool, for fileURL: URL, notify: Bool = true) throws {
        let sidecar = sidecarURL(for: fileURL)
        var payload = readMetadata(sidecar) ?? [:]
        payload["saved"] = saved
        if payload["session"] == nil {
            payload["session"] = fallbackName(for: fileURL).name
        }
        try write(payload, to: sidecar)
        if notify {
            NotificationCenter.default.post(name: .connectionLogArchiveDidChange, object: nil)
        }
    }

    static func delete(_ fileURL: URL, fileManager: FileManager = .default, notify: Bool = true) throws {
        if fileManager.fileExists(atPath: fileURL.path) {
            try fileManager.removeItem(at: fileURL)
        }
        let sidecar = sidecarURL(for: fileURL)
        if fileManager.fileExists(atPath: sidecar.path) {
            try fileManager.removeItem(at: sidecar)
        }
        if notify {
            NotificationCenter.default.post(name: .connectionLogArchiveDidChange, object: nil)
        }
    }

    /// 会话日志开始时写入元数据（由 TerminalSession 调用）。
    static func writeSessionMetadata(for fileURL: URL, config: SessionConfig, startedAt: Date) {
        let payload: [String: Any] = [
            "session": config.displayName,
            "host": config.host,
            "port": config.port,
            "username": config.username,
            "protocol": "ssh",
            "startedAt": isoString(startedAt),
            "localUsername": NSUserName(),
            "localHostname": ProcessInfo.processInfo.hostName,
            "saved": false,
        ]
        try? write(payload, to: sidecarURL(for: fileURL))
        NotificationCenter.default.post(name: .connectionLogArchiveDidChange, object: nil)
    }

    /// 本机终端日志开始：写入独立协议标记，日志列表据此区分「本地 / SSH / RDP」。
    static func writeLocalSessionMetadata(for fileURL: URL, title: String, startedAt: Date) {
        let payload: [String: Any] = [
            "session": title,
            "host": ProcessInfo.processInfo.hostName,
            "port": 0,
            "username": NSUserName(),
            "protocol": "local",
            "startedAt": isoString(startedAt),
            "localUsername": NSUserName(),
            "localHostname": ProcessInfo.processInfo.hostName,
            "saved": false,
        ]
        try? write(payload, to: sidecarURL(for: fileURL))
        NotificationCenter.default.post(name: .connectionLogArchiveDidChange, object: nil)
    }

    /// 会话日志结束时补齐结束时间/字节数；保留用户已收藏标记。
    static func finalizeSessionMetadata(for fileURL: URL, endedAt: Date) {
        let sidecar = sidecarURL(for: fileURL)
        var payload = readMetadata(sidecar) ?? [:]
        payload["endedAt"] = isoString(endedAt)
        if let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber {
            payload["bytes"] = size.intValue
        }
        try? write(payload, to: sidecar)
        NotificationCenter.default.post(name: .connectionLogArchiveDidChange, object: nil)
    }

    // MARK: - Sidecar I/O

    static func readMetadata(_ url: URL,
                             fileManager: FileManager = .default) -> [String: Any]? {
        guard fileManager.fileExists(atPath: url.path) else { return nil }
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey,
                                                            .isSymbolicLinkKey,
                                                            .fileSizeKey]),
              values.isRegularFile == true,
              values.isSymbolicLink != true,
              let size = values.fileSize, size > 0, size <= 512 * 1024,
              let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func write(_ payload: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: payload,
                                              options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                               ofItemAtPath: url.path)
    }

    // MARK: - 推导旧日志

    private static func fallbackName(for fileURL: URL) -> (name: String, host: String) {
        let folder = fileURL.deletingLastPathComponent().lastPathComponent
        let name = folder.replacingOccurrences(
            of: #"-[0-9a-fA-F]{8}$"#, with: "", options: .regularExpression)
        let resolved = name.isEmpty ? "会话" : name
        return (resolved, resolved)
    }

    /// 日期格式化器创建开销大，复用实例并用锁保证跨线程安全。
    private static let dateLock = NSLock()
    nonisolated(unsafe) private static let filenameDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss"
        return formatter
    }()
    nonisolated(unsafe) private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    nonisolated(unsafe) private static let isoBasicFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func parseFilenameDate(_ stem: String) -> Date? {
        // 文件名为 yyyy-MM-dd'T'HH-mm-ss（同秒冲突时带 -2 后缀）。
        let prefix = String(stem.prefix(19))
        dateLock.lock(); defer { dateLock.unlock() }
        return filenameDateFormatter.date(from: prefix)
    }

    static func parseISODate(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        dateLock.lock(); defer { dateLock.unlock() }
        if let date = isoFractionalFormatter.date(from: raw) { return date }
        return isoBasicFormatter.date(from: raw)
    }

    static func isoString(_ date: Date) -> String {
        dateLock.lock(); defer { dateLock.unlock() }
        return isoFractionalFormatter.string(from: date)
    }
}

/// 日志目录的可观察索引；文件扫描/删除在后台队列，主线程只发布结果。
@MainActor
final class ConnectionLogLibrary: ObservableObject {
    @Published private(set) var entries: [ConnectionLogEntry] = []
    @Published private(set) var isLoading = false
    @Published var lastError: String?

    private var reloadTask: Task<Void, Never>?

    /// 重新扫描目录。会话日志写入/结束时会产生多次通知，`debounced` 用于合并，
    /// 避免短时间内重复全目录扫描。
    func reload(debounced: Bool = false) {
        reloadTask?.cancel()
        let directory = ConnectionLogStore.shared.baseDirectory()
        isLoading = true
        reloadTask = Task { [weak self] in
            if debounced {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled else { return }
            let scanned = await Task.detached(priority: .userInitiated) {
                ConnectionLogArchive.scan(directory: directory)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.entries = scanned
            self.isLoading = false
        }
    }

    /// 收藏：先就地更新 UI，再把 sidecar 写入放到后台，避免主线程做文件 I/O；
    /// 本库已是唯一消费者，不再广播通知触发整目录重扫。
    func setSaved(_ saved: Bool, entry: ConnectionLogEntry) {
        if let index = entries.firstIndex(where: { $0.id == entry.id }) {
            entries[index] = entries[index].withSaved(saved)
        }
        writeSaved(saved, urls: [entry.fileURL])
    }

    /// 批量收藏：一次更新内存，后台批量写 sidecar。
    func setSaved(_ saved: Bool, for batch: [ConnectionLogEntry]) {
        guard !batch.isEmpty else { return }
        let ids = Set(batch.map(\.id))
        for index in entries.indices where ids.contains(entries[index].id) {
            entries[index] = entries[index].withSaved(saved)
        }
        writeSaved(saved, urls: batch.map(\.fileURL))
    }

    private func writeSaved(_ saved: Bool, urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task.detached(priority: .utility) { [weak self] in
            var failed = 0
            for url in urls {
                do { try ConnectionLogArchive.setSaved(saved, for: url, notify: false) }
                catch { failed += 1 }
            }
            if failed > 0 {
                await MainActor.run { self?.lastError = "\(failed) 条收藏更新失败" }
            }
        }
    }

    func delete(_ entry: ConnectionLogEntry) { delete([entry]) }

    /// 批量删除：先从内存移除，再后台删文件；不触发整目录重扫。
    func delete(_ batch: [ConnectionLogEntry]) {
        guard !batch.isEmpty else { return }
        let ids = Set(batch.map(\.id))
        entries.removeAll { ids.contains($0.id) }
        let urls = batch.map(\.fileURL)
        Task.detached(priority: .utility) { [weak self] in
            var failed = 0
            for url in urls {
                do { try ConnectionLogArchive.delete(url, notify: false) }
                catch { failed += 1 }
            }
            if failed > 0 {
                await MainActor.run { self?.lastError = "\(failed) 条日志删除失败" }
            }
        }
    }

    func deleteUnsaved(_ candidates: [ConnectionLogEntry]) {
        delete(candidates.filter { !$0.saved })
    }
}
