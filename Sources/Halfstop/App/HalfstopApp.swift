import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The executable's entry point. `halfstop <command> …` (see `CommandLineTool`) runs without any
/// window or Dock icon and exits; everything else starts the app.
@main
enum HalfstopMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if CommandLineTool.handles(args) {
            exit(CommandLineTool.main(args))
        }
        if CommandLineTool.startedThroughLink {
            // `halfstop` on its own: the app runs only from its bundle, so explain instead.
            if args.isEmpty {
                print(CommandLineHelp.overview)
                exit(0)
            }
            FileHandle.standardError.write(Data("halfstop: unknown command “\(args[0])”. Run halfstop --help. (To use the app, open Halfstop.app.)\n".utf8))
            exit(2)
        }
        HalfstopApp.main()
    }
}

struct HalfstopApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var store: LibraryStore
    @State private var renderer = PreviewRenderer()

    init() {
        SelfTest.runIfRequested()
        Bench.runIfRequested()
        Soak.runIfRequested()
        // Before the library and settings are read.
        LegacyNames.migrateAppData()
        let store = LibraryStore(catalogURL: Snapshot.catalogOverride ?? Catalog.defaultURL)
        LibraryStore.appStore = store
        _store = State(initialValue: store)
    }

    var body: some Scene {
        Window("Halfstop", id: "main") {
            ContentView()
                .environment(store)
                .environment(renderer)
                .preferredColorScheme(.dark)
                .frame(minWidth: 980, minHeight: 620)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1440, height: 900)
        .commands { HalfstopCommands(store: store) }

        Settings {
            SettingsView()
                .environment(store)
                .preferredColorScheme(.dark)
        }

        Window("Halfstop Help", id: "help") {
            HelpView()
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 860, height: 680)
        .windowResizability(.contentMinSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSApp.activate(ignoringOtherApps: true)
        MainActor.assumeIsolated { Updater.shared.start() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Saves everything; if some edits can't be saved, asks before quitting loses them.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            guard let store = LibraryStore.appStore else { return .terminateNow }
            store.flushSaves()
            guard store.hasSaveProblems else { return .terminateNow }
            let problems = store.saveProblems
            let photos = problems.reduce(0) { $0 + $1.photoCount }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = photos > 0
                ? "\(photos) photo\(photos == 1 ? " has" : "s have") edits that couldn’t be saved"
                : "Your library couldn’t be saved"
            let reasons = problems.prefix(3).map { "\($0.title): \($0.reason.prefix(1).lowercased() + $0.reason.dropFirst())" }
            alert.informativeText = reasons.joined(separator: "\n") + "\n\nIf you quit now, these changes are lost."
            alert.addButton(withTitle: "Don’t Quit")
            alert.addButton(withTitle: "Quit Anyway")
            if alert.runModal() == .alertFirstButtonReturn {
                store.showSaveProblems = true
                return .terminateCancel
            }
            return .terminateNow
        }
    }
}

