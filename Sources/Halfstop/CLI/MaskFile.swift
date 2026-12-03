import Foundation

/// Masks for `halfstop masks --add/--replace <file>`: a JSON file in the sidecar's own mask format
/// (one mask object, or an array of them). Checked strictly, so a misspelled field is an error
/// rather than a mask that silently does nothing; values are clamped like the app's sliders.
enum MaskFile {
    static let maxBytes = 16 << 20

    static let maskKeys: Set<String> = [
        "id", "name", "kind", "enabled", "invert", "center", "radiusX", "radiusY", "feather", "start", "end",
        "strokes", "shapes", "subjects", "grow", "softness", "range", "local",
    ]
    static let localKeys: Set<String> = [
        "exposure", "contrast", "highlights", "shadows", "whites", "blacks", "temperature", "tint",
        "vibrance", "saturation", "texture", "clarity", "dehaze",
    ]

    static func load(_ path: String) -> Result<[Mask], CommandLineTool.CommandError> {
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        guard let data = try? Data(contentsOf: url) else { return .failure(.init("Couldn't read the mask file \(path).")) }
        guard data.count <= maxBytes else { return .failure(.init("The mask file \(path) is too large.")) }
        return parse(data, name: path)
    }

    static func parse(_ data: Data, name: String) -> Result<[Mask], CommandLineTool.CommandError> {
        guard let any = try? JSONSerialization.jsonObject(with: data) else {
            return .failure(.init("\(name) isn't valid JSON. It needs a mask object or an array of them."))
        }
        let objects: [Any]
        if let list = any as? [Any] { objects = list } else { objects = [any] }
        guard objects.count <= EditLimits.masks else { return .failure(.init("\(name) has more than \(EditLimits.masks) masks.")) }
        for (i, o) in objects.enumerated() {
            let which = objects.count == 1 ? "The mask" : "Mask \(i + 1)"
            guard let m = o as? [String: Any] else { return .failure(.init("\(which) in \(name) isn't a JSON object.")) }
            if let bad = m.keys.sorted().first(where: { !maskKeys.contains($0) }) {
                return .failure(.init("\(which) in \(name) has an unknown field “\(bad)”. Run halfstop help masks."))
            }
            guard let kind = m["kind"] as? String, MaskKind(rawValue: kind) != nil else {
                return .failure(.init("\(which) in \(name) needs a kind: \(MaskKind.allCases.map(\.rawValue).joined(separator: ", "))."))
            }
            if let local = m["local"] {
                guard let l = local as? [String: Any] else { return .failure(.init("\(which) in \(name): local must be an object of sliders.")) }
                if let bad = l.keys.sorted().first(where: { !localKeys.contains($0) }) {
                    return .failure(.init("\(which) in \(name) has an unknown local slider “\(bad)”. Run halfstop help masks."))
                }
                if let bad = l.first(where: { !($0.value is NSNumber) || ($0.value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } == true }) {
                    return .failure(.init("\(which) in \(name): local \(bad.key) must be a number."))
                }
            }
        }
        let list = objects.compactMap { o -> Mask? in
            guard let d = try? JSONSerialization.data(withJSONObject: o) else { return nil }
            return try? JSONDecoder().decode(Mask.self, from: d)
        }
        guard list.count == objects.count else { return .failure(.init("\(name) has a mask that couldn't be read.")) }
        return .success(list)
    }

    /// The masks as they go into a photo: new ids (so adding the same file twice doesn't make
    /// two masks with one id) and local sliders clamped to the app's ranges.
    static func fresh(_ list: [Mask]) -> [Mask] {
        list.map { mask in
            var m = mask
            m.id = UUID()
            m.shapes = m.shapes.map { var s = $0; s.id = UUID(); return s }
            m.local = clamped(m.local)
            return m
        }
    }

    static func clamped(_ l: LocalAdjustments) -> LocalAdjustments {
        var c = l
        let r = EditLimits.slider
        c.exposure = l.exposure.clamped(to: EditLimits.exposure)
        c.contrast = l.contrast.clamped(to: r); c.highlights = l.highlights.clamped(to: r); c.shadows = l.shadows.clamped(to: r)
        c.whites = l.whites.clamped(to: r); c.blacks = l.blacks.clamped(to: r)
        c.temperature = l.temperature.clamped(to: r); c.tint = l.tint.clamped(to: r)
        c.vibrance = l.vibrance.clamped(to: r); c.saturation = l.saturation.clamped(to: r)
        c.texture = l.texture.clamped(to: r); c.clarity = l.clarity.clamped(to: r); c.dehaze = l.dehaze.clamped(to: r)
        return c
    }

    static func json(_ masks: [Mask]) -> JSONValue {
        guard let data = try? JSONEncoder().encode(masks), case .success(let v) = JSONValue.parse(data) else { return .array([]) }
        return v
    }

    /// One line per mask for the text output.
    static func describe(_ m: Mask, number: Int) -> String {
        func f(_ d: Double) -> String { String(format: "%.2f", d) }
        var shape: String
        switch m.kind {
        case .radial: shape = "center \(f(m.center.x)),\(f(m.center.y)) radius \(f(m.radiusX))×\(f(m.radiusY)) feather \(f(m.feather))"
        case .linear: shape = "from \(f(m.start.x)),\(f(m.start.y)) to \(f(m.end.x)),\(f(m.end.y))"
        case .subject: shape = m.subjects.map { "subjects \($0.map(String.init).joined(separator: ","))" } ?? "all subjects"
        case .teeth: shape = m.subjects.map { "faces \($0.map(String.init).joined(separator: ","))" } ?? "all faces"
        case .sky, .brush: shape = ""
        }
        if !m.shapes.isEmpty { shape += " +\(m.shapes.count) shape\(m.shapes.count == 1 ? "" : "s")" }
        let local = Mirror(reflecting: m.local).children.compactMap { c -> String? in
            guard let label = c.label, let v = c.value as? Double, v != 0 else { return nil }
            return "\(label) \(label == "exposure" ? f(v) : String(format: "%+.0f", v))"
        }
        let flags = [m.invert ? "inverted" : nil, m.enabled ? nil : "off"].compactMap { $0 }
        return "\(number). \(m.name) (\(m.kind.rawValue)\(flags.isEmpty ? "" : ", " + flags.joined(separator: ", ")))"
            + (shape.isEmpty ? "" : ": \(shape)") + (local.isEmpty ? "; no adjustments" : "; " + local.joined(separator: ", "))
    }
}
