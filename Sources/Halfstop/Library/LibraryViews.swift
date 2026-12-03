import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The library grid. Click, ⇧-click (range) and ⌘-click (add or remove) select photos; a click on
/// empty space clears the selection, and dragging a box over empty space selects what it touches
/// (with ⇧ or ⌘ held, adds to the selection).
struct LibraryGridView: View {
    @Environment(LibraryStore.self) private var store
    private let spacing: CGFloat = 14
    private let padding: CGFloat = 20
    private static let space = "libraryGrid"

    /// Where each cell on screen sits in the grid's content. Not observed: it changes as you
    /// scroll and only the drag box reads it.
    @State private var cellFrames = CellFrames()
    @State private var box: CGRect?
    @State private var boxBase: Set<URL> = []

    var body: some View {
        GeometryReader { geo in
            let size = store.thumbnailSize
            let columns = max(1, Int((geo.size.width - padding * 2 + spacing) / (size + spacing)))
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: columns), spacing: spacing) {
                        ForEach(store.visiblePhotos) { photo in
                            GridCell(photo: photo,
                                     selected: store.selection.contains(photo.url),
                                     isCurrent: store.currentID == photo.url)
                                .id(photo.url)
                                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(Self.space)) } action: {
                                    cellFrames.frames[photo.url] = $0
                                }
                                .onDisappear { cellFrames.frames[photo.url] = nil }
                        }
                    }
                    .padding(padding)
                    .frame(minHeight: geo.size.height, alignment: .top)
                    .background {
                        Color.clear
                            .contentShape(Rectangle())
                            .onTapGesture { store.deselectAll() }
                            .gesture(boxGesture)
                    }
                    .overlay(alignment: .topLeading) {
                        if let box {
                            Rectangle()
                                .fill(Theme.accent.opacity(0.12))
                                .overlay(Rectangle().strokeBorder(Theme.accent.opacity(0.7), lineWidth: 1))
                                .frame(width: box.width, height: box.height)
                                .offset(x: box.minX, y: box.minY)
                                .allowsHitTesting(false)
                        }
                    }
                    .coordinateSpace(.named(Self.space))
                }
                .onChange(of: store.currentID) { _, id in
                    withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo(id) }
                }
                .onAppear { proxy.scrollTo(store.currentID, anchor: .center) }
            }
            .onAppear { store.gridColumns = columns }
            .onChange(of: columns) { _, c in store.gridColumns = c }
        }
        .background(Theme.background)
        .overlay {
            if store.isLoading {
                ProgressView()
            } else if store.visiblePhotos.isEmpty && !store.photos.isEmpty {
                Text("No photos match this filter").foregroundStyle(Theme.secondary)
            } else if store.visiblePhotos.isEmpty {
                if case .collection = store.source {
                    Text("Drag photos here, or select them and press B").foregroundStyle(Theme.secondary)
                } else {
                    Text("No photos here yet").foregroundStyle(Theme.secondary)
                }
            }
        }
    }
}

extension LibraryGridView {
    private var boxGesture: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.space))
            .onChanged { g in
                if box == nil {
                    let adding = !NSEvent.modifierFlags.intersection([.shift, .command]).isEmpty
                    boxBase = adding ? store.selection : []
                }
                let rect = CGRect(x: min(g.startLocation.x, g.location.x), y: min(g.startLocation.y, g.location.y),
                                  width: abs(g.location.x - g.startLocation.x), height: abs(g.location.y - g.startLocation.y))
                box = rect
                let hits = cellFrames.frames.filter { $0.value.intersects(rect) }.map(\.key)
                store.selectBox(Set(hits), adding: boxBase)
            }
            .onEnded { _ in
                box = nil
                boxBase = []
                store.finishBoxSelection()
            }
    }
}

private final class CellFrames {
    var frames: [URL: CGRect] = [:]
}

private struct GridCell: View {
    @Environment(LibraryStore.self) private var store
    let photo: Photo
    let selected: Bool
    let isCurrent: Bool
    @State private var hovering = false

