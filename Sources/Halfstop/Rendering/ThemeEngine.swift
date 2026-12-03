import Foundation
import CoreGraphics

/// What a theme reads from a photo before it builds its edit. Measured on the photo as cropped,
/// after ✦ Auto's white balance at exposure 0 (so it describes the scene, not the current edit).
struct ThemeReading: Equatable, Sendable {
    /// Mean display luminance (0...1) of a 3×3 grid over the cropped photo, top row first.
    var grid: [Double]
    /// Faces, normalized with a top-left origin in the cropped photo, largest first.
    var faces: [CGRect]
    var scene: AutoAdjust.Scene
    /// Oriented size of the photo in pixels (masks are placed in the uncropped photo).
    var imageSize: CGSize
    /// The crop the reading was measured with.
    var crop: CropSettings

    /// Grid cells, by column (0 left...2 right) and row (0 top...2 bottom).
    func cell(_ col: Int, _ row: Int) -> Double { grid[row * 3 + col] }
    var top: Double { (cell(0, 0) + cell(1, 0) + cell(2, 0)) / 3 }
    var bottom: Double { (cell(0, 2) + cell(1, 2) + cell(2, 2)) / 3 }

    /// Measures a developed bitmap (the photo as cropped).
    static func grid(_ bm: AutoAdjust.Bitmap) -> [Double] {
        var sums = [Double](repeating: 0, count: 9), counts = [Int](repeating: 0, count: 9)
        guard bm.width > 0, bm.height > 0 else { return [Double](repeating: 0.5, count: 9) }
        bm.pixels.withUnsafeBufferPointer { px in
            for y in stride(from: 0, to: bm.height, by: 2) {
                let row = min(y * 3 / bm.height, 2)
                for x in stride(from: 0, to: bm.width, by: 2) {
                    let i = (y * bm.width + x) * 4
                    let l = (0.2126 * Double(px[i]) + 0.7152 * Double(px[i + 1]) + 0.0722 * Double(px[i + 2])) / 255
                    let c = row * 3 + min(x * 3 / bm.width, 2)
                    sums[c] += l; counts[c] += 1
                }
            }
        }
        return (0..<9).map { counts[$0] > 0 ? sums[$0] / Double(counts[$0]) : 0.5 }
    }

    static func measure(source: ImageSource, auto: AutoResult, crop: CropSettings) -> ThemeReading {
        var base = Adjustments()
        base.crop = crop
        if let wb = auto.whiteBalance { base.temperature = wb.temperature; base.tint = wb.tint }
        let g = AutoAdjust.readback(AutoAdjust.measurementImage(source, base)).map(grid) ?? [Double](repeating: 0.5, count: 9)
        return ThemeReading(grid: g, faces: auto.hints.faces, scene: auto.scene ?? .normal, imageSize: source.size, crop: crop)
    }
}

/// Where the light comes from and where a theme puts its glow and shade, all in the cropped photo
/// (0...1, top-left origin). The rules behind the cinematic look: the glow starts in the top corner
/// on the light's side and reaches across the faces; the shade comes in from the other side (and the
/// bottom), fading out before the nearest face so no one ends up in it.
struct LightPlan: Equatable {
    var lightRight: Bool
    /// The light side is clearly brighter (not a guess).
    var sure: Bool
    /// The top isn't brighter than the bottom (shot from above, or flat light): no shade from the bottom.
    var flat: Bool
    /// Shade on the dark side: fully applied up to `edge`, gone by `reach` (distance from that side).
    var edge: Double
    var reach: Double
    /// How dark the shade gets, in EV (before a theme scales it).
    var strength: Double
    var glowCenter: CGPoint
    var glowRadius: CGSize
    var faces: [CGRect]
    var top: Double

