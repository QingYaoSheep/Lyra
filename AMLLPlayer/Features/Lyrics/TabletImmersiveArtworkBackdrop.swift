import AVFoundation
import CoreGraphics
import Foundation
import QuartzCore
import SwiftUI
import UIKit

enum TabletImmersiveEdge: CaseIterable, Hashable, Sendable {
    case top
    case bottom
    case left
    case right
}

/// All 8 surrounding tiles of a 3×3 mirror grid around the primary cover.
enum TabletImmersiveMirrorTile: CaseIterable, Hashable, Sendable {
    case topLeft
    case top
    case topRight
    case left
    case right
    case bottomLeft
    case bottom
    case bottomRight

    var offset: (dx: Int, dy: Int) {
        switch self {
        case .topLeft: (-1, -1)
        case .top: (0, -1)
        case .topRight: (1, -1)
        case .left: (-1, 0)
        case .right: (1, 0)
        case .bottomLeft: (-1, 1)
        case .bottom: (0, 1)
        case .bottomRight: (1, 1)
        }
    }

    var flipTransform: CGAffineTransform {
        let delta = offset
        return CGAffineTransform(
            scaleX: delta.dx == 0 ? 1 : -1,
            y: delta.dy == 0 ? 1 : -1
        )
    }

    func frame(around cover: CGRect) -> CGRect {
        let delta = offset
        return CGRect(
            x: cover.minX + CGFloat(delta.dx) * cover.width,
            y: cover.minY + CGFloat(delta.dy) * cover.height,
            width: cover.width,
            height: cover.height
        )
    }
}

/// Pure geometry and 2D blur/reflection-ramp profile for iPad `regularExtended` immersive
/// artwork with 100% seamless 8-tile mirror reflections and variable blur on all edges.
struct TabletImmersiveEdgeProfile: Equatable, Sendable {
    static let defaultBlurRadius: CGFloat = 24
    static let reflectionOpacity: CGFloat = 1.0

    let visibleCover: CGRect
    let viewport: CGSize
    let showsLyrics: Bool
    let rtl: Bool
    var blurRadius: CGFloat = Self.defaultBlurRadius
    var topReflectionSpan: CGFloat
    var bottomReflectionSpan: CGFloat
    var leftReflectionSpan: CGFloat
    var rightReflectionSpan: CGFloat

    static func pixelAlignedCover(_ rect: CGRect, scale: CGFloat) -> CGRect {
        let s = max(1, scale.isFinite ? scale : 1)
        let minX = (rect.minX * s).rounded() / s
        let minY = (rect.minY * s).rounded() / s
        let maxX = (rect.maxX * s).rounded() / s
        let maxY = (rect.maxY * s).rounded() / s
        return CGRect(
            x: minX,
            y: minY,
            width: max(1 / s, maxX - minX),
            height: max(1 / s, maxY - minY)
        )
    }

    static func resolve(
        visibleCover: CGRect,
        viewport: CGSize,
        showsLyrics: Bool,
        rtl: Bool = false,
        blurRadius: CGFloat = Self.defaultBlurRadius
    ) -> Self {
        let w = max(1, viewport.width)
        let h = max(1, viewport.height)
        let maxH = max(1, visibleCover.height)
        let maxW = max(1, visibleCover.width)
        let topSpan = min(maxH, max(24, visibleCover.minY * 1.15))
        let bottomSpan = min(maxH, max(160, h - visibleCover.maxY))
        let leftSpan: CGFloat
        let rightSpan: CGFloat
        if showsLyrics {
            let leadingEdge = rtl ? (w - visibleCover.maxX) : visibleCover.minX
            let leadingSpan = min(maxW, max(32, leadingEdge * 1.15))
            let gapToLyrics = rtl ? max(0, visibleCover.minX - w * 0.46) : max(0, w * 0.54 - visibleCover.maxX)
            let trailingSpan = min(maxW, max(120, min(w * 0.20, gapToLyrics + 110)))
            leftSpan = rtl ? trailingSpan : leadingSpan
            rightSpan = rtl ? leadingSpan : trailingSpan
        } else {
            let sideGap = max(0, min(visibleCover.minX, w - visibleCover.maxX))
            let sideSpan = min(maxW, max(80, min(w * 0.22, sideGap * 0.88)))
            leftSpan = sideSpan
            rightSpan = sideSpan
        }
        return Self(
            visibleCover: visibleCover,
            viewport: CGSize(width: w, height: h),
            showsLyrics: showsLyrics,
            rtl: rtl,
            blurRadius: blurRadius.isFinite ? max(0, blurRadius) : Self.defaultBlurRadius,
            topReflectionSpan: topSpan,
            bottomReflectionSpan: bottomSpan,
            leftReflectionSpan: leftSpan,
            rightReflectionSpan: rightSpan
        )
    }

