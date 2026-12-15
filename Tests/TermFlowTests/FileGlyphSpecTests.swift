import Testing
import Foundation
import AppKit
@testable import TermFlow

// MARK: - 文件图标体系（TF-SFTP-REDESIGN-01 Phase 1）
//
// 覆盖纯逻辑：目录角色、隐藏/符号链接标记、扩展名与语言识别、缩略图准入策略、
// 缩略图 LRU 缓存行为。视图造型本身由构建、截图验收覆盖。

@Suite("文件图标体系（TF-SFTP-REDESIGN-01）")
struct FileGlyphSpecTests {

    // MARK: 目录角色

    @Test func 目录角色区分普通当前上级隐藏特殊与链接() {
        func role(_ name: String, isSymlink: Bool = false) -> FolderGlyphRole? {
            FileGlyphSpec.resolve(name: name, isDirectory: true, isSymlink: isSymlink)
                .folderRoleValue
        }
        #expect(role("src") == .standard)
        #expect(role(".") == .current)
        #expect(role("..") == .parent)
        #expect(role(".git") == .hidden)
        #expect(role("node_modules") == .special)
        #expect(role("node_modules", isSymlink: true) == .symlink)
        #expect(role("current", isSymlink: true) == .symlink)
    }

    @Test func 特殊目录角标只出现在特殊与上级目录() {
        #expect(FileGlyphSpec.resolve(name: "node_modules", isDirectory: true).folderBadge == "gearshape.fill")
        #expect(FileGlyphSpec.resolve(name: "..", isDirectory: true).folderBadge == "arrow.up")
        #expect(FileGlyphSpec.resolve(name: "src", isDirectory: true).folderBadge == nil)
    }

    @Test func 隐藏文件夹压暗且使用中性色() {
        let hidden = FileGlyphSpec.resolve(name: ".ssh", isDirectory: true)
        #expect(hidden.isHidden)
        #expect(hidden.tint == .gray)
        let normal = FileGlyphSpec.resolve(name: "ssh", isDirectory: true)
        #expect(!normal.isHidden)
        #expect(normal.tint == .folder)
    }

    // MARK: 隐藏文件 / 符号链接

    @Test func 隐藏文件保留真实类型图标() {
        let env = FileGlyphSpec.resolve(name: ".env", isDirectory: false)
        #expect(env.isHidden)
        #expect(env.category == .config)
        #expect(env.symbol != "doc.fill")

        let zip = FileGlyphSpec.resolve(name: ".backup.zip", isDirectory: false)
        #expect(zip.isHidden)
        #expect(zip.category == .archive)
    }

    @Test func 文件符号链接保留类型并加链接角标() {
        let link = FileGlyphSpec.resolve(name: "release.pdf", isDirectory: false, isSymlink: true)
        #expect(link.showsLinkBadge)
        #expect(link.category == .pdf)
        #expect(!link.isHidden)
    }

    @Test func 隐藏标记可来自真实属性而非文件名() {
        let spec = FileGlyphSpec.resolve(name: "Secret.txt", isDirectory: false, isHidden: true)
        #expect(spec.isHidden)
        #expect(spec.category == .text)
    }

    // MARK: 文件类型识别

    @Test func Markdown获得独立类别与图标() {
        for name in ["README.md", "NOTES.MARKDOWN", "doc.mdx"] {
            let spec = FileGlyphSpec.resolve(name: name, isDirectory: false)
            #expect(spec.category == .markdown, "\(name)")
            #expect(spec.symbol == "text.alignleft")
        }
    }

    @Test func 结构化配置归入配置类别() {
        for name in ["package.json", "compose.yml", "Cargo.toml", "nginx.conf", "settings.xml"] {
            #expect(FileGlyphSpec.resolve(name: name, isDirectory: false).category == .config, "\(name)")
        }
        #expect(FileGlyphSpec.resolve(name: "package.json", isDirectory: false).language == .json)
        #expect(FileGlyphSpec.resolve(name: "compose.yml", isDirectory: false).language == .yaml)
    }

    @Test func 数据库与SQL归入数据类别() {
        for name in ["app.sqlite", "dump.sql", "data.db"] {
            #expect(FileGlyphSpec.resolve(name: name, isDirectory: false).category == .data, "\(name)")
        }
    }

    @Test func 扩展名大小写不敏感() {
        #expect(FileGlyphSpec.resolve(name: "PHOTO.PNG", isDirectory: false).category == .image)
        #expect(FileGlyphSpec.resolve(name: "Main.SWIFT", isDirectory: false).language == .swift)
        #expect(FileGlyphSpec.resolve(name: "SCRIPT.SH", isDirectory: false).category == .script)
        #expect(FileGlyphSpec.resolve(name: "DOC.PDF", isDirectory: false).category == .pdf)
    }

    @Test func 无扩展名与尾点文件不会显示异常() {
        for name in ["LICENSE-UNKNOWN", "no-extension", "trailingdot.", "_unknown"] {
            let spec = FileGlyphSpec.resolve(name: name, isDirectory: false)
            #expect(spec.category == .other, "\(name)")
            #expect(spec.symbol == "doc.fill", "\(name)")
        }
    }

    // MARK: 语言识别