    init(_ r: ThemeReading) {
        let diff = (r.cell(2, 0) + r.cell(2, 1)) - (r.cell(0, 0) + r.cell(0, 1))
        sure = abs(diff) > 0.06
        if sure {
            lightRight = diff > 0
        } else {
            // No clear side: the brighter top corner, then the side away from the faces' middle.
            let corner = r.cell(2, 0) - r.cell(0, 0)
            if abs(corner) > 0.02 {
                lightRight = corner > 0
            } else if let f = r.faces.first {
                lightRight = f.midX <= 0.5
            } else {
                lightRight = true
            }
        }
        top = r.top
        flat = r.top - r.bottom < 0.02
        faces = r.faces.filter { $0.maxX > 0 && $0.minX < 1 && $0.maxY > 0 && $0.minY < 1 }
        // Room between the shaded side and the nearest face.
        let room: Double
        if faces.isEmpty {
            room = 0.37
        } else if lightRight {
            room = Double(faces.map(\.minX).min() ?? 0.37)
        } else {
            room = 1 - Double(faces.map(\.maxX).max() ?? 0.63)
        }
        reach = room < 0.12 ? max(0.10, room - 0.02) : max(0.10, min(0.37, room - 0.04))
        edge = max(0.02, reach * 0.33)
        // A short fade at full strength reads as a dark band: scale with how far the shade reaches.
        strength = flat ? 0.55 : 0.6 + 0.4 * min(1, (reach - 0.10) / 0.2)
        let cx = lightRight ? 0.95 : 0.05
        let fx = faces.isEmpty ? 0.5 : faces.map(\.midX).reduce(0, +) / Double(faces.count)
        let fy = faces.isEmpty ? 0.4 : faces.map(\.midY).reduce(0, +) / Double(faces.count)
        glowCenter = CGPoint(x: cx, y: 0)
        glowRadius = CGSize(width: max(0.7, 1.25 * abs(fx - cx)), height: max(0.65, 1.25 * fy))
    }

    /// "Light from the upper right, 2 faces" (for the panel and the command line).
    var summary: String {
        var parts = [sure ? "Light from the \(flat ? "" : "upper ")\(lightRight ? "right" : "left")"
                          : "Soft light, glow placed \(lightRight ? "right" : "left")"]
        parts.append(faces.isEmpty ? "no faces" : faces.count == 1 ? "1 face" : "\(faces.count) faces")
        if flat { parts.append("even top to bottom") }
        return parts.joined(separator: ", ")
    }
}

/// Builds themes. Everything here is a pure function of the reading and the edits, so the same
/// photo and edits always give the same result.
enum ThemeEngine {
    /// What one theme does to one photo, before Amount scales it.
    struct Recipe {
        /// Moves of the global sliders (by `ThemeSliders` name).
        var offsets: [String: Double] = [:]
        /// Absolute targets for sliders ("saturation to -100"), turned into moves when applied.
        var targets: [String: Double] = [:]
        /// A master tone curve (assumes a flat curve; Amount blends toward flat).
        var curve: [CurvePoint]?
        var parametric = ParametricCurve()
        var grading: ColorGrading?
        /// Added to the HSL bands.
        var hsl: [HSLColor: HSLBand] = [:]
        var grain: Grain?
        /// Masks in the cropped photo's coordinates (converted when applied).
        var masks: [Mask] = []
    }

    // MARK: Applying