    /// Right-clicking a selected photo acts on the whole selection, otherwise just this one.
    private var contextTargets: [Photo] {
        selected ? store.visiblePhotos.filter { store.selection.contains($0.url) } : [photo]
    }

    /// The photo and its virtual copies, counted on the photo itself.
    private var versionCount: Int { photo.isCopy ? 0 : store.versions(of: photo).count }

    var body: some View {
        VStack(spacing: 6) {
            ThumbnailView(photo: photo)
                .aspectRatio(3 / 2, contentMode: .fit)
                .padding(8)
                .background(selected ? Theme.panelRaised : (hovering ? Theme.panel : .clear),
                            in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8)
                    .stroke(isCurrent ? Theme.accent : (selected ? Theme.accent.opacity(0.4) : .clear), lineWidth: 2))
                .overlay(alignment: .bottomLeading) { StarsBadge(rating: photo.rating).padding(6) }
                .overlay(alignment: .topTrailing) { FlagBadge(flag: photo.flag).padding(4) }
                .overlay(alignment: .bottomTrailing) {
                    if !photo.adjustments.isDefault { EditedBadge().padding(12) }
                }
                .overlay(alignment: .topLeading) {
                    HStack(spacing: 6) {
                        if versionCount > 1 { VersionsBadge(count: versionCount) }
                        if store.failedSaves[photo.url] != nil { UnsavedDot() }
                    }
                    .padding(12)
                }
                .opacity(photo.flag == .reject ? 0.35 : 1)
            HStack(spacing: 4) {
                Text(photo.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if photo.isCopy { CopyChip(number: photo.copy) }
            }
            .font(.system(size: 10.5))
            .foregroundStyle(Theme.secondary)
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture {
            let flags = NSEvent.modifierFlags
            if NSApp.currentEvent?.clickCount == 2 {
                store.open(photo)
            } else {
                store.select(photo, extend: flags.contains(.shift), toggle: flags.contains(.command))
            }
        }
        .draggable(photo.fileURL) {
            ThumbnailView(photo: photo, maxSize: 200)
                .frame(width: 120, height: 80)
                .overlay(alignment: .topTrailing) {
                    if store.selection.count > 1 && selected {
                        Text("\(store.selection.count)")
                            .font(.system(size: 11, weight: .bold))
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.accent, in: Capsule())
                            .foregroundStyle(.black)
                    }
                }
        }
        .contextMenu {
            Button("Edit") { store.open(photo) }
            Button(contextTargets.count > 1 ? "Duplicate \(contextTargets.count) Photos" : "Duplicate") {
                store.duplicate(contextTargets)
            }
            Button("Duplicate Without Edits") { store.duplicate(contextTargets, keepEdits: false) }
            Menu("Add to collection") {
                ForEach(store.catalog.collections) { c in
                    Button(c.name) { store.addToCollection(c.id, contextTargets) }
                }
                if !store.catalog.collections.isEmpty { Divider() }
                Button("New collection…") {
                    if let id = store.createCollection(named: "New collection", with: contextTargets) {
                        store.source = .collection(id)
                    }
                }
            }
            if case .collection(let id) = store.source {
                Button("Remove from collection") { store.removeFromCollection(id, contextTargets) }
            }
            Divider()
            AutoAndPresetItems(photos: contextTargets)
            Divider()
            Button("Pick") { store.select(photo); store.setFlag(.pick) }
            Button("Reject") { store.select(photo); store.setFlag(.reject) }
            Divider()
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([photo.fileURL]) }
            Divider()
            Button(TrashText.menuTitle(contextTargets), role: .destructive) {
                store.requestTrash(contextTargets)
            }
        }
    }
}

/// Names a virtual copy next to its file name: "Copy 2".
struct CopyChip: View {
    let number: Int

    var body: some View {
        Text("Copy \(number)")
            .font(.system(size: 9.5, weight: .medium))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(Theme.panelRaised, in: RoundedRectangle(cornerRadius: 3))
            .fixedSize()
            .help("Virtual copy \(number): its own edits of the same photo file")
    }
}