struct ContentView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(PreviewRenderer.self) private var renderer
    @State private var keyMonitor: Any?
    @State private var dropTargeted = false

    var body: some View {
        @Bindable var store = store
        VStack(spacing: 0) {
            TopBar()
            Rectangle().fill(Theme.hairline).frame(height: 1)
            Group {
                if !store.hasLibrary {
                    WelcomeView()
                } else if store.mode == .library {
                    HStack(spacing: 0) {
                        if store.showSidebar {
                            LibrarySidebar()
                            Rectangle().fill(Theme.hairline).frame(width: 1)
                        }
                        LibraryGridView()
                    }
                } else {
                    EditorView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(Theme.background)
        .ignoresSafeArea(.container, edges: .top)
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 10).stroke(Theme.accent, lineWidth: 3).padding(6)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                let folder = isDir.boolValue ? url : url.deletingLastPathComponent()
                DispatchQueue.main.async { store.showImportSheet(prefill: folder) }
            }
            return true
        }
        .sheet(isPresented: $store.showExport) { ExportSheet() }
        .sheet(isPresented: $store.showImport) { ImportSheet() }
        .sheet(isPresented: $store.showSavePreset) { SavePresetSheet() }
        .sheet(isPresented: $store.showSelectivePaste) { SelectivePasteSheet() }
        .sheet(isPresented: Binding(get: { Updater.shared.showSheet }, set: { Updater.shared.showSheet = $0 })) { UpdateSheet() }
        .alert(TrashText.title(store.trashRequest),
               isPresented: Binding(get: { store.trashRequest != nil }, set: { if !$0 { store.trashRequest = nil } }),
               presenting: store.trashRequest) { request in
            Button(TrashText.button(request), role: .destructive) {
                store.trashFailures = store.moveToTrash(request.urls)
                store.trashRequest = nil
            }
            Button("Cancel", role: .cancel) { store.trashRequest = nil }
        } message: { request in
            Text(TrashText.message(request, photos: store.photos))
        }
        .alert("Some photos couldn’t be moved to the Trash",
               isPresented: Binding(get: { !store.trashFailures.isEmpty }, set: { if !$0 { store.trashFailures = [] } })) {
            Button("OK") { store.trashFailures = [] }
        } message: {
            Text(TrashText.list(store.trashFailures) + ". They may be locked, or on a read-only drive.")
        }
        .onAppear {
            SubjectDetector.shared.onDetected = { _ in renderer.bump() }
            TeethDetector.shared.onDetected = { _ in renderer.bump() }
            Snapshot.run(store: store, renderer: renderer)
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
                if event.type == .keyUp { return KeyHandler.handleUp(event, store: store) ? nil : event }
                return KeyHandler.handle(event, store: store) ? nil : event
            }
        }
    }
}

/// Wording for the Move to Trash warning. Virtual copies are removed rather than trashed: only
/// their edits go to the Trash, and the photo file stays.
enum TrashText {
    /// The photo files a request trashes, and the copies it removes on their own (a copy whose
    /// photo is trashed too goes with it).
    static func parts(_ r: TrashRequest) -> (files: [URL], copies: [URL]) {
        let files = r.urls.filter { VirtualCopies.number($0) == 0 }
        let trashed = Set(files)
        let copies = r.urls.filter { VirtualCopies.number($0) != 0 && !trashed.contains(VirtualCopies.file($0)) }
        return (files, copies)
    }

    /// The menu item: "Move to Trash…", or "Remove Copy…" when only copies are picked.
    static func menuTitle(_ items: [Photo]) -> String {
        if !items.isEmpty, items.allSatisfy(\.isCopy) {
            return items.count > 1 ? "Remove \(items.count) Copies…" : "Remove Copy…"
        }
        return items.count > 1 ? "Move \(items.count) Photos to Trash…" : "Move to Trash…"
    }

    static func button(_ r: TrashRequest) -> String {
        parts(r).files.isEmpty ? (parts(r).copies.count > 1 ? "Remove Copies" : "Remove Copy") : "Move to Trash"
    }

    static func title(_ r: TrashRequest?) -> String {
        guard let r else { return "Move to Trash?" }
        let (files, copies) = parts(r)
        let c = copies.count
        let copyText = c == 1 ? "1 copy" : "\(c) copies"
        guard !files.isEmpty else { return c == 1 ? "Remove this copy?" : "Remove \(copyText)?" }
        let n = files.count
        let what = r.rejectedOnly ? (n == 1 ? "rejected photo" : "rejected photos") : (n == 1 ? "photo" : "photos")
        return c == 0 ? "Move \(n) \(what) to the Trash?" : "Move \(n) \(what) to the Trash and remove \(copyText)?"
    }

