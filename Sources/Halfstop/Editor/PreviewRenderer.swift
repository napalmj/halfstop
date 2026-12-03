import Foundation
import CoreImage
import MetalKit
import SwiftUI
import Observation
import ImageIO

/// Owns the decoded preview sources for the editor and produces developed images on demand.
@MainActor
@Observable
final class PreviewRenderer {
    nonisolated static let previewPixelSize: CGFloat = 3200

    private(set) var histogram: HistogramData?
    private(set) var isLoadingFullPreview = false

    @ObservationIgnored private var sources: [URL: ImageSource] = [:]
    @ObservationIgnored private var lru: [URL] = []
    @ObservationIgnored private var inflight: Set<URL> = []
    @ObservationIgnored private var placeholders: [URL: ImageSource] = [:]
    /// Bumped whenever a source finishes loading so views redraw.
    private(set) var generation = 0

    /// The full-resolution decode of one photo, for zooming in past what the preview holds.
    @ObservationIgnored private var detail: (url: URL, source: ImageSource)?
    @ObservationIgnored private var detailInflight: URL?
    private(set) var isLoadingDetail = false
    @ObservationIgnored private var originalSizes: [URL: CGSize] = [:]

    /// Best available source right now: full preview if decoded, else the thumbnail.
    func source(for url: URL) -> ImageSource? {
        if let s = sources[url] { return s }
        if let p = placeholders[url] { return p }
        if let thumb = ThumbnailService.shared.cachedBase(url: url) {
            let p = ImageSource(image: thumb, url: url)
            placeholders[url] = p
            return p
        }
        return nil
    }

    func hasFullSource(_ url: URL) -> Bool { sources[url] != nil }

    /// The full-resolution source, once `loadDetail` has decoded it.
    func detailSource(for url: URL) -> ImageSource? {
        detail?.url == url ? detail?.source : nil
    }

    /// Decodes the photo at full resolution in the background, if the preview holds less than
    /// that. Only one is kept: a 50 MP photo is a lot of memory.
    func loadDetail(_ url: URL) {
        guard detail?.url != url, detailInflight != url, let preview = sources[url] else { return }
        guard max(preview.size.width, preview.size.height) >= Self.previewPixelSize - 1 else { return }
        detailInflight = url
        isLoadingDetail = true
        Task.detached(priority: .userInitiated) {
            let source = ImageSource(url: url, maxPixelSize: nil)
            await MainActor.run {
                guard self.detailInflight == url else { return }
                self.detailInflight = nil
                self.isLoadingDetail = false
                if let source {
                    self.detail = (url, source)
                    self.generation += 1
                }
            }
        }
    }

    /// The photo's oriented pixel size as stored (not the preview's), for showing zoom as a percentage.
    func originalSize(for url: URL) -> CGSize? {
        if let s = detail?.url == url ? detail?.source.size : nil { return s }
        if let s = originalSizes[url] { return s }
        guard let s = ImageSource.declaredPixelSize(url: url) else { return nil }
        originalSizes[url] = s
        if originalSizes.count > 200 { originalSizes.removeAll() }
        return s
    }

    /// The image the live preview draws for a frame (shared with `--bench`).
    ///
    /// Develops at the resolution the image actually occupies on screen rather than the
    /// full decoded preview size: every filter then touches only the pixels you can see.
    nonisolated static func previewImage(_ source: ImageSource, _ a: Adjustments, geometry: GeometryMode, overlayMask: UUID?,
                                         drawableSize: CGSize, scale: CGFloat, zoom: CGFloat = 1) -> CIImage {
        source.developed(a, geometry: geometry, overlayMask: overlayMask,
                         renderScale: renderScale(source: source, a, geometry: geometry, drawableSize: drawableSize,
                                                  scale: scale, zoom: zoom))
    }

