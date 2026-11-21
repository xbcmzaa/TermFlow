import Foundation

// MARK: - 本地跨栏复制执行器（TF-FMTS P8-C4）
//
// 纯 Foundation 逻辑，供 TransferManager 的 `.localCopy` 任务调用，也可脱离
// 调度器独立测试。安全规则：
//  - 禁止源 = 目标、禁止目录复制进自身或其子目录
//  - 复制一律先落到目标目录内的唯一临时名，再原子替换/改名提交
//    （复用 TransferManager.finalizeLocal 的替换与回滚语义）
//  - 取消/失败只清理临时文件，绝不触碰已存在的目标文件

// MARK: - 拖入落点规划（跨窗口/跨栏拖拽）
//
// 拖拽落点必须是**松手的那一栏**，不是「对侧」：跨窗口拖到别人的本地栏时按对侧语义落盘，
// 文件会跑到另一个窗格的目录里（对侧是远程时甚至被直接上传），用户看到的就是「拷不过去」。

enum LocalDropPlan {

    /// 过滤掉「拖回文件自己所在目录」的源（Finder 同语义：无操作，不报错、不建任务）
    static func copySources(_ urls: [URL], into destination: URL) -> [URL] {
        let target = normalizedPath(destination)
        return urls.filter { normalizedPath($0.deletingLastPathComponent()) != target }
    }

    /// 路径比较用归一化：标准化的同时去掉尾部斜杠（`/a/b/` 与 `/a/b` 视为同一目录）
    private static func normalizedPath(_ url: URL) -> String {
        var path = url.standardizedFileURL.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        return path
    }
}

enum LocalFileCopier {
    enum GuardError: LocalizedError, Equatable {
        case sourceMissing(String)
        case samePath(String)
        case directoryIntoSelf(String)

        var errorDescription: String? {
            switch self {
            case .sourceMissing(let name): return "源不存在：\(name)"
            case .samePath(let name): return "「\(name)」的源与目标是同一个文件"
            case .directoryIntoSelf(let name): return "不能把目录「\(name)」复制到它自身或其子目录里"
            }
        }
    }

    struct ScanResult: Sendable {
        /// (源文件 URL, 相对路径, 字节大小)
        var files: [(url: URL, relativePath: String, size: UInt64)] = []
        /// 相对目录路径（保证空目录与嵌套结构落位）
        var directories: [String] = []
        var totalBytes: UInt64 = 0
    }

    // MARK: 防护校验

    /// 入队前的路径防护。`targetName` 为冲突策略解析后的最终目标名（nil = 保持原名）。
    static func validate(source: URL, destinationDirectory: URL, targetName: String?) throws {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDir) else {
            throw GuardError.sourceMissing(source.lastPathComponent)
        }
        let finalName = targetName ?? source.lastPathComponent
        let target = destinationDirectory.appendingPathComponent(finalName).standardizedFileURL
        let sourceStd = source.standardizedFileURL

        if target.path == sourceStd.path {
            throw GuardError.samePath(finalName)
        }
        // 目录 → 自身子目录（target 落在源目录内部）
        if isDir.boolValue, target.path.hasPrefix(sourceStd.path + "/") {
            throw GuardError.directoryIntoSelf(finalName)
        }
    }

    // MARK: 递归扫描

    /// 展开复制计划：目录递归出文件与子目录清单（relativePath 以被复制目录自身为根）。
    /// `onProgress` 每 128 项回调一次真实计数（P8-D6 扫描进度；调用方负责跨线程）。
    static func scan(source: URL,
                     targetName: String?,
                     onProgress: (@Sendable (TransferScanProgress) -> Void)? = nil) throws -> ScanResult {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: source.path, isDirectory: &isDir) else {
            throw GuardError.sourceMissing(source.lastPathComponent)
        }
        var result = ScanResult()
        guard isDir.boolValue else {
            let size = (try? fm.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.uint64Value ?? 0
            result.files.append((source, "", size))
            result.totalBytes = size
            return result
        }

        var sinceReport = 0
        func reportIfNeeded() {
            guard let onProgress else { return }
            sinceReport += 1
            if sinceReport >= 128 {
                sinceReport = 0
                onProgress(TransferScanProgress(files: result.files.count,
                                                directories: result.directories.count,
                                                bytes: result.totalBytes))
            }
        }

        // 结构与 TransferManager.collectTree 相同的遍历语义，但保留相对路径前缀
        func walk(_ url: URL, relative: String) {
            var children: [URL] = []
            if let items = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: []) {
                children = items
            }
            for child in children {
                let childRelative = relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent
                let values = try? child.resourceValues(forKeys: [.isDirectoryKey])
                if values?.isDirectory == true {
                    result.directories.append(childRelative)
                    walk(child, relative: childRelative)
                } else {
                    let size = (try? child.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                    result.files.append((child, childRelative, UInt64(size)))
                    result.totalBytes += UInt64(size)
                }
                reportIfNeeded()
            }
        }
        walk(source, relative: "")
        if let onProgress {
            onProgress(TransferScanProgress(files: result.files.count,
                                            directories: result.directories.count,
                                            bytes: result.totalBytes))
        }
        _ = targetName   // 目录改名在任务层处理（targetPath 已含新名）
        return result
    }

    // MARK: 单文件流式复制

    /// 打开源文件的读取句柄（供执行器分块读取）。
    /// 执行循环在调用方（nonisolated 上下文）内完成：每块之间跨 actor 检查暂停/取消
    /// 并上报进度，块 IO 本身阻塞后台线程池而不阻塞主线程。
    static func openReader(_ source: URL) throws -> FileHandle {
        try FileHandle(forReadingFrom: source)
    }

    /// 创建并打开目标临时文件（截断式：恢复/重试时从头复制）。
    static func createTemp(at tempPath: URL) throws -> FileHandle {
        guard FileManager.default.createFile(atPath: tempPath.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try FileHandle(forWritingTo: tempPath)
    }

    /// 源/产物大小一致性校验（尽早失败；finalizeLocal 还有第二道）。
    static func sourceSize(of source: URL) -> UInt64? {
        (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? NSNumber)?.uint64Value
    }
}