    static func message(_ r: TrashRequest, photos: [Photo]) -> String {
        let (files, copies) = parts(r)
        let putBack = "\n\nYou can put them back from the Trash in Finder until you empty it."
        guard !files.isEmpty else {
            let only = copies.first.map { "Copy \(VirtualCopies.number($0)) of “\($0.lastPathComponent)”" } ?? "This copy"
            return (copies.count == 1
                ? "\(only) and its edits will be removed. The photo itself and its other versions stay."
                : "These copies and their edits will be removed. The photos themselves and their other versions stay.")
                + "\n\nThe edits go to the Trash in Finder until you empty it."
        }
        let names = files.map(\.lastPathComponent)
        let wanted = Set(files)
        let edited = photos.filter { wanted.contains($0.url) && !$0.adjustments.isDefault }.count
        var text = names.count == 1
            ? "“\(names[0])” will be moved from its folder to the Trash, along with its Halfstop edits."
            : "\(list(names)) will be moved from their folders to the Trash, along with their Halfstop edits."
        if edited > 0 && names.count > 1 { text += " \(edited) of them \(edited == 1 ? "has" : "have") edits." }
        let one = names.count == 1
        let theirCopies = photos.filter { $0.isCopy && wanted.contains($0.fileURL) }.count
        if theirCopies > 0 {
            text += " \(one ? "Its" : "Their") \(theirCopies == 1 ? "copy goes" : "\(theirCopies) copies go") too."
        }
        if !copies.isEmpty {
            text += " \(copies.count == 1 ? "1 other copy is" : "\(copies.count) other copies are") removed; \(copies.count == 1 ? "its photo stays" : "their photos stay")."
        }
        text += one ? " It’s also removed from your collections." : " They’re also removed from your collections."
        text += one && copies.isEmpty ? "\n\nYou can put it back from the Trash in Finder until you empty it." : putBack
        return text
    }

    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return "“\(names[0])”"
        case 2...3: return names.dropLast().map { "“\($0)”" }.joined(separator: ", ") + " and “\(names.last!)”"
        default: return names.prefix(2).map { "“\($0)”" }.joined(separator: ", ") + " and \(names.count - 2) more"
        }
    }
}

/// Single-key shortcuts for culling and editing.
@MainActor
enum KeyHandler {
    /// Letting go of Space ends panning.
    static func handleUp(_ event: NSEvent, store: LibraryStore) -> Bool {
        guard event.keyCode == 49, store.spacePanning else { return false }
        store.spacePanning = false
        NSCursor.arrow.set()
        return true
    }

