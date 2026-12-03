import Foundation
import AppKit
import Observation

/// What the running app was built from, as `scripts/bundle.sh` wrote it into Info.plist.
struct BuildInfo: Equatable {
    var version: String
    /// The source checkout it was built from; nil for a build without one (`swift run`, say).
    var sourcePath: String?
    var commit: String?
    var branch: String?
    /// Built with uncommitted changes in the checkout.
    var localChanges: Bool
    var builtAt: Date?

    var shortCommit: String { commit.map { String($0.prefix(7)) } ?? "unknown" }

    init(version: String = "", sourcePath: String? = nil, commit: String? = nil, branch: String? = nil,
         localChanges: Bool = false, builtAt: Date? = nil) {
        self.version = version; self.sourcePath = sourcePath; self.commit = commit; self.branch = branch
        self.localChanges = localChanges; self.builtAt = builtAt
    }

    init(plist: [String: Any]) {
        func text(_ key: String) -> String? { (plist[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        self.init(version: text("CFBundleShortVersionString") ?? "",
                  sourcePath: text("HalfstopSourcePath"),
                  commit: text("HalfstopCommit"),
                  branch: text("HalfstopBranch").flatMap { $0 == "HEAD" ? nil : $0 },
                  localChanges: plist["HalfstopLocalChanges"] as? Bool ?? false,
                  builtAt: text("HalfstopBuiltAt").flatMap { ISO8601DateFormatter().date(from: $0) })
    }

    static let current = BuildInfo(plist: Bundle.main.infoDictionary ?? [:])
}

/// One commit not in the running build.
struct SourceChange: Identifiable, Hashable {
    let id: String
    let subject: String
    var shortID: String { String(id.prefix(7)) }

    /// `git log --format=%H%x09%s` output.
    static func parse(_ log: String) -> [SourceChange] {
        log.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard let id = parts.first, id.count >= 7, id.allSatisfy(\.isHexDigit) else { return nil }
            return SourceChange(id: String(id), subject: parts.count > 1 ? String(parts[1]) : "")
        }
    }
}

/// A build kept for rolling back to: `<Application Support>/Halfstop/Builds/<folder>/Halfstop.app`
/// with `build.json` beside it.
struct ArchivedBuild: Identifiable, Codable, Hashable {
    var id: String { folder }
    var folder: String
    var commit: String
    var subject: String
    var builtAt: Date
    var localChanges: Bool

    var shortCommit: String { String(commit.prefix(7)) }
}

enum BuildArchive {
    static let keep = 5

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Halfstop/Builds", isDirectory: true)
    }

    static func appURL(_ build: ArchivedBuild, in dir: URL = defaultDirectory) -> URL {
        dir.appendingPathComponent(build.folder).appendingPathComponent("Halfstop.app")
    }

    /// Newest first; folders without a readable `build.json` or app are left out.
    static func list(in dir: URL = defaultDirectory) -> [ArchivedBuild] {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return folders.compactMap { name -> ArchivedBuild? in
            let folder = dir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("build.json")),
                  var build = try? decoder.decode(ArchivedBuild.self, from: data),
                  fm.fileExists(atPath: folder.appendingPathComponent("Halfstop.app/Contents/MacOS/Halfstop").path)
            else { return nil }
            build.folder = name
            return build
        }
        .sorted { $0.builtAt > $1.builtAt }
    }

