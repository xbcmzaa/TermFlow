import Foundation

// MARK: - 文件夹上传策略器（v0.13.0"智能文件夹上传"）
// 根据本地目录统计 + 远端能力（tar/gzip 可用性）择优：
//   - 单文件/空目录 → 直传
//   - 文件数 ≥ 15 且远端有 tar+gzip → 本地打包 tar.gz → 上传单文件 → 远端解包（海量小文件最快）
//   - 其余多文件 → 并发直传（4 路上限）
// 决策函数为纯函数，单元测试覆盖。

struct SFTPUploadStatistics: Equatable, Sendable {
    let fileCount: Int
    let totalBytes: UInt64
}

enum SFTPUploadMode: String, Equatable, Sendable {
    case single
    case concurrent
    case compress
}

enum SFTPUploadPlanner {

    /// 目录文件统计（递归；跳过隐藏文件与符号链接目录环）
    static func statistics(for url: URL) -> SFTPUploadStatistics {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            return SFTPUploadStatistics(fileCount: 0, totalBytes: 0)
        }
        if !isDir.boolValue {
            let size = (try? fm.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
            return SFTPUploadStatistics(fileCount: 1, totalBytes: (size ?? 0))
        }
        var count = 0
        var bytes: UInt64 = 0
        if let en = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let item as URL in en {
                let v = try? item.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                if v?.isRegularFile == true {
                    count += 1
                    bytes += UInt64(v?.fileSize ?? 0)
                }
            }
        }
        return SFTPUploadStatistics(fileCount: count, totalBytes: bytes)
    }

    /// 择优决策
    static func decide(stats: SFTPUploadStatistics, hasTarGzip: Bool) -> SFTPUploadMode {
        if stats.fileCount <= 1 { return .single }
        if hasTarGzip && stats.fileCount >= 15 { return .compress }
        return .concurrent
    }
}