/// On a photo with virtual copies: how many versions of it there are.
struct VersionsBadge: View {
    let count: Int
    var compact = false

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "square.on.square")
            Text("\(count)")
        }
        .font(.system(size: compact ? 8.5 : 10, weight: .semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, compact ? 3 : 5)
        .padding(.vertical, compact ? 1 : 2)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
        .help("\(count) versions of this photo (it and its copies)")
    }
}

/// Marks a photo that has edits.
struct EditedBadge: View {
    var compact = false

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "slider.horizontal.3")
            if !compact { Text("Edited") }
        }
        .font(.system(size: compact ? 8.5 : 10, weight: .semibold))
        .foregroundStyle(.black)
        .padding(.horizontal, compact ? 4 : 6)
        .padding(.vertical, compact ? 2 : 3)
        .background(Theme.accent, in: Capsule())
        .shadow(color: .black.opacity(0.4), radius: 1.5)
        .help("This photo has edits")
    }
}

/// Marks a photo whose edits couldn't be saved.
struct UnsavedDot: View {
    var body: some View {
        Circle()
            .fill(Theme.accent)
            .frame(width: 8, height: 8)
            .overlay(Circle().stroke(.black.opacity(0.5), lineWidth: 1))
            .help("Edits to this photo aren’t saved")
    }
}

/// "Saved" / "Saving…" in the top bar. Edits save automatically next to each photo.
/// When saves fail, a warning that opens the details instead.
private struct SaveStatus: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        @Bindable var store = store
        if store.hasSaveProblems {
            let photos = store.saveProblems.reduce(0) { $0 + $1.photoCount }
            Button { store.showSaveProblems.toggle() } label: {
                Label(photos > 0 ? "\(photos) photo\(photos == 1 ? "" : "s") not saved" : "Library not saved",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Theme.accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain)
            .shortcutTip("Some edits can’t be saved. Click for details.")
            .popover(isPresented: $store.showSaveProblems, arrowEdge: .bottom) { SaveProblemsView() }
        } else {
            let saving = store.unsavedCount > 0
            HStack(spacing: 4) {
                Image(systemName: saving ? "arrow.triangle.2.circlepath" : "checkmark.circle.fill")
                Text(saving ? "Saving…" : "Saved")
            }
            .font(.system(size: 11.5, weight: store.savedFlash ? .semibold : .regular))
            .foregroundStyle(store.savedFlash ? Theme.accent : Theme.secondary)
            .animation(.easeOut(duration: 0.2), value: store.savedFlash)
            .shortcutTip(helpText)
        }
    }

    private var helpText: String {
        var t = "Edits save automatically next to your photos (⌘S saves right away)."
        if let d = store.lastSaved {
            let f = RelativeDateTimeFormatter()
            t += " Last saved \(f.localizedString(for: d, relativeTo: Date()))."
        }
        return t
    }
}

/// Where edits can't be saved, and why.
private struct SaveProblemsView: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        let problems = store.saveProblems
        let photos = problems.reduce(0) { $0 + $1.photoCount }
        VStack(alignment: .leading, spacing: 8) {
            Text(photos > 0 ? "Edits to \(photos) photo\(photos == 1 ? "" : "s") aren’t saved" : "Your library isn’t saved")
                .font(.system(size: 13, weight: .semibold))
            Text("They’re kept while Halfstop is open and saved as soon as the folder can be written to. Halfstop tries again every 30 seconds and on every change.")
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(problems) { p in
                Divider()
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 4) {
                            Text(p.title)
                            if p.photoCount > 0 {
                                Text("· \(p.photoCount) photo\(p.photoCount == 1 ? "" : "s")").foregroundStyle(Theme.secondary)
                            }
                        }
                        .font(.system(size: 12))
                        Text(p.reason).font(.system(size: 11)).foregroundStyle(Theme.secondary)
                    }
                    Spacer()
                    if let folder = p.folder {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                            .controlSize(.small)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Try Again") { store.retryFailedSaves() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .padding(14)
        .frame(width: 360)
    }
}