    /// Copies `app` into the archive (once per build) and keeps the newest `keep`.
    @discardableResult
    static func add(app: URL, info: BuildInfo, subject: String, in dir: URL = defaultDirectory) throws -> ArchivedBuild {
        let fm = FileManager.default
        guard let commit = info.commit, let builtAt = info.builtAt else {
            throw NSError(domain: "Halfstop", code: 30, userInfo: [NSLocalizedDescriptionKey: "This build doesn't say which commit it is."])
        }
        if let existing = list(in: dir).first(where: { $0.commit == commit && $0.builtAt == builtAt }) { return existing }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        stamp.timeZone = TimeZone(identifier: "UTC")
        let build = ArchivedBuild(folder: "\(stamp.string(from: builtAt))-\(commit.prefix(7))", commit: commit,
                                  subject: subject, builtAt: builtAt, localChanges: info.localChanges)
        let folder = dir.appendingPathComponent(build.folder)
        try? fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let copy = Shell.run("/usr/bin/ditto", [app.path, folder.appendingPathComponent("Halfstop.app").path])
        guard copy.status == 0 else {
            try? fm.removeItem(at: folder)
            throw NSError(domain: "Halfstop", code: 31, userInfo: [NSLocalizedDescriptionKey: "Couldn't keep a copy of the build: \(copy.output)"])
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(build).write(to: folder.appendingPathComponent("build.json"))
        prune(in: dir)
        return build
    }

    static func prune(in dir: URL = defaultDirectory, keep: Int = keep) {
        for old in list(in: dir).dropFirst(keep) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(old.folder))
        }
    }
}

/// Runs a command and waits, stdout and stderr together. Not on the main thread.
enum Shell {
    struct Result { var status: Int32; var output: String }

    /// An app started from the Dock gets a bare PATH; the build needs git and swift.
    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin:/usr/local/bin:/opt/homebrew/bin" + (env["PATH"].map { ":" + $0 } ?? "")
        return env
    }

    /// `started` gets the process once it runs (to stop it); `line` gets output as it comes.
    static func run(_ executable: String, _ args: [String], in dir: String? = nil,
                    started: ((Process) -> Void)? = nil, line: ((String) -> Void)? = nil) -> Result {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        if let dir { p.currentDirectoryURL = URL(fileURLWithPath: dir) }
        p.environment = environment
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return Result(status: -1, output: error.localizedDescription) }
        started?(p)
        var data = Data()
        var pending = Data()
        let handle = pipe.fileHandleForReading
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            data.append(chunk)
            if let line {
                pending.append(chunk)
                while let nl = pending.firstIndex(of: 0x0A) {
                    line(String(decoding: pending[pending.startIndex..<nl], as: UTF8.self))
                    pending.removeSubrange(pending.startIndex...nl)
                }
            }
        }
        p.waitUntilExit()
        return Result(status: p.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    /// Stops `pid` and everything it started (the build runs swift, which runs the compiler).
    static func terminateTree(_ pid: Int32) {
        let children = run("/usr/bin/pgrep", ["-P", String(pid)]).output
            .split(separator: "\n").compactMap { Int32($0.trimmingCharacters(in: .whitespaces)) }
        for child in children { terminateTree(child) }
        kill(pid, SIGTERM)
    }
}

/// Keeps Halfstop up to date with its own source checkout: sees new commits, rebuilds with
/// `scripts/bundle.sh`, swaps the app in place and restarts it. Every installed build is kept
/// (the last few) so Settings ▸ Versions can go back to one without building.
@MainActor
@Observable
final class Updater {
    static let shared = Updater()

    enum Phase: Equatable {
        case idle
        case working(step: String, progress: Double)
        case failed(message: String, log: String)
        case restarting
    }

    let info: BuildInfo
    private(set) var phase: Phase = .idle
    private(set) var isChecking = false
    /// Commits in the checkout (or on its remote) that this build doesn't have, newest first.
    private(set) var changes: [SourceChange] = []
    /// The checkout's branch now (it may have moved since this build).
    private(set) var branch: String?
    private(set) var lastChecked: Date?
    /// Why the last check couldn't reach the remote (offline, say); local changes still count.
    private(set) var checkProblem: String?
    private(set) var builds: [ArchivedBuild] = []
    var showSheet = false
    /// Last lines of the build, for the sheet's details.
    private(set) var log: [String] = []

    nonisolated static let autoCheckKey = "updates.autoCheck"
    nonisolated static let dismissedKey = "updates.dismissedTip"
    nonisolated static let buildSecondsKey = "updates.buildSeconds"

    var autoCheck: Bool {
        didSet { UserDefaults.standard.set(autoCheck, forKey: Self.autoCheckKey); scheduleChecks() }
    }

