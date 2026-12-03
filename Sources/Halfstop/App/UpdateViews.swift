import SwiftUI
import AppKit

/// Top bar: "Update ready · 2 changes", the progress of an update, or that it failed. Opens the sheet.
struct UpdateChip: View {
    var body: some View {
        let updater = Updater.shared
        if updater.showsChip {
            Button { updater.showSheet = true } label: {
                HStack(spacing: 5) {
                    switch updater.phase {
                    case .working(_, let progress):
                        ProgressView(value: progress).progressViewStyle(.circular).controlSize(.mini)
                        Text("Updating \(Int(progress * 100))%").monospacedDigit()
                    case .restarting:
                        ProgressView().controlSize(.mini)
                        Text("Restarting")
                    case .failed:
                        Image(systemName: "exclamationmark.triangle")
                        Text("Update failed")
                    case .idle:
                        Image(systemName: "arrow.up.circle")
                        Text("Update ready · \(updater.changes.count) change\(updater.changes.count == 1 ? "" : "s")")
                    }
                }
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.accent)
                .padding(.horizontal, 9)
                .padding(.vertical, 3)
                .background(Theme.accent.opacity(0.14), in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.35), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .shortcutTip("Update Halfstop from \(updater.sourceDisplay)")
        }
    }
}

/// What's new, then progress, then (rarely) what went wrong.
struct UpdateSheet: View {
    @State private var showLog = false