// MARK: - Top bar

struct TopBar: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        @Bindable var store = store
        HStack(spacing: 12) {
            Color.clear.frame(width: 64, height: 1) // traffic lights
            if store.hasLibrary {
                let leftShown = store.mode == .library ? store.showSidebar : store.showHistory
                Button {
                    if store.mode == .library { store.showSidebar.toggle() } else { store.showHistory.toggle() }
                } label: {
                    Image(systemName: "sidebar.left")
                }
                .buttonStyle(.plain)
                .foregroundStyle(leftShown ? Theme.text : Theme.secondary)
                .shortcutTip(store.mode == .library ? "Show or hide sidebar" : "Show or hide history", key: "⇧⌘S")
                HStack(spacing: 6) {
                    Text(store.sourceTitle).fontWeight(.semibold).foregroundStyle(Theme.text)
                    Text("\(store.visiblePhotos.count) photos").foregroundStyle(Theme.secondary)
                    if store.selection.count > 1 {
                        Text("· \(store.selection.count) selected").foregroundStyle(Theme.secondary)
                    }
                }
                if store.mode == .edit, let photo = store.current {
                    Rectangle().fill(Theme.hairline).frame(width: 1, height: 18)
                    RatingControl(photo: photo)
                }
            }
            Spacer()
            if store.hasLibrary {
                ModeSwitch()
            }
            Spacer()
            UpdateChip()
            if store.hasLibrary {
                if store.mode == .library, let target = store.targetCollection {
                    Button { store.addSelectionToTarget() } label: {
                        Label("Add to \(target.name)", systemImage: "plus.square.on.square")
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.text.opacity(0.85))
                    .shortcutTip("Add the selection to “\(target.name)”", key: "B")
                }
                BatchAutoStatus()
                SaveStatus()
                Button { store.showImportSheet() } label: {
                    Label("Import", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.plain)
                .foregroundStyle(Theme.text.opacity(0.85))
                .shortcutTip("Import photos", key: "⌘I")
                if store.mode == .library {
                    Slider(value: $store.thumbnailSize, in: 120...360)
                        .controlSize(.mini)
                        .frame(width: 90)
                        .shortcutTip("Thumbnail size")
                }
                if store.mode == .library {
                    Menu {
                        Picker("Sort by", selection: $store.sortOrder) {
                            ForEach(SortOrder.allCases) { Text($0.label).tag($0) }
                        }
                        .pickerStyle(.inline)
                        Toggle("Reverse order", isOn: $store.sortDescending)
                    } label: {
                        Label(store.sortOrder.label, systemImage: "arrow.up.arrow.down")
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .shortcutTip("Sort photos")
                }
                Menu {
                    Picker("Show", selection: $store.filter) {
                        ForEach(LibraryFilter.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline)
                    Picker("Rating", selection: $store.minRating) {
                        Text("Any rating").tag(0)
                        ForEach(1...5, id: \.self) { Text(String(repeating: "★", count: $0) + " and up").tag($0) }
                    }
                    .pickerStyle(.inline)
                    Picker("Edits", selection: $store.editsFilter) {
                        ForEach(EditsFilter.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.inline)
                    Toggle("Hide rejected", isOn: $store.hideRejected)
                    Divider()
                    Button("Delete Rejected Photos…") { store.requestTrashRejected() }
                        .disabled(store.rejectedInSource.isEmpty)
                } label: {
                    Label(filterLabel, systemImage: "line.3.horizontal.decrease")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Button {
                    store.showExport = true
                } label: {
                    Label("Export", systemImage: "square.and.arrow.up")
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Theme.panelRaised, in: RoundedRectangle(cornerRadius: 6))
                .disabled(store.targets.isEmpty)
                .shortcutTip("Export", key: "⇧⌘E")
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background(Theme.panel)
    }

    private var filterLabel: String {
        var parts: [String] = []
        if store.filter != .all { parts.append(store.filter.label) }
        if store.minRating > 0 { parts.append("\(store.minRating)★+") }
        if store.editsFilter == .edited { parts.append("Edited") }
        if store.editsFilter == .unedited { parts.append("Not edited") }
        return parts.isEmpty ? "All" : parts.joined(separator: " · ")
    }
}

/// Stars plus pick/reject for the photo being edited. Click a star to rate (click it again to clear);
/// same as the 0–5, P, X and U keys.
private struct RatingControl: View {
    @Environment(LibraryStore.self) private var store
    let photo: Photo
    @State private var hover: Int?

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 2) {
                ForEach(1...5, id: \.self) { n in
                    let lit = n <= (hover ?? photo.rating)
                    Image(systemName: lit ? "star.fill" : "star")
                        .font(.system(size: 12))
                        .foregroundStyle(lit ? (hover != nil ? Theme.accent.opacity(0.7) : Theme.accent) : Theme.secondary.opacity(0.7))
                        .frame(width: 16, height: 20)
                        .contentShape(Rectangle())
                        .onHover { inside in
                            if inside { hover = n } else if hover == n { hover = nil }
                        }
                        .onTapGesture { store.setRating(n) }
                        .shortcutTip(photo.rating == n ? "Clear rating" : "Rate \(n) star\(n == 1 ? "" : "s")", key: photo.rating == n ? "0" : "\(n)")
                }
            }
            HStack(spacing: 4) {
                flagButton(.pick, icon: "flag.fill", help: "Pick", key: "P")
                flagButton(.reject, icon: "xmark", help: "Reject", key: "X")
            }
        }
    }

    private func flagButton(_ flag: Flag, icon: String, help: String, key: String) -> some View {
        let on = photo.flag == flag
        return Button {
            store.setFlag(on ? .none : flag)
        } label: {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
                .frame(width: 24, height: 20)
                .background(on ? Theme.panelRaised : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .foregroundStyle(on ? (flag == .reject ? Color(red: 1, green: 0.45, blue: 0.4) : Theme.text) : Theme.secondary)
        .shortcutTip(on ? "Unflag" : help, key: on ? "U" : key)
    }
}

/// Auto and preset items for a menu, acting on `photos`: the grid's right-click menu (the
/// selection, or the photo clicked) and the Photo menu.
struct AutoAndPresetItems: View {
    @Environment(LibraryStore.self) private var store
    let photos: [Photo]

    var body: some View {
        let busy = store.batchAuto != nil
        let suffix = photos.count > 1 ? " (\(photos.count) Photos)" : ""
        Button("Auto" + suffix) { store.runAuto(.auto, on: photos) }
            .disabled(busy || photos.isEmpty)
        Button("Auto Tone" + suffix) { store.runAuto(.tone, on: photos) }
            .disabled(busy || photos.isEmpty)
        Button("Auto White Balance" + suffix) { store.runAuto(.whiteBalance, on: photos) }
            .disabled(busy || photos.isEmpty)
        Menu("Apply Preset" + suffix) {
            if store.presets.isEmpty {
                Text("No presets yet. Save one from the editor.")
            }
            ForEach(store.presets) { preset in
                Button(preset.name) { store.apply(preset, to: photos) }
            }
        }
        .disabled(photos.isEmpty)
        Menu("Apply Theme" + suffix) {
            ForEach(PhotoTheme.allCases) { theme in
                Button(theme.name) { store.applyTheme(theme, to: photos) }
            }
            Divider()
            Button("Remove Theme") { store.applyTheme(nil, to: photos) }
                .disabled(!photos.contains { $0.adjustments.theme != nil })
        }
        .disabled(busy || photos.isEmpty)
    }
}

/// "Auto 12 of 40" with a stop button while an auto action runs over several photos.
private struct BatchAutoStatus: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        if let batch = store.batchAuto {
            HStack(spacing: 6) {
                ProgressView(value: Double(batch.done), total: Double(max(batch.total, 1)))
                    .progressViewStyle(.linear)
                    .controlSize(.mini)
                    .frame(width: 60)
                Text("\(batch.label) \(min(batch.done + 1, batch.total)) of \(batch.total)")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.secondary)
                    .monospacedDigit()
                Button { store.cancelBatchAuto() } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.secondary)
                    .shortcutTip("Stop. Photos already done keep their edits.")
            }
        }
    }
}

