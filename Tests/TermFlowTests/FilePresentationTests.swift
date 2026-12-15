import Testing
import Foundation
@testable import TermFlow

// MARK: - 文件表现层（TF-NETCATTY-01）
//
// 只覆盖可测的纯逻辑：图标类别/回退、大小格式化、密度与列持久化、
// 窄窗口工具栏收纳、并发设置应用。视图渲染本身由构建与人工验收覆盖。

@Suite("文件表现层（TF-NETCATTY-01）")
struct FilePresentationTests {

    @Test func 目录与符号链接使用专用图标() {
        let folder = FileIconResolver.resolve(name: "src", isDirectory: true)
        #expect(folder.symbol == "folder.fill")
        #expect(folder.tint == .folder)

        // 符号链接不再用箭头顶替类型：真实类型图标保留，链接标识由 FileGlyph 角标表达
        let link = FileGlyphSpec.resolve(name: "config.yaml", isDirectory: false, isSymlink: true)
        #expect(link.showsLinkBadge)
        #expect(link.category == .config)
        #expect(link.language == .yaml)
    }

    @Test func 已知扩展名映射到类别与配色() {
        #expect(FileIconResolver.resolve(name: "report.pdf", isDirectory: false).category == .pdf)
        #expect(FileIconResolver.resolve(name: "report.pdf", isDirectory: false).tint == .red)
        #expect(FileIconResolver.resolve(name: "data.csv", isDirectory: false).category == .spreadsheet)
        #expect(FileIconResolver.resolve(name: "main.swift", isDirectory: false).category == .code)
        #expect(FileIconResolver.resolve(name: "run.sh", isDirectory: false).category == .script)
        #expect(FileIconResolver.resolve(name: "photo.png", isDirectory: false).category == .image)
        #expect(FileIconResolver.resolve(name: "bundle.tar.gz", isDirectory: false).category == .archive)
        #expect(FileIconResolver.resolve(name: "server.pem", isDirectory: false).category == .key)
        #expect(FileIconResolver.resolve(name: ".env", isDirectory: false).category == .config)
        #expect(FileIconResolver.resolve(name: "Dockerfile", isDirectory: false).category == .code)
    }

    @Test func 未知扩展名统一回退() {
        for name in ["blob.qqq", "no-extension", "trailingdot."] {
            let icon = FileIconResolver.resolve(name: name, isDirectory: false)
            #expect(icon.symbol == "doc.fill", "\(name) 应回退到统一文件图标")
            #expect(icon.category == .other)
            #expect(icon.tint == .secondary)
        }
    }

    @Test func 大小格式化统一且不伪造() {
        #expect(FileSizeFormatter.string(0) == "0 B")
        #expect(FileSizeFormatter.string(512) == "512 B")
        #expect(FileSizeFormatter.string(1024) == "1.0 KB")
        #expect(FileSizeFormatter.string(1536) == "1.5 KB")
        #expect(FileSizeFormatter.string(1024 * 1024) == "1.0 MB")
        #expect(FileSizeFormatter.string(nil) == "—")
        #expect(FileSizeFormatter.string(1_048_576, isDirectory: true) == "—")
        #expect(FileSizeFormatter.string(42, isDirectory: false) == "42 B")
    }

    @Test func 密度与列按栏持久化() {
        let suite = "tf.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        var settings = FilePaneSettings()
        settings.query.searchText = "log"
        settings.query.sortKey = .size
        settings.viewMode = .detail
        settings.density = .compact
        settings.columns.showsPermissions = false
        settings.save(side: "left", defaults: defaults)

        let loaded = FilePaneSettings.load(side: "left", defaults: defaults)
        #expect(loaded.query.searchText == "log")
        #expect(loaded.query.sortKey == .size)
        #expect(loaded.viewMode == .detail)
        #expect(loaded.density == .compact)
        #expect(loaded.columns.showsPermissions == false)
        // 另一栏必须是默认值，不能被左栏污染
        let right = FilePaneSettings.load(side: "right", defaults: defaults)
        #expect(right.density == .standard)
        #expect(right.query.searchText.isEmpty)
    }

    @Test func 旧设置JSON缺少新字段时保留原有查询() throws {
        let legacy = """
        {"query":{"searchText":"nginx","sortKey":"modified","ascending":false,"showsHidden":true,"groupByTime":true},"viewMode":"detail"}
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(FilePaneSettings.self, from: legacy)
        #expect(decoded.query.searchText == "nginx")
        #expect(decoded.query.showsHidden)
        #expect(decoded.query.groupByTime)
        #expect(decoded.viewMode == .detail)
        #expect(decoded.density == .standard)
        #expect(decoded.columns == FilePaneColumns())
    }

    @Test func 窄窗口工具栏收纳规则() {
        #expect(FileToolbarLayout.isCompact(width: 419))
        #expect(!FileToolbarLayout.isCompact(width: 420))

        let full = FileToolbarLayout.resolve(compact: false)
        #expect(full.inline.contains(.refresh))
        #expect(full.inline.contains(.sort))
        #expect(full.inline.contains(.display))
        #expect(full.overflow.contains(.upload))

        let compact = FileToolbarLayout.resolve(compact: true)
        #expect(compact.inline == [.source, .back, .up, .search])
        #expect(compact.overflow.contains(.refresh))
        #expect(compact.overflow.contains(.sort))
        #expect(compact.overflow.contains(.display))
        #expect(compact.overflow.contains(.forward))
        #expect(!compact.inline.contains(.refresh))
    }

    @Test @MainActor func 并发设置真正作用于调度器() async {
        let manager = TransferManager(
            scheduler: TransferScheduler(maxConcurrent: 3),
            quarantineStore: InMemoryQuarantineStore()
        )
        #expect(await manager.currentMaxConcurrentUploads() == 3)

        await manager.applyMaxConcurrentUploads(6).value
        #expect(await manager.currentMaxConcurrentUploads() == 6)

        await manager.applyMaxConcurrentUploads(99).value
        #expect(await manager.currentMaxConcurrentUploads() == 8)

        await manager.applyMaxConcurrentUploads(0).value
        #expect(await manager.currentMaxConcurrentUploads() == 1)
    }
}
