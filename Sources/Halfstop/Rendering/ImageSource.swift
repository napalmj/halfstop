import Foundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

enum GeometryMode {
    /// Straighten and crop (final look).
    case full
    /// Straighten only — what the crop tool draws its overlay on top of.
    case straightenOnly
    /// No straighten or crop — used while drawing masks, whose geometry is in uncropped space.
    case none
}

/// A decoded photo that can be "developed" with a set of adjustments.
///
/// Not thread-safe: a RAW source wraps a mutable `CIRAWFilter`, so each consumer
/// (the live preview, an export job) owns its own instance.
final class ImageSource {
    let url: URL
    let isRAW: Bool
    /// A stand-in decoded from the thumbnail; its geometry may not match the real photo.
    let isProxy: Bool
    private let raw: CIRAWFilter?
    private let base: CIImage?
    private let asShotTemperature: Float
    private let asShotTint: Float
    private let defaultNoiseReduction: Float
    /// The camera provides a lens profile for this RAW file.
    private(set) var lensProfileSupported = false
    /// Oriented pixel size of the undeveloped image at the scale it was loaded.
    private(set) var size: CGSize

    /// The most pixels decoded at full size (export). A tiny file can declare enormous dimensions
    /// (a 380 KB PNG decodes to gigabytes), so this is checked from the header before decoding.
    nonisolated(unsafe) static var maxFullSizePixels = 200_000_000   // var: the self-test lowers it

