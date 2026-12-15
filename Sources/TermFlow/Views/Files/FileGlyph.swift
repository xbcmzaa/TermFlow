import SwiftUI

// MARK: - 统一文件图标（TF-SFTP-REDESIGN-01 Phase 1）
//
// 所有文件列表 / 图标视图 / 属性面板都只通过这个组件画图标：
// - 目录：自绘矢量文件夹（两片式，跟随深浅色），不再用 `folder.fill` 的单色剪影；
// - 文件：SF Symbol + 类别/语言色；
// - 隐藏条目整体压暗但保留真实类型图标；
// - 符号链接叠加链接角标，特殊目录叠加齿轮角标。
//
// 规格计算在 Features/Files/FileGlyphSpec.swift（纯逻辑，无 SwiftUI 依赖）。

struct FileGlyph: View {
    let spec: FileGlyphSpec
    /// 图标高度（与 SF Symbol 字号等价，便于沿用既有密度令牌）
    var size: CGFloat = 13
    /// 是否绘制角标（极小尺寸如 8pt 时可关闭，避免糊成一团）
    var showsBadge: Bool = true

    init(spec: FileGlyphSpec, size: CGFloat = 13, showsBadge: Bool = true) {
        self.spec = spec
        self.size = size
        self.showsBadge = showsBadge
    }

    init(name: String,
         isDirectory: Bool,
         isSymlink: Bool = false,
         isHidden: Bool? = nil,
         size: CGFloat = 13,
         showsBadge: Bool = true) {
        self.init(spec: FileGlyphSpec.resolve(name: name,
                                              isDirectory: isDirectory,
                                              isSymlink: isSymlink,
                                              isHidden: isHidden),
                  size: size,
                  showsBadge: showsBadge)
    }

    private var boxWidth: CGFloat { (size * 1.26).rounded() }
    private var boxHeight: CGFloat { (size * 1.18).rounded() }

    private var badgeSymbol: String? {
        if spec.showsLinkBadge { return "arrow.turn.up.right" }
        return spec.folderBadge
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            base
            if showsBadge, let badgeSymbol, size >= 9 {
                badge(badgeSymbol)
                    .offset(x: size * 0.10, y: size * 0.06)
            }
        }
        .frame(width: boxWidth, height: boxHeight, alignment: .bottomLeading)
        .opacity(spec.isHidden ? 0.60 : 1)
    }

    @ViewBuilder
    private var base: some View {
        switch spec.shape {
        case .folder(let role):
            FolderGlyphArt(role: role, tint: spec.tint.color)
                .frame(width: size * 1.18, height: size)
        case .file:
            Image(systemName: spec.symbol)
                .font(.system(size: size, weight: .regular))
                .foregroundStyle(spec.tint.color)
                .frame(width: size * 1.18, height: size)
        }
    }

    /// 角标：实心圆 + 反色符号。用中性色而不是类别色，保证在任何类别图标上都读得清。
    private func badge(_ symbol: String) -> some View {
        let diameter = max(6, size * 0.66)
        return Image(systemName: symbol)
            .font(.system(size: diameter * 0.62, weight: .bold))
            .foregroundStyle(TermFlowPalette.panelBackground)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(TermFlowPalette.textSecondary))
            .overlay(Circle().strokeBorder(TermFlowPalette.panelBackground.opacity(0.55), lineWidth: 0.5))
    }
}

// MARK: - 矢量文件夹造型

/// 文件夹剪影：左上标签 + 右下主体，一次 Path 画完，避免拼接两层矩形出现接缝。
private struct FolderSilhouette: Shape {
    /// 圆角
    var radius: CGFloat
    /// 标签宽度占整体宽度的比例
    var tabRatio: CGFloat
    /// 标签肩部高度占整体高度的比例
    var tabHeightRatio: CGFloat

    func path(in rect: CGRect) -> Path {
        let w = rect.width
        let h = rect.height
        let r = min(radius, min(w, h) * 0.28)
        let tabW = w * tabRatio
        let tabH = h * tabHeightRatio
        // 标签右肩过渡长度（保持小圆角，不做出夸张的斜切）
        let shoulder = min(w * 0.16, h * 0.16)

        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY),
                          control: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + tabW - shoulder, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.minX + tabW, y: rect.minY + tabH),
                          control: CGPoint(x: rect.minX + tabW + shoulder * 0.1, y: rect.minY + tabH * 0.9))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY + tabH))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + tabH + r),
                          control: CGPoint(x: rect.maxX, y: rect.minY + tabH))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY),
                          control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r),
                          control: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// 两片式文件夹：后片（含标签）+ 前片（略浅/略深一档），靠明度差体现厚度。
