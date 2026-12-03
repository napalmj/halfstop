import Foundation
import CoreImage
import Metal
import Darwin

/// Memory soak: `Halfstop --soak <dir> [--rounds N]`.
///
/// Replays an editing session — open a photo, drag sliders, paint, zoom to 100%, thumbnails,
/// one-click Auto, a resized export — over the same photos again and again, printing the
/// process's memory footprint after each round. Caches fill in the first round or two, so a
/// footprint that keeps climbing after that is a leak.
@MainActor
enum Soak {
    static func runIfRequested() {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--soak"), i + 1 < args.count else { return }
        let dir = URL(fileURLWithPath: args[i + 1])
        let rounds = args.firstIndex(of: "--rounds").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 5
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var photos: [URL] = []
        // Real libraries mix sizes, and CoreImage keeps buffers per size, so every photo differs.
        let count = args.firstIndex(of: "--photos").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 10
        for n in 0..<count {
            let url = dir.appendingPathComponent("soak-\(n).jpg")
            if !FileManager.default.fileExists(atPath: url.path),
               let img = SelfTest.scene(width: 4000 + n * 97, height: 3000 + n * 61, hue: Double(n % 10) / 10, variant: n % 3) {
                SelfTest.write(img, to: url)
            }
            photos.append(url)
        }
        if args.contains("--export") {
            runExports(photos, rounds: rounds, out: dir.appendingPathComponent("soak-out"))
        } else {
            run(photos, rounds: rounds, out: dir.appendingPathComponent("soak-out"))
        }
        // `--hold N`: stay alive N seconds so footprint/vmmap can look at the process.
        if let h = args.firstIndex(of: "--hold"), h + 1 < args.count, let secs = Double(args[h + 1]) {
            print("holding \(Int(secs)) s, pid \(getpid())"); fflush(stdout)
            Thread.sleep(forTimeInterval: secs)
        }
        exit(0)
    }

    nonisolated static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
    }


    /// Batch exports exactly as the Export sheet runs them (a detached task, `exportAll`).
    static func runExports(_ photos: [URL], rounds: Int, out: URL) {
        print("Export soak: \(photos.count) photos × \(rounds) batches   start \(Int(footprintMB())) MB")
        for (name, longEdge) in [("full size", 0), ("2048 px", 2048)] {
            for round in 1...rounds {
                try? FileManager.default.removeItem(at: out)
                try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
                var s = ExportSettings(); s.longEdge = longEdge
                var a = Adjustments(); a.clarity = 20; a.dehaze = 10; a.sharpening = 30
                let jobs = photos.enumerated().map { i, url in
                    var b = a
                    b.crop.rect = NormRect(x: 0.02 * Double(i % 5), y: 0.01 * Double(i % 7), width: 0.9 - 0.01 * Double(i % 9), height: 0.85)
                    return (url: url, adjustments: b)
                }
                let sem = DispatchSemaphore(value: 0)
                nonisolated(unsafe) var peak = 0.0
                let t0 = Date()
                Task.detached(priority: .userInitiated) {
                    _ = await Exporter.exportAll(jobs, settings: s, to: out, concurrency: Exporter.concurrency(for: s, count: jobs.count, largestMegapixels: Exporter.largestMegapixels(jobs.map(\.url)))) { _ in
                        peak = max(peak, Soak.footprintMB())
                    }
                    sem.signal()
                }
                sem.wait()
                print(String(format: "  %@ batch %d   after %6.0f MB   peak %6.0f MB   %5.1f s", name, round, footprintMB(), peak, Date().timeIntervalSince(t0)))
            }
        }
        try? FileManager.default.removeItem(at: out)
    }

    static func run(_ photos: [URL], rounds: Int, out: URL) {
        let tex = Bench.makeTexture()
        print("Soak: \(photos.count) photos × \(rounds) rounds   start \(Int(footprintMB())) MB")
        var brush = Mask(name: "Brush", kind: .brush)
        brush.local.exposure = 0.5
        for s in 0..<6 { brush.strokes.append(BrushStroke(points: (0..<60).map { NormPoint(x: 0.2 + Double($0) * 0.01, y: 0.2 + Double(s) * 0.1) }, radius: 0.03)) }
        var radial = Mask(name: "Radial", kind: .radial)
        radial.local.clarity = 30
        for round in 1...rounds {
            let t0 = Date()
            for url in photos {
                autoreleasepool {
                    guard let src = ImageSource(url: url, maxPixelSize: PreviewRenderer.previewPixelSize) else { return }
                    // Slider drags.
                    for n in 0..<12 {
                        var a = Adjustments()
                        a.exposure = Double(n) * 0.05; a.clarity = Double(n * 3); a.dehaze = Double(n * 2)
                        a.highlights = -30; a.shadows = 20; a.hsl[2].saturation = Double(n * 4)
                        _ = Bench.frame(src, a, tex: tex, histogram: n % 3 == 0)
                    }
                    // Masks.
                    for n in 0..<6 {
                        var a = Adjustments(); a.exposure = 0.2
                        var b = brush; b.strokes[0].points.append(NormPoint(x: 0.9, y: 0.1 + Double(n) * 0.02))
                        a.masks = [b, radial]
                        _ = Bench.frame(src, a, tex: tex, histogram: false)
                    }
                    // 100% zoom on the full-resolution decode, at a few zoom levels.
                    if let full = ImageSource(url: url, maxPixelSize: nil) {
                        for (n, s) in [1.5, 2.2, 3.0, 4.0].enumerated() {
                            var z = PreviewZoom(); z.scale = s; z.focus = CGPoint(x: 0.3 + Double(n) * 0.1, y: 0.5)
                            var a = Adjustments(); a.clarity = 20; a.dehaze = 15; a.sharpening = 30
                            _ = Bench.frame(full, a, tex: tex, histogram: false, zoom: z)
                        }
                    }
                    // Auto.
                    _ = AutoEngine.shared.resultNow(for: AutoRequest(url: url, kind: .tone, adjustments: Adjustments()))
                }
                // Thumbnail of the edit.
                let sem = DispatchSemaphore(value: 0)
                Task.detached {
                    var a = Adjustments(); a.exposure = Double(round) * 0.1
                    _ = await ThumbnailService.shared.image(url: url, adjustments: a)
                    sem.signal()
                }
                sem.wait()
            }
            // A resized export of every photo.
            try? FileManager.default.removeItem(at: out)
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            var s = ExportSettings(); s.longEdge = 2048
            for url in photos { autoreleasepool { var a = Adjustments(); a.clarity = 20; _ = try? Exporter.export((url, a), settings: s, to: out) } }
            print(String(format: "  round %2d   %6.0f MB   %5.1f s", round, footprintMB(), Date().timeIntervalSince(t0)))
        }
        try? FileManager.default.removeItem(at: out)
    }
}