    static func handle(_ event: NSEvent, store: LibraryStore) -> Bool {
        guard let window = NSApp.keyWindow, window.sheetParent == nil, window.attachedSheet == nil else { return false }
        if window.firstResponder is NSText { return false }
        let mods = event.modifierFlags.intersection([.command, .control, .option])
        // ⌘A selects every photo. Handled here, not as a menu shortcut, so text fields keep their own ⌘A.
        if mods == .command, !event.modifierFlags.contains(.shift), store.hasLibrary,
           event.charactersIgnoringModifiers?.lowercased() == "a" {
            store.selectAll()
            return true
        }
        if !mods.isEmpty { return false }
        guard store.hasLibrary else { return false }
        let shift = event.modifierFlags.contains(.shift)

        // ↑/↓ over a slider nudge it (⇧ = 5 steps) instead of changing photos.
        if store.mode == .edit, event.keyCode == 125 || event.keyCode == 126 {
            let steps = (event.keyCode == 126 ? 1.0 : -1.0) * (event.modifierFlags.contains(.shift) ? 5 : 1)
            if SliderFocus.shared.nudge(steps) { return true }
        }

        switch event.keyCode {
        // Arrows move to the next photo; with ⇧ they extend the selection instead.
        case 123, 124, 125, 126:
            let row = store.mode == .library ? max(store.gridColumns, 1) : 1
            let delta = [123: -1, 124: 1, 125: row, 126: -row][event.keyCode]!
            if shift { store.extendSelection(by: delta) } else { store.step(delta) }
            return true
        case 36, 76:                                                                  // return
            if store.isCropping { store.isCropping = false }
            else if store.mode == .library, store.current != nil { store.mode = .edit }
            return true
        case 51, 117:                                                                 // delete
            if store.mode == .edit, store.removingSpots, let id = store.activeSpotID {
                store.deleteSpot(id)
                return true
            }
            // In a collection Delete only takes photos out of it; elsewhere it asks to move the files to the Trash.
            guard store.mode == .library else { return false }
            if case .collection(let id) = store.source {
                store.removeFromCollection(id, store.selectedPhotos)
            } else {
                store.requestTrash(store.selectedPhotos)
            }
            return true
        case 49:                                                                      // space
            // Held in the editor: drag to pan a zoomed-in photo, even with a tool active.
            guard store.mode == .edit else { return false }
            if !store.spacePanning, store.zoom.isZoomed { NSCursor.openHand.set() }
            store.spacePanning = true
            return true
        case 53:                                                                      // esc
            if store.pickingWhite { store.pickingWhite = false }
            else if store.pickingRangeColor { store.pickingRangeColor = false }
            else if store.removingSpots { store.removingSpots = false }
            else if store.targetAdjusting { store.targetAdjusting = false }
            else if store.isCropping { store.isCropping = false }
            else if store.refineMode != nil { store.refineMode = nil }
            else if store.activeMaskID != nil { store.activeMaskID = nil }
            else if store.showBefore { store.showBefore = false }
            else if store.selection.count > 1 { store.deselectAll() }
            else if store.mode == .edit { store.mode = .library }
            return true
        default: break
        }

        // Rating and flags; ⇧ (or Auto Advance) then moves on to the next photo. Digits go by key
        // code because ⇧1 types "!".
        let digits: [UInt16: Int] = [29: 0, 18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 82: 0, 83: 1, 84: 2, 85: 3, 86: 4, 87: 5]  // row + keypad
        let advance = (store.autoAdvance || event.modifierFlags.contains(.shift)) && store.targets.count <= 1
        if let rating = digits[event.keyCode] {
            store.setRating(rating)
            if advance { store.step(1) }
            return true
        }

        guard let chars = event.charactersIgnoringModifiers?.lowercased(), chars.count == 1 else { return false }
        switch chars {
        case "p": store.setFlag(.pick); if advance { store.step(1) }
        case "x": store.setFlag(.reject); if advance { store.step(1) }
        case "u": store.setFlag(.none); if advance { store.step(1) }
        case "g": store.mode = .library
        case "e": if store.current != nil { store.mode = .edit }
        case "c", "r":
            guard store.current != nil else { return false }
            store.mode = .edit
            store.isCropping.toggle()
        case "\\": if store.mode == .edit { store.showBefore.toggle() }
        case "z":
            guard store.mode == .edit, !store.isCropping else { return false }
            store.toggleZoom()
        case "j": if store.mode == .edit { store.showClipping.toggle() }
        case "w":
            guard store.current != nil else { return false }
            store.mode = .edit
            store.isCropping = false
            store.activeMaskID = nil
            store.pickingWhite.toggle()
        case "o": if store.activeMaskID != nil { store.setOverlay(!store.showMaskOverlay) }
        case "[": if store.removingSpots { store.scaleSpotSize(1 / 1.2) } else { store.brushSize = max(0.005, store.brushSize / 1.2) }
        case "]": if store.removingSpots { store.scaleSpotSize(1.2) } else { store.brushSize = min(0.25, store.brushSize * 1.2) }
        case "q":
            guard store.current != nil else { return false }
            store.mode = .edit
            store.panelTab = .detailed
            store.removingSpots.toggle()
        case "t":
            guard store.current != nil else { return false }
            store.mode = .edit
            store.panelTab = .detailed
            store.targetAdjusting.toggle()
        case "b": store.addSelectionToTarget()
        case "d": store.panelTab = store.panelTab == .quick ? .detailed : .quick
        default: return false
        }
        return true
    }
}

struct HalfstopCommands: Commands {
    let store: LibraryStore
    @Environment(\.openWindow) private var openWindow