    var coreRect: CGRect {
        let sideInset = min(visibleCover.width * 0.055, 20)
        let topInset = min(visibleCover.height * 0.045, 16)
        let bottomInset = min(visibleCover.height * 0.10, 30)
        let rightBias = showsLyrics && !rtl ? min(visibleCover.width * 0.05, 18) : 0
        let leftBias = showsLyrics && rtl ? min(visibleCover.width * 0.05, 18) : 0
        let minX = visibleCover.minX + sideInset + leftBias
        let maxX = visibleCover.maxX - sideInset - rightBias
        let minY = visibleCover.minY + topInset
        let maxY = visibleCover.maxY - bottomInset
        let safeMaxX = max(minX + 1, maxX)
        let safeMaxY = max(minY + 1, maxY)
        return CGRect(x: minX, y: minY, width: safeMaxX - minX, height: safeMaxY - minY)
    }

    func tileFrame(for tile: TabletImmersiveMirrorTile) -> CGRect {
        tile.frame(around: visibleCover)
    }

    func reflectionFrame(for edge: TabletImmersiveEdge) -> CGRect {
        switch edge {
        case .top:
            return CGRect(
                x: visibleCover.minX,
                y: 0,
                width: max(1, visibleCover.width),
                height: max(0, visibleCover.minY)
            )
        case .bottom:
            let bottom = min(viewport.height, visibleCover.maxY + bottomReflectionSpan)
            return CGRect(
                x: visibleCover.minX,
                y: visibleCover.maxY,
                width: max(1, visibleCover.width),
                height: max(0, bottom - visibleCover.maxY)
            )
        case .left:
            return CGRect(
                x: 0,
                y: visibleCover.minY,
                width: max(0, visibleCover.minX),
                height: max(1, visibleCover.height)
            )
        case .right:
            let right = min(viewport.width, visibleCover.maxX + rightReflectionSpan)
            return CGRect(
                x: visibleCover.maxX,
                y: visibleCover.minY,
                width: max(0, right - visibleCover.maxX),
                height: max(1, visibleCover.height)
            )
        }
    }

    func reflectionOpacity(at point: CGPoint) -> CGFloat {
        let c = visibleCover
        let uLeft = point.x < c.minX ? (c.minX - point.x) / max(1, leftReflectionSpan) : 0
        let uRight = point.x > c.maxX ? (point.x - c.maxX) / max(1, rightReflectionSpan) : 0
        let uTop = point.y < c.minY ? (c.minY - point.y) / max(1, topReflectionSpan) : 0
        let uBottom = point.y > c.maxY ? (point.y - c.maxY) / max(1, bottomReflectionSpan) : 0
        let u = hypot(max(uLeft, uRight), max(uTop, uBottom))
        if u <= 0.16 { return Self.reflectionOpacity }
        if u >= 1.0 { return 0 }
        let t = (u - 0.16) / 0.84
        return Self.reflectionOpacity * (1 - t * t * (3 - 2 * t))
    }

    func blurStrength(at point: CGPoint) -> CGFloat {
        let core = coreRect
        let topEnd = -max(8, visibleCover.minY * 0.18)
        let bottomEnd = min(viewport.height, visibleCover.maxY + bottomReflectionSpan * 0.65)
        let leftEnd = rtl && showsLyrics
            ? max(0, visibleCover.minX - leftReflectionSpan * 0.75)
            : -max(8, visibleCover.minX * 0.18)
        let rightEnd = !rtl && showsLyrics
            ? min(viewport.width, visibleCover.maxX + rightReflectionSpan * 0.75)
            : viewport.width + max(8, (viewport.width - visibleCover.maxX) * 0.18)

        let topT = point.y < core.minY ? Self.smoothstep((core.minY - point.y) / max(1, core.minY - topEnd)) : 0
        let bottomT = point.y > core.maxY
            ? Self.smoothstep((point.y - core.maxY) / max(1, bottomEnd - core.maxY)) : 0
        let leftT = point.x < core.minX ? Self.smoothstep((core.minX - point.x) / max(1, core.minX - leftEnd)) : 0
        let rightT = point.x > core.maxX
            ? Self.smoothstep((point.x - core.maxX) / max(1, rightEnd - core.maxX)) : 0

        let clearFraction = (1 - topT) * (1 - bottomT) * (1 - leftT) * (1 - rightT)
        return min(1, max(0, 1 - clearFraction))
    }