    /// `a` with `theme` applied at `amount` (0...1), replacing any theme already on it. Only the
    /// theme's own changes move: the crop, removed spots, other masks and anything else stay.
    static func apply(_ theme: PhotoTheme, amount: Double, reading: ThemeReading, to a: Adjustments) -> Adjustments {
        let k = amount.clamped(to: EditLimits.unit)
        var out = remove(from: a)
        let before = ThemeParts(out)
        let plan = LightPlan(reading)
        let recipe = self.recipe(theme, plan: plan, reading: reading, base: out)

        var moved: [String: Double] = [:]
        for s in ThemeSliders.all {
            let current = out[keyPath: s.key]
            var delta = (recipe.offsets[s.name] ?? 0) * k
            if let target = recipe.targets[s.name] { delta += (target - current) * k }
            guard delta != 0 else { continue }
            let next = round((current + delta).clamped(to: s.range), places: s.key == \Adjustments.exposure ? 2 : 0)
            if next != current {
                out[keyPath: s.key] = next
                moved[s.name] = next - current
            }
        }
        if let curve = recipe.curve, k > 0 {
            out.curve = curve.map { CurvePoint(x: $0.x, y: round($0.x + ($0.y - $0.x) * k, places: 4)) }
        }
        if !recipe.parametric.isNeutral {
            func add(_ p: WritableKeyPath<ParametricCurve, Double>) {
                out.parametric[keyPath: p] = (out.parametric[keyPath: p] + recipe.parametric[keyPath: p] * k).clamped(to: EditLimits.slider).rounded()
            }
            add(\.shadows); add(\.darks); add(\.lights); add(\.highlights)
        }
        if let g = recipe.grading, k > 0 {
            func mix(_ old: GradeWheel, _ new: GradeWheel) -> GradeWheel {
                guard !new.isNeutral else { return old }
                return GradeWheel(hue: new.hue, saturation: (old.saturation * (1 - k) + new.saturation * k).rounded(),
                                  luminance: (old.luminance * (1 - k) + new.luminance * k).rounded())
            }
            out.grading.shadows = mix(out.grading.shadows, g.shadows)
            out.grading.midtones = mix(out.grading.midtones, g.midtones)
            out.grading.highlights = mix(out.grading.highlights, g.highlights)
            out.grading.balance = (out.grading.balance * (1 - k) + g.balance * k).rounded()
        }
        for (color, band) in recipe.hsl {
            var b = out.hsl[color.rawValue]
            b.hue = (b.hue + band.hue * k).clamped(to: EditLimits.slider).rounded()
            b.saturation = (b.saturation + band.saturation * k).clamped(to: EditLimits.slider).rounded()
            b.luminance = (b.luminance + band.luminance * k).clamped(to: EditLimits.slider).rounded()
            out.hsl[color.rawValue] = b
        }
        if let grain = recipe.grain, grain.amount * k > out.grain.amount {
            out.grain = grain
            out.grain.amount = (grain.amount * k).rounded()
        }
        var ids: [UUID] = []
        if k > 0 {
            for var m in recipe.masks {
                m = toPhoto(m, reading: reading, crop: out.crop)
                m.local = scaled(m.local, by: k)
                guard !m.local.isNeutral else { continue }
                m.id = UUID()
                m.shapes = m.shapes.map { var s = $0; s.id = UUID(); return s }
                ids.append(m.id)
                out.masks.append(m)
            }
        }
        out.theme = ThemeState(theme: theme, amount: k, offsets: moved, before: before, after: ThemeParts(out),
                               maskIDs: ids, reading: plan.summary)
        return out
    }

    /// `a` without its theme: the sliders moved back, the parts restored where they're still as the
    /// theme left them, its masks removed. Changes made after the theme are kept.
    static func remove(from a: Adjustments) -> Adjustments {
        guard let t = a.theme else { return a }
        var out = a
        for s in ThemeSliders.all {
            if let d = t.offsets[s.name] {
                out[keyPath: s.key] = round((out[keyPath: s.key] - d).clamped(to: s.range), places: s.key == \Adjustments.exposure ? 2 : 0)
            }
        }
        if out.curve == t.after.curve { out.curve = t.before.curve }
        if out.parametric == t.after.parametric { out.parametric = t.before.parametric }
        if out.grading == t.after.grading { out.grading = t.before.grading }
        if out.grain == t.after.grain { out.grain = t.before.grain }
        for i in out.hsl.indices where i < t.after.hsl.count && out.hsl[i] == t.after.hsl[i] {
            out.hsl[i] = t.before.hsl[i]
        }
        let ids = Set(t.maskIDs)
        out.masks.removeAll { ids.contains($0.id) }
        out.theme = nil
        return out
    }

    private static func round(_ v: Double, places: Int) -> Double {
        let p = pow(10, Double(places))
        return (v * p).rounded() / p + 0
    }

    static func scaled(_ l: LocalAdjustments, by k: Double) -> LocalAdjustments {
        var o = l
        func s(_ p: WritableKeyPath<LocalAdjustments, Double>, ev: Bool = false) {
            o[keyPath: p] = ev ? round(l[keyPath: p] * k, places: 2) : (l[keyPath: p] * k).rounded() + 0
        }
        s(\.exposure, ev: true); s(\.contrast); s(\.highlights); s(\.shadows); s(\.whites); s(\.blacks)
        s(\.temperature); s(\.tint); s(\.vibrance); s(\.saturation); s(\.texture); s(\.clarity); s(\.dehaze)
        return o
    }