    /// "Auto", or "Auto (12 Photos)" when it will run over a library selection.
    private var autoTitle: String {
        let n = store.selectedPhotos.count
        return n > 1 ? "Auto (\(n) Photos)" : "Auto"
    }

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Check for Updates…") {
                Updater.shared.showSheet = true
                Task { await Updater.shared.check() }
            }
        }
        CommandGroup(replacing: .help) {
            Button("Halfstop Help") { openWindow(id: "help") }
                .keyboardShortcut("?", modifiers: .command)
        }
        CommandGroup(replacing: .newItem) {
            Button("Import Photos…") { store.showImportSheet() }
                .keyboardShortcut("i")
        }
        CommandGroup(replacing: .saveItem) {
            Button("Save") { store.saveNow() }
                .keyboardShortcut("s")
        }
        CommandGroup(after: .newItem) {
            Button("Export…") { store.showExport = true }
                .keyboardShortcut("e", modifiers: [.command, .shift])
        }
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") { store.undo() }
                .keyboardShortcut("z")
            Button("Redo") { store.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift])
        }
        CommandMenu("Photo") {
            Button("Copy Settings") { store.copySettings() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Paste Settings") { store.pasteSettings() }
                .keyboardShortcut("v", modifiers: [.command, .shift])
            Button("Paste Selected Settings…") { store.showSelectivePaste = true }
                .keyboardShortcut("v", modifiers: [.command, .shift, .option])
                .disabled(store.clipboard == nil)
            Button("Reset All Adjustments") { store.resetAdjustments() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Divider()
            Button(store.selectedPhotos.count > 1 ? "Duplicate \(store.selectedPhotos.count) Photos" : "Duplicate") {
                store.duplicate(store.selectedPhotos)
            }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(store.selectedPhotos.isEmpty)
            Button("Duplicate Without Edits") { store.duplicate(store.selectedPhotos, keepEdits: false) }
                .keyboardShortcut("d", modifiers: [.command, .option])
                .disabled(store.selectedPhotos.isEmpty)
            Divider()
            Button("Deselect All") { store.deselectAll() }
                .keyboardShortcut("a", modifiers: [.command, .option])
                .disabled(store.selection.isEmpty)
            Divider()
            Button(autoTitle) { store.runAutoOnSelection(.auto) }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(store.batchAuto != nil || store.selectedPhotos.isEmpty)
            Menu("Apply Preset") {
                if store.presets.isEmpty { Text("No presets yet") }
                ForEach(store.presets) { preset in
                    Button(preset.name) { store.apply(preset) }
                }
            }
            .disabled(store.targets.isEmpty)
            Menu("Apply Theme") {
                ForEach(PhotoTheme.allCases) { theme in
                    Button(theme.name) { store.applyTheme(theme, to: store.targets) }
                }
                Divider()
                Button("Remove Theme") { store.applyTheme(nil, to: store.targets) }
            }
            .disabled(store.targets.isEmpty || store.batchAuto != nil)
            Divider()
            Button("Save Preset…") { store.showSavePreset = true }
            Divider()
            Button("Add to Target Collection") { store.addSelectionToTarget() }
                .disabled(store.targetCollection == nil)
            Divider()
            Button(TrashText.menuTitle(store.selectedPhotos)) {
                store.requestTrash(store.selectedPhotos)
            }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(store.selectedPhotos.isEmpty)
            Button("Delete Rejected Photos…") { store.requestTrashRejected() }
                .disabled(store.rejectedInSource.isEmpty)
            Divider()
            Button("Show or Hide Sidebar / History") {
                if store.mode == .library { store.showSidebar.toggle() } else { store.showHistory.toggle() }
            }
                .keyboardShortcut("s", modifiers: [.command, .shift])
            Button("Library") { store.mode = .library }
            Button("Edit") { store.mode = .edit }
            Divider()
            Toggle("Auto Advance After Rating", isOn: Binding(get: { store.autoAdvance }, set: { store.autoAdvance = $0 }))
            Divider()
            Button(store.showClipping ? "Hide Clipping (J)" : "Show Clipping (J)") { store.showClipping.toggle() }
                .disabled(store.mode != .edit)
        }
        CommandGroup(after: .toolbar) {
            Button("Zoom In") { store.zoomStep(1.5) }
                .keyboardShortcut("=", modifiers: .command)
                .disabled(store.mode != .edit || store.isCropping)
            Button("Zoom Out") { store.zoomStep(1 / 1.5) }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(store.mode != .edit || !store.zoom.isZoomed)
            Button("Zoom to Fit") { store.zoom = PreviewZoom() }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(store.mode != .edit || !store.zoom.isZoomed)
            Button(store.zoom.isZoomed ? "Back to Fit (Z)" : "Zoom to 100% (Z)") { store.toggleZoom() }
                .disabled(store.mode != .edit || store.isCropping)
        }
    }
}