    /// Fraction of the decoded source's resolution needed to fill the on-screen image rect,
    /// quantized so small window resizes don't keep invalidating cached intermediates.
    /// `zoom` is the editor's zoom (1 = fit): zoomed in, the photo needs that many times the pixels.
    nonisolated static func renderScale(source: ImageSource, _ a: Adjustments, geometry: GeometryMode,
                                        drawableSize: CGSize, scale: CGFloat, zoom: CGFloat = 1) -> CGFloat {
        guard source.size.width > 0, drawableSize.width > 0, scale > 0 else { return 1 }
        let content = PreviewLayout.contentSize(source.size, a, geometry)
        let rect = PreviewLayout.fit(content, in: CGSize(width: drawableSize.width / scale, height: drawableSize.height / scale))
        guard content.width > 0, rect.width > 0 else { return 1 }
        let needed = rect.width * scale * max(zoom, 1) / content.width
        let step: CGFloat = 1 / 16
        return min(1, max(step, (needed / step).rounded(.up) * step))
    }

    /// Forces a redraw (e.g. a subject mask finished detecting).
    func bump() { generation += 1 }

    /// Ensures the given photo (and its neighbors, at lower priority) get decoded.
    func prepare(_ url: URL, neighbors: [URL]) {
        load(url, priority: .userInitiated)
        for n in neighbors { load(n, priority: .utility) }
        isLoadingFullPreview = sources[url] == nil
    }

    private func load(_ url: URL, priority: TaskPriority) {
        if sources[url] != nil {
            touch(url)
            return
        }
        guard !inflight.contains(url) else { return }
        inflight.insert(url)
        if placeholders[url] == nil {
            Task.detached(priority: priority) {
                _ = await ThumbnailService.shared.image(url: url, adjustments: Adjustments())
                await MainActor.run { self.generation += 1 }
            }
        }
        Task.detached(priority: priority) {
            let source = ImageSource(url: url, maxPixelSize: PreviewRenderer.previewPixelSize)
            // Force the expensive decode off the main thread.
            if let source { _ = source.developed(Adjustments()).extent }
            await MainActor.run {
                self.inflight.remove(url)
                if let source {
                    self.sources[url] = source
                    self.placeholders[url] = nil
                    self.touch(url)
                    self.evict()
                }
                self.isLoadingFullPreview = false
                self.generation += 1
            }
        }
    }

    private func touch(_ url: URL) {
        lru.removeAll { $0 == url }
        lru.append(url)
    }

    private func evict() {
        while lru.count > 5 {
            let old = lru.removeFirst()
            sources[old] = nil
        }
    }

    func clear() {
        sources = [:]
        placeholders = [:]
        lru = []
        histogram = nil
    }

    /// Size of the area the image occupies on screen (crop mode shows the straightened frame).
    func displaySize(for url: URL, adjustments: Adjustments, cropping: Bool) -> CGSize? {
        guard let s = source(for: url) else { return nil }
        if cropping {
            return ImageSource.straightenedFrameSize(size: s.size, angle: adjustments.crop.angle)
        }
        let frame = ImageSource.straightenedFrameSize(size: s.size, angle: adjustments.crop.angle)
        let r = adjustments.crop.rect
        return CGSize(width: frame.width * r.width, height: frame.height * r.height)
    }

    // MARK: - Histogram

    @ObservationIgnored private var histogramLatest: HistogramData?
    @ObservationIgnored private var histogramScheduled = false

    /// Takes the histogram of a frame that was just drawn. Publishes at most ~15 times a
    /// second (always ending on the latest frame) so the panel doesn't re-render per frame.
    func receiveHistogram(_ data: HistogramData) {
        histogramLatest = data
        guard !histogramScheduled else { return }
        histogramScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0 / 15) { [weak self] in
            guard let self else { return }
            self.histogramScheduled = false
            if let latest = self.histogramLatest, latest != self.histogram { self.histogram = latest }
        }
    }
}

// MARK: - Layout

enum PreviewLayout {
    static let padding: CGFloat = 28