    /// Width × height as the file's header declares them, without decoding; nil if unreadable.
    static func declaredPixelCount(url: URL) -> Double? {
        guard let src = CGImageSourceCreateWithURL(VirtualCopies.file(url) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue else { return nil }
        return w * h
    }

    /// Oriented width × height as the file's header declares them, without decoding; nil if unreadable.
    static func declaredPixelSize(url: URL) -> CGSize? {
        guard let src = CGImageSourceCreateWithURL(VirtualCopies.file(url) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue, w > 0, h > 0 else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return orientation >= 5 ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    /// Loads a photo. `maxPixelSize` downsamples for fast previews; nil means full resolution
    /// (refused above `maxFullSizePixels`).
    init?(url: URL, maxPixelSize: CGFloat?) {
        self.url = url
        // A virtual copy reads its photo's file.
        let file = VirtualCopies.file(url)
        if maxPixelSize == nil, let n = ImageSource.declaredPixelCount(url: url), n > Double(ImageSource.maxFullSizePixels) { return nil }
        let ext = url.pathExtension.lowercased()
        if ImageFormats.raw.contains(ext), let raw = CIRAWFilter(imageURL: file) {
            if let maxPixelSize {
                let native = raw.nativeSize
                let longEdge = max(native.width, native.height)
                if longEdge > maxPixelSize { raw.scaleFactor = Float(maxPixelSize / longEdge) }
            }
            self.lensProfileSupported = raw.isLensCorrectionSupported
            if raw.isLensCorrectionSupported { raw.isLensCorrectionEnabled = true }
            self.raw = raw
            self.base = nil
            self.isRAW = true
            self.isProxy = false
            self.asShotTemperature = raw.neutralTemperature
            self.asShotTint = raw.neutralTint
            self.defaultNoiseReduction = raw.luminanceNoiseReductionAmount
            guard let out = raw.outputImage else { return nil }
            self.size = out.extent.size
        } else {
            let image: CIImage?
            if let maxPixelSize {
                image = ImageSource.downsampled(url: file, maxPixelSize: maxPixelSize).map { CIImage(cgImage: $0) }
            } else {
                image = CIImage(contentsOf: file, options: [.applyOrientationProperty: true])
            }
            guard let image else { return nil }
            let normalized = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            self.raw = nil
            self.base = normalized
            self.isRAW = false
            self.isProxy = false
            self.asShotTemperature = 6500
            self.asShotTint = 0
            self.defaultNoiseReduction = 0
            self.size = normalized.extent.size
        }
    }

    /// Wraps an already-decoded image (used for thumbnails).
    init(image: CGImage, url: URL) {
        self.url = url
        self.raw = nil
        self.base = CIImage(cgImage: image)
        self.isRAW = false
        self.isProxy = true
        self.asShotTemperature = 6500
        self.asShotTint = 0
        self.defaultNoiseReduction = 0
        self.size = CGSize(width: image.width, height: image.height)
    }

    /// Prepares to develop at `scale` of the loaded size (an export smaller than the photo).
    /// A RAW file then decodes at about that size itself, far less work than decoding every
    /// pixel and shrinking afterwards. Returns the `renderScale` still to pass to `developed`.
    func decode(atScale scale: CGFloat) -> CGFloat {
        guard scale < 0.999, scale > 0, let raw else { return scale }
        let before = max(size.width, size.height)
        raw.scaleFactor *= Float(scale)
        guard let out = raw.outputImage, before > 0 else { return scale }
        size = out.extent.size
        // The RAW decoder may not land exactly on the scale asked for.
        return min(1, scale * before / max(size.width, size.height, 1))
    }

    // MARK: - Develop

    /// - Parameters:
    ///   - overlayMask: draws this mask as a red overlay (for the mask tools).
    ///   - exporting: detect subjects synchronously instead of skipping them while pending.
    ///   - renderScale: develop at this fraction of the source's resolution (the live preview
    ///     passes what fits on screen). Radii and masks scale with the image, so the look holds.
    ///   - flatten: renders the image so far into a buffer and returns it, called before each
    ///     masked adjustment (export passes one; see `Exporter.flattened`).
    func developed(_ a: Adjustments, geometry: GeometryMode = .full, overlayMask: UUID? = nil, exporting: Bool = false,
                   renderScale: CGFloat = 1, flatten: ((CIImage) -> CIImage)? = nil) -> CIImage {
        var img: CIImage
        if let raw {
            if lensProfileSupported, raw.isLensCorrectionEnabled != a.lens.profile { raw.isLensCorrectionEnabled = a.lens.profile }
            raw.exposure = Float(a.exposure)
            raw.neutralTemperature = asShotTemperature * pow(2, Float(a.temperature / 100) * 0.7)
            raw.neutralTint = asShotTint + Float(a.tint) * 1.2
            if raw.isLuminanceNoiseReductionSupported {
                let amount = Float(a.noiseReduction / 100)
                raw.luminanceNoiseReductionAmount = defaultNoiseReduction + (1 - defaultNoiseReduction) * amount
            }
            img = raw.outputImage ?? CIImage.empty()
            img = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
            img = Self.downscaled(img, renderScale)
        } else {
            img = Self.downscaled(base ?? CIImage.empty(), renderScale)
            if a.temperature != 0 || a.tint != 0 {
                let f = CIFilter.temperatureAndTint()
                f.inputImage = img
                f.neutral = CIVector(x: 6500, y: 0)
                f.targetNeutral = CIVector(x: 6500 * pow(2, -a.temperature / 100 * 0.7), y: -a.tint * 1.2)
                img = f.outputImage ?? img
            }
            if a.exposure != 0 {
                let f = CIFilter.exposureAdjust()
                f.inputImage = img
                f.ev = Float(a.exposure)
                img = f.outputImage ?? img
            }
            if a.noiseReduction > 0 {
                let f = CIFilter.noiseReduction()
                f.inputImage = img
                f.noiseLevel = Float(a.noiseReduction / 100 * 0.06)
                f.sharpness = 0.4
                img = f.outputImage ?? img
            }
        }
        let extent = img.extent
        let longEdge = max(extent.width, extent.height)

        // Lens corrections, then removed spots (placed on what the lens-corrected photo shows).
        img = Effects.lens(img, a.lens)
        img = Effects.removeSpots(img, a.spots)

        // Local highlight recovery + shadow lift.
        if a.highlights < 0 || a.shadows != 0 {
            let f = CIFilter.highlightShadowAdjust()
            f.inputImage = img
            f.highlightAmount = Float(1 + min(0, a.highlights) / 100)
            f.shadowAmount = Float(a.shadows / 100)
            f.radius = Float(longEdge / 200)
            img = (f.outputImage ?? img).cropped(to: extent)
        }

        if a.texture != 0 || a.clarity != 0 || a.dehaze != 0 {
            img = Effects.presence(img, texture: a.texture, clarity: a.clarity, dehaze: a.dehaze, longEdge: longEdge)
        }

        // Tone + curves + HSL + hue curves + grading, all in one lookup.
        let lutKey = ColorLUTKey(a)
        if !lutKey.isIdentity {
            let f = CIFilter.colorCubeWithColorSpace()
            f.inputImage = img
            f.cubeDimension = Float(ColorLUT.dimension)
            f.cubeData = ColorLUT.cubeData(for: lutKey)
            f.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            img = f.outputImage ?? img
        }

        if a.vibrance != 0 {
            let f = CIFilter.vibrance()
            f.inputImage = img
            f.amount = Float(a.vibrance / 100)
            img = f.outputImage ?? img
        }
        if a.saturation != 0 {
            let f = CIFilter.colorControls()
            f.inputImage = img
            f.saturation = Float(1 + a.saturation / 100)
            f.brightness = 0
            f.contrast = 1
            img = f.outputImage ?? img
        }
        // Local adjustments, each blended through its mask.
        //
        // Each one reads the image twice (the adjusted copy and the background it blends over),
        // so chained masks make a graph whose paths double with every mask. CoreImage works out
        // each tile's regions along every path: a 6000×4000 export took 0.4 s with one mask,
        // 4 s with three, and didn't finish in minutes with four or more. `flatten` renders the
        // image so far into a buffer before each mask, so each mask costs the same.
        var overlay: CIImage?
        for mask in a.masks where mask.enabled {
            let needsApply = !mask.local.isNeutral
            let wantsOverlay = mask.id == overlayMask
            guard needsApply || wantsOverlay else { continue }
            if needsApply, let flatten { img = flatten(img) }
            guard let m = MaskRenderer.image(for: mask, size: extent.size, url: url, base: img,
                                             canDetect: !isProxy, exporting: exporting) else { continue }
            if needsApply {
                let local = ImageSource.applyLocal(mask.local, to: img, longEdge: longEdge)
                img = local.applyingFilter("CIBlendWithMask", parameters: [
                    kCIInputBackgroundImageKey: img, kCIInputMaskImageKey: m,
                ]).cropped(to: extent)
            }
            if wantsOverlay { overlay = m }
        }
        if let overlay {
            let red = CIImage(color: CIColor(red: 1, green: 0.15, blue: 0.15, alpha: 0.55)).cropped(to: extent)
            let tinted = red.composited(over: img)
            img = tinted.applyingFilter("CIBlendWithMask", parameters: [
                kCIInputBackgroundImageKey: img, kCIInputMaskImageKey: overlay,
            ]).cropped(to: extent)
        }

        if a.sharpening > 0 {
            let f = CIFilter.sharpenLuminance()
            f.inputImage = img
            f.sharpness = Float(a.sharpening / 100 * 1.2)
            f.radius = Float(max(0.6, longEdge / 3000 * 1.5))
            img = (f.outputImage ?? img).cropped(to: extent)
        }

        if geometry != .none {
            img = ImageSource.applyGeometry(img, crop: a.crop, mode: geometry)
        }

        if a.vignette != 0 {
            let e = img.extent
            let f = CIFilter.vignetteEffect()
            f.inputImage = img
            f.center = CGPoint(x: e.midX, y: e.midY)
            f.radius = Float(hypot(e.width, e.height) * 0.5 * 0.85)
            f.intensity = Float(-a.vignette / 100)
            f.falloff = 0.7
            img = (f.outputImage ?? img).cropped(to: e)
        }
        if a.grain.amount > 0 {
            img = Effects.grain(img, a.grain, longEdge: longEdge)
        }
        return img
    }

    /// Scales an origin-at-zero image down (bilinear for mild reductions, Lanczos below half
    /// size where bilinear would alias), cropped to whole pixels.
    static func downscaled(_ image: CIImage, _ scale: CGFloat) -> CIImage {
        guard scale < 0.999, scale > 0, !image.extent.isEmpty, image.extent.width.isFinite else { return image }
        let out: CIImage
        // Clamp first so edge pixels don't blend with transparency.
        let clamped = image.clampedToExtent()
        if scale >= 0.5 {
            out = clamped.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        } else {
            let f = CIFilter.lanczosScaleTransform()
            f.inputImage = clamped
            f.scale = Float(scale)
            f.aspectRatio = 1
            out = f.outputImage ?? clamped
        }
        let size = image.extent.size
        return out.cropped(to: CGRect(x: 0, y: 0, width: max(1, floor(size.width * scale)), height: max(1, floor(size.height * scale))))
    }

    /// The subset of develop steps a mask can apply locally.
    static func applyLocal(_ l: LocalAdjustments, to input: CIImage, longEdge: CGFloat) -> CIImage {
        let extent = input.extent
        var img = input
        if l.exposure != 0 {
            let f = CIFilter.exposureAdjust()
            f.inputImage = img
            f.ev = Float(l.exposure)
            img = f.outputImage ?? img
        }
        if l.temperature != 0 || l.tint != 0 {
            let f = CIFilter.temperatureAndTint()
            f.inputImage = img
            f.neutral = CIVector(x: 6500, y: 0)
            f.targetNeutral = CIVector(x: 6500 * pow(2, -l.temperature / 100 * 0.7), y: -l.tint * 1.2)
            img = f.outputImage ?? img
        }
        if l.highlights < 0 || l.shadows != 0 {
            let f = CIFilter.highlightShadowAdjust()
            f.inputImage = img
            f.highlightAmount = Float(1 + min(0, l.highlights) / 100)
            f.shadowAmount = Float(l.shadows / 100)
            f.radius = Float(longEdge / 200)
            img = (f.outputImage ?? img).cropped(to: extent)
        }
        if l.texture != 0 || l.clarity != 0 || l.dehaze != 0 {
            img = Effects.presence(img, texture: l.texture, clarity: l.clarity, dehaze: l.dehaze, longEdge: longEdge)
        }
        let key = ColorLUTKey(local: l)
        if !key.isIdentity {
            let f = CIFilter.colorCubeWithColorSpace()
            f.inputImage = img
            f.cubeDimension = Float(ColorLUT.dimension)
            f.cubeData = ColorLUT.cubeData(for: key)
            f.colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
            img = f.outputImage ?? img
        }
        if l.vibrance != 0 {
            let f = CIFilter.vibrance()
            f.inputImage = img
            f.amount = Float(l.vibrance / 100)
            img = f.outputImage ?? img
        }
        if l.saturation != 0 {
            let f = CIFilter.colorControls()
            f.inputImage = img
            f.saturation = Float(1 + l.saturation / 100)
            f.brightness = 0
            f.contrast = 1
            img = f.outputImage ?? img
        }
        return img
    }

    // MARK: - Geometry

    /// Scale needed so a rotated w×h image still covers its original w×h frame.
    static func straightenScale(size: CGSize, angle: Double) -> Double {
        let t = abs(angle) * .pi / 180
        guard t > 0 else { return 1 }
        let w = size.width, h = size.height
        return max((w * cos(t) + h * sin(t)) / w, (w * sin(t) + h * cos(t)) / h)
    }

    /// Size of the straightened (auto-cropped) frame the crop rect lives in.
    static func straightenedFrameSize(size: CGSize, angle: Double) -> CGSize {
        let k = straightenScale(size: size, angle: angle)
        return CGSize(width: size.width / k, height: size.height / k)
    }

    static func applyGeometry(_ image: CIImage, crop: CropSettings, mode: GeometryMode) -> CIImage {
        guard !crop.isIdentity else { return image }
        let e = image.extent
        var img = image
        if crop.angle != 0 {
            let c = CGPoint(x: e.midX, y: e.midY)
            let t = CGAffineTransform(translationX: c.x, y: c.y)
                .rotated(by: -crop.angle * .pi / 180)
                .translatedBy(x: -c.x, y: -c.y)
            img = img.clampedToExtent().transformed(by: t)
        }
        let frameSize = straightenedFrameSize(size: e.size, angle: crop.angle)
        let frame = CGRect(x: e.midX - frameSize.width / 2, y: e.midY - frameSize.height / 2,
                           width: frameSize.width, height: frameSize.height)
        var target = frame
        if mode == .full {
            let r = crop.rect
            target = CGRect(x: frame.minX + r.minX * frame.width,
                            y: frame.minY + (1 - r.maxY) * frame.height,
                            width: r.width * frame.width,
                            height: r.height * frame.height)
        }
        target = target.integral.intersection(frame.integral)
        // A degenerate crop (from a damaged file) would give an empty or infinite image.
        if target.isNull || target.isEmpty || target.isInfinite { target = frame.integral }
        img = img.cropped(to: target)
        return img.transformed(by: CGAffineTransform(translationX: -target.minX, y: -target.minY))
    }

    // MARK: - Thumbnails

    static func downsampled(url: URL, maxPixelSize: CGFloat, preferEmbedded: Bool = false) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(VirtualCopies.file(url) as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var opts: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if preferEmbedded {
            opts[kCGImageSourceCreateThumbnailFromImageIfAbsent] = true
        } else {
            opts[kCGImageSourceCreateThumbnailFromImageAlways] = true
        }
        if let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) {
            // Embedded RAW previews are sometimes tiny; fall back to a real decode.
            if preferEmbedded, max(img.width, img.height) < Int(maxPixelSize) / 2 {
                opts.removeValue(forKey: kCGImageSourceCreateThumbnailFromImageIfAbsent)
                opts[kCGImageSourceCreateThumbnailFromImageAlways] = true
                return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) ?? img
            }
            return img
        }
        return nil
    }
}