    func scrimFrame() -> CGRect {
        let top = viewport.height * 0.60
        return CGRect(x: 0, y: top, width: viewport.width, height: max(1, viewport.height - top))
    }

    private static func smoothstep(_ progress: CGFloat) -> CGFloat {
        let t = min(1, max(0, progress))
        return t * t * (3 - 2 * t)
    }
}

/// Compact 2D RGBA8 mask builders for `CAFilter("variableBlur")` and 2D radial reflection fade.
enum TabletImmersiveVariableBlurMask {
    static func make(profile: TabletImmersiveEdgeProfile, resolution: Int = 96) -> CGImage? {
        let size = max(4, resolution)
        guard profile.viewport.width > 0, profile.viewport.height > 0 else { return nil }
        return makeRGBAImage(width: size, height: size) { col, row in
            let x = (CGFloat(col) + 0.5) / CGFloat(size) * profile.viewport.width
            let y = (CGFloat(row) + 0.5) / CGFloat(size) * profile.viewport.height
            return profile.blurStrength(at: CGPoint(x: x, y: y))
        }
    }

    static func makeReflectionMask(profile: TabletImmersiveEdgeProfile, resolution: Int = 128) -> CGImage? {
        let size = max(4, resolution)
        guard profile.viewport.width > 0, profile.viewport.height > 0 else { return nil }
        return makeRGBAImage(width: size, height: size) { col, row in
            let x = (CGFloat(col) + 0.5) / CGFloat(size) * profile.viewport.width
            let y = (CGFloat(row) + 0.5) / CGFloat(size) * profile.viewport.height
            return profile.reflectionOpacity(at: CGPoint(x: x, y: y))
        }
    }

    static func makeCoverEdgeFeather(
        size: CGSize,
        insetX: CGFloat,
        insetY: CGFloat,
        resolution: Int = 96
    ) -> CGImage? {
        let dim = max(4, resolution)
        guard size.width > 0, size.height > 0 else { return nil }
        let fx = max(1, min(size.width * 0.45, insetX))
        let fy = max(1, min(size.height * 0.45, insetY))
        return makeRGBAImage(width: dim, height: dim) { col, row in
            let x = (CGFloat(col) + 0.5) / CGFloat(dim) * size.width
            let y = (CGFloat(row) + 0.5) / CGFloat(dim) * size.height
            let left = smoothstep(x / fx)
            let right = smoothstep((size.width - x) / fx)
            let top = smoothstep(y / fy)
            let bottom = smoothstep((size.height - y) / fy)
            return min(1, max(0, left * right * top * bottom))
        }
    }

    private static func smoothstep(_ progress: CGFloat) -> CGFloat {
        let t = min(1, max(0, progress))
        return t * t * (3 - 2 * t)
    }

    private static func makeRGBAImage(width: Int, height: Int, sample: (Int, Int) -> CGFloat) -> CGImage? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for row in 0 ..< height {
            for col in 0 ..< width {
                let alpha = min(1, max(0, sample(col, row)))
                let byte = UInt8(clamping: Int((alpha * 255).rounded()))
                let offset = (row * width + col) * 4
                bytes[offset] = byte
                bytes[offset + 1] = byte
                bytes[offset + 2] = byte
                bytes[offset + 3] = byte
            }
        }
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB)
        else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: space,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}

/// WindowServer `CABackdropLayer` 2D variable blur driven by `TabletImmersiveEdgeProfile`.
@MainActor
final class TabletImmersiveBlurView: UIVisualEffectView {
    private struct ProfileKey: Equatable {
        let vx: Int
        let vy: Int
        let vw: Int
        let vh: Int
        let w: Int
        let h: Int
        let showsLyrics: Bool
        let rtl: Bool

        init(_ profile: TabletImmersiveEdgeProfile) {
            vx = Int((profile.visibleCover.minX * 2).rounded())
            vy = Int((profile.visibleCover.minY * 2).rounded())
            vw = Int((profile.visibleCover.width * 2).rounded())
            vh = Int((profile.visibleCover.height * 2).rounded())
            w = Int((profile.viewport.width * 2).rounded())
            h = Int((profile.viewport.height * 2).rounded())
            showsLyrics = profile.showsLyrics
            rtl = profile.rtl
        }
    }