    @Test func 常见代码与脚本识别到语言() {
        let cases: [(String, FileLanguage)] = [
            ("main.swift", .swift),
            ("app.py", .python),
            ("index.js", .javascript),
            ("view.tsx", .typescript),
            ("index.html", .html),
            ("theme.scss", .css),
            ("deploy.sh", .shell),
            ("Dockerfile", .dockerfile),
            ("Makefile", .makefile),
            (".zshrc", .shell),
            ("server.go", .go),
            ("lib.rs", .rust),
            ("schema.sql", .sql),
        ]
        for (name, language) in cases {
            #expect(FileGlyphSpec.resolve(name: name, isDirectory: false).language == language, "\(name)")
        }
    }

    @Test func Swift与Shell使用语言专属符号与色调() {
        let swift = FileGlyphSpec.resolve(name: "main.swift", isDirectory: false)
        #expect(swift.symbol == "swift")
        #expect(swift.tint == .orange)
        #expect(swift.kindLabel == "Swift")

        let shell = FileGlyphSpec.resolve(name: "deploy.sh", isDirectory: false)
        #expect(shell.symbol == "terminal.fill")
        #expect(shell.tint == .green)
        #expect(shell.kindLabel == "Shell")
    }

    @Test func 未知文件统一回退到默认文件图标() {
        let spec = FileGlyphSpec.resolve(name: "data.qqq", isDirectory: false)
        #expect(spec.symbol == "doc.fill")
        #expect(spec.tint == .secondary)
        #expect(spec.category == .other)
        #expect(spec.language == nil)
        #expect(spec.kindLabel == "文件")
    }

    // MARK: 缩略图准入

    @Test func 缩略图只对受支持位图格式开放() {
        #expect(FileThumbnailPolicy.canThumbnail(name: "photo.png", size: 1024))
        #expect(FileThumbnailPolicy.canThumbnail(name: "PHOTO.JPEG", size: 1024))
        #expect(FileThumbnailPolicy.canThumbnail(name: "anim.gif", size: 1024))
        #expect(!FileThumbnailPolicy.canThumbnail(name: "vector.svg", size: 1024))
        #expect(!FileThumbnailPolicy.canThumbnail(name: "clip.mp4", size: 1024))
        #expect(!FileThumbnailPolicy.canThumbnail(name: "no-extension", size: 1024))
    }

    @Test func 超大图片与未知体积分别处理() {
        #expect(!FileThumbnailPolicy.canThumbnail(name: "huge.png",
                                                 size: FileThumbnailPolicy.maxSourceBytes + 1))
        // 远端拿不到大小时不能一律拒绝，否则 SFTP 图片永远没有缩略图
        #expect(FileThumbnailPolicy.canThumbnail(name: "photo.png", size: nil))
        #expect(FileThumbnailPolicy.maxRemoteBytes == 512 * 1024)
        #expect(FileThumbnailPolicy.maxConcurrentRemoteLoads == 2)
    }

    // MARK: 缩略图解码与缓存

    @Test @MainActor func 缩略图解码限制最长边且坏数据安全回退() throws {
        let url = try makePNG(size: NSSize(width: 640, height: 480))
        defer { try? FileManager.default.removeItem(at: url) }

        let bitmap = try #require(ThumbnailDecoder.bitmap(url: url))
        #expect(max(bitmap.cgImage.width, bitmap.cgImage.height) <= ThumbnailDecoder.maxPixelSize)

        #expect(ThumbnailDecoder.bitmap(data: Data([0x00, 0x01, 0x02])) == nil)
    }

    @Test @MainActor func 缩略图缓存命中后不再重复加载() async throws {
        let store = FileThumbnailStore()
        let image = NSImage(size: NSSize(width: 8, height: 8))
        let counter = Counter()

        let first = await store.image(key: "demo") {
            counter.value += 1
            return image
        }
        let second = await store.image(key: "demo") {
            counter.value += 1
            return image
        }
        #expect(first != nil)
        #expect(second != nil)
        #expect(counter.value == 1)
        #expect(store.cachedCount == 1)
    }

    @Test @MainActor func 加载失败不写入缓存() async {
        let store = FileThumbnailStore()
        let result = await store.image(key: "missing") { nil }
        #expect(result == nil)
        #expect(store.cachedCount == 0)
    }

    @Test @MainActor func 并发请求同一键只加载一次() async {
        let store = FileThumbnailStore()
        let counter = Counter()
        // 四个并发请求同一个 key：只应真正加载一次，其余复用同一个在途任务
        let tasks = (0..<4).map { _ in
            Task { @MainActor in
                await store.image(key: "same") {
                    counter.value += 1
                    try? await Task.sleep(nanoseconds: 30_000_000)
                    return NSImage(size: NSSize(width: 4, height: 4))
                }
            }
        }
        for task in tasks { _ = await task.value }
        #expect(counter.value == 1)
        #expect(store.cachedCount == 1)
    }

    // MARK: 辅助

    /// 生成一张真实 PNG（避免测试依赖外部资源）
    private func makePNG(size: NSSize) throws -> URL {
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.systemBlue.setFill()
        NSRect(origin: .zero, size: size).fill()
        image.unlockFocus()

        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let data = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "FileGlyphSpecTests", code: 1)
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("tf-thumb-\(UUID().uuidString).png")
        try data.write(to: url)
        return url
    }
}

// MARK: - 测试小工具

/// 仅在测试内使用的可变计数器（加载闭包都在 MainActor 上串行执行）
@MainActor
private final class Counter {
    var value = 0
}

// MARK: - 便于断言的便捷访问

extension FileGlyphSpec {
    /// 目录角色（非目录返回 nil），仅用于测试降低嵌套
    var folderRoleValue: FolderGlyphRole? {
        if case .folder(let role) = shape { return role }
        return nil
    }
}
