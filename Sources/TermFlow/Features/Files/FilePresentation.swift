import Foundation

// MARK: - 文件表现层基础（TF-NETCATTY-01）
//
// 只依赖文件名/类型/符号链接标记，不发任何远端请求。
// 图标与配色只描述「类别」，具体颜色到视图层再映射，避免 Features 层依赖 SwiftUI。

enum FileVisualCategory: String, Codable, CaseIterable, Sendable {
    case folder
    case document
    case spreadsheet
    case presentation
    case pdf
    case code
    case script
    case config
    case data
    case image
    case video
    case audio
    case archive
    case executable
    case key
    case text
    case other
}

enum FileIconTint: String, Codable, CaseIterable, Sendable {
    case folder
    case blue
    case green
    case orange
    case red
    case yellow
    case purple
    case pink
    case cyan
    case amber
    case gray
    case secondary
}

struct FileIconDescriptor: Equatable, Sendable {
    let symbol: String
    let tint: FileIconTint
    let category: FileVisualCategory
}

enum FileIconResolver {

    /// 目录 / 符号链接 / 扩展名 → SF Symbol + 类别色。
    /// 未知扩展名统一回退到 `doc.fill`（不允许每个文件各造一个图标）。
    static func resolve(name: String,
                        isDirectory: Bool,
                        isSymlink: Bool = false) -> FileIconDescriptor {
        if isDirectory {
            return descriptor(for: .folder)
        }
        if isSymlink {
            return FileIconDescriptor(symbol: "arrow.turn.up.right",
                                      tint: .cyan,
                                      category: .other)
        }
        let category = category(for: name)
        return descriptor(for: category)
    }

    /// 仅按名称判断类别；文件名不含扩展名时识别常见无扩展名文件。
    static func category(for name: String) -> FileVisualCategory {
        let lower = name.lowercased()
        if let special = specialNames[lower] { return special }

        guard let dot = name.lastIndex(of: "."), dot > name.startIndex else {
            return .other
        }
        let ext = String(name[name.index(after: dot)...]).lowercased()
        guard !ext.isEmpty else { return .other }
        return extensionCategories[ext] ?? .other
    }

    private static func descriptor(for category: FileVisualCategory) -> FileIconDescriptor {
        switch category {
        case .folder:
            return FileIconDescriptor(symbol: "folder.fill", tint: .folder, category: .folder)
        case .document:
            return FileIconDescriptor(symbol: "doc.text.fill", tint: .blue, category: .document)
        case .spreadsheet:
            return FileIconDescriptor(symbol: "tablecells", tint: .green, category: .spreadsheet)
        case .presentation:
            return FileIconDescriptor(symbol: "rectangle.on.rectangle", tint: .orange, category: .presentation)
        case .pdf:
            return FileIconDescriptor(symbol: "doc.richtext", tint: .red, category: .pdf)
        case .code:
            return FileIconDescriptor(symbol: "chevron.left.forwardslash.chevron.right",
                                      tint: .yellow,
                                      category: .code)
        case .script:
            return FileIconDescriptor(symbol: "terminal.fill", tint: .green, category: .script)
        case .config:
            return FileIconDescriptor(symbol: "gearshape.fill", tint: .gray, category: .config)
        case .data:
            return FileIconDescriptor(symbol: "cylinder.fill", tint: .blue, category: .data)
        case .image:
            return FileIconDescriptor(symbol: "photo.fill", tint: .purple, category: .image)
        case .video:
            return FileIconDescriptor(symbol: "film.fill", tint: .pink, category: .video)
        case .audio:
            return FileIconDescriptor(symbol: "music.note", tint: .green, category: .audio)
        case .archive:
            return FileIconDescriptor(symbol: "archivebox.fill", tint: .amber, category: .archive)
        case .executable:
            return FileIconDescriptor(symbol: "cpu", tint: .red, category: .executable)
        case .key:
            return FileIconDescriptor(symbol: "key.fill", tint: .yellow, category: .key)
        case .text:
            return FileIconDescriptor(symbol: "doc.plaintext", tint: .secondary, category: .text)
        case .other:
            return FileIconDescriptor(symbol: "doc.fill", tint: .secondary, category: .other)
        }
    }