    private var currentProfile: TabletImmersiveEdgeProfile?
    private var currentMaskImage: CGImage?
    private var maskKey: ProfileKey?
    private var blurRadius: CGFloat = TabletImmersiveEdgeProfile.defaultBlurRadius
    private var appliedRadius: CGFloat = -1
    private var activeFilter: NSObject?
    private var activeMode: ImmersiveBackdropBlurView.Mode = .systemMaterialFallback
    private var reassertScheduled = false

    init() {
        super.init(effect: UIBlurEffect(style: .regular))
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = true
    }

    required init?(coder _: NSCoder) { nil }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        applyFilter(forceReassert: true)
        scheduleDeferredReassert()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let mask, !bounds.isEmpty, mask.frame != bounds {
            mask.frame = bounds
        }
        applyFilter(forceReassert: true)
        scheduleDeferredReassert()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyFilter(forceReassert: true)
        scheduleDeferredReassert()
    }

    func configure(profile: TabletImmersiveEdgeProfile, hidden: Bool) {
        currentProfile = profile
        blurRadius = profile.blurRadius
        isHidden = hidden
        alpha = 1
        if hidden { return }
        applyFilter(forceReassert: false)
    }

    func stop() {
        currentProfile = nil
        currentMaskImage = nil
        maskKey = nil
        appliedRadius = -1
        activeFilter = nil
        reassertScheduled = false
        mask = nil
        if let backdrop = findBackdropLayer(in: layer) {
            backdrop.filters = []
        }
    }

    private func scheduleDeferredReassert() {
        guard !isHidden, window != nil, currentProfile != nil, !reassertScheduled else { return }
        reassertScheduled = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.reassertScheduled = false
            self.applyFilter(forceReassert: false)
        }
    }

    private func applyFilter(forceReassert: Bool) {
        guard !isHidden, let profile = currentProfile else { return }
        let nextKey = ProfileKey(profile)
        let maskChanged = nextKey != maskKey
        let radiusChanged = abs(appliedRadius - blurRadius) > 0.01

        guard let backdrop = findBackdropLayer(in: layer) else {
            activeFilter = nil
            activeMode = .systemMaterialFallback
            applyFallbackMask(profile: profile, rebuild: maskChanged)
            maskKey = nextKey
            appliedRadius = blurRadius
            return
        }

        let currentFilters = backdrop.filters as? [NSObject] ?? []
        let filtersDrifted = blurRadius > 0
            && (activeMode == .variableBlur || activeMode == .gaussianBlurFallback)
            && (activeFilter == nil || currentFilters.count != 1 || currentFilters.first !== activeFilter)
        let overlaysDrifted = hasVisibleSystemOverlay(keeping: backdrop)

        guard forceReassert || maskChanged || radiusChanged || filtersDrifted || overlaysDrifted else { return }

        neutralizeSystemOverlays(keeping: backdrop)

        if blurRadius <= 0 {
            backdrop.filters = []
            activeFilter = nil
            mask = nil
            currentMaskImage = nil
            maskKey = nextKey
            appliedRadius = 0
            return
        }

        if maskChanged || currentMaskImage == nil {
            currentMaskImage = TabletImmersiveVariableBlurMask.make(profile: profile)
            maskKey = nextKey
        }

        if let maskImage = currentMaskImage,
           let filter = makeCAFilter(type: "variableBlur")
        {
            filter.setValue(blurRadius as NSNumber, forKey: "inputRadius")
            filter.setValue(maskImage, forKey: "inputMaskImage")
            filter.setValue(true as NSNumber, forKey: "inputNormalizeEdges")
            backdrop.filters = [filter]
            if backdrop.responds(to: NSSelectorFromString("setScale:")) {
                backdrop.setValue(1.0 as NSNumber, forKey: "scale")
            }
            activeFilter = filter
            activeMode = .variableBlur
            appliedRadius = blurRadius
            mask = nil
            return
        }

        if let filter = makeCAFilter(type: "gaussianBlur") {
            filter.setValue(blurRadius as NSNumber, forKey: "inputRadius")
            filter.setValue(true as NSNumber, forKey: "inputNormalizeEdges")
            backdrop.filters = [filter]
            activeFilter = filter
            activeMode = .gaussianBlurFallback
            appliedRadius = blurRadius
            applyFallbackMask(profile: profile, rebuild: maskChanged)
            return
        }

        activeFilter = nil
        activeMode = .systemMaterialFallback
        applyFallbackMask(profile: profile, rebuild: maskChanged)
        appliedRadius = blurRadius
    }

    private func applyFallbackMask(profile: TabletImmersiveEdgeProfile, rebuild: Bool) {
        if rebuild || currentMaskImage == nil {
            currentMaskImage = TabletImmersiveVariableBlurMask.make(profile: profile)
        }
        guard let maskImage = currentMaskImage else { mask = nil; return }
        let imageView = (mask as? UIImageView) ?? UIImageView()
        if rebuild || imageView.image == nil {
            imageView.image = UIImage(cgImage: maskImage)
        }
        imageView.contentMode = .scaleToFill
        imageView.isUserInteractionEnabled = false
        imageView.frame = bounds.isEmpty ? CGRect(origin: .zero, size: profile.viewport) : bounds
        if rebuild || mask !== imageView {
            mask = imageView
        }
    }

    private func findBackdropLayer(in root: CALayer) -> CALayer? {
        if String(describing: type(of: root)).contains("BackdropLayer") {
            return root
        }
        for sublayer in root.sublayers ?? [] {
            if let found = findBackdropLayer(in: sublayer) {
                return found
            }
        }
        return nil
    }

    private func hasVisibleSystemOverlay(keeping backdropLayer: CALayer) -> Bool {
        subviews.contains { subview in
            !ImmersiveBackdropBlurView.layerTree(subview.layer, contains: backdropLayer)
                && (!subview.isHidden || subview.alpha > 0)
        }
    }

    private func neutralizeSystemOverlays(keeping backdropLayer: CALayer) {
        for subview in subviews {
            let hostsBackdrop = ImmersiveBackdropBlurView.layerTree(subview.layer, contains: backdropLayer)
            subview.alpha = hostsBackdrop ? 1 : 0
            subview.isHidden = !hostsBackdrop
            subview.isUserInteractionEnabled = false
        }
    }

    private func makeCAFilter(type: String) -> NSObject? {
        ImmersiveBackdropBlurView.makeCAFilter(type: type)
    }
}

