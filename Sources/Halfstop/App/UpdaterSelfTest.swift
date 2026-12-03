import Foundation

/// Self-tests for in-app updates (part of `--selftest`): the build stamp, the change list from a
/// real git repository, and the kept builds. Nothing here builds or installs anything.
enum UpdaterTest {
    static func run(dir: URL) -> Bool {
        var ok = true
        func check(_ name: String, _ cond: Bool, _ detail: String = "") {
            print((cond ? "PASS  " : "FAIL  ") + name + (detail.isEmpty ? "" : "  " + detail))
            if !cond { ok = false }
        }
        let fm = FileManager.default
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        // The stamp bundle.sh writes.
        let info = BuildInfo(plist: ["CFBundleShortVersionString": "0.1.0", "HalfstopSourcePath": "/src/halfstop",
                                     "HalfstopCommit": "7f09a59c0ffee", "HalfstopBranch": "main",
                                     "HalfstopLocalChanges": true, "HalfstopBuiltAt": "2026-12-03T18:30:00Z"])
        check("build stamp is read", info.commit == "7f09a59c0ffee" && info.shortCommit == "7f09a59" && info.branch == "main"
              && info.localChanges && info.builtAt != nil && info.sourcePath == "/src/halfstop", "\(info)")
        let bare = BuildInfo(plist: ["HalfstopBranch": "HEAD", "HalfstopCommit": ""])
        check("a build without a stamp has no source", bare.commit == nil && bare.branch == nil && bare.sourcePath == nil && bare.shortCommit == "unknown")

        // The change list.
        let parsed = SourceChange.parse("7f09a59c0ffee00\tExport: masks\tand tabs\nnot a commit\n\na4603db1234567\t\n")
        check("change list is parsed", parsed.count == 2 && parsed[0].subject == "Export: masks\tand tabs" && parsed[1].subject == "",
              "\(parsed)")

        // Kept builds: newest first, the same build kept once, only the last five.
        let archive = dir.appendingPathComponent("builds")
        let fakeApp = dir.appendingPathComponent("Fake.app")
        try? fm.createDirectory(at: fakeApp.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true)
        fm.createFile(atPath: fakeApp.appendingPathComponent("Contents/MacOS/Halfstop").path, contents: Data("x".utf8))
        let base = Date(timeIntervalSince1970: 1_790_000_000)
        for i in 0..<7 {
            var b = BuildInfo(commit: String(format: "%07x", 0xabc0000 + i) + "deadbeef", builtAt: base.addingTimeInterval(Double(i) * 60))
            b.localChanges = i == 6
            _ = try? BuildArchive.add(app: fakeApp, info: b, subject: "Build \(i)", in: archive)
        }
        let again = BuildInfo(commit: String(format: "%07x", 0xabc0006) + "deadbeef", builtAt: base.addingTimeInterval(360))
        _ = try? BuildArchive.add(app: fakeApp, info: again, subject: "Build 6", in: archive)
        let kept = BuildArchive.list(in: archive)
        check("keeps the last five builds, newest first", kept.count == 5 && kept.first?.subject == "Build 6"
              && kept.last?.subject == "Build 2" && kept.first?.localChanges == true, kept.map(\.subject).joined(separator: ", "))
        check("a kept build has its app", fm.fileExists(atPath: BuildArchive.appURL(kept[0], in: archive)
            .appendingPathComponent("Contents/MacOS/Halfstop").path))

        // Changes since a build, from a real repository (no remote: the check says it couldn't reach one).
        let repo = dir.appendingPathComponent("repo").path
        try? fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
        func git(_ args: [String]) -> String {
            Shell.run("/usr/bin/git", ["-C", repo, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
                                       "-c", "commit.gpgsign=false"] + args).output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        _ = git(["init", "-q", "-b", "main"])
        var commits: [String] = []
        for subject in ["First", "Second", "Third"] {
            _ = git(["commit", "-q", "--allow-empty", "-m", subject])
            commits.append(git(["rev-parse", "HEAD"]))
        }
        if commits.allSatisfy({ $0.count == 40 }) {
            let since = Updater.findChanges(in: repo, since: commits[0])
            check("lists commits newer than the build", since.changes.map(\.subject) == ["Third", "Second"] && since.branch == "main",
                  "\(since.changes.map(\.subject)) \(since.branch ?? "nil")")
            check("says when the remote can't be reached", since.problem != nil)
            check("nothing new for the newest build", Updater.findChanges(in: repo, since: commits[2]).changes.isEmpty)
            let unknown = Updater.findChanges(in: repo, since: String(repeating: "0", count: 40))
            check("a build the checkout doesn't know is offered the tip", unknown.changes.map(\.subject) == ["Third"],
                  "\(unknown.changes.map(\.subject))")
        } else {
            check("git repository for the change list", false, "git not available: \(commits)")
        }

        // A build with no source folder can't update, and shows no chip.
        MainActor.assumeIsolated {
            let updater = Updater(info: bare, archiveDir: archive)
            check("no source folder: can't update, no chip", !updater.canUpdate && !updater.showsChip)
            let stamped = Updater(info: BuildInfo(sourcePath: repo, commit: commits.first), archiveDir: archive)
            check("a checkout without the build script can't update", !stamped.canUpdate)
        }

        print(ok ? "UPDATER PASSED" : "UPDATER FAILED")
        return ok
    }
}