private struct ModeSwitch: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        HStack(spacing: 2) {
            item("Library", "G", .library)
            item("Edit", "E", .edit)
        }
        .padding(2)
        .background(Color.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 7))
    }

    private func item(_ title: String, _ key: String, _ mode: ViewMode) -> some View {
        Text(title)
            .font(.system(size: 12, weight: store.mode == mode ? .semibold : .regular))
            .foregroundStyle(store.mode == mode ? Theme.text : Theme.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 4)
            .background(store.mode == mode ? Theme.panelRaised : .clear, in: RoundedRectangle(cornerRadius: 5))
            .contentShape(Rectangle())
            .onTapGesture { store.mode = mode }
            .shortcutTip(title, key: key)
    }
}

// MARK: - Empty state

struct WelcomeView: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Theme.secondary)
            Text("Import your photos")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(Theme.text)
            Text("Photos stay where they are on disk. Edits are saved next to them in a hidden .halfstop folder.")
                .font(.system(size: 12.5))
                .foregroundStyle(Theme.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)
            Button("Import photos…") { store.showImportSheet() }
                .keyboardShortcut("i")
                .controlSize(.large)
            Text("or drop a folder here")
                .font(.system(size: 11))
                .foregroundStyle(Theme.secondary.opacity(0.7))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
    }
}