private struct FolderGlyphArt: View {
    let role: FolderGlyphRole
    let tint: Color

    private var isMuted: Bool { role == .hidden || role == .special }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let h = geo.size.height
            let radius = max(1.2, h * 0.16)
            let backOpacity: Double = isMuted ? 0.40 : 0.58
            let frontOpacity: Double = isMuted ? 0.58 : 0.92
            let frontHeight = h * 0.72

            ZStack(alignment: .topLeading) {
                // 后片：完整剪影（标签在上方露出来）
                FolderSilhouette(radius: radius,
                                 tabRatio: 0.46,
                                 tabHeightRatio: 0.20)
                    .fill(tint.opacity(backOpacity))
                // 前片：顶边平直、只保留底部与右上的圆角，读起来是「文件夹前片」
                // 而不是叠了三张卡片
                UnevenRoundedRectangle(topLeadingRadius: 0,
                                       bottomLeadingRadius: radius,
                                       bottomTrailingRadius: radius,
                                       topTrailingRadius: radius * 0.9,
                                       style: .continuous)
                    .fill(tint.opacity(frontOpacity))
                    .frame(width: w, height: frontHeight)
                    .offset(y: h - frontHeight)
            }
        }
    }
}

// MARK: - 带缩略图的图标（图片优先缩略图，失败回退类型图标）

/// 本地图片缩略图；非图片或读取失败时回退到统一文件图标。
struct LocalFileGlyph: View {
    let entry: LocalEntry
    var size: CGFloat = 13

    @State private var image: NSImage?

    private var fallback: FileGlyphSpec {
        FileGlyphSpec.resolve(name: entry.name, isDirectory: entry.isDirectory)
    }

    var body: some View {
        Group {
            if let image, !entry.isDirectory {
                ThumbnailImage(image: image, size: size)
            } else {
                FileGlyph(spec: fallback, size: size)
            }
        }
        .task(id: thumbnailKey) {
            guard !entry.isDirectory,
                  FileThumbnailPolicy.canThumbnail(name: entry.name, size: entry.size) else { return }
            image = await FileThumbnailStore.shared.image(key: thumbnailKey) {
                await FileThumbnailStore.decodeLocal(url: entry.url)
            }
        }
    }

    private var thumbnailKey: String {
        "local:\(entry.url.path):\(entry.modificationDate?.timeIntervalSince1970 ?? 0)"
    }
}

/// 远程图片缩略图；按 `FileThumbnailPolicy` 限流限字节，失败回退类型图标。
struct RemoteFileGlyph: View {
    let entry: RemoteEntry
    let session: SFTPSession
    var size: CGFloat = 13

    @State private var image: NSImage?

    private var fallback: FileGlyphSpec {
        FileGlyphSpec.resolve(name: entry.name,
                              isDirectory: entry.isDirectory,
                              isSymlink: entry.isSymlink)
    }

    var body: some View {
        Group {
            if let image, !entry.isDirectory {
                ThumbnailImage(image: image, size: size)
            } else {
                FileGlyph(spec: fallback, size: size)
            }
        }
        .task(id: thumbnailKey) {
            guard !entry.isDirectory,
                  FileThumbnailPolicy.canThumbnail(name: entry.name, size: entry.size) else { return }
            image = await FileThumbnailStore.shared.image(key: thumbnailKey) {
                await FileThumbnailStore.decodeRemote(entry: entry, session: session)
            }
        }
    }

    private var thumbnailKey: String {
        let stamp = entry.modificationDate?.timeIntervalSince1970 ?? 0
        return "remote:\(entry.absolutePath):\(stamp)"
    }
}

/// 缩略图统一外观：等比缩放 + 细边框，尺寸与图标视图单元一致。
struct ThumbnailImage: View {
    let image: NSImage
    let size: CGFloat

    var body: some View {
        Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .background(
                RoundedRectangle(cornerRadius: max(2, size * 0.12), style: .continuous)
                    .fill(TermFlowPalette.panelSubBackground)
            )
            .clipShape(RoundedRectangle(cornerRadius: max(2, size * 0.12), style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: max(2, size * 0.12), style: .continuous)
                    .strokeBorder(TermFlowPalette.divider, lineWidth: 0.5)
            )
    }
}
