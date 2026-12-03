import Foundation

/// Virtual copies: more than one version of a photo, each with its own edits, rating, flag,
/// history and snapshots, all reading the same image file (no pixels are copied).
///
/// A copy is known by its photo's file URL with a `#copyN` fragment (N ≥ 2), so it stays a distinct
/// photo everywhere photos are keyed by URL. Its edits live next to the original's, in
/// `.halfstop/<name>.copyN.json` (and `.copyN.history.json`), and that file is what makes the copy
/// exist: the library finds copies by their sidecars when it scans a folder.
enum VirtualCopies {
    static let marker = "copy"

    /// The copy number in a photo URL: 0 for the photo itself.
    static func number(_ url: URL) -> Int {
        guard let fragment = url.fragment, fragment.hasPrefix(marker),
              let n = Int(fragment.dropFirst(marker.count)), n >= 2 else { return 0 }
        return n
    }

    /// The URL for copy `n` of `file` (the file itself for 0).
    static func url(_ file: URL, copy n: Int) -> URL {
        let plain = self.file(file)
        guard n >= 2, var c = URLComponents(url: plain, resolvingAgainstBaseURL: false) else { return plain }
        c.fragment = marker + String(n)
        return c.url ?? plain
    }

    /// The image file a photo URL reads (the URL without its copy fragment).
    static func file(_ url: URL) -> URL {
        guard url.fragment != nil, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        c.fragment = nil
        return c.url ?? url
    }

    /// `".copyN"` for a copy, empty for the photo itself: what goes between the file's name and
    /// `.json` in its sidecar's name.
    static func sidecarInfix(_ n: Int) -> String { n >= 2 ? "." + marker + String(n) : "" }

    /// Splits a sidecar's photo part (`IMG_1.jpg.copy2`) into the photo's file name and copy number.
    static func split(sidecarStem stem: String) -> (name: String, copy: Int) {
        guard let dot = stem.range(of: "." + marker, options: .backwards) else { return (stem, 0) }
        let digits = stem[dot.upperBound...]
        guard !digits.isEmpty, digits.allSatisfy(\.isASCII), digits.allSatisfy(\.isNumber),
              let n = Int(digits), n >= 2, String(n) == digits else { return (stem, 0) }
        let name = String(stem[..<dot.lowerBound])
        // Only a photo's file name is followed by a copy number.
        guard ImageFormats.all.contains((name as NSString).pathExtension.lowercased()) else { return (stem, 0) }
        return (name, n)
    }

    /// The copy numbers whose sidecars are in `dir` (a `.halfstop` folder), by photo file name.
    /// Read once per folder while scanning.
    static func copies(inSidecarFolder dir: URL) -> [String: [Int]] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [:] }
        var out: [String: [Int]] = [:]
        for file in names where file.hasSuffix(".json") && !file.hasSuffix(".history.json") {
            let (name, n) = split(sidecarStem: String(file.dropLast(".json".count)))
            guard n >= 2, LibraryFiles.kind(dir.appendingPathComponent(file)) == .file else { continue }
            out[name, default: []].append(n)
        }
        for k in out.keys { out[k]!.sort() }
        return out
    }

    /// The copies of `file` that have sidecars now.
    static func copies(of file: URL) -> [Int] {
        let plain = self.file(file)
        let dir = SidecarFiles.folder(for: plain)
        return copies(inSidecarFolder: dir)[plain.lastPathComponent] ?? []
    }

    /// The lowest copy number from 2 up that isn't in `used`.
    static func nextNumber(after used: some Sequence<Int>) -> Int {
        let taken = Set(used)
        var n = 2
        while taken.contains(n) { n += 1 }
        return n
    }
}