    /// Size of what's drawn for a source of `size` (the straightened frame while cropping,
    /// the uncropped photo while editing a mask, else the crop).
    static func contentSize(_ size: CGSize, _ a: Adjustments, _ mode: GeometryMode) -> CGSize {
        switch mode {
        case .none: return size
        case .straightenOnly: return ImageSource.straightenedFrameSize(size: size, angle: a.crop.angle)
        case .full:
            if a.crop.isIdentity { return size }
            let f = ImageSource.straightenedFrameSize(size: size, angle: a.crop.angle)
            return CGSize(width: f.width * a.crop.rect.width, height: f.height * a.crop.rect.height)
        }
    }

    /// Where an image of `content` size sits inside `bounds` (top-left origin, points).
    static func fit(_ content: CGSize, in bounds: CGSize, padding: CGFloat = padding) -> CGRect {
        guard content.width > 0, content.height > 0 else { return .zero }
        let avail = CGSize(width: max(bounds.width - padding * 2, 1), height: max(bounds.height - padding * 2, 1))
        let s = min(avail.width / content.width, avail.height / content.height)
        let size = CGSize(width: content.width * s, height: content.height * s)
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2,
                      width: size.width, height: size.height)
    }
}

// MARK: - Metal view

final class PreviewMTKView: MTKView {
    /// Called with the drawable size (pixels), backing scale, and whether to develop the photo as
    /// it would be at fit (whole, at screen size) rather than at the current zoom.
    var imageProvider: ((CGSize, CGFloat, Bool) -> CIImage?)?
    /// Where the image goes (points), given its size and the view's; nil fits it (see `PreviewZoom`).
    var placement: ((CGSize, CGSize) -> CGRect)?
    /// When set, gets the histogram of each drawn frame (main thread).
    var onHistogram: ((HistogramData) -> Void)?
    var backgroundColor = CIColor(red: 0.09, green: 0.09, blue: 0.095)
    private let colorSpace = Render.displayP3

    // Pinching and panning move what's already developed instead of developing every frame (each
    // frame of a gesture would otherwise run every filter again: far too slow to follow the
    // fingers). Once the gesture rests, the photo is developed sharp at the new zoom.

    /// The photo as last developed and drawn.
    private var drawn: DrawnPhoto?
    /// The whole photo at about fit size, for the parts the last frame didn't show (zooming out, panning).
    private var whole: DrawnPhoto?
    /// The size of what the provider last developed: only its shape matters for placing it.
    private var content: CGSize?
    private var moving = false
    private var settle: DispatchWorkItem?
    /// How long a gesture rests before the photo is developed again.
    static let settleDelay: TimeInterval = 0.15

    init() {
        super.init(frame: .zero, device: Render.device)
        framebufferOnly = false
        enableSetNeedsDisplay = true
        isPaused = true
        autoResizeDrawable = true
        colorPixelFormat = .bgra8Unorm
        clearColor = MTLClearColor(red: 0.09, green: 0.09, blue: 0.095, alpha: 1)
        (layer as? CAMetalLayer)?.colorspace = colorSpace
        layerContentsRedrawPolicy = .duringViewResize
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// What's shown changed: develop it again.
    func contentChanged() {
        settle?.cancel()
        settle = nil
        moving = false
        whole = nil
        needsDisplay = true
    }

    /// Only the zoom or position changed: move the last frame now, develop once it rests.
    func placementChanged() {
        settle?.cancel()
        moving = drawn != nil
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.moving = false
            self.settle = nil
            self.needsDisplay = true
        }
        settle = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelay, execute: work)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let drawable = currentDrawable,
              let commandBuffer = Render.commandQueue.makeCommandBuffer() else { return }
        let scale = window?.backingScaleFactor ?? 2
        let full = CGRect(origin: .zero, size: drawableSize)

