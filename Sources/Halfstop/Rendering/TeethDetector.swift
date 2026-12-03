import Foundation
import CoreImage
import Vision

/// Finds open mouths with Vision's face landmarks, for the Teeth mask and Whiten teeth.
///
/// Detection runs once per photo, in the background, on a small decode of the file (the same
/// oriented, uncropped frame masks use), never on the editor's own image. The mask is the
/// mouth opening narrowed to bright, not-red pixels, so lips, gums, tongue and dark gaps drop out.
///
/// Test hook: `install(_:for:)` stands in for Vision on a photo.
final class TeethDetector: @unchecked Sendable {
    static let shared = TeethDetector()

    /// One open mouth. Normalized, top-left origin, oriented uncropped photo.
    struct Mouth: Equatable, Sendable {
        /// The inner-lip outline: the opening the teeth show through.
        var outline: [CGPoint]
        /// The face it belongs to.
        var face: CGRect
    }

    /// The size the photo is decoded at to look for faces.
    static let detectionSize: CGFloat = 1536
    /// A mouth counts as open when its opening covers at least this much of the face box.
    static let minOpening: Double = 0.006

    private let lock = NSLock()
    private var found: [URL: [Mouth]] = [:]
    private var inflight: Set<URL> = []
    private var versions: [URL: Int] = [:]
    /// Called on the main thread when a detection finishes.
    var onDetected: ((URL) -> Void)?

    func version(_ url: URL) -> Int {
        lock.lock(); defer { lock.unlock() }
        return versions[url] ?? 0
    }

    /// Open mouths in the photo, left to right; nil while detecting (or never started).
    func mouths(_ url: URL) -> [Mouth]? {
        lock.lock(); defer { lock.unlock() }
        return found[url]
    }

    /// Starts detection in the background if it hasn't run for this photo.
    func prepare(_ url: URL) {
        lock.lock()
        let go = found[url] == nil && !inflight.contains(url)
        if go { inflight.insert(url) }
        lock.unlock()
        guard go else { return }
        DispatchQueue.global(qos: .userInitiated).async { self.detect(url) }
    }

    /// Blocking: the mouths, detecting first if needed (for export and the command line).
    func mouthsSync(_ url: URL) -> [Mouth] {
        prepare(url)
        while true {
            lock.lock()
            let hit = found[url], busy = inflight.contains(url)
            lock.unlock()
            if let hit { return hit }
            if !busy { return [] }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// Which mouth (1-based) a normalized point falls on: inside its face box, nearest first.
    func mouth(at p: NormPoint, url: URL) -> Int? {
        guard let all = mouths(url) else { return nil }
        let pt = CGPoint(x: p.x, y: p.y)
        return all.enumerated()
            .filter { $0.element.face.insetBy(dx: -$0.element.face.width * 0.1, dy: -$0.element.face.height * 0.1).contains(pt) }
            .min { hypot($0.element.face.midX - pt.x, $0.element.face.midY - pt.y) < hypot($1.element.face.midX - pt.x, $1.element.face.midY - pt.y) }
            .map { $0.offset + 1 }
    }

    /// Test hook: these mouths instead of Vision's.
    func install(_ mouths: [Mouth], for url: URL) {
        lock.lock()
        found[url] = mouths
        versions[url, default: 0] += 1
        lock.unlock()
    }

    private func detect(_ url: URL) {
        let result = ImageSource.downsampled(url: url, maxPixelSize: Self.detectionSize).map(Self.run) ?? []
        lock.lock()
        inflight.remove(url)
        found[url] = result
        versions[url, default: 0] += 1
        lock.unlock()
        DispatchQueue.main.async { self.onDetected?(url) }
    }

    /// Open mouths in an image (oriented, top row first), left to right.
    static func run(_ cg: CGImage) -> [Mouth] {
        guard AutoVision.shared.visionEnabled else { return [] }
        let request = VNDetectFaceLandmarksRequest()
        do {
            try VNImageRequestHandler(cgImage: cg, options: [:]).perform([request])
        } catch {
            return []
        }
        let size = CGSize(width: cg.width, height: cg.height)
        var out: [Mouth] = []
        for face in request.results ?? [] where face.confidence >= AutoVision.minFaceConfidence {
            guard let lips = face.landmarks?.innerLips, lips.pointCount >= 3 else { continue }
            // Vision's points have a bottom-left origin.
            let outline = lips.pointsInImage(imageSize: size).map { CGPoint(x: $0.x / size.width, y: 1 - $0.y / size.height) }
            let b = face.boundingBox
            let box = CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height)
            guard box.width > 0, box.height > 0,
                  polygonArea(outline) / Double(box.width * box.height) >= minOpening else { continue }
            out.append(Mouth(outline: outline, face: box))
        }
        return out.sorted { $0.face.midX < $1.face.midX }
    }

    static func polygonArea(_ pts: [CGPoint]) -> Double {
        guard pts.count >= 3 else { return 0 }
        var sum = 0.0
        for i in pts.indices {
            let a = pts[i], b = pts[(i + 1) % pts.count]
            sum += Double(a.x * b.y - b.x * a.y)
        }
        return abs(sum) / 2
    }

    // MARK: Mask

    private let outlineCache: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.countLimit = 12
        return c
    }()