    var body: some View {
        let updater = Updater.shared
        VStack(alignment: .leading, spacing: 12) {
            switch updater.phase {
            case .idle:
                overview(updater)
            case .working(let step, let progress):
                Text("Updating Halfstop").font(.system(size: 15, weight: .semibold))
                ProgressView(value: progress)
                Text(step + "…").font(.system(size: 12)).foregroundStyle(Theme.secondary).monospacedDigit()
                Text("You can keep editing. Halfstop restarts when the new version is ready.")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.secondary)
                logDisclosure(updater.log.joined(separator: "\n"))
                HStack {
                    Spacer()
                    Button("Hide") { updater.showSheet = false }
                    Button("Cancel") { updater.cancel() }
                }
            case .restarting:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Restarting Halfstop…").font(.system(size: 13))
                }
            case .failed(let message, let log):
                Label("Update didn't finish", systemImage: "exclamationmark.triangle")
                    .font(.system(size: 15, weight: .semibold))
                Text(message).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                if !log.isEmpty {
                    ScrollView {
                        Text(log)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(Theme.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 160)
                    .padding(8)
                    .background(Theme.background, in: RoundedRectangle(cornerRadius: 6))
                }
                HStack {
                    if !log.isEmpty {
                        Button("Copy Error") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(message + "\n\n" + log, forType: .string)
                        }
                    }
                    Spacer()
                    Button("Close") { updater.dismissFailure() }
                    Button("Try Again") { updater.update() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(20)
        .frame(width: 460)
        .task { if case .idle = updater.phase { await updater.check() } }
    }

    @ViewBuilder
    private func overview(_ updater: Updater) -> some View {
        Text(updater.updateAvailable ? "Update Halfstop" : "Halfstop is up to date")
            .font(.system(size: 15, weight: .semibold))
        Text(sourceLine(updater))
            .font(.system(size: 11.5)).foregroundStyle(Theme.secondary)
        if updater.isChecking && updater.changes.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Checking for changes…").font(.system(size: 12)).foregroundStyle(Theme.secondary)
            }
        } else if updater.updateAvailable {
            VStack(spacing: 0) {
                ForEach(updater.changes.prefix(8)) { change in
                    HStack(alignment: .firstTextBaseline) {
                        Text(change.subject).font(.system(size: 12)).lineLimit(2)
                        Spacer()
                        Text(change.shortID).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(Theme.secondary)
                    }
                    .padding(.vertical, 6)
                    Divider()
                }
                if updater.changes.count > 8 {
                    Text("and \(updater.changes.count - 8) more")
                        .font(.system(size: 11.5)).foregroundStyle(Theme.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 6)
                }
            }
        }
        if let problem = updater.checkProblem {
            Text(problem).font(.system(size: 11.5)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if !updater.canUpdate {
            Text("This copy of Halfstop wasn't built from a source folder on this Mac, so it can't update itself. Build it with scripts/bundle.sh.")
                .font(.system(size: 11.5)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            Text("Builds in the background (about a minute). You can keep editing; Halfstop restarts when it's ready.")
                .font(.system(size: 11.5)).foregroundStyle(Theme.secondary).fixedSize(horizontal: false, vertical: true)
        }
        HStack {
            Spacer()
            if updater.updateAvailable {
                Button("Later") { updater.later() }
                Button("Update and Restart") { updater.update() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!updater.canUpdate)
            } else {
                Button("Rebuild and Restart") { updater.update() }.disabled(!updater.canUpdate)
                Button("Close") { updater.showSheet = false }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func sourceLine(_ updater: Updater) -> String {
        var line = "From \(updater.sourceDisplay)"
        if let branch = updater.branch { line += ", \(branch)" }
        line += " · \(updater.info.shortCommit)"
        if let newest = updater.changes.first { line += " → \(newest.shortID)" }
        return line
    }

    @ViewBuilder
    private func logDisclosure(_ log: String) -> some View {
        DisclosureGroup("Details", isExpanded: $showLog) {
            ScrollView {
                Text(log.isEmpty ? "Waiting for output…" : log)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(Theme.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom)
            .frame(height: 120)
        }
        .font(.system(size: 11.5))
    }
}

/// Settings ▸ Versions: what's running, where updates come from, and the builds kept for going back.
struct VersionsSection: View {
    var body: some View {
        @Bindable var updater = Updater.shared
        Section("Versions") {
            LabeledContent("Current version") {
                Text(currentLine(updater.info)).textSelection(.enabled)
            }
            LabeledContent("Updates from") {
                Text(updater.canUpdate ? "\(updater.sourceDisplay)\(updater.branch.map { " · \($0)" } ?? "")" : "Not built from a source folder")
                    .foregroundStyle(Theme.secondary)
            }
            Toggle("Check for updates automatically", isOn: $updater.autoCheck)
                .disabled(!updater.canUpdate)
            HStack {
                Text(statusLine(updater)).font(.system(size: 11.5)).foregroundStyle(Theme.secondary)
                Spacer()
                Button("Check Now") { Task { await updater.check() } }
                    .disabled(!updater.canUpdate || updater.isChecking || updater.isBusy)
                Button(updater.updateAvailable ? "Update and Restart" : "Rebuild and Restart") { updater.update() }
                    .disabled(!updater.canUpdate || updater.isBusy)
            }
            if case .working(let step, let progress) = updater.phase {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: progress)
                    Text(step + "…").font(.system(size: 11.5)).foregroundStyle(Theme.secondary).monospacedDigit()
                }
            }
        }
        Section {
            if updater.builds.isEmpty {
                Text("Builds you update to are kept here, so you can go back to one.")
                    .font(.system(size: 11.5)).foregroundStyle(Theme.secondary)
            }
            ForEach(updater.builds) { build in
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(build.subject.isEmpty ? "Build \(build.shortCommit)" : build.subject).lineLimit(1)
                        Text("\(build.shortCommit)\(build.localChanges ? " + local changes" : "") · \(build.builtAt.formatted(.relative(presentation: .named)))")
                            .font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    }
                    Spacer()
                    if updater.isCurrent(build) {
                        Text("Current").font(.system(size: 11.5)).foregroundStyle(Theme.secondary)
                    } else {
                        Button("Roll Back") { updater.rollBack(to: build) }.disabled(updater.isBusy)
                    }
                }
            }
        } header: {
            Text("Recent builds")
        } footer: {
            Text("Keeps the last \(BuildArchive.keep) builds. Going back restarts Halfstop in that build; your photos and edits aren't touched.")
                .font(.system(size: 11)).foregroundStyle(Theme.secondary)
        }
        .task { await updater.refreshBuilds() }
    }

    private func currentLine(_ info: BuildInfo) -> String {
        var line = info.version.isEmpty ? info.shortCommit : "\(info.version) · \(info.shortCommit)"
        if info.localChanges { line += " + local changes" }
        return line
    }

    private func statusLine(_ updater: Updater) -> String {
        if updater.isChecking { return "Checking…" }
        if updater.updateAvailable { return "\(updater.changes.count) new change\(updater.changes.count == 1 ? "" : "s")" }
        if let last = updater.lastChecked { return "Up to date · checked \(last.formatted(.relative(presentation: .named)))" }
        return updater.canUpdate ? "Not checked yet" : ""
    }
}