        if moving, let drawn, let content {
            let to = Self.photoRect(content: content, drawableSize: drawableSize, scale: scale, placement: placement)
            var layers = [drawn]
            if !drawn.covers(to.intersection(full), movedTo: to) {
                if whole == nil { whole = developWhole(scale: scale, commandBuffer: commandBuffer) }
                if let whole { layers.insert(whole, at: 0) }
            }
            Self.encodeMoved(layers, content: content, drawableSize: drawableSize, scale: scale, background: backgroundColor,
                             colorSpace: colorSpace, pixelFormat: colorPixelFormat, commandBuffer: commandBuffer,
                             texture: { drawable.texture }, placement: placement)
            commandBuffer.present(drawable)
            commandBuffer.commit()
            return
        }

        let image = imageProvider?(drawableSize, scale, false)
        let rect = Self.encode(image, drawableSize: drawableSize, scale: scale,
                               background: backgroundColor, colorSpace: colorSpace, pixelFormat: colorPixelFormat,
                               commandBuffer: commandBuffer, texture: { drawable.texture }, placement: placement)
        // Keep what was drawn, for moving it during the next gesture.
        if let image, rect != nil {
            let photo = Self.photoRect(content: image.extent.size, drawableSize: drawableSize, scale: scale, placement: placement)
            content = image.extent.size
            drawn = DrawnPhoto.copy(of: drawable.texture, showing: photo, colorSpace: colorSpace, commandBuffer: commandBuffer)
            // All of the photo is on screen: that's the whole photo, sharp.
            if let drawn, full.insetBy(dx: -1, dy: -1).contains(photo) { whole = drawn }
        } else {
            drawn = nil
            whole = nil
        }
        // Histogram of the pixels just drawn: no second trip through the develop pipeline.
        if let onHistogram, let rect,
           let readback = HistogramReadback(source: drawable.texture, rect: rect, commandBuffer: commandBuffer) {
            commandBuffer.addCompletedHandler { _ in
                guard let data = readback.read() else { return }
                DispatchQueue.main.async { onHistogram(data) }
            }
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    /// The whole photo, developed as at fit, into a texture of its own.
    private func developWhole(scale: CGFloat, commandBuffer: MTLCommandBuffer) -> DrawnPhoto? {
        guard let image = imageProvider?(drawableSize, scale, true), !image.extent.isEmpty, image.extent.width.isFinite else { return nil }
        return DrawnPhoto.render(image, colorSpace: colorSpace, commandBuffer: commandBuffer)
    }

    /// Where an image of `content` size lands in the drawable (pixels, Core Image's bottom-left
    /// origin). Zoomed in, it runs past the drawable's edges.
    static func photoRect(content: CGSize, drawableSize: CGSize, scale: CGFloat,
                          placement: ((CGSize, CGSize) -> CGRect)?) -> CGRect {
        let viewPts = CGSize(width: drawableSize.width / scale, height: drawableSize.height / scale)
        let r = placement?(content, viewPts) ?? PreviewLayout.fit(content, in: viewPts)
        return CGRect(x: r.minX * scale, y: drawableSize.height - r.maxY * scale, width: r.width * scale, height: r.height * scale)
    }

    /// Shared by the live view, the benchmark and the offscreen check, so all go through identical code.
    /// Returns where the image landed in the drawable (pixels, Metal's top-left origin), if anything was drawn.
    @discardableResult
    static func encode(_ image: CIImage?, drawableSize: CGSize, scale: CGFloat, background: CIColor,
                       colorSpace: CGColorSpace, pixelFormat: MTLPixelFormat,
                       commandBuffer: MTLCommandBuffer, texture: @escaping () -> MTLTexture,
                       placement: ((CGSize, CGSize) -> CGRect)? = nil) -> CGRect? {
        let full = CGRect(origin: .zero, size: drawableSize)
        var composite = CIImage(color: background).cropped(to: full)
        var placedRect: CGRect?
        if let image, !image.extent.isEmpty, image.extent.width.isFinite {
            let rect = photoRect(content: image.extent.size, drawableSize: drawableSize, scale: scale, placement: placement)
            let s = rect.width / image.extent.width
            let placed = image
                .transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
                .transformed(by: CGAffineTransform(scaleX: s, y: s))
                .transformed(by: CGAffineTransform(translationX: rect.minX, y: rect.minY))
            composite = placed.composited(over: composite)
            // Only what's on screen (zoomed in, the photo runs past the edges).
            placedRect = CGRect(x: rect.minX, y: drawableSize.height - rect.maxY, width: rect.width, height: rect.height)
                .intersection(full)
        }
        render(composite, drawableSize: drawableSize, colorSpace: colorSpace, pixelFormat: pixelFormat,
               commandBuffer: commandBuffer, texture: texture)
        return placedRect
    }

    /// A frame of a gesture: what was already developed (`layers`, back to front), moved to where
    /// the photo goes now. Nothing is developed.
    static func encodeMoved(_ layers: [DrawnPhoto], content: CGSize, drawableSize: CGSize, scale: CGFloat, background: CIColor,
                            colorSpace: CGColorSpace, pixelFormat: MTLPixelFormat,
                            commandBuffer: MTLCommandBuffer, texture: @escaping () -> MTLTexture,
                            placement: ((CGSize, CGSize) -> CGRect)? = nil) {
        let full = CGRect(origin: .zero, size: drawableSize)
        let to = photoRect(content: content, drawableSize: drawableSize, scale: scale, placement: placement)
        var composite = CIImage(color: background).cropped(to: full)
        for layer in layers {
            let move = layer.transform(to: to)
            // Clamped, then cropped: no soft edge where a layer stops over the one below.
            let moved = layer.image.clampedToExtent().transformed(by: move)
                .cropped(to: layer.image.extent.applying(move).intersection(to))
            composite = moved.composited(over: composite)
        }
        render(composite.cropped(to: full), drawableSize: drawableSize, colorSpace: colorSpace, pixelFormat: pixelFormat,
               commandBuffer: commandBuffer, texture: texture)
    }

    private static func render(_ image: CIImage, drawableSize: CGSize, colorSpace: CGColorSpace, pixelFormat: MTLPixelFormat,
                               commandBuffer: MTLCommandBuffer, texture: @escaping () -> MTLTexture) {
        let dest = CIRenderDestination(width: Int(drawableSize.width), height: Int(drawableSize.height),
                                       pixelFormat: pixelFormat, commandBuffer: commandBuffer,
                                       mtlTextureProvider: texture)
        dest.colorSpace = colorSpace
        _ = try? Render.preview.startTask(toRender: image, to: dest)
    }

    /// Renders through the live-view path into a readable texture and saves a PNG (orientation check).
    static func renderOffscreen(_ image: CIImage, size: CGSize, to url: URL) -> Bool {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(size.width), height: Int(size.height), mipmapped: false)
        desc.usage = [.shaderWrite, .renderTarget, .shaderRead]
        desc.storageMode = .shared
        guard let tex = Render.device.makeTexture(descriptor: desc),
              let cb = Render.commandQueue.makeCommandBuffer() else { return false }
        encode(image, drawableSize: size, scale: 1, background: CIColor(red: 0.09, green: 0.09, blue: 0.095),
               colorSpace: Render.sRGB, pixelFormat: .bgra8Unorm, commandBuffer: cb, texture: { tex })
        cb.commit()
        cb.waitUntilCompleted()
        let w = Int(size.width), h = Int(size.height)
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        tex.getBytes(&bytes, bytesPerRow: w * 4, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)
        guard let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: Render.sRGB, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let cg = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return false }
        CGImageDestinationAddImage(dest, cg, nil)
        return CGImageDestinationFinalize(dest)
    }
}