    private static let specialNames: [String: FileVisualCategory] = [
        "dockerfile": .code,
        "makefile": .code,
        "cmakelists.txt": .code,
        "license": .text,
        "notice": .text,
        "readme": .text,
        "changelog": .text,
        ".env": .config,
        ".gitignore": .text,
        ".gitattributes": .text,
        ".bashrc": .script,
        ".zshrc": .script,
        ".profile": .script,
    ]

    private static let extensionCategories: [String: FileVisualCategory] = {
        var map: [String: FileVisualCategory] = [:]
        func add(_ category: FileVisualCategory, _ extensions: [String]) {
            for ext in extensions { map[ext] = category }
        }
        add(.document, ["doc", "docx", "rtf", "odt", "pages"])
        add(.spreadsheet, ["xls", "xlsx", "csv", "ods", "numbers"])
        add(.presentation, ["ppt", "pptx", "odp", "keynote"])
        add(.pdf, ["pdf"])
        add(.code, ["js", "jsx", "mjs", "cjs", "ts", "tsx", "vue", "svelte",
                    "c", "cc", "cpp", "cxx", "h", "hpp", "m", "mm",
                    "java", "kt", "kts", "go", "rs", "rb", "php", "pl", "lua",
                    "swift", "dart", "cs", "fs", "vb", "scala", "clj", "ex", "exs",
                    "html", "htm", "xhtml", "css", "scss", "sass", "less",
                    "json", "json5", "jsonc", "xml", "xsl", "xslt",
                    "yml", "yaml", "toml", "ini", "conf", "cfg", "config",
                    "sql", "graphql", "gql", "proto", "gradle", "cmake"])
        add(.script, ["sh", "bash", "zsh", "fish", "bat", "cmd", "ps1", "psm1", "awk"])
        add(.config, ["env", "lock", "plist", "properties", "service", "socket", "timer"])
        add(.data, ["db", "sqlite", "sqlite3", "mdb", "accdb", "dat", "bin"])
        add(.image, ["jpg", "jpeg", "png", "gif", "bmp", "webp", "svg", "ico",
                     "tif", "tiff", "heic", "heif", "avif", "psd", "ai", "eps", "raw"])
        add(.video, ["mp4", "mkv", "avi", "mov", "wmv", "flv", "webm", "m4v",
                     "3gp", "mpeg", "mpg"])
        add(.audio, ["mp3", "wav", "flac", "aac", "ogg", "m4a", "wma", "opus", "aiff"])
        add(.archive, ["zip", "rar", "7z", "tar", "gz", "bz2", "xz", "tgz", "tbz2",
                       "txz", "lz", "lzma", "zst", "cab", "iso", "dmg", "jar", "war", "ear"])
        add(.executable, ["exe", "msi", "app", "deb", "rpm", "apk", "ipa",
                          "dll", "so", "dylib", "o", "obj", "pyc", "class"])
        add(.key, ["pem", "crt", "cer", "key", "pub", "ppk", "p12", "pfx", "asc", "gpg"])
        add(.text, ["txt", "log", "md", "markdown", "mdx", "text", "rst", "adoc"])
        return map
    }()
}

// MARK: - 统一大小格式化
//
// 1024 进制；B 不带小数，其余保留 1 位；未知/目录返回占位符，不伪装成 0。

enum FileSizeFormatter {
    static let placeholder = "—"

    private static let units = ["B", "KB", "MB", "GB", "TB", "PB"]

    static func string(_ bytes: UInt64?) -> String {
        guard let bytes else { return placeholder }
        return string(bytes)
    }

    static func string(_ bytes: UInt64) -> String {
        let value = Double(bytes)
        if bytes == 0 { return "0 B" }
        var index = 0
        var scaled = value
        while scaled >= 1024, index < units.count - 1 {
            scaled /= 1024
            index += 1
        }
        if index == 0 {
            return "\(bytes) B"
        }
        return String(format: "%.1f %@", locale: Locale(identifier: "en_US_POSIX"), scaled, units[index])
    }

    /// 目录没有大小语义，统一占位。
    static func string(_ bytes: UInt64?, isDirectory: Bool) -> String {
        isDirectory ? placeholder : string(bytes)
    }
}
