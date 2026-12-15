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
    case markdown
    case other
}

// MARK: - 代码语言识别（TF-SFTP-REDESIGN-01 Phase 1）
//
// 只做「可识别」的轻量判定：扩展名 → 语言。用于给代码/配置类文件更精确的配色与提示，
// 不做语法检测，也不读文件内容（不发任何请求、不碰磁盘）。

enum FileLanguage: String, Codable, CaseIterable, Sendable {
    case swift
    case python
    case javascript
    case typescript
    case html
    case css
    case json
    case yaml
    case toml
    case shell
    case sql
    case ruby
    case go
    case rust
    case java
    case kotlin
    case c
    case cpp
    case php
    case lua
    case perl
    case dart
    case csharp
    case scala
    case elixir
    case vue
    case svelte
    case dockerfile
    case makefile

    /// 展示名（属性面板 / 类型列 / Tooltip 共用，保持同一口径）
    var displayName: String {
        switch self {
        case .swift: return "Swift"
        case .python: return "Python"
        case .javascript: return "JavaScript"
        case .typescript: return "TypeScript"
        case .html: return "HTML"
        case .css: return "CSS"
        case .json: return "JSON"
        case .yaml: return "YAML"
        case .toml: return "TOML"
        case .shell: return "Shell"
        case .sql: return "SQL"
        case .ruby: return "Ruby"
        case .go: return "Go"
        case .rust: return "Rust"
        case .java: return "Java"
        case .kotlin: return "Kotlin"
        case .c: return "C"
        case .cpp: return "C++"
        case .php: return "PHP"
        case .lua: return "Lua"
        case .perl: return "Perl"
        case .dart: return "Dart"
        case .csharp: return "C#"
        case .scala: return "Scala"
        case .elixir: return "Elixir"
        case .vue: return "Vue"
        case .svelte: return "Svelte"
        case .dockerfile: return "Dockerfile"
        case .makefile: return "Makefile"
        }
    }

    /// 语言色：同一类别内用克制、可区分的色调，不改变图标风格
    var tint: FileIconTint {
        switch self {
        case .swift: return .orange
        case .python: return .blue
        case .javascript: return .yellow
        case .typescript: return .blue
        case .html: return .orange
        case .css: return .cyan
        case .json: return .amber
        case .yaml, .toml: return .purple
        case .shell: return .green
        case .sql: return .blue
        case .ruby: return .red
        case .go: return .cyan
        case .rust: return .orange
        case .java: return .red
        case .kotlin: return .purple
        case .c, .cpp: return .blue
        case .php: return .purple
        case .lua: return .blue
        case .perl: return .cyan
        case .dart: return .cyan
        case .csharp: return .purple
        case .scala: return .red
        case .elixir: return .purple
        case .vue: return .green
        case .svelte: return .red
        case .dockerfile: return .cyan
        case .makefile: return .gray
        }
    }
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

