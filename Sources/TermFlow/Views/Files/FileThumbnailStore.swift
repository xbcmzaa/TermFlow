import AppKit
import ImageIO
import SwiftUI

// MARK: - 文件缩略图缓存（TF-SFTP-REDESIGN-01 Phase 1）
//
// 目标：列表里能给图片一个真实缩略图，同时绝不拖慢文件浏览。
// - 只在图标视图（以及属性面板）使用；列表行不取缩略图；
// - 只解码「缩略图尺寸」（ImageIO downsample），不把原图整份解进内存；
// - 本地与远程共用一份 LRU（160 项），同一路径同一时间只跑一个任务；
// - 远程读取按 `FileThumbnailPolicy` 限流（并发 2、单张最多 512KB），失败安静回退类型图标。

/// 解码结果跨线程传递的包装：`CGImage` 不可变，可在后台解码后交给主线程包装成 `NSImage`。
struct ThumbnailBitmap: @unchecked Sendable {
    let cgImage: CGImage
}

/// 缩略图解码器：只产出小尺寸位图，避免把 20MB 原图读进内存。
enum ThumbnailDecoder {
    /// 缩略图最长边像素（Retina 下 2x 也够用）
    static let maxPixelSize = 256

    static func bitmap(url: URL) -> ThumbnailBitmap? {
        guard let source = CGImageSourceCreateWithURL(
            url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else { return nil }
        return bitmap(source: source)
    }

    static func bitmap(data: Data) -> ThumbnailBitmap? {
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            [kCGImageSourceShouldCache: false] as CFDictionary
        ) else { return nil }
        return bitmap(source: source)
    }

    private static func bitmap(source: CGImageSource) -> ThumbnailBitmap? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return ThumbnailBitmap(cgImage: cgImage)
    }
}

/// 远程缩略图并发闸门：最多同时读取 N 张，其余排队；不占用传输通道的并发配额。
actor ThumbnailGate {
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) {
        self.limit = max(1, limit)
    }

    func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { waiters.append($0) }
        active += 1
    }

    func release() {
        active = max(0, active - 1)
        guard active < limit, !waiters.isEmpty else { return }
        waiters.removeFirst().resume()
    }
}

/// 缩略图 LRU 缓存（主线程持有，命中即返回，不做任何 IO）。
@MainActor
final class FileThumbnailStore {
    static let shared = FileThumbnailStore()

    /// 缓存上限：160 张 256px 缩略图，最坏约 40MB，且只有图标视图会填进来。
    private let limit = 160
    private var cache: [String: NSImage] = [:]
    private var order: [String] = []
    private var inflight: [String: Task<NSImage?, Never>] = [:]
    private let remoteGate = ThumbnailGate(limit: FileThumbnailPolicy.maxConcurrentRemoteLoads)

    func cached(_ key: String) -> NSImage? {
        guard let image = cache[key] else { return nil }
        touch(key)
        return image
    }

    /// 当前缓存条目数（诊断与测试共用；不含正在解码的任务）
    var cachedCount: Int { cache.count }

    /// 命中缓存直接返回；否则合并同一 key 的并发请求，只解一次、只读一次。
    func image(key: String,
               load: @escaping @MainActor () async -> NSImage?) async -> NSImage? {
        if let hit = cached(key) { return hit }
        if let running = inflight[key] { return await running.value }

        let task = Task { @MainActor in await load() }
        inflight[key] = task
        let image = await task.value
        inflight[key] = nil

        if let image { store(image, key: key) }
        return image
    }

    func removeAll() {
        cache.removeAll()
        order.removeAll()
    }

    private func store(_ image: NSImage, key: String) {
        cache[key] = image
        touch(key)
        while order.count > limit {
            let evicted = order.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }

    private func touch(_ key: String) {
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        order.append(key)
    }

    // MARK: 加载入口

    /// 本地图片：后台 downsample 解码，主线程包装 NSImage。
    @MainActor
    static func decodeLocal(url: URL) async -> NSImage? {
        let bitmap = await Task.detached(priority: .utility) {
            ThumbnailDecoder.bitmap(url: url)
        }.value
        return bitmap.map(makeImage)
    }

    /// 远程图片：限流读取文件头 → 后台解码。任何一步失败都安静回退类型图标。
    @MainActor
    static func decodeRemote(entry: RemoteEntry, session: SFTPSession) async -> NSImage? {
        let gate = shared.remoteGate
        await gate.acquire()
        let data = await session.readFilePreview(entry,
                                                maxBytes: FileThumbnailPolicy.maxRemoteBytes)
        await gate.release()
        guard let data, !data.isEmpty else { return nil }

        let bitmap = await Task.detached(priority: .utility) {
            ThumbnailDecoder.bitmap(data: data)
        }.value
        return bitmap.map(makeImage)
    }

    private static func makeImage(_ bitmap: ThumbnailBitmap) -> NSImage {
        NSImage(cgImage: bitmap.cgImage,
                size: NSSize(width: bitmap.cgImage.width, height: bitmap.cgImage.height))
    }
}