/// The photo as drawn into a texture, and where the whole photo sat when it was (pixels, Core
/// Image's bottom-left origin; may run past what `image` covers).
struct DrawnPhoto {
    let image: CIImage
    let rect: CGRect

    /// Maps where the photo was to `to`.
    func transform(to: CGRect) -> CGAffineTransform {
        let s = to.width / rect.width
        return CGAffineTransform(translationX: -rect.minX, y: -rect.minY)
            .concatenating(CGAffineTransform(scaleX: s, y: s))
            .concatenating(CGAffineTransform(translationX: to.minX, y: to.minY))
    }

    /// Whether, with the photo moved to `to`, this covers all of `visible`.
    func covers(_ visible: CGRect, movedTo to: CGRect) -> Bool {
        visible.isEmpty || image.extent.applying(transform(to: to)).insetBy(dx: -0.5, dy: -0.5).contains(visible)
    }

    /// Copies the part of `texture` the photo covers (it's a drawable, reused by the next frame).
    static func copy(of texture: MTLTexture, showing photo: CGRect, colorSpace: CGColorSpace,
                     commandBuffer: MTLCommandBuffer) -> DrawnPhoto? {
        let full = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        let visible = photo.intersection(full).integral.intersection(full)
        guard !visible.isEmpty, let copy = makeTexture(width: texture.width, height: texture.height, format: texture.pixelFormat),
              let blit = commandBuffer.makeBlitCommandEncoder() else { return nil }
        blit.copy(from: texture, to: copy)
        blit.endEncoding()
        guard let image = image(of: copy, colorSpace: colorSpace) else { return nil }
        return DrawnPhoto(image: image.cropped(to: visible), rect: photo)
    }