    /// 目录 / 扩展名 → SF Symbol + 类别色。
    ///
    /// 符号链接不再「用箭头顶替文件类型」：类型图标保留，链接标识由 `FileGlyph` 叠加
    /// （见 Features/Files/FileGlyphSpec.swift）。这样 `config.yaml -> prod.yaml`
    /// 仍然一眼是配置文件，而不是所有链接长得一模一样。
    static func resolve(name: String,
                        isDirectory: Bool) -> FileIconDescriptor {
        if isDirectory {
            return descriptor(for: .folder)
        }
        let category = category(for: name)
        return descriptor(for: category, language: language(for: name))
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

    /// 扩展名 / 特殊文件名 → 语言（识别不了返回 nil，不做猜测）。
    static func language(for name: String) -> FileLanguage? {
        let lower = name.lowercased()
        if let special = specialLanguages[lower] { return special }

        guard let dot = lower.lastIndex(of: "."), dot > lower.startIndex else {
            return nil
        }
        let ext = String(lower[lower.index(after: dot)...])
        return languageExtensions[ext]
    }

    private static func descriptor(for category: FileVisualCategory,
                                   language: FileLanguage? = nil) -> FileIconDescriptor {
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
            // Swift 有官方 SF Symbol，可以直接用真正的语言标识
            if language == .swift {
                return FileIconDescriptor(symbol: "swift", tint: .orange, category: .code)
            }
            return FileIconDescriptor(symbol: "chevron.left.forwardslash.chevron.right",
                                      tint: language?.tint ?? .yellow,
                                      category: .code)
        case .script:
            return FileIconDescriptor(symbol: "terminal.fill",
                                      tint: language?.tint ?? .green,
                                      category: .script)
        case .config:
            return FileIconDescriptor(symbol: "curlybraces",
                                      tint: language?.tint ?? .orange,
                                      category: .config)
        case .data:
            return FileIconDescriptor(symbol: "cylinder.fill",
                                      tint: language?.tint ?? .blue,
                                      category: .data)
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
        case .markdown:
            return FileIconDescriptor(symbol: "text.alignleft", tint: .blue, category: .markdown)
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

    /// 无扩展名/点开头的常见文件 → 语言
    private static let specialLanguages: [String: FileLanguage] = [
        "dockerfile": .dockerfile,
        "makefile": .makefile,
        "cmakelists.txt": .makefile,
        ".bashrc": .shell,
        ".zshrc": .shell,
        ".profile": .shell,
        ".bash_profile": .shell,
        ".zprofile": .shell,
    ]

    private static let languageExtensions: [String: FileLanguage] = {
        var map: [String: FileLanguage] = [:]
        func add(_ language: FileLanguage, _ extensions: [String]) {
            for ext in extensions { map[ext] = language }
        }
        add(.swift, ["swift"])
        add(.python, ["py", "pyi", "pyw"])
        add(.javascript, ["js", "jsx", "mjs", "cjs"])
        add(.typescript, ["ts", "tsx", "mts", "cts"])
        add(.html, ["html", "htm", "xhtml"])
        add(.css, ["css", "scss", "sass", "less"])
        add(.json, ["json", "json5", "jsonc"])
        add(.yaml, ["yml", "yaml"])
        add(.toml, ["toml"])
        add(.shell, ["sh", "bash", "zsh", "fish", "bashrc", "zshrc", "ksh"])
        add(.sql, ["sql"])
        add(.ruby, ["rb", "rake", "gemspec"])
        add(.go, ["go"])
        add(.rust, ["rs"])
        add(.java, ["java"])
        add(.kotlin, ["kt", "kts"])
        add(.c, ["c", "h"])
        add(.cpp, ["cc", "cpp", "cxx", "hpp", "hh", "hxx", "m", "mm"])
        add(.php, ["php"])
        add(.lua, ["lua"])
        add(.perl, ["pl", "pm"])
        add(.dart, ["dart"])
        add(.csharp, ["cs"])
        add(.scala, ["scala", "sc"])
        add(.elixir, ["ex", "exs"])
        add(.vue, ["vue"])
        add(.svelte, ["svelte"])
        return map
    }()

    private static let extensionCategories: [String: FileVisualCategory] = {
        var map: [String: FileVisualCategory] = [:]
        func add(_ category: FileVisualCategory, _ extensions: [String]) {
            for ext in extensions { map[ext] = category }
        }
        add(.document, ["doc", "docx", "rtf", "odt", "pages"])
        add(.spreadsheet, ["xls", "xlsx", "csv", "ods", "numbers"])
        add(.presentation, ["ppt", "pptx", "odp", "keynote"])
        add(.pdf, ["pdf"])
        // 代码：语言细分由 languageExtensions 提供，这里只决定「大类」
        add(.code, ["js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts", "vue", "svelte",
                    "c", "cc", "cpp", "cxx", "h", "hpp", "hh", "hxx", "m", "mm",
                    "java", "kt", "kts", "go", "rs", "rb", "rake", "gemspec", "php",
                    "pl", "pm", "lua", "swift", "dart", "cs", "fs", "vb", "scala", "sc",
                    "clj", "ex", "exs", "html", "htm", "xhtml", "css", "scss", "sass", "less",
                    "graphql", "gql", "proto", "gradle", "cmake"])
        add(.script, ["sh", "bash", "zsh", "fish", "ksh", "bat", "cmd", "ps1", "psm1", "awk"])
        // 配置文件：JSON/YAML/TOML 等结构化配置统一进「配置」而不是「代码」，
        // 避免脚本、源码、配置三种东西在列表里长得一样。
        add(.config, ["json", "json5", "jsonc", "xml", "xsl", "xslt", "yml", "yaml",
                      "toml", "ini", "conf", "cfg", "config", "env", "lock", "plist",
                      "properties", "service", "socket", "timer"])
        add(.data, ["db", "sqlite", "sqlite3", "mdb", "accdb", "dat", "bin", "sql"])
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
        add(.markdown, ["md", "markdown", "mdx"])
        add(.text, ["txt", "log", "text", "rst", "adoc"])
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