// MARK: - Save preset

struct SavePresetSheet: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var includeMasks = true

    var body: some View {
        let maskCount = store.current?.adjustments.masks.count ?? 0
        VStack(alignment: .leading, spacing: 12) {
            Text("Save preset").font(.headline)
            Text(maskCount > 0 && includeMasks
                 ? "Saves the current look and its masks. Crop and removed spots aren’t included."
                 : "Saves the current global look. Crop, masks and removed spots aren’t included.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Moody blue", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            if maskCount > 0 {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(maskCount == 1 ? "Include the mask" : "Include the \(maskCount) masks", isOn: $includeMasks)
                        .toggleStyle(.checkbox)
                    if includeMasks {
                        Text("Applying the preset adds them to each photo. Subject and sky masks are found again on each photo; drawn masks keep their place in the frame.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.leading, 20)
                    }
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    private func save() {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        store.saveCurrentAsPreset(named: name, includeMasks: includeMasks)
        dismiss()
    }
}

// MARK: - Selective paste

struct SelectivePasteSheet: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var groups: Set<SettingsGroup> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(store.targets.count > 1 ? "Paste onto \(store.targets.count) photos" : "Paste settings").font(.headline)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(SettingsGroup.allCases) { g in
                    Toggle(g.label, isOn: Binding(get: { groups.contains(g) }, set: { on in
                        if on { groups.insert(g) } else { groups.remove(g) }
                    }))
                }
            }
            .font(.system(size: 12))
            HStack {
                Button("All") { groups = Set(SettingsGroup.allCases) }
                Button("None") { groups = [] }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Paste") {
                    store.pasteGroups = groups
                    store.pasteSettings(groups)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(groups.isEmpty || store.clipboard == nil)
            }
        }
        .padding(20)
        .frame(width: 380)
        .onAppear { groups = store.pasteGroups }
    }
}

// MARK: - Export

struct ExportSheet: View {
    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var settings = ExportSheet.loadSettings()
    @State private var progress: Double?
    @State private var finished = 0
    @State private var done: [URL] = []
    @State private var errors: [String] = []
    @State private var targets: [(url: URL, adjustments: Adjustments)] = []
    @State private var job: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(targets.count == 1 ? "Export 1 photo" : "Export \(targets.count) photos").font(.headline)