    /// Renders `image` (the whole photo) into a texture of its own.
    static func render(_ image: CIImage, colorSpace: CGColorSpace, commandBuffer: MTLCommandBuffer) -> DrawnPhoto? {
        let size = image.extent.integral.size
        guard size.width >= 1, size.height >= 1,
              let tex = makeTexture(width: Int(size.width), height: Int(size.height), format: .bgra8Unorm) else { return nil }
        let dest = CIRenderDestination(mtlTexture: tex, commandBuffer: commandBuffer)
        dest.colorSpace = colorSpace
        let origin = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        guard (try? Render.preview.startTask(toRender: origin, to: dest)) != nil,
              let read = Self.image(of: tex, colorSpace: colorSpace) else { return nil }
        return DrawnPhoto(image: read, rect: read.extent)
    }

    private static func makeTexture(width: Int, height: Int, format: MTLPixelFormat) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .private
        return Render.device.makeTexture(descriptor: desc)
    }

    /// A texture Core Image wrote, read back the right way up (Metal's rows run top-down).
    private static func image(of texture: MTLTexture, colorSpace: CGColorSpace) -> CIImage? {
        CIImage(mtlTexture: texture, options: [.colorSpace: colorSpace])?.oriented(.downMirrored)
    }
}

struct PreviewImageView: NSViewRepresentable {
    /// Changes to this value trigger a redraw: what's shown changed.
    let token: AnyHashable
    /// Changes to this one move the photo (zoom, pan): what's drawn is moved until it rests.
    var placementToken: AnyHashable = 0
    /// Develops the photo for a drawable size and scale; `true` asks for it as at fit (see `PreviewMTKView`).
    let provider: (CGSize, CGFloat, Bool) -> CIImage?
    var placement: ((CGSize, CGSize) -> CGRect)? = nil
    /// nil = don't take histograms (e.g. while the red mask overlay is showing).
    let onHistogram: ((HistogramData) -> Void)?

    final class Coordinator {
        var lastToken: AnyHashable?
        var lastPlacement: AnyHashable?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PreviewMTKView {
        let v = PreviewMTKView()
        v.imageProvider = provider
        v.placement = placement
        v.onHistogram = onHistogram
        context.coordinator.lastToken = token
        context.coordinator.lastPlacement = placementToken
        return v
    }

    func updateNSView(_ view: PreviewMTKView, context: Context) {
        view.imageProvider = provider
        view.placement = placement
        view.onHistogram = onHistogram
        // Only redraw when what's shown actually changed (histogram updates re-run body too).
        let c = context.coordinator
        if c.lastToken != token {
            c.lastToken = token
            c.lastPlacement = placementToken
            view.contentChanged()
        } else if c.lastPlacement != placementToken {
            c.lastPlacement = placementToken
            view.placementChanged()
        }
    }
}