    // MARK: Geometry

    /// A point of the cropped photo (0...1, top-left origin) in the uncropped photo masks use.
    static func uncropped(_ p: CGPoint, size: CGSize, crop: CropSettings) -> NormPoint {
        let r = crop.rect
        let W = max(size.width, 1), H = max(size.height, 1)
        let frame = ImageSource.straightenedFrameSize(size: CGSize(width: W, height: H), angle: crop.angle)
        // Pixels from the center, y up (as Core Image turns the photo).
        let qx = (r.x + p.x * r.width - 0.5) * frame.width
        let qy = -(r.y + p.y * r.height - 0.5) * frame.height
        let t = crop.angle * .pi / 180
        let sx = cos(t) * qx - sin(t) * qy, sy = sin(t) * qx + cos(t) * qy
        return NormPoint(x: round(0.5 + sx / W, places: 4), y: round(0.5 - sy / H, places: 4))
    }

    /// A mask laid out in the cropped photo, moved to the uncropped photo.
    static func toPhoto(_ m: Mask, reading: ThemeReading, crop: CropSettings) -> Mask {
        var o = m
        let size = reading.imageSize
        func pt(_ p: NormPoint) -> NormPoint { uncropped(CGPoint(x: p.x, y: p.y), size: size, crop: crop) }
        let frame = ImageSource.straightenedFrameSize(size: size, angle: crop.angle)
        let kx = crop.rect.width * frame.width / max(size.width, 1)
        let ky = crop.rect.height * frame.height / max(size.height, 1)
        o.center = pt(m.center); o.start = pt(m.start); o.end = pt(m.end)
        o.radiusX = round(m.radiusX * kx, places: 4); o.radiusY = round(m.radiusY * ky, places: 4)
        o.shapes = m.shapes.map { s in
            var t = s
            t.center = pt(s.center); t.start = pt(s.start); t.end = pt(s.end)
            t.radiusX = round(s.radiusX * kx, places: 4); t.radiusY = round(s.radiusY * ky, places: 4)
            return t
        }
        return o
    }

    // MARK: Light masks (cropped coordinates)

    private static func local(_ change: (inout LocalAdjustments) -> Void) -> LocalAdjustments {
        var l = LocalAdjustments()
        change(&l)
        return l
    }

    /// Shade from the side away from the light, and (unless the light is flat) from the bottom.
    static func shade(_ plan: LightPlan, name: String, _ l: LocalAdjustments) -> Mask {
        var m = Mask(name: name, kind: .linear)
        let (x0, x1) = plan.lightRight ? (1 - plan.edge, 1 - plan.reach) : (plan.edge, plan.reach)
        m.start = NormPoint(x: x0, y: 0.28)
        m.end = NormPoint(x: x1, y: 0.37)
        if !plan.flat {
            m.shapes = [MaskShape(kind: .linear, mode: .add, start: NormPoint(x: 0.5, y: 0.9), end: NormPoint(x: 0.5, y: 0.55))]
        }
        m.local = l
        return m
    }

    /// A warm glow from the top corner on the light's side, wide enough to reach the faces.
    static func glow(_ plan: LightPlan, name: String, scale: Double = 1, _ l: LocalAdjustments) -> Mask {
        var m = Mask(name: name, kind: .radial)
        m.center = NormPoint(x: plan.glowCenter.x, y: plan.glowCenter.y)
        m.radiusX = plan.glowRadius.width * scale
        m.radiusY = plan.glowRadius.height * scale
        m.feather = 1
        m.local = l
        return m
    }

    /// A soft light over each face (at most four).
    static func faceLights(_ plan: LightPlan, name: String, _ l: LocalAdjustments) -> [Mask] {
        plan.faces.prefix(4).enumerated().map { i, f in
            var m = Mask(name: plan.faces.count > 1 ? "\(name) \(i + 1)" : name, kind: .radial)
            m.center = NormPoint(x: f.midX, y: f.minY + f.height * 0.55)
            m.radiusX = max(f.width * 1.5, 0.03)
            m.radiusY = max(f.height * 1.5, 0.03)
            m.feather = 1
            m.local = l
            return m
        }
    }