    /// The teeth mask at `size`: the chosen mouths' openings (all of them with nil), limited to
    /// what looks like teeth in `base`. nil until detection has run, or with no open mouth.
    func mask(for url: URL, base: CIImage, size: CGSize, faces: [Int]?, exporting: Bool) -> CIImage? {
        let all: [Mouth]
        if exporting {
            all = mouthsSync(url)
        } else {
            prepare(url)
            guard let m = mouths(url) else { return nil }
            all = m
        }
        let chosen = all.enumerated().filter { faces?.contains($0.offset + 1) ?? true }.map(\.element)
        guard !chosen.isEmpty, let openings = openings(chosen, url: url, faces: faces, size: size) else { return nil }
        let extent = CGRect(origin: .zero, size: size)
        return openings.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: Self.teethKey(base)])
            .cropped(to: extent)
    }

    /// The mouth openings, a little larger than the inner lips and softly edged, white on black.
    private func openings(_ mouths: [Mouth], url: URL, faces: [Int]?, size: CGSize) -> CIImage? {
        let long = max(size.width, size.height)
        guard long > 0 else { return nil }
        let k = min(1, 2048 / long)
        let w = max(Int(size.width * k), 1), h = max(Int(size.height * k), 1)
        let key = "\(url.path)#\(version(url))#\(faces ?? [])#\(w)x\(h)" as NSString
        var cg = outlineCache.object(forKey: key)
        if cg == nil {
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: MaskRenderer.linearGray,
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
            ctx.setFillColor(gray: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.setFillColor(gray: 1, alpha: 1)
            for m in mouths {
                // Grow the opening about its middle: Vision's inner lips sit a touch inside the teeth.
                let cx = m.outline.map(\.x).reduce(0, +) / CGFloat(m.outline.count)
                let cy = m.outline.map(\.y).reduce(0, +) / CGFloat(m.outline.count)
                let pts = m.outline.map { p in
                    CGPoint(x: (cx + (p.x - cx) * 1.15) * CGFloat(w), y: (1 - (cy + (p.y - cy) * 1.3)) * CGFloat(h))
                }
                ctx.addLines(between: pts)
                ctx.closePath()
                ctx.fillPath()
            }
            cg = ctx.makeImage()
            if let cg { outlineCache.setObject(cg, forKey: key) }
        }
        guard let cg else { return nil }
        let extent = CGRect(origin: .zero, size: size)
        // Soften by a share of the smallest mouth's width, so the edge suits the face's size.
        let mouthWidth = mouths.map { m in (m.outline.map(\.x).max() ?? 0) - (m.outline.map(\.x).min() ?? 0) }.min() ?? 0
        let sigma = max(0.5, Double(mouthWidth * long) * 0.03)
        return CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(scaleX: size.width / CGFloat(w), y: size.height / CGFloat(h)))
            .clampedToExtent()
            .applyingGaussianBlur(sigma: sigma)
            .cropped(to: extent)
    }

    /// Where `base` (linear) looks like teeth: bright enough, and not red like lips, gums or tongue.
    static func teethKey(_ base: CIImage) -> CIImage {
        let srgb = base.applyingFilter("CILinearToSRGBToneCurve")
        let alpha = CIVector(x: 0, y: 0, z: 0, w: 1)
        // Brightness: none at 0.28, all from 0.45.
        let l = CIVector(x: 0.2126 * 6, y: 0.7152 * 6, z: 0.0722 * 6, w: 0)
        let bright = srgb.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": l, "inputGVector": l, "inputBVector": l, "inputAVector": alpha,
            "inputBiasVector": CIVector(x: -1.68, y: -1.68, z: -1.68, w: 0),
        ]).applyingFilter("CIColorClamp")
        // Redness (red over green): all up to 0.10, none from 0.225.
        let r = CIVector(x: -8, y: 8, z: 0, w: 0)
        let notRed = srgb.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": r, "inputGVector": r, "inputBVector": r, "inputAVector": alpha,
            "inputBiasVector": CIVector(x: 1.8, y: 1.8, z: 1.8, w: 0),
        ]).applyingFilter("CIColorClamp")
        return bright.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: notRed])
    }
}