            Form {
                Picker("Format", selection: $settings.format) {
                    ForEach(ExportFormat.allCases) { Text($0.label).tag($0) }
                }
                if settings.format != .tiff {
                    HStack {
                        Slider(value: $settings.quality, in: 0.5...1) { Text("Quality") }
                        Text("\(Int(settings.quality * 100))").monospacedDigit().frame(width: 30)
                    }
                }
                Picker("Size", selection: $settings.longEdge) {
                    Text("Original").tag(0)
                    Text("Long edge 4096 px").tag(4096)
                    Text("Long edge 2048 px").tag(2048)
                    Text("Long edge 1080 px").tag(1080)
                }
                Toggle("Display P3 (wide color)", isOn: $settings.useDisplayP3)
                Toggle("Keep camera info and capture date", isOn: $settings.keepMetadata)
                if settings.keepMetadata {
                    Toggle("Remove location", isOn: $settings.stripLocation)
                }
                LabeledContent("Folder") {
                    HStack {
                        Text(destination?.path(percentEncoded: false).replacingOccurrences(of: NSHomeDirectory(), with: "~") ?? "Choose…")
                            .lineLimit(1)
                            .truncationMode(.head)
                            .foregroundStyle(.secondary)
                        Button("Choose…", action: chooseFolder)
                    }
                }
            }
            .formStyle(.grouped)

            if let progress {
                ProgressView(value: progress)
                if progress < 1 {
                    Text("\(finished) / \(targets.count) exported")
                        .font(.system(size: 12)).monospacedDigit().foregroundStyle(.secondary)
                } else {
                    HStack {
                        Text(errors.isEmpty ? "Exported \(done.count) photos" : "Exported \(done.count), \(errors.count) failed")
                            .font(.system(size: 12))
                        Spacer()
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting(done) }
                    }
                    ForEach(errors, id: \.self) { Text($0).font(.system(size: 11)).foregroundStyle(.red) }
                }
            }

            HStack {
                Spacer()
                Button(progress == nil || progress! >= 1 ? "Close" : "Cancel") {
                    job?.cancel()
                    dismiss()
                }
                    .keyboardShortcut(.cancelAction)
                Button("Export", action: run)
                    .keyboardShortcut(.defaultAction)
                    .disabled(destination == nil || targets.isEmpty || (progress != nil && progress! < 1))
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear {
            targets = store.targets.map { ($0.url, $0.adjustments) }
            if settings.destinationPath == nil, let first = store.targets.first {
                settings.destinationPath = first.url.deletingLastPathComponent().appendingPathComponent("Exports").path
            }
        }
        .onChange(of: settings.format) { save() }
        .onChange(of: settings.quality) { save() }
        .onChange(of: settings.longEdge) { save() }
        .onChange(of: settings.useDisplayP3) { save() }
        .onChange(of: settings.keepMetadata) { save() }
        .onChange(of: settings.stripLocation) { save() }
        .onDisappear { job?.cancel() }
    }

    private var destination: URL? { settings.destinationPath.map { URL(fileURLWithPath: $0) } }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url {
            settings.destinationPath = url.path
            save()
        }
    }

    private func run() {
        guard let dest = destination else { return }
        save()
        let jobs = targets
        let settings = self.settings
        progress = 0
        finished = 0
        done = []
        errors = []
        job = Task.detached(priority: .userInitiated) {
            try? FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            let concurrency = Exporter.concurrency(for: settings, count: jobs.count,
                                                   largestMegapixels: Exporter.largestMegapixels(jobs.map(\.url)))
            let results = await Exporter.exportAll(jobs, settings: settings, to: dest, concurrency: concurrency) { count in
                await MainActor.run { finished = count; progress = Double(count) / Double(jobs.count) }
            }
            await MainActor.run {
                for r in results {
                    switch r.result {
                    case .success(let out): done.append(out)
                    case .failure(let error): errors.append("\(r.url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                progress = 1
            }
        }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(settings) { UserDefaults.standard.set(data, forKey: "exportSettings") }
    }

    private static func loadSettings() -> ExportSettings {
        guard let data = UserDefaults.standard.data(forKey: "exportSettings"),
              let s = try? JSONDecoder().decode(ExportSettings.self, from: data) else { return ExportSettings() }
        return s
    }
}