    /// Covers the whole photo, after every other mask (so no mask brings color back).
    static func everywhere(name: String, _ l: LocalAdjustments) -> Mask {
        var m = Mask(name: name, kind: .radial)
        m.center = NormPoint(x: 0.5, y: 0.5)
        m.radiusX = 3; m.radiusY = 3
        m.feather = 0
        m.local = l
        return m
    }

    /// The warm glow's light, gentler where the top is already bright (it would only wash out).
    static func glowLight(_ plan: LightPlan, warmth: Double = 1) -> LocalAdjustments {
        let top = plan.top
        return local {
            $0.exposure = top < 0.5 ? 0.18 : top < 0.6 ? 0.08 : 0
            $0.temperature = ((top < 0.6 ? 26 : 10) * warmth).rounded()
            $0.tint = top < 0.6 ? 3 : 0
            $0.highlights = top < 0.6 ? -5 : -15
            $0.dehaze = top < 0.5 ? -14 : top < 0.6 ? -8 : -3
            $0.contrast = -6
        }
    }

    // MARK: Recipes

    static func recipe(_ theme: PhotoTheme, plan: LightPlan, reading: ThemeReading, base: Adjustments) -> Recipe {
        var r = Recipe()
        let name = theme.name
        // Already warm (by its edit): warm it less.
        let warmth = base.temperature > 25 ? 0.4 : base.temperature > 12 ? 0.7 : 1.0
        let hasFaces = !plan.faces.isEmpty
        switch theme {
        case .cinematic:
            r.offsets = ["contrast": 6, "temperature": 6 * warmth, "vignette": -10]
            var g = ColorGrading()
            g.shadows = GradeWheel(hue: 195, saturation: 10)
            g.highlights = GradeWheel(hue: 40, saturation: 12)
            r.grading = g
            r.hsl = [.green: HSLBand(saturation: -10), .orange: HSLBand(luminance: 4)]
            let s = plan.strength
            r.masks = [
                glow(plan, name: "\(name): glow", glowLight(plan, warmth: warmth)),
                shade(plan, name: "\(name): shade", local {
                    $0.exposure = -s; $0.contrast = -16; $0.highlights = -24; $0.shadows = -23
                    $0.temperature = (60 * warmth).rounded(); $0.vibrance = -11
                }),
            ]
        case .goldenHour:
            r.offsets = ["temperature": 14 * warmth, "tint": 3, "highlights": -10, "shadows": 10, "contrast": -4,
                         "vibrance": 8, "dehaze": -4]
            var g = ColorGrading()
            g.highlights = GradeWheel(hue: 38, saturation: 20)
            g.midtones = GradeWheel(hue: 35, saturation: 6)
            r.grading = g
            r.hsl = [.orange: HSLBand(saturation: 6), .green: HSLBand(saturation: -12)]
            var light = glowLight(plan, warmth: 1.4)
            light.exposure = plan.top < 0.6 ? max(light.exposure, 0.12) * 1.4 : 0
            light.dehaze = min(light.dehaze, -10)
            r.masks = [glow(plan, name: "\(name): sun", scale: 1.2, light)]
            r.masks += faceLights(plan, name: "\(name): face", local { $0.exposure = 0.08; $0.temperature = 4; $0.shadows = 8 })
        case .vintage:
            let lift = reading.scene == .lowKey || reading.scene == .night ? 0.07 : 0.11
            r.curve = [CurvePoint(x: 0, y: lift), CurvePoint(x: 0.25, y: 0.25 + lift * 0.25),
                       CurvePoint(x: 0.75, y: 0.73), CurvePoint(x: 1, y: 0.9)]
            r.offsets = ["saturation": -28, "vibrance": -6, "contrast": -10, "temperature": 14 * warmth,
                         "clarity": -8, "texture": -6, "highlights": -10, "vignette": -22]
            var g = ColorGrading()
            g.highlights = GradeWheel(hue: 48, saturation: 28)
            g.shadows = GradeWheel(hue: 30, saturation: 18)
            r.grading = g
            r.hsl = [.green: HSLBand(saturation: -25), .blue: HSLBand(saturation: -20), .aqua: HSLBand(saturation: -15)]
            var grain = Grain(); grain.amount = 35; grain.size = 2; grain.roughness = 60
            r.grain = grain
            r.masks = [glow(plan, name: "\(name): light", scaled(glowLight(plan, warmth: warmth), by: 0.6))]
        case .film:
            r.curve = [CurvePoint(x: 0, y: 0.07), CurvePoint(x: 0.25, y: 0.24), CurvePoint(x: 0.75, y: 0.77), CurvePoint(x: 1, y: 0.95)]
            r.offsets = ["contrast": 6, "saturation": -10, "vibrance": 4]
            var g = ColorGrading()
            g.shadows = GradeWheel(hue: 185, saturation: 20)
            g.highlights = GradeWheel(hue: 42, saturation: 12)
            r.grading = g
            r.hsl = [.green: HSLBand(saturation: -15), .orange: HSLBand(luminance: 4)]
            var grain = Grain(); grain.amount = 18; grain.size = 1.5; grain.roughness = 40
            r.grain = grain
        case .moody:
            let ev: Double = switch reading.scene {
            case .lowKey, .night: -0.1
            case .highKey: -0.45
            default: -0.3
            }
            r.offsets = ["exposure": ev, "contrast": 14, "highlights": -20, "shadows": -8, "blacks": -8,
                         "saturation": -12, "vibrance": -4, "clarity": 6, "vignette": -28,
                         "temperature": hasFaces ? 0 : -4]
            var g = ColorGrading()
            g.shadows = GradeWheel(hue: 210, saturation: 14)
            g.highlights = GradeWheel(hue: 35, saturation: 8)
            r.grading = g
            r.hsl = [.green: HSLBand(saturation: -30, luminance: -15), .blue: HSLBand(saturation: -10)]
            let s = plan.strength * 0.7
            r.masks = [shade(plan, name: "\(name): shade", local {
                $0.exposure = -s; $0.highlights = -20; $0.shadows = -15; $0.vibrance = -11
            })]
            r.masks += faceLights(plan, name: "\(name): face", local {
                $0.exposure = 0.3; $0.shadows = 12; $0.temperature = 3; $0.texture = -6
            })
        case .brightAiry:
            let ev: Double = switch reading.scene {
            case .highKey: 0.1
            case .lowKey, .night: 0.5
            default: 0.3
            }
            r.offsets = ["exposure": ev, "contrast": -18, "highlights": -15, "shadows": 25, "whites": 8, "blacks": 10,
                         "saturation": -8, "vibrance": 6, "tint": 2, "clarity": -8, "dehaze": -6]
            r.hsl = [.orange: HSLBand(saturation: -8, luminance: 8), .green: HSLBand(saturation: -20, luminance: 10),
                     .blue: HSLBand(saturation: -10, luminance: 10)]
            r.masks = [glow(plan, name: "\(name): light", local {
                $0.exposure = plan.top < 0.6 ? 0.12 : 0; $0.temperature = 6; $0.dehaze = -10; $0.highlights = -10
            })]
        case .blackWhite:
            r.targets = ["saturation": -100]
            r.offsets = ["contrast": 14, "clarity": 8, "vignette": -18]
            r.hsl = [.red: HSLBand(luminance: 8), .orange: HSLBand(luminance: 12), .yellow: HSLBand(luminance: 10),
                     .green: HSLBand(luminance: -5), .aqua: HSLBand(luminance: -15), .blue: HSLBand(luminance: -25)]
            var grain = Grain(); grain.amount = 25; grain.size = 1.5; grain.roughness = 50
            r.grain = grain
            r.masks = [
                glow(plan, name: "\(name): light", local { $0.exposure = plan.top < 0.6 ? 0.12 : 0; $0.highlights = -10 }),
                shade(plan, name: "\(name): shade", local { $0.exposure = -plan.strength * 0.5; $0.shadows = -10 }),
                everywhere(name: "\(name): monochrome", local { $0.saturation = -100 }),
            ]
        }
        return r
    }
}
