import Foundation

/// A one-click look that reads the photo (where the light comes from, faces, how bright it is)
/// and builds its edit from that: global color and tone plus local light (masks) placed for this
/// photo. Called "theme" in the app; `PhotoTheme` in code (`Theme` holds the app's own colors).
enum PhotoTheme: String, Codable, CaseIterable, Identifiable, Sendable {
    case cinematic
    case goldenHour = "golden-hour"
    case vintage
    case film
    case moody
    case brightAiry = "bright-airy"
    case blackWhite = "black-white"

    var id: String { rawValue }

    var name: String {
        switch self {
        case .cinematic: "Cinematic"
        case .goldenHour: "Golden hour"
        case .vintage: "Vintage"
        case .film: "Film"
        case .moody: "Moody"
        case .brightAiry: "Bright and airy"
        case .blackWhite: "Black and white"
        }
    }

    var about: String {
        switch self {
        case .cinematic: "warm glow from where the light comes from, shade on the other side and low in the frame, kept off faces; teal and orange color"
        case .goldenHour: "a low, warm sun from the light's side, haze in the glow, warm skin and lifted shadows"
        case .vintage: "an old print: faded blacks, yellowed highlights, muted color, grain and a soft vignette"
        case .film: "matte blacks, gentle contrast, teal shadows and fine grain"
        case .moody: "a darker frame with deep shadows and muted greens; faces kept bright against it"
        case .brightAiry: "lifted shadows, soft contrast, clean whites and pastel color"
        case .blackWhite: "black and white with skin rendered bright and skies darker, grain, and the light side kept brighter"
        }
    }

    /// Looks a theme up by its id ("golden-hour") or name, ignoring case, spaces and dashes.
    static func named(_ text: String) -> PhotoTheme? {
        func key(_ s: String) -> String { s.lowercased().filter { $0.isLetter } }
        let k = key(text)
        if ["bw", "blackandwhite", "monochrome", "mono"].contains(k) { return .blackWhite }
        if ["brightandairy", "airy", "bright"].contains(k) { return .brightAiry }
        if k == "oldphoto" || k == "old" { return .vintage }
        return allCases.first { key($0.rawValue) == k || key($0.name) == k }
    }
}

/// The global sliders a theme moves. It records how far it moved each, so taking the theme off
/// (or switching to another) moves them back by the same amount and keeps changes made since.
enum ThemeSliders {
    static let all: [(name: String, key: WritableKeyPath<Adjustments, Double>, range: ClosedRange<Double>)] = [
        ("exposure", \.exposure, EditLimits.exposure), ("contrast", \.contrast, EditLimits.slider),
        ("highlights", \.highlights, EditLimits.slider), ("shadows", \.shadows, EditLimits.slider),
        ("whites", \.whites, EditLimits.slider), ("blacks", \.blacks, EditLimits.slider),
        ("temperature", \.temperature, EditLimits.slider), ("tint", \.tint, EditLimits.slider),
        ("vibrance", \.vibrance, EditLimits.slider), ("saturation", \.saturation, EditLimits.slider),
        ("texture", \.texture, EditLimits.slider), ("clarity", \.clarity, EditLimits.slider),
        ("dehaze", \.dehaze, EditLimits.slider), ("vignette", \.vignette, EditLimits.slider),
    ]
}

/// The parts of an edit a theme sets as a whole (not by moving a slider).
struct ThemeParts: Codable, Hashable {
    var curve: [CurvePoint]
    var parametric: ParametricCurve
    var grading: ColorGrading
    var hsl: [HSLBand]
    var grain: Grain

    init(_ a: Adjustments) {
        curve = a.curve; parametric = a.parametric; grading = a.grading; hsl = a.hsl; grain = a.grain
    }

    init(from decoder: Decoder) throws {
        let t = try TolerantContainer(decoder, keyedBy: CodingKeys.self)
        let d = ThemeParts(Adjustments())
        curve = t.array(.curve, default: d.curve, limit: 64)
        if curve.count < 2 { curve = d.curve }
        parametric = t.value(.parametric, d.parametric)
        grading = t.value(.grading, d.grading)
        hsl = t.value(.hsl, d.hsl)
        if hsl.count != HSLColor.allCases.count { hsl = d.hsl }
        grain = t.value(.grain, d.grain)
    }
}

/// The theme on a photo, saved with its edits: which one, how strong, and what it changed (so
/// another theme replaces it rather than piling on, and it can be taken off).
struct ThemeState: Codable, Hashable {
    var theme: PhotoTheme
    /// 0...1.
    var amount: Double
    /// How far it moved each slider (by `ThemeSliders` name), after clamping.
    var offsets: [String: Double]
    /// The whole-part settings before and after the theme. Taking it off restores `before` for
    /// each part that is still as the theme left it.
    var before: ThemeParts
    var after: ThemeParts
    /// The masks it added (taken off with it).
    var maskIDs: [UUID]
    /// What it read from the photo, in a few words ("Light from the upper right, 2 faces").
    var reading: String

    init(theme: PhotoTheme, amount: Double, offsets: [String: Double], before: ThemeParts, after: ThemeParts,
         maskIDs: [UUID], reading: String) {
        self.theme = theme; self.amount = amount; self.offsets = offsets; self.before = before; self.after = after
        self.maskIDs = maskIDs; self.reading = reading
    }

    init(from decoder: Decoder) throws {
        let t = try TolerantContainer(decoder, keyedBy: CodingKeys.self)
        theme = try t.required(.theme)
        amount = t.value(.amount, 1.0).clamped(to: EditLimits.unit)
        offsets = t.value(.offsets, [:])
        let d = ThemeParts(Adjustments())
        before = t.value(.before, d)
        after = t.value(.after, d)
        maskIDs = t.array(.maskIDs, default: [], limit: 64)
        reading = t.value(.reading, "")
    }
}