/// iPad `regularExtended` immersive artwork surface: full-screen dynamic backdrop,
/// pixel-aligned primary cover surrounded by an 8-tile 100% mirror grid fading
/// radially outward, 2D variable blur haze, and a full-width subtle bottom scrim.
struct TabletImmersiveArtworkView: UIViewRepresentable {
    let video: AnimatedArtwork?
    let visibleCover: CGRect
    let viewport: CGSize
    let showsLyrics: Bool
    let rtl: Bool
    let presentsFrame: Bool
    let reduceTransparency: Bool
    let backgroundDimming: Double
    let background: AMLLBackground
    let still: ImmersiveStillFrame?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeUIView(context _: Context) -> Surface { Surface() }

    func updateUIView(_ view: Surface, context: Context) {
        view.configure(
            video: video,
            visibleCover: visibleCover,
            viewport: viewport,
            showsLyrics: showsLyrics,
            rtl: rtl,
            presentsFrame: presentsFrame,
            reduceTransparency: reduceTransparency,
            backgroundDimming: backgroundDimming,
            background: background,
            still: still,
            animation: context.transaction.animation,
            reduceMotion: reduceMotion
        )
    }

    static func dismantleUIView(_ view: Surface, coordinator _: ()) { view.dismantle() }

    final class MirrorTileView: UIView {
        let tile: TabletImmersiveMirrorTile
        let videoView = ImmersiveArtworkMedia.ReflectionPlayerView()
        let stillView = UIImageView()

        init(tile: TabletImmersiveMirrorTile) {
            self.tile = tile
            super.init(frame: .zero)
            isOpaque = false
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            clipsToBounds = true

            videoView.playerLayer.videoGravity = .resize
            stillView.contentMode = .scaleToFill
            addSubview(videoView)
            addSubview(stillView)
            transform = tile.flipTransform
        }

        required init?(coder _: NSCoder) { nil }

        func layoutTile(cover: CGRect) {
            let delta = tile.offset
            bounds = CGRect(origin: .zero, size: cover.size)
            center = CGPoint(
                x: cover.midX + CGFloat(delta.dx) * cover.width,
                y: cover.midY + CGFloat(delta.dy) * cover.height
            )
            videoView.frame = bounds
            stillView.frame = bounds
        }
    }

    final class Surface: UIView {
        private var storedVideoSurface: AnimatedArtwork.Surface?
        private var videoSurface: AnimatedArtwork.Surface {
            if let storedVideoSurface { return storedVideoSurface }
            let view = AnimatedArtwork.Surface()
            storedVideoSurface = view
            coverPlane.insertSubview(view, belowSubview: stillSurface)
            return view
        }

