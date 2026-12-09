import Foundation
import Metal
import TermFlowIronRDP

/// Phase 2：IronRDP BGRA 帧的 Metal 数据通道。
///
/// 范围：
/// - 把 Rust 解码出的 BGRA32 帧（整帧或脏矩形）上传到 `bgra8Unorm` 纹理；
/// - 提供离屏 readback，供探针/单测验证 GPU 路径像素正确；
/// - 不包含窗口/CAMetalLayer 呈现与 AVC/VideoToolbox（下一步接入），
///   也不改动现有 `RDPMetalView` 的帧调度。
public final class RDPIronMetalPresenter {
    public enum PresenterError: Error, CustomStringConvertible {
        case noDevice
        case noQueue
        case invalidFrame
        case textureCreationFailed
        case commandBufferFailed(String)

        public var description: String {
            switch self {
            case .noDevice: return "no Metal device"
            case .noQueue: return "no Metal command queue"
            case .invalidFrame: return "invalid frame dimensions/rects"
            case .textureCreationFailed: return "MTLTexture creation failed"
            case .commandBufferFailed(let reason): return "Metal command failed: \(reason)"
            }
        }
    }

    public let device: MTLDevice
    private let queue: MTLCommandQueue
    private var texture: MTLTexture?
    private var textureWidth = 0
    private var textureHeight = 0

    public init?() {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        guard let queue = device.makeCommandQueue() else { return nil }
        self.device = device
        self.queue = queue
    }

    public var metalDeviceName: String { device.name }

    public var currentSize: (width: Int, height: Int) { (textureWidth, textureHeight) }

    private func ensureTexture(width: Int, height: Int) throws {
        if texture != nil, width == textureWidth, height == textureHeight { return }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        descriptor.usage = [.shaderRead, .shaderWrite]
        // 与 RDPMetalView 一致：CPU 脏区上传走 shared 纹理。
        // private 纹理在大尺寸 replaceRegion 下会触发驱动 tiled 转换崩溃（本机复现）。
        descriptor.storageMode = .shared
        guard let created = device.makeTexture(descriptor: descriptor) else {
            throw PresenterError.textureCreationFailed
        }
        texture = created
        textureWidth = width
        textureHeight = height
    }

    /// 上传一帧。`dirty` 为空表示整帧；否则只更新给定矩形。
    /// `base` 指向 `stride * height` 字节的 BGRA32 缓冲。
    public func upload(width: Int, height: Int, stride: Int,
                       base: UnsafePointer<UInt8>, dirty: [TFIronRect]) throws {
        guard width > 0, height > 0, stride >= width * 4 else {
            throw PresenterError.invalidFrame
        }
        try ensureTexture(width: width, height: height)
        guard let texture else { throw PresenterError.textureCreationFailed }

        let regions = dirty.isEmpty
            ? [TFIronRect(x: 0, y: 0, w: Int32(width), h: Int32(height))]
            : dirty
        for rect in regions {
            let x = Int(rect.x)
            let y = Int(rect.y)
            let w = Int(rect.w)
            let h = Int(rect.h)
            guard w > 0, h > 0, x >= 0, y >= 0, x + w <= width, y + h <= height else {
                continue
            }
            let region = MTLRegionMake2D(x, y, w, h)
            texture.replace(
                region: region,
                mipmapLevel: 0,
                withBytes: base + y * stride + x * 4,
                bytesPerRow: stride
            )
        }
    }

    /// 把当前纹理复制到共享缓冲并读回（调试/单测；不用于实时呈现）。
    public func readback() throws -> (width: Int, height: Int, bytesPerRow: Int, data: [UInt8]) {
        guard let texture else { throw PresenterError.invalidFrame }
        let bytesPerRow = textureWidth * 4
        let length = bytesPerRow * textureHeight
        guard let buffer = device.makeBuffer(length: length, options: .storageModeShared) else {
            throw PresenterError.commandBufferFailed("readback buffer allocation")
        }
        guard let commandBuffer = queue.makeCommandBuffer() else {
            throw PresenterError.commandBufferFailed("command buffer allocation")
        }
        guard let blit = commandBuffer.makeBlitCommandEncoder() else {
            throw PresenterError.commandBufferFailed("blit encoder allocation")
        }
        blit.copy(from: texture,
                  sourceSlice: 0, sourceLevel: 0,
                  sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                  sourceSize: MTLSize(width: textureWidth, height: textureHeight, depth: 1),
                  to: buffer,
                  destinationOffset: 0,
                  destinationBytesPerRow: bytesPerRow,
                  destinationBytesPerImage: length)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        if let error = commandBuffer.error {
            throw PresenterError.commandBufferFailed(error.localizedDescription)
        }
        let pointer = buffer.contents().bindMemory(to: UInt8.self, capacity: length)
        let data = [UInt8](UnsafeBufferPointer(start: pointer, count: length))
        return (textureWidth, textureHeight, bytesPerRow, data)
    }
}