    /// The newest commit the person said "Later" to; the top-bar chip stays hidden until there's a newer one.
    private var dismissedTip: String? {
        didSet { UserDefaults.standard.set(dismissedTip, forKey: Self.dismissedKey) }
    }

    private let archiveDir: URL
    private var timer: Timer?
    private var process: Process?
    private var cancelled = false

    init(info: BuildInfo = .current, archiveDir: URL = BuildArchive.defaultDirectory) {
        self.info = info
        self.archiveDir = archiveDir
        self.branch = info.branch
        autoCheck = UserDefaults.standard.object(forKey: Self.autoCheckKey) as? Bool ?? true
        dismissedTip = UserDefaults.standard.string(forKey: Self.dismissedKey)
    }

    /// Where updates build from, when this app was built from a checkout that's still there.
    var sourceURL: URL? {
        guard let path = info.sourcePath else { return nil }
        let url = URL(fileURLWithPath: path, isDirectory: true)
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("scripts/bundle.sh").path) ? url : nil
    }

    var canUpdate: Bool { sourceURL != nil }
    var isBusy: Bool {
        switch phase { case .working, .restarting: true; default: false }
    }
    var updateAvailable: Bool { !changes.isEmpty }
    /// The top-bar chip: new commits not put off with "Later", or an update running or failed.
    var showsChip: Bool {
        switch phase {
        case .working, .restarting, .failed: return true
        default: return updateAvailable && changes.first?.id != dismissedTip
        }
    }

    /// `~/dev/pixon` rather than the full path.
    var sourceDisplay: String {
        guard let path = info.sourcePath else { return "—" }
        let home = NSHomeDirectory()
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }

    // MARK: - Starting and checking

    func start() {
        Task { await refreshBuilds(archivingCurrent: true) }
        scheduleChecks()
        if autoCheck { Task { await check() } }
    }

    private func scheduleChecks() {
        timer?.invalidate()
        timer = nil
        guard autoCheck else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { _ in
            Task { @MainActor in await Updater.shared.check() }
        }
    }

    /// Fetches the branch and lists the commits this build doesn't have. Quiet: builds nothing.
    func check() async {
        guard let source = sourceURL, !isBusy, !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        let built = info.commit
        let result = await Task.detached { Self.findChanges(in: source.path, since: built) }.value
        branch = result.branch ?? branch
        changes = result.changes
        checkProblem = result.problem
        lastChecked = Date()
    }

    nonisolated static func findChanges(in source: String, since built: String?)
        -> (changes: [SourceChange], branch: String?, problem: String?) {
        func git(_ args: [String]) -> Shell.Result { Shell.run("/usr/bin/git", ["-C", source] + args) }
        let head = git(["rev-parse", "--abbrev-ref", "HEAD"])
        let branch = head.status == 0 ? head.output.trimmingCharacters(in: .whitespacesAndNewlines) : nil
        var problem: String?
        var refs = ["HEAD"]
        if let branch, branch != "HEAD" {
            let fetch = git(["fetch", "--quiet", "origin", branch])
            if fetch.status == 0 {
                refs.insert("origin/\(branch)", at: 0)
            } else {
                problem = "Couldn't reach the remote, so only changes already in \(source) are listed."
            }
        }
        guard let built, git(["cat-file", "-e", "\(built)^{commit}"]).status == 0 else {
            // A build from a commit the checkout doesn't have (rewritten history): offer the tip.
            let tip = git(["log", "-1", "--format=%H%x09%s", refs[0]])
            let changes = SourceChange.parse(tip.output).filter { $0.id != built }
            return (changes, branch, problem)
        }
        var seen = Set<String>()
        var changes: [SourceChange] = []
        for ref in refs {
            for change in SourceChange.parse(git(["log", "--format=%H%x09%s", "\(built)..\(ref)"]).output)
            where seen.insert(change.id).inserted {
                changes.append(change)
            }
        }
        return (changes, branch == "HEAD" ? nil : branch, problem)
    }

    /// Hides the chip until there's a commit newer than the ones listed now.
    func later() {
        dismissedTip = changes.first?.id
        showSheet = false
    }

    func refreshBuilds(archivingCurrent: Bool = false) async {
        let dir = archiveDir, info = info, app = Bundle.main.bundleURL, source = info.sourcePath
        builds = await Task.detached {
            if archivingCurrent, info.commit != nil, info.builtAt != nil,
               FileManager.default.fileExists(atPath: app.appendingPathComponent("Contents/MacOS/Halfstop").path) {
                _ = try? BuildArchive.add(app: app, info: info, subject: Self.subject(of: info.commit, in: source), in: dir)
            }
            return BuildArchive.list(in: dir)
        }.value
    }

    nonisolated static func subject(of commit: String?, in source: String?) -> String {
        guard let commit, let source else { return "" }
        let r = Shell.run("/usr/bin/git", ["-C", source, "log", "-1", "--format=%s", commit])
        return r.status == 0 ? r.output.trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    func isCurrent(_ build: ArchivedBuild) -> Bool {
        build.commit == info.commit && build.builtAt == info.builtAt
    }

    // MARK: - Updating

    /// Gets the latest code (when the checkout is on its branch), builds it, keeps a copy,
    /// puts it in place of this app and restarts. Builds even with nothing new ("Rebuild").
    func update() {
        guard let source = sourceURL, !isBusy else { return }
        cancelled = false
        log = []
        showSheet = true
        // The longest of the last three builds: one that compiled nothing shouldn't make the next look done.
        let recent = UserDefaults.standard.array(forKey: Self.buildSecondsKey) as? [Double] ?? []
        let expected = max(20, recent.max() ?? 75)
        phase = .working(step: "Getting the latest code", progress: 0.03)
        let dir = archiveDir
        Task {
            // 1. Pull, only fast-forward, so local work is never merged or lost.
            let pulled = await Task.detached { () -> Shell.Result in
                let git = { (args: [String]) in Shell.run("/usr/bin/git", ["-C", source.path] + args) }
                let head = git(["rev-parse", "--abbrev-ref", "HEAD"]).output.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !head.isEmpty, head != "HEAD" else { return Shell.Result(status: 0, output: "Detached checkout: building it as it is.") }
                if git(["fetch", "--quiet", "origin", head]).status != 0 {
                    return Shell.Result(status: 0, output: "Couldn't reach the remote: building what's here.")
                }
                return git(["merge", "--ff-only", "--quiet", "origin/\(head)"])
            }.value
            appendLog(pulled.output)
            if cancelled { return finishCancelled() }
            guard pulled.status == 0 else {
                return fail("Couldn't get the latest code. Your checkout has commits or changes that conflict with it; nothing was changed.",
                            pulled.output)
            }

            // 2. Build, with progress estimated from how long the last build took.
            phase = .working(step: "Building", progress: 0.08)
            let started = Date()
            let ticker = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard case .working(let step, _) = phase, step.hasPrefix("Building") else { continue }
                    let t = Date().timeIntervalSince(started)
                    let left = max(0, expected - t)
                    let label = left > 5 ? "Building, about \(Int((left / 5).rounded(.up)) * 5) s left" : "Building, almost done"
                    phase = .working(step: label, progress: 0.08 + 0.77 * min(0.97, t / expected))
                }
            }
            let built = await Task.detached { [weak self] in
                Shell.run("/bin/zsh", ["scripts/bundle.sh"], in: source.path,
                          started: { p in Task { @MainActor in self?.process = p } },
                          line: { l in Task { @MainActor in self?.appendLog(l) } })
            }.value
            ticker.cancel()
            process = nil
            if cancelled { return finishCancelled() }
            guard built.status == 0 else {
                return fail("The build failed. You're still on \(info.shortCommit); nothing was installed.", built.output)
            }
            UserDefaults.standard.set(Array((recent + [Date().timeIntervalSince(started)]).suffix(3)), forKey: Self.buildSecondsKey)

            // 3. Check it starts, and keep a copy for rolling back.
            phase = .working(step: "Checking the build", progress: 0.88)
            let app = source.appendingPathComponent("build/Halfstop.app")
            let checked = await Task.detached { () -> Result<ArchivedBuild, Error> in
                let run = Shell.run(app.appendingPathComponent("Contents/MacOS/Halfstop").path, ["--version"])
                guard run.status == 0, run.output.hasPrefix("halfstop") else {
                    return .failure(NSError(domain: "Halfstop", code: 32, userInfo: [NSLocalizedDescriptionKey:
                        "The new build doesn't start: \(run.output.isEmpty ? "exit \(run.status)" : run.output)"]))
                }
                let plist = NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist")) as? [String: Any] ?? [:]
                let newInfo = BuildInfo(plist: plist)
                return Result { try BuildArchive.add(app: app, info: newInfo, subject: Self.subject(of: newInfo.commit, in: source.path), in: dir) }
            }.value
            if cancelled { return finishCancelled() }
            switch checked {
            case .failure(let error): return fail(error.localizedDescription, log.joined(separator: "\n"))
            case .success(let build): install(build)
            }
        }
    }

    /// Restarts into a kept build: the one just made, or an older one from Settings ▸ Versions.
    func rollBack(to build: ArchivedBuild) {
        guard !isBusy else { return }
        log = []
        showSheet = true
        install(build)
    }

    func cancel() {
        guard case .working = phase else { return }
        cancelled = true
        if let p = process, p.isRunning { Shell.terminateTree(p.processIdentifier) }
    }

    func dismissFailure() {
        if case .failed = phase { phase = .idle }
        showSheet = false
    }

    /// Copies the build next to this app, then quits; a small script waits for the quit, swaps
    /// the new app in and opens it. Edits are saved by the normal quit.
    private func install(_ build: ArchivedBuild) {
        phase = .working(step: "Installing", progress: 0.94)
        let src = BuildArchive.appURL(build, in: archiveDir)
        let dest = Bundle.main.bundleURL
        let staged = dest.deletingLastPathComponent().appendingPathComponent(".Halfstop-update.app")
        Task {
            let copy = await Task.detached { () -> Shell.Result in
                try? FileManager.default.removeItem(at: staged)
                return Shell.run("/usr/bin/ditto", [src.path, staged.path])
            }.value
            guard copy.status == 0 else {
                return fail("Couldn't put the new version next to \(dest.lastPathComponent). Is \(dest.deletingLastPathComponent().path) writable?", copy.output)
            }
            phase = .restarting
            // Waits up to 2 minutes for this app to quit (a quit cancelled to save edits gives up).
            let script = """
            pid="$1"; staged="$2"; dest="$3"; n=0
            while kill -0 "$pid" 2>/dev/null; do
              sleep 0.2; n=$((n+1))
              if [ "$n" -gt 600 ]; then rm -rf "$staged"; exit 1; fi
            done
            rm -rf "$dest" && mv "$staged" "$dest" && open "$dest"
            """
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", script, "halfstop-update", String(ProcessInfo.processInfo.processIdentifier), staged.path, dest.path]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run() } catch {
                try? FileManager.default.removeItem(at: staged)
                return fail("Couldn't restart Halfstop: \(error.localizedDescription)", "")
            }
            // AppKit won't quit with a sheet open (this one, or Export's): close them first.
            showSheet = false
            try? await Task.sleep(for: .milliseconds(400))
            for window in NSApp.windows {
                if let sheet = window.attachedSheet { window.endSheet(sheet) }
            }
            try? await Task.sleep(for: .milliseconds(100))
            NSApp.terminate(nil)
            // Still here: the quit was cancelled (edits that couldn't be saved).
            p.terminate()
            try? FileManager.default.removeItem(at: staged)
            fail("Halfstop didn't quit, so the update wasn't installed. Save or fix your edits, then try again.", "")
        }
    }

    private func appendLog(_ text: String) {
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            log.append(String(line))
        }
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }

    private func fail(_ message: String, _ output: String) {
        phase = .failed(message: message, log: output.trimmingCharacters(in: .whitespacesAndNewlines))
        showSheet = true
    }

    private func finishCancelled() {
        phase = .idle
        showSheet = false
    }
}