        private let backgroundSurface = UIView()
        private let dimmingSurface = UIView()
        private let mediaStage = UIView()
        private let reflectionContainer = UIView()
        private let reflectionMaskView = UIImageView()
        private let mirrorTiles: [MirrorTileView] = TabletImmersiveMirrorTile.allCases.map {
            MirrorTileView(tile: $0)
        }
        private let coverPlane = UIView()
        private let stillSurface = UIImageView()
        private let blurSurface = TabletImmersiveBlurView()
        private let scrimSurface = UIView()
        private let scrimLayer = CAGradientLayer()

        private var backgroundHost: UIHostingController<AMLLBackground>?
        private var configuredURL: URL?
        private var stillFrame: ImmersiveStillFrame?
        private var hasVideo = false
        private var configuredVideo = false
        private var appliedProfile: TabletImmersiveEdgeProfile?
        private var appliedReflectionMaskKey: String?
        private var outgoingView: UIView?
        private var outgoingRevision = 0
        private var dismantled = false

        private struct State {
            let video: AnimatedArtwork?
            let visibleCover: CGRect
            let viewport: CGSize
            let showsLyrics: Bool
            let rtl: Bool
            let presentsFrame: Bool
            let reduceTransparency: Bool
            let backgroundDimming: Double
            let background: AMLLBackground
            let still: ImmersiveStillFrame?
            let animation: Animation?
            let reduceMotion: Bool
        }
        private var lastState: State?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isOpaque = false
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            clipsToBounds = true

            backgroundSurface.isOpaque = false
            backgroundSurface.isUserInteractionEnabled = false
            addSubview(backgroundSurface)

            dimmingSurface.isOpaque = false
            dimmingSurface.isUserInteractionEnabled = false
            addSubview(dimmingSurface)

            mediaStage.isOpaque = false
            mediaStage.isUserInteractionEnabled = false
            addSubview(mediaStage)

            reflectionContainer.isOpaque = false
            reflectionContainer.isUserInteractionEnabled = false
            reflectionContainer.clipsToBounds = true
            reflectionContainer.alpha = TabletImmersiveEdgeProfile.reflectionOpacity
            reflectionMaskView.contentMode = .scaleToFill
            reflectionMaskView.isUserInteractionEnabled = false
            reflectionContainer.mask = reflectionMaskView
            for tile in mirrorTiles {
                reflectionContainer.addSubview(tile)
            }
            mediaStage.addSubview(reflectionContainer)

            coverPlane.isOpaque = false
            coverPlane.isUserInteractionEnabled = false
            coverPlane.clipsToBounds = true
            coverPlane.mask = nil
            stillSurface.contentMode = .scaleToFill
            coverPlane.addSubview(stillSurface)
            mediaStage.addSubview(coverPlane)

            addSubview(blurSurface)

            scrimSurface.isOpaque = false
            scrimSurface.isUserInteractionEnabled = false
            scrimLayer.startPoint = CGPoint(x: 0.5, y: 0)
            scrimLayer.endPoint = CGPoint(x: 0.5, y: 1)
            scrimLayer.colors = [
                UIColor.black.withAlphaComponent(0.0).cgColor,
                UIColor.black.withAlphaComponent(0.08).cgColor,
                UIColor.black.withAlphaComponent(0.20).cgColor,
            ]
            scrimLayer.locations = [0, 0.45, 1]
            scrimSurface.layer.addSublayer(scrimLayer)
            addSubview(scrimSurface)
        }

        required init?(coder _: NSCoder) { nil }

        func configure(
            video: AnimatedArtwork?,
            visibleCover: CGRect,
            viewport: CGSize,
            showsLyrics: Bool,
            rtl: Bool,
            presentsFrame: Bool,
            reduceTransparency: Bool,
            backgroundDimming: Double,
            background: AMLLBackground,
            still: ImmersiveStillFrame?,
            animation: Animation?,
            reduceMotion: Bool
        ) {
            guard !dismantled else { return }
            lastState = State(
                video: video,
                visibleCover: visibleCover,
                viewport: viewport,
                showsLyrics: showsLyrics,
                rtl: rtl,
                presentsFrame: presentsFrame,
                reduceTransparency: reduceTransparency,
                backgroundDimming: backgroundDimming,
                background: background,
                still: still,
                animation: animation,
                reduceMotion: reduceMotion
            )
            applyState()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            attachBackgroundController()
            applyState()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            applyState()
        }

        private func attachBackgroundController() {
            guard window != nil, let host = backgroundHost, host.parent == nil else { return }
            var responder: UIResponder? = next
            while let current = responder {
                if let controller = current as? UIViewController {
                    controller.addChild(host)
                    host.didMove(toParent: controller)
                    return
                }
                responder = current.next
            }
        }

