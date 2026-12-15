import Foundation

// MARK: - 文件图标规格（TF-SFTP-REDESIGN-01 Phase 1）
//
// 把「一个条目该长什么样」收敛成一份纯数据规格：目录角色 + 文件类型 + 语言色 +
// 隐藏/符号链接标记。视图层（Views/Files/FileGlyph.swift）只负责按规格绘制，
// 不再各自 `Image(systemName: entry.isDirectory ? "folder.fill" : "doc.fill")`。
//
// 这里不发任何远端请求、不读磁盘、不import SwiftUI，可被测试直接覆盖。

/// 目录在列表中的角色：不同角色共用同一套文件夹造型，只换色调与角标，
/// 避免同一列里出现四五种风格不同的文件夹。
enum FolderGlyphRole: String, Codable, CaseIterable, Sendable {
    /// 普通文件夹
    case standard
    /// 当前目录（列表里极少出现，留给面包屑/树形视图）
    case current
    /// 上级目录
    case parent
    /// 隐藏文件夹（以 . 开头）
    case hidden
    /// 特殊用途目录（依赖缓存、构建产物、版本库元数据等）
    case special
    /// 指向目录的符号链接
    case symlink
}

/// 一个条目的完整图标规格。
struct FileGlyphSpec: Equatable, Sendable {

    enum Shape: Equatable, Sendable {
        case folder(FolderGlyphRole)
        case file(symbol: String, tint: FileIconTint, category: FileVisualCategory)
    }

    let shape: Shape
    /// 代码/配置类文件的语言（识别不了为 nil，不猜测）
    let language: FileLanguage?
    /// 是否隐藏条目（隐藏条目仍保留真实类型图标，只是整体压暗）
    let isHidden: Bool
    /// 是否需要叠加链接角标（文件符号链接与目录符号链接都适用）
    let showsLinkBadge: Bool

    var isDirectory: Bool {
        if case .folder = shape { return true }
        return false
    }

    var category: FileVisualCategory {
        switch shape {
        case .folder: return .folder
        case .file(_, _, let category): return category
        }
    }

    /// SF Symbol 名；目录返回占位符号（视图层用矢量造型，不直接画这个）
    var symbol: String {
        switch shape {
        case .folder: return "folder.fill"
        case .file(let symbol, _, _): return symbol
        }
    }

    var tint: FileIconTint {
        switch shape {
        case .folder(let role):
            switch role {
            case .hidden, .special: return .gray
            default: return .folder
            }
        case .file(_, let tint, _): return tint
        }
    }

    /// 目录角标符号（特殊目录齿轮 / 上级目录箭头）；普通与隐藏目录无角标
    var folderBadge: String? {
        switch shape {
        case .folder(.special): return "gearshape.fill"
        case .folder(.parent): return "arrow.up"
        case .folder(.current): return "arrow.down"
        case .folder(.hidden), .folder(.standard), .folder(.symlink): return nil
        case .file: return nil
        }
    }

    /// 是否是符号链接目录（造型仍是文件夹，链接标识用角标表达）
    var isSymlinkFolder: Bool {
        if case .folder(.symlink) = shape { return true }
        return false
    }

    /// 类型描述：目录 / 语言 / 扩展名（属性面板与 MP-Finder 的「种类」列共用）
    var kindLabel: String {
        switch shape {
        case .folder: return "文件夹"
        case .file(_, _, let category):
            if let language { return language.displayName }
            switch category {
            case .markdown: return "Markdown"
            case .pdf: return "PDF 文稿"
            case .image: return "图像"
            case .video: return "视频"
            case .audio: return "音频"
            case .archive: return "压缩包"
            case .executable: return "可执行文件"
            case .config: return "配置文件"
            case .data: return "数据文件"
            case .key: return "密钥/证书"
            case .document: return "文稿"
            case .spreadsheet: return "表格"
            case .presentation: return "演示文稿"
            case .script: return "脚本"
            case .code: return "源代码"
            case .text: return "文本"
            case .folder: return "文件夹"
            case .other: return "文件"
            }
        }
    }

    // MARK: 解析

    /// 统一入口：目录角色 / 文件类型 / 语言 / 隐藏 / 符号链接一次算清。
    /// - Parameter isHidden: 传入真实隐藏标记（本地可来自 FileManager）；为 nil 时按文件名推断。
    static func resolve(name: String,
                        isDirectory: Bool,
                        isSymlink: Bool = false,
                        isHidden: Bool? = nil) -> FileGlyphSpec {
        let hidden = isHidden ?? isHiddenName(name)

        if isDirectory {
            let role = folderRole(name: name, isSymlink: isSymlink, isHidden: hidden)
            return FileGlyphSpec(shape: .folder(role),
                                 language: nil,
                                 isHidden: hidden && role == .hidden,
                                 showsLinkBadge: isSymlink)
        }

        let descriptor = FileIconResolver.resolve(name: name, isDirectory: false)
        return FileGlyphSpec(shape: .file(symbol: descriptor.symbol,
                                          tint: descriptor.tint,
                                          category: descriptor.category),
                             language: FileIconResolver.language(for: name),
                             isHidden: hidden,
                             showsLinkBadge: isSymlink)
    }

    /// `.` / `..` / 隐藏 / 特殊目录 / 链接 → 角色
    static func folderRole(name: String, isSymlink: Bool, isHidden: Bool) -> FolderGlyphRole {
        if name == "." { return .current }
        if name == ".." { return .parent }
        if isSymlink { return .symlink }
        if isHidden { return .hidden }
        if specialFolderNames.contains(name.lowercased()) { return .special }
        return .standard
    }

    static func isHiddenName(_ name: String) -> Bool {
        name.hasPrefix(".") && name != "." && name != ".."
    }

    /// 常见「基础设施」目录：依赖缓存、构建产物、版本库元数据等。
    /// 只影响图标色调/角标，不影响可见性与排序。
    static let specialFolderNames: Set<String> = [
        "node_modules", "__pycache__", "venv", ".venv", "vendor", "pods",
        "deriveddata", ".build", "build", "dist", "target", "out",
        ".git", ".svn", ".hg", ".ssh", ".config", ".cache", ".gradle", ".cargo",
        ".idea", ".vscode", ".next", ".nuxt", "coverage", "tmp", "temp", "logs",
    ]
}

// MARK: - 缩略图适用性（视图层与测试共用同一判定）
//
// 只有「确实能渲染、体积可接受」的图片才去取缩略图；其他一律回退类型图标。
// 远程缩略图必须经过这个闸门，避免在大目录里对一堆 GIF/SVG/超大图滥发读请求。

enum FileThumbnailPolicy {
    /// 可生成缩略图的扩展名（ImageIO 能直接解码的位图格式）
    static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "bmp", "tiff", "tif", "heic", "heif", "webp", "ico",
    ]

    /// 单张缩略图最多读取的远程字节数（只取文件头，足够解码常见图片）
    static let maxRemoteBytes: UInt64 = 512 * 1024

    /// 超过这个体积不取缩略图（避免把大图整份搬到内存/网络）
    static let maxSourceBytes: UInt64 = 24 * 1024 * 1024

    /// 同时进行的远程缩略图读取上限（不占用传输通道的并发配额）
    static let maxConcurrentRemoteLoads = 2

    static func canThumbnail(name: String, size: UInt64?) -> Bool {
        let lower = name.lowercased()
        guard let dot = lower.lastIndex(of: "."), dot > lower.startIndex else { return false }
        let ext = String(lower[lower.index(after: dot)...])
        guard supportedExtensions.contains(ext) else { return false }
        if let size, size > maxSourceBytes { return false }
        return true
    }
}
