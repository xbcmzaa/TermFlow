import Foundation
import AppKit

// MARK: - 本地文件浏览器（SFTP 双栏窗口左栏数据源 / v0.13.0）
// 直接 FileManager 列目录；排序：目录优先 + 名称本地化比较；隐藏文件默认不显示。
// （由 v0.7 旧 UI LocalBrowser 移植，适配 TermFlow）

struct LocalEntry: Identifiable, Hashable {
    let name: String
    let url: URL
    let isDirectory: Bool
    let size: UInt64?
    let modificationDate: Date?
    /// 是否为符号链接（TF-SFTP-REDESIGN-01 Phase 2：树形视图与链接角标用）
    var isSymlink: Bool = false

    var id: String { url.path }

    var sizeLabel: String {
        FileSizeFormatter.string(size, isDirectory: isDirectory)
    }
}

@MainActor
final class LocalBrowser: ObservableObject {
    @Published private(set) var currentURL: URL
    @Published private(set) var entries: [LocalEntry] = []
    @Published private(set) var listing = false
    @Published private(set) var statusMessage: String?

    init(startAt: URL? = nil) {
        self.currentURL = startAt ?? FileManager.default.homeDirectoryForCurrentUser
        list(self.currentURL)
    }

    func list(_ url: URL) {
        listing = true
        statusMessage = nil
        Task {
            do {
                // P8-B：不再在数据层跳过隐藏文件，交给 FilePaneQuery 的 showsHidden
                // 统一过滤（本地/远程同规则、每栏独立开关）
                let children = try FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey,
                                                .contentModificationDateKey, .isSymbolicLinkKey],
                    options: []
                )
                var items: [LocalEntry] = []
                for child in children {
                    let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey,
                                                                    .contentModificationDateKey,
                                                                    .isSymbolicLinkKey])
                    items.append(LocalEntry(
                        name: child.lastPathComponent,
                        url: child,
                        isDirectory: values?.isDirectory ?? false,
                        size: values?.fileSize.map(UInt64.init),
                        modificationDate: values?.contentModificationDate,
                        isSymlink: values?.isSymbolicLink ?? false
                    ))
                }
                entries = items.sorted { a, b in
                    if a.isDirectory != b.isDirectory { return a.isDirectory }
                    return a.name.localizedCompare(b.name) == .orderedAscending
                }
                // P8-C1：成功列出才提交路径；失败保持原目录与原列表（导航失败不污染状态）
                currentURL = url
            } catch {
                statusMessage = "读取本地目录失败：\(error.localizedDescription)"
            }
            listing = false
        }
    }

    func refresh() { list(currentURL) }

    func enter(_ entry: LocalEntry) {
        guard entry.isDirectory else { return }
        list(entry.url)
    }

    func goUp() {
        let parent = currentURL.deletingLastPathComponent()
        if parent.path != currentURL.path {
            list(parent)
        }
    }

    /// 本地快捷位置
    static let quickLocations: [(String, URL)] = {
        let fm = FileManager.default
        var result: [(String, URL)] = []
        if let desktop = fm.urls(for: .desktopDirectory, in: .userDomainMask).first {
            result.append(("桌面", desktop))
        }
        if let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            result.append(("下载", downloads))
        }
        // v0.28.65：设置页可自定义下载目录；存在时替换默认「下载」入口
        let customDownload = UserDefaults.standard.string(forKey: "sftp.downloadDirectory") ?? ""
        if !customDownload.isEmpty, fm.fileExists(atPath: customDownload) {
            result.removeAll { $0.0 == "下载" }
            result.append(("下载", URL(fileURLWithPath: customDownload)))
        }
        if let documents = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            result.append(("文稿", documents))
        }
        result.append(("主目录", fm.homeDirectoryForCurrentUser))
        return result
    }()
}