        private func applyState() {
            guard !dismantled, let state = lastState else { return }
            guard window != nil, bounds.width > 0, bounds.height > 0 else { return }

            let changesMedia = appliedProfile != nil
                && (configuredURL != state.video?.url || (stillFrame != nil && stillFrame?.image !== state.still?.image))
            if changesMedia {
                triggerOutgoingCrossfade(reduceMotion: state.reduceMotion)
            }

            configuredURL = state.video?.url
            hasVideo = state.video != nil

            if stillFrame?.image !== state.still?.image {
                stillFrame = state.still
                let uiImage = state.still.map { UIImage(cgImage: $0.image) }
                stillSurface.image = uiImage
                for tile in mirrorTiles {
                    tile.stillView.image = uiImage
                }
            }

            if let host = backgroundHost {
                host.rootView = state.background
            } else {
                let host = UIHostingController(rootView: state.background)
                host.safeAreaRegions = []
                host.view.backgroundColor = .clear
                host.view.isOpaque = false
                backgroundSurface.addSubview(host.view)
                backgroundHost = host
                attachBackgroundController()
            }

            if let video = state.video {
                videoSurface.onFailure = video.onFailure
                videoSurface.onState = video.onState
                videoSurface.onFirstFrame = video.onFirstFrame
            }

            let mediaSize: CGSize = {
                if hasVideo, state.presentsFrame, let videoSize = storedVideoSurface?.currentVideoSize,
                   videoSize.width.isFinite, videoSize.height.isFinite,
                   videoSize.width > 0, videoSize.height > 0
                {
                    return videoSize
                }
                if let stillSize = stillFrame?.size,
                   stillSize.width.isFinite, stillSize.height.isFinite,
                   stillSize.width > 0, stillSize.height > 0
                {
                    return stillSize
                }
                return state.visibleCover.size
            }()
            let displayScale = window?.screen.scale ?? traitCollection.displayScale
            let fitted = AMLLImmersiveArtworkGeometry.fittedFrame(container: state.visibleCover, source: mediaSize)
            let actualCover = TabletImmersiveEdgeProfile.pixelAlignedCover(
                fitted.isEmpty ? state.visibleCover : fitted,
                scale: displayScale > 0 ? displayScale : 2
            )
            let profile = TabletImmersiveEdgeProfile.resolve(
                visibleCover: actualCover,
                viewport: bounds.size,
                showsLyrics: state.showsLyrics,
                rtl: state.rtl
            )
            let animate = appliedProfile != nil && state.animation != nil && !state.reduceMotion
            let applyLayout = {
                self.backgroundSurface.frame = self.bounds
                self.backgroundHost?.view.frame = self.backgroundSurface.bounds

                let isApple = state.background.mode.isAppleBackdrop
                self.dimmingSurface.frame = self.bounds
                self.dimmingSurface.isHidden = isApple || state.backgroundDimming <= 0
                self.dimmingSurface.backgroundColor = UIColor.black.withAlphaComponent(
                    CGFloat(max(0, min(1, state.backgroundDimming)))
                )

                self.mediaStage.frame = self.bounds
                self.reflectionContainer.frame = self.mediaStage.bounds
                self.reflectionContainer.alpha = TabletImmersiveEdgeProfile.reflectionOpacity

                self.coverPlane.frame = profile.visibleCover
                self.coverPlane.mask = nil
                self.storedVideoSurface?.frame = self.coverPlane.bounds
                self.stillSurface.frame = self.coverPlane.bounds
                self.stillSurface.isHidden = self.stillFrame == nil
                self.stillSurface.alpha = self.hasVideo && state.presentsFrame ? 0 : 1
                self.storedVideoSurface?.isHidden = !self.hasVideo

                let presentsMedia = state.presentsFrame || self.stillFrame != nil
                self.reflectionContainer.isHidden = !presentsMedia
                for tile in self.mirrorTiles {
                    let tileRect = profile.tileFrame(for: tile.tile)
                    let intersects = presentsMedia && tileRect.intersects(self.bounds)
                    tile.isHidden = !intersects
                    tile.stillView.isHidden = self.stillFrame == nil
                    tile.stillView.alpha = self.hasVideo && state.presentsFrame ? 0 : 1
                    tile.videoView.isHidden = !self.hasVideo
                    tile.layoutTile(cover: profile.visibleCover)
                }

                let maskKey = [
                    Int((profile.visibleCover.minX * 2).rounded()),
                    Int((profile.visibleCover.minY * 2).rounded()),
                    Int((profile.visibleCover.width * 2).rounded()),
                    Int((profile.visibleCover.height * 2).rounded()),
                    Int((profile.viewport.width * 2).rounded()),
                    Int((profile.viewport.height * 2).rounded()),
                    profile.showsLyrics ? 1 : 0,
                    profile.rtl ? 1 : 0,
                ].map(String.init).joined(separator: ":")
                if maskKey != self.appliedReflectionMaskKey {
                    self.appliedReflectionMaskKey = maskKey
                    if let cg = TabletImmersiveVariableBlurMask.makeReflectionMask(profile: profile) {
                        self.reflectionMaskView.image = UIImage(cgImage: cg)
                    }
                }
                self.reflectionMaskView.frame = self.reflectionContainer.bounds

                self.blurSurface.frame = self.bounds
                self.blurSurface.configure(
                    profile: profile,
                    hidden: state.reduceTransparency || !presentsMedia || profile.blurRadius <= 0
                )

                self.scrimSurface.frame = profile.scrimFrame()
                self.scrimLayer.frame = self.scrimSurface.bounds
                self.scrimSurface.isHidden = state.reduceTransparency || !presentsMedia
            }

            if animate, let animation = state.animation {
                UIView.animate(animation) { applyLayout() }
            } else {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                applyLayout()
                CATransaction.commit()
            }
            appliedProfile = profile

            if let video = state.video {
                configuredVideo = true
                videoSurface.configure(
                    url: video.url,
                    active: video.active,
                    allowCellular: video.allowCellular,
                    gravity: .resize,
                    fadesBottom: false
                )
                for tile in mirrorTiles {
                    if !tile.isHidden {
                        videoSurface.attachReflection(to: tile.videoView.playerLayer)
                    } else {
                        videoSurface.detachReflection(tile.videoView.playerLayer)
                    }
                }
            } else if configuredVideo {
                if let storedVideoSurface {
                    for tile in mirrorTiles {
                        storedVideoSurface.detachReflection(tile.videoView.playerLayer)
                    }
                    storedVideoSurface.stop()
                    storedVideoSurface.removeFromSuperview()
                }
                for tile in mirrorTiles {
                    tile.videoView.playerLayer.player = nil
                }
                storedVideoSurface = nil
                configuredVideo = false
            }
        }

        private func triggerOutgoingCrossfade(reduceMotion: Bool) {
            clearOutgoing()
            guard !reduceMotion, window != nil else { return }
            guard let snapshot = mediaStage.snapshotView(afterScreenUpdates: false) else { return }
            snapshot.frame = mediaStage.bounds
            snapshot.isUserInteractionEnabled = false
            outgoingRevision &+= 1
            let ticket = outgoingRevision
            outgoingView = snapshot
            mediaStage.addSubview(snapshot)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            CATransaction.setCompletionBlock { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.outgoingRevision == ticket else { return }
                    self.clearOutgoing()
                }
            }
            snapshot.layer.opacity = 0
            let animation = CABasicAnimation(keyPath: "opacity")
            animation.fromValue = Float(1)
            animation.toValue = Float(0)
            animation.duration = LyricsPageMotion.contentDuration
            animation.timingFunction = LyricsPageMotion.contentTimingFunction
            snapshot.layer.add(animation, forKey: "tabletImmersiveOutgoing")
            CATransaction.commit()
        }

        private func clearOutgoing() {
            outgoingRevision &+= 1
            outgoingView?.layer.removeAnimation(forKey: "tabletImmersiveOutgoing")
            outgoingView?.removeFromSuperview()
            outgoingView = nil
        }

        func stop() {
            clearOutgoing()
            configuredURL = nil
            lastState = nil
            appliedProfile = nil
            appliedReflectionMaskKey = nil
            if let storedVideoSurface {
                for tile in mirrorTiles {
                    storedVideoSurface.detachReflection(tile.videoView.playerLayer)
                }
                storedVideoSurface.stop()
                storedVideoSurface.removeFromSuperview()
            }
            storedVideoSurface = nil
            for tile in mirrorTiles {
                tile.videoView.playerLayer.player = nil
                tile.stillView.image = nil
            }
            configuredVideo = false
            hasVideo = false
            stillFrame = nil
            stillSurface.image = nil
            blurSurface.stop()
            if let host = backgroundHost {
                host.willMove(toParent: nil)
                host.view.removeFromSuperview()
                host.removeFromParent()
            }
            backgroundHost = nil
        }

        func dismantle() {
            dismantled = true
            stop()
        }
    }
}
