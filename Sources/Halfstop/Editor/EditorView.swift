import SwiftUI

struct EditorView: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        HStack(spacing: 0) {
            if store.showHistory {
                HistoryPanel()
                Rectangle().fill(Theme.hairline).frame(width: 1)
            }
            VStack(spacing: 0) {
                PreviewArea()
                Rectangle().fill(Theme.hairline).frame(height: 1)
                Filmstrip()
                    .frame(height: 78)
            }
            Rectangle().fill(Theme.hairline).frame(width: 1)
            AdjustPanel()
                .frame(width: 292)
        }
    }
}

private struct PreviewToken: Hashable {
    let url: URL
    let revision: Int
    let before: Bool
    let clipping: Bool
    let geometry: String
    let overlay: UUID?
    let generation: Int
}

struct PreviewArea: View {
    @Environment(LibraryStore.self) private var store
    @Environment(PreviewRenderer.self) private var renderer
    @State private var zoomEvents = PreviewZoomEvents()

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Theme.background
                if let photo = store.current {
                    content(photo, size: geo.size)
                } else {
                    Text("No photo selected").foregroundStyle(Theme.secondary)
                }
            }
            .clipped()
            .onContinuousHover { phase in
                if case .active(let p) = phase { store.zoomContext.hover = p } else { store.zoomContext.hover = nil }
            }
        }
        .onAppear {
            prepare()
            AutoVision.shared.warmUp()
            zoomEvents.install(store: store, context: store.zoomContext)
        }
        .onDisappear {
            zoomEvents.remove()
            store.zoomContext.hover = nil
            store.spacePanning = false
        }
        .onChange(of: store.currentID) { prepare(); loadDetailIfZoomed() }
        .onChange(of: store.zoom.isZoomed) { loadDetailIfZoomed() }
        .onChange(of: renderer.hasFullSource(store.currentID ?? URL(fileURLWithPath: "/"))) { loadDetailIfZoomed() }
    }

    /// Zoomed in, the full-resolution photo replaces the preview (once it's decoded).
    private func loadDetailIfZoomed() {
        guard store.zoom.isZoomed, let url = store.currentID else { return }
        renderer.loadDetail(url)
    }

    /// A tool that takes clicks and drags on the photo is active (Space then pans instead).
    private var toolActive: Bool {
        (store.pickingWhite && !store.isCropping && store.activeMaskID == nil)
            || (store.pickingRangeColor && store.activeMask != nil && !store.showBefore)
            || (store.removingSpots && !store.showBefore)
            || (store.targetAdjusting && !store.showBefore)
            || store.isCropping
            || (store.activeMask != nil && !store.showBefore)
    }

    private var geometryMode: GeometryMode {
        if store.isCropping { return .straightenOnly }
        if store.activeMaskID != nil || store.removingSpots { return .none }
        return .full
    }

    @ViewBuilder
    private func content(_ photo: Photo, size: CGSize) -> some View {
        let url = photo.url
        let a = photo.adjustments
        let shown: Adjustments = {
            guard store.showBefore else { return a }
            var b = Adjustments()
            b.crop = a.crop
            return b
        }()
        let mode = geometryMode
        // Show the red overlay when asked, while a mask is being drawn, or when the mask has no
        // adjustments yet (otherwise fresh brush strokes would be invisible).
        let wantsOverlay = store.showMaskOverlay || store.maskInteracting || (store.activeMask?.local.isNeutral ?? false)
        let overlayID = store.showBefore ? nil : (wantsOverlay ? store.activeMaskID : nil) ?? store.peekedMaskID
        let clipping = store.showClipping && overlayID == nil
        // Cropping always shows the whole frame.
        let zoom = store.isCropping ? PreviewZoom() : store.zoom
        let detail = zoom.isZoomed ? renderer.detailSource(for: url) : nil
        let token = PreviewToken(url: url, revision: photo.revision, before: store.showBefore, clipping: clipping,
                                 geometry: "\(mode)", overlay: overlayID, generation: renderer.generation)

        PreviewImageView(
            token: token,
            // Zooming and panning move what's drawn, and develop again only once they rest.
            placementToken: [zoom.scale, zoom.focus.x, zoom.focus.y],
            provider: { drawable, scale, atFit in
                ((atFit ? nil : detail) ?? renderer.source(for: url)).map {
                    let img = PreviewRenderer.previewImage($0, shown, geometry: mode, overlayMask: overlayID,
                                                           drawableSize: drawable, scale: scale, zoom: atFit ? 1 : zoom.scale)
                    return clipping ? ClippingOverlay.apply(img) : img
                }
            },
            placement: { content, view in zoom.rect(content: content, in: view) },
            // The histogram reads the drawn pixels, so skip it while overlays are drawn on them, and
            // while zoomed in (it would only see part of the photo).
            onHistogram: overlayID == nil && !clipping && !zoom.isZoomed ? { renderer.receiveHistogram($0) } : nil
        )

        if let source = renderer.source(for: url) {
            let contentSize = PreviewLayout.contentSize(source.size, a, mode)
            let rect = zoom.rect(content: contentSize, in: size)
            let _ = updateZoomContext(url: url, adjustments: a, mode: mode, content: contentSize, bounds: size)
            if store.pickingWhite && !store.isCropping && store.activeMaskID == nil {
                WhitePicker(imageRect: rect) { p in store.pickWhiteBalance(at: p) }
            } else if store.pickingRangeColor, store.activeMask != nil, !store.showBefore {
                // Sampled before any mask, which is close to what the range sees.
                WhitePicker(imageRect: rect) { p in
                    var base = a
                    base.masks = []
                    if let c = PixelSampler.color(source, base, geometry: .none, at: p) { store.pickRangeColor(c) }
                }
            } else if store.removingSpots && !store.showBefore {
                SpotOverlay(spots: a.spots, imageRect: rect) { center, radius in
                    PixelSampler.spotSource(source, a, center: center, radius: radius)
                }
            } else if store.targetAdjusting && !store.showBefore {
                TargetAdjustOverlay(imageRect: rect) { p in
                    // The color as it is before the hue curves, so the point stays put while dragging.
                    var base = a
                    base.hueCurves = HueCurves()
                    return PixelSampler.color(source, base, geometry: .full, at: p)
                }
            } else if store.isCropping {
                CropOverlay(
                    imageRect: rect,
                    crop: a.crop.rect,
                    ratio: a.crop.pixelRatio(imageSize: source.size),
                    onBegin: store.checkpoint,
                    onChange: { r in store.edit { $0.crop.rect = r } }
                )
            } else if let mask = store.activeMask, !store.showBefore {
                MaskOverlay(mask: mask, imageRect: rect)
            }
            // Drag to pan and double-click to zoom; over the tools only while Space is held.
            if !store.isCropping && (!toolActive || store.spacePanning) {
                ZoomPanLayer(context: store.zoomContext)
            }
        }

        VStack {
            HStack {
                if let hint = store.hint { badge(hint) }
                else if store.pickingWhite { badge("Click something that should be neutral gray · Esc cancels") }
                else if store.pickingRangeColor { badge("Click the color the mask should keep · Esc cancels") }
                else if store.removingSpots { badge("Remove spots: click a spot · ⌥-click deletes · Esc when done") }
                else if store.targetAdjusting { badge("\(store.hueCurveChannel.label) curve: drag up or down on a color · Esc when done") }
                else if store.showBefore { badge("Before") }
                else if clipping { badge("Clipping: red = blown, blue = crushed (J)") }
                else if let mask = store.activeMask { badge("Editing \(mask.name)") }
                else if store.isCropping { badge("Crop") }
                Spacer()
                if !renderer.hasFullSource(url) || (zoom.isZoomed && renderer.isLoadingDetail) {
                    ProgressView().controlSize(.small).padding(10)
                }
                if zoom.isZoomed {
                    Button { store.zoom = PreviewZoom() } label: { badge(zoomLabel(zoom)) }
                        .buttonStyle(.plain)
                        .shortcutTip("Back to fit", key: "Z")
                }
            }
            Spacer()
        }
    }

    /// Keeps the zoom gestures' geometry current, and works out the zoom that shows 100%.
    private func updateZoomContext(url: URL, adjustments a: Adjustments, mode: GeometryMode, content: CGSize, bounds: CGSize) {
        let c = store.zoomContext
        c.bounds = bounds
        c.content = content
        let fit = PreviewLayout.fit(content, in: bounds)
        let backing = NSApp.keyWindow?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        if let original = renderer.originalSize(for: url), fit.width > 0 {
            let full = PreviewLayout.contentSize(original, a, mode)
            c.actualSize = max(full.width / (fit.width * backing), 1.01)
        } else {
            c.actualSize = 2
        }
    }

    /// "100%", "250%"… of the photo's own pixels.
    private func zoomLabel(_ zoom: PreviewZoom) -> String {
        let percent = zoom.scale / store.zoomContext.actualSize * 100
        return "\(Int(percent.rounded()))%"
    }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(.black.opacity(0.5), in: RoundedRectangle(cornerRadius: 5))
            .foregroundStyle(Theme.text)
            .padding(10)
    }

    private func prepare() {
        guard let url = store.currentID else { return }
        let list = store.visiblePhotos
        // Two ahead in the direction you're browsing, one behind (the decoded-source cache holds five).
        var neighbors: [URL] = []
        if let i = list.firstIndex(where: { $0.url == url }) {
            let d = store.browseDirection
            for offset in [d, 2 * d, -d] where list.indices.contains(i + offset) { neighbors.append(list[i + offset].url) }
        }
        renderer.prepare(url, neighbors: neighbors)
    }
}

// MARK: - Mask handles

/// Interactive handles for the active mask, in uncropped image space.
struct MaskOverlay: View {
    @Environment(LibraryStore.self) private var store
    let mask: Mask
    let imageRect: CGRect

    private enum Drag: Equatable {
        case center(UUID), radiusX(UUID), radiusY(UUID), start(UUID), end(UUID)
        case redefine(UUID), newShape(UUID), paint, pickSubject
    }

    /// Brush masks always paint; other masks paint while Add/Subtract is on.
    private var painting: Bool { mask.kind == .brush || store.refineMode != nil }
    @State private var drag: Drag?
    @State private var dragStart: CGPoint?
    @State private var hover: CGPoint?
    /// Resets even when SwiftUI cancels a gesture without calling onEnded.
    @GestureState private var gestureActive = false

    private var allShapes: [MaskShape] { (mask.mainShape.map { [$0] } ?? []) + mask.shapes }
    /// The shape the handles edit: the selected extra shape, else the mask's own.
    private var activeShape: MaskShape? { mask.shape(store.activeShapeID) }

    private func view(_ p: NormPoint) -> CGPoint {
        CGPoint(x: imageRect.minX + p.x * imageRect.width, y: imageRect.minY + p.y * imageRect.height)
    }

    private func norm(_ p: CGPoint) -> NormPoint {
        NormPoint(x: Double((p.x - imageRect.minX) / imageRect.width), y: Double((p.y - imageRect.minY) / imageRect.height))
    }

    private var longEdge: CGFloat { max(imageRect.width, imageRect.height) }

    var body: some View {
        ZStack {
            Canvas { ctx, _ in draw(&ctx) }
                .allowsHitTesting(false)
            if mask.kind == .sky && mask.shapes.isEmpty && !painting && !NSEvent.modifierFlags.contains(.shift) {
                Color.clear
            } else {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0)
                        .updating($gestureActive) { _, state, _ in state = true }
                        .onChanged(changed)
                        .onEnded { _ in endDrag() })
                    .onChange(of: gestureActive) { _, active in
                        if !active { endDrag() }
                    }
                    .onContinuousHover { phase in
                        if case .active(let p) = phase { hover = p } else { hover = nil }
                    }
            }
        }
    }

    // MARK: Drawing

    private func draw(_ ctx: inout GraphicsContext) {
        let activeID = activeShape?.id
        // Inactive shapes first, faint and without handles; the active one on top.
        for shape in allShapes where shape.id != activeID { drawShape(&ctx, shape, active: false) }
        if let active = activeShape { drawShape(&ctx, active, active: !painting) }
        if painting, let hover {
            let white = Color.white.opacity(0.9)
            let r = store.brushSize * longEdge
            ctx.stroke(Path(ellipseIn: CGRect(x: hover.x - r, y: hover.y - r, width: r * 2, height: r * 2)), with: .color(white), lineWidth: 1)
            let ri = r * (1 - store.brushFeather)
            if ri > 1 {
                ctx.stroke(Path(ellipseIn: CGRect(x: hover.x - ri, y: hover.y - ri, width: ri * 2, height: ri * 2)),
                           with: .color(white.opacity(0.4)), lineWidth: 1)
            }
        }
    }

    private func drawShape(_ ctx: inout GraphicsContext, _ shape: MaskShape, active: Bool) {
        let alpha = active ? 0.9 : 0.35
        let white = Color.white.opacity(alpha)
        switch shape.kind {
        case .radial:
            let c = view(shape.center)
            let rx = shape.radiusX * imageRect.width, ry = shape.radiusY * imageRect.height
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - rx, y: c.y - ry, width: rx * 2, height: ry * 2)), with: .color(white), lineWidth: 1.2)
            let k = 1 - shape.feather
            ctx.stroke(Path(ellipseIn: CGRect(x: c.x - rx * k, y: c.y - ry * k, width: rx * k * 2, height: ry * k * 2)),
                       with: .color(white.opacity(0.5)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            if active {
                dot(&ctx, c, 5)
                dot(&ctx, CGPoint(x: c.x + rx, y: c.y), 4)
                dot(&ctx, CGPoint(x: c.x, y: c.y - ry), 4)
            }
        case .linear:
            let s = view(shape.start), e = view(shape.end)
            let dx = e.x - s.x, dy = e.y - s.y
            let len = max(hypot(dx, dy), 1)
            let px = -dy / len * 4000, py = dx / len * 4000
            for (p, solid) in [(s, true), (e, false), (CGPoint(x: (s.x + e.x) / 2, y: (s.y + e.y) / 2), false)] {
                var path = Path()
                path.move(to: CGPoint(x: p.x - px, y: p.y - py))
                path.addLine(to: CGPoint(x: p.x + px, y: p.y + py))
                ctx.stroke(path, with: .color(white.opacity(solid ? 1 : 0.55)), style: StrokeStyle(lineWidth: 1, dash: solid ? [] : [5, 4]))
            }
            if active {
                dot(&ctx, s, 5)
                dot(&ctx, e, 4)
            } else {
                ctx.fill(Path(ellipseIn: CGRect(x: s.x - 3, y: s.y - 3, width: 6, height: 6)), with: .color(white))
            }
        }
    }

    private func dot(_ ctx: inout GraphicsContext, _ p: CGPoint, _ r: CGFloat) {
        let rect = CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2)
        ctx.fill(Path(ellipseIn: rect), with: .color(.white))
        ctx.stroke(Path(ellipseIn: rect), with: .color(.black.opacity(0.4)), lineWidth: 1)
    }

    // MARK: Interaction

    private func edit(_ shapeID: UUID, _ change: @escaping (inout MaskShape) -> Void) {
        store.editMask(mask.id) { $0.editShape(shapeID, change) }
    }

    private func changed(_ g: DragGesture.Value) {
        hover = g.location
        // A new start location means a new gesture, even if the last one never reported its end.
        if drag == nil || dragStart != g.startLocation {
            dragStart = g.startLocation
            store.maskInteracting = true
            let picked = pick(g.startLocation, shift: NSEvent.modifierFlags.contains(.shift))
            if case .newShape = picked {
                // addShape records its own undo step.
            } else {
                store.checkpoint()
            }
            drag = picked
            if drag == .paint {
                let option = NSEvent.modifierFlags.contains(.option)
                let erase = mask.kind == .brush ? (store.brushErase || option) : ((store.refineMode == .subtract) != option)
                let stroke = BrushStroke(points: [norm(g.startLocation)], radius: store.brushSize, feather: store.brushFeather,
                                         flow: store.brushFlow, erase: erase)
                store.editMask(mask.id) { $0.strokes.append(stroke) }
                return
            }
        }
        let p = norm(g.location)
        let s = norm(g.startLocation)
        let moved = hypot(g.translation.width, g.translation.height) > 4
        switch drag {
        case .center(let id): edit(id) { $0.center = p }
        case .radiusX(let id): edit(id) { $0.radiusX = max(0.01, abs(p.x - $0.center.x)) }
        case .radiusY(let id): edit(id) { $0.radiusY = max(0.01, abs(p.y - $0.center.y)) }
        case .start(let id): edit(id) { $0.start = p }
        case .end(let id): edit(id) { $0.end = p }
        case .redefine(let id), .newShape(let id):
            guard moved else { break }
            edit(id) { shape in
                if shape.kind == .linear {
                    shape.start = s; shape.end = p
                } else {
                    shape.center = s
                    shape.radiusX = max(0.01, abs(p.x - s.x)); shape.radiusY = max(0.01, abs(p.y - s.y))
                }
            }
        case .pickSubject, nil:
            break
        case .paint:
            addPaintPoint(p, force: false)
        }
    }

    /// Adds a point to the stroke being painted, skipping ones too close to the last to change
    /// anything (dabs are spaced 0.2 × radius apart). Keeps strokes, history and sidecars small.
    private func addPaintPoint(_ p: NormPoint, force: Bool) {
        guard let stroke = store.activeMask?.strokes.last, let last = stroke.points.last else { return }
        let dx = (p.x - last.x) * imageRect.width, dy = (p.y - last.y) * imageRect.height
        let d = hypot(dx, dy)
        guard d > 0, force || d >= stroke.radius * longEdge * 0.1 else { return }
        store.editMask(mask.id) { m in
            guard !m.strokes.isEmpty else { return }
            m.strokes[m.strokes.count - 1].points.append(p)
        }
    }

    private func endDrag() {
        // End the stroke exactly where the pointer stopped.
        if drag == .paint, let hover { addPaintPoint(norm(hover), force: true) }
        if drag == .pickSubject, let start = dragStart, let hover, hypot(hover.x - start.x, hover.y - start.y) < 5 {
            store.toggleSubject(at: norm(start))
        }
        drag = nil
        dragStart = nil
        store.maskInteracting = false
    }

    private func pick(_ loc: CGPoint, shift: Bool) -> Drag? {
        if painting { return .paint }
        let near: (CGPoint) -> Bool = { hypot($0.x - loc.x, $0.y - loc.y) < 14 }

        // ⇧-drag: start a new shape (same kind as the one being edited, else linear).
        if shift {
            let kind = activeShape?.kind ?? .linear
            let start = norm(loc)
            if let id = store.addShape(kind, configure: { shape in
                shape.start = start; shape.end = start
                shape.center = start; shape.radiusX = 0.01; shape.radiusY = 0.01
            }) {
                return .newShape(id)
            }
        }

        // Handles: the active shape first, then any other shape (which also selects it).
        let ordered = (activeShape.map { [$0] } ?? []) + allShapes.filter { $0.id != activeShape?.id }
        for shape in ordered {
            var hit: Drag?
            switch shape.kind {
            case .radial:
                let c = view(shape.center)
                if near(CGPoint(x: c.x + shape.radiusX * imageRect.width, y: c.y)) { hit = .radiusX(shape.id) }
                else if near(CGPoint(x: c.x, y: c.y - shape.radiusY * imageRect.height)) { hit = .radiusY(shape.id) }
                else if near(c) { hit = .center(shape.id) }
            case .linear:
                if near(view(shape.start)) { hit = .start(shape.id) }
                else if near(view(shape.end)) { hit = .end(shape.id) }
            }
            if let hit {
                store.activeShapeID = shape.id == mask.id ? nil : shape.id
                return hit
            }
        }

        if mask.kind.picksDetections && store.activeShapeID == nil { return .pickSubject }
        guard let active = activeShape else { return nil }
        // Empty space: a linear is redrawn from here; a radial moves here.
        return active.kind == .linear ? .redefine(active.id) : .center(active.id)
    }
}

// MARK: - Filmstrip

struct Filmstrip: View {
    @Environment(LibraryStore.self) private var store

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 6) {
                    ForEach(store.visiblePhotos) { photo in
                        FilmstripCell(photo: photo, isCurrent: photo.url == store.currentID,
                                      isSelected: store.selection.count > 1 && store.selection.contains(photo.url))
                            .id(photo.url)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
            }
            .onChange(of: store.currentID) { _, id in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(id, anchor: .center) }
            }
            .onAppear { proxy.scrollTo(store.currentID, anchor: .center) }
        }
        .background(Theme.panel)
    }
}

/// Its own view so a cell's edits re-render only that cell, not the whole strip.
/// ⇧-click selects a range and ⌘-click adds or removes a photo, as in the grid.
private struct FilmstripCell: View {
    @Environment(LibraryStore.self) private var store
    let photo: Photo
    let isCurrent: Bool
    let isSelected: Bool

    var body: some View {
        ThumbnailView(photo: photo, maxSize: 150)
            .frame(width: 96, height: 64)
            .opacity(photo.flag == .reject ? 0.35 : 1)
            .overlay(
                RoundedRectangle(cornerRadius: 4)
                    .stroke(isCurrent ? Theme.accent : isSelected ? Theme.accent.opacity(0.45) : .clear, lineWidth: 2)
            )
            .overlay(alignment: .bottomLeading) { StarsBadge(rating: photo.rating, size: 7) }
            .overlay(alignment: .topTrailing) {
                if !photo.adjustments.isDefault { EditedBadge(compact: true).padding(3) }
            }
            .overlay(alignment: .topLeading) {
                if photo.isCopy {
                    Text("\(photo.copy)")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 3)
                        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 3))
                        .padding(3)
                        .help("Copy \(photo.copy)")
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                let flags = NSEvent.modifierFlags
                store.select(photo, extend: flags.contains(.shift), toggle: flags.contains(.command))
            }
    }
}

/// Crosshair over the photo; a click reports the spot (normalized, top-left origin).
private struct WhitePicker: View {
    let imageRect: CGRect
    let onPick: (NormPoint) -> Void

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.crosshair.set() } else { NSCursor.arrow.set() }
            }
            .onTapGesture(coordinateSpace: .local) { loc in
                guard imageRect.contains(loc) else { return }
                NSCursor.arrow.set()
                onPick(NormPoint(x: Double((loc.x - imageRect.minX) / imageRect.width),
                                 y: Double((loc.y - imageRect.minY) / imageRect.height)))
            }
    }
}

// MARK: - Spot removal

/// Spot removal: click to remove a spot (the source is picked automatically), drag a spot or its
/// source to move it, ⌥-click a spot to delete it. In uncropped image space, like masks.
private struct SpotOverlay: View {
    @Environment(LibraryStore.self) private var store
    let spots: [Spot]
    let imageRect: CGRect
    /// Picks a source for a new spot (center, radius) → source.
    let findSource: (NormPoint, Double) -> NormPoint

    private enum Drag: Equatable { case center(UUID), source(UUID), new }
    @State private var drag: Drag?
    @State private var dragStart: CGPoint?
    @State private var grabOffset: CGSize = .zero
    @State private var hover: CGPoint?

    private var longEdge: CGFloat { max(imageRect.width, imageRect.height) }

    private func view(_ p: NormPoint) -> CGPoint {
        CGPoint(x: imageRect.minX + p.x * imageRect.width, y: imageRect.minY + p.y * imageRect.height)
    }

    private func norm(_ p: CGPoint) -> NormPoint {
        NormPoint(x: Double((p.x - imageRect.minX) / imageRect.width), y: Double((p.y - imageRect.minY) / imageRect.height))
    }

    var body: some View {
        ZStack {
            Canvas { ctx, _ in
                for spot in spots {
                    let active = spot.id == store.activeSpotID
                    let r = spot.radius * longEdge
                    let c = view(spot.center), s = view(spot.source)
                    let white = Color.white.opacity(active ? 0.95 : 0.55)
                    ctx.stroke(Path(ellipseIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)),
                               with: .color(active ? Theme.accent : white), lineWidth: active ? 1.6 : 1.1)
                    if active {
                        ctx.stroke(Path(ellipseIn: CGRect(x: s.x - r, y: s.y - r, width: r * 2, height: r * 2)),
                                   with: .color(white), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
                        let d = hypot(c.x - s.x, c.y - s.y)
                        if d > r * 2 {
                            var line = Path()
                            line.move(to: CGPoint(x: s.x + (c.x - s.x) / d * r, y: s.y + (c.y - s.y) / d * r))
                            line.addLine(to: CGPoint(x: c.x - (c.x - s.x) / d * r, y: c.y - (c.y - s.y) / d * r))
                            ctx.stroke(line, with: .color(white.opacity(0.6)), style: StrokeStyle(lineWidth: 1, dash: [2, 3]))
                        }
                    }
                }
                if drag == nil, let hover {
                    let r = store.spotSize * longEdge
                    ctx.stroke(Path(ellipseIn: CGRect(x: hover.x - r, y: hover.y - r, width: r * 2, height: r * 2)),
                               with: .color(.white.opacity(0.7)), lineWidth: 1)
                }
            }
            .allowsHitTesting(false)
            Color.clear
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged(changed)
                    .onEnded(ended))
                .onContinuousHover { phase in
                    if case .active(let p) = phase { hover = p } else { hover = nil }
                }
        }
    }

    /// The spot (or its source, for the selected spot) under a point.
    private func hit(_ loc: CGPoint) -> Drag? {
        if let active = store.activeSpot {
            let r = active.radius * longEdge
            if hypot(view(active.center).x - loc.x, view(active.center).y - loc.y) <= max(r, 6) { return .center(active.id) }
            if hypot(view(active.source).x - loc.x, view(active.source).y - loc.y) <= max(r, 6) { return .source(active.id) }
        }
        for spot in spots.reversed() {
            let c = view(spot.center)
            if hypot(c.x - loc.x, c.y - loc.y) <= max(spot.radius * longEdge, 6) { return .center(spot.id) }
        }
        return nil
    }

    private func changed(_ g: DragGesture.Value) {
        hover = g.location
        if drag == nil || dragStart != g.startLocation {
            dragStart = g.startLocation
            let picked = hit(g.startLocation)
            if case .center(let id) = picked, NSEvent.modifierFlags.contains(.option) {
                store.deleteSpot(id)
                drag = .new  // swallow the rest of this click
                return
            }
            switch picked {
            case .center(let id), .source(let id):
                store.activeSpotID = id
                store.checkpoint()
                let spot = spots.first { $0.id == id }
                let anchor = picked == .center(id) ? spot?.center : spot?.source
                if let anchor {
                    let v = view(anchor)
                    grabOffset = CGSize(width: v.x - g.startLocation.x, height: v.y - g.startLocation.y)
                }
            default:
                break
            }
            drag = picked ?? .new
        }
        let p = norm(CGPoint(x: g.location.x + grabOffset.width, y: g.location.y + grabOffset.height))
        switch drag {
        case .center(let id): store.editSpot(id) { $0.center = p }
        case .source(let id): store.editSpot(id) { $0.source = p }
        case .new, nil: break
        }
    }

    private func ended(_ g: DragGesture.Value) {
        defer { drag = nil; dragStart = nil; grabOffset = .zero }
        // A click on empty photo adds a spot (not when it deleted one, or was a drag).
        guard drag == .new, !NSEvent.modifierFlags.contains(.option),
              hypot(g.translation.width, g.translation.height) < 5, imageRect.contains(g.startLocation) else {
            if drag == .new, !NSEvent.modifierFlags.contains(.option), !imageRect.contains(g.startLocation) { store.activeSpotID = nil }
            return
        }
        let center = norm(g.startLocation)
        store.addSpot(center: center, source: findSource(center, store.spotSize))
    }
}

// MARK: - Target adjust

/// Drag up or down on the photo to bend the current hue curve at the color under the pointer.
private struct TargetAdjustOverlay: View {
    @Environment(LibraryStore.self) private var store
    let imageRect: CGRect
    /// The color (display RGB) at a point, before hue curves.
    let sample: (NormPoint) -> SIMD3<Float>?

    @State private var target: (hue: Double, startY: Double)?
    @State private var dragStart: CGPoint?

    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active = phase { NSCursor.resizeUpDown.set() } else { NSCursor.arrow.set() }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { g in
                    if dragStart != g.startLocation {
                        dragStart = g.startLocation
                        target = nil
                        guard imageRect.contains(g.startLocation) else { return }
                        let p = NormPoint(x: Double((g.startLocation.x - imageRect.minX) / imageRect.width),
                                          y: Double((g.startLocation.y - imageRect.minY) / imageRect.height))
                        guard let c = sample(p) else { return }
                        let (h, s, _) = ColorLUT.rgbToHSL(c.x, c.y, c.z)
                        // Gray has no hue to adjust.
                        guard s > 0.04 else { store.showHint("That spot is too gray to adjust by color"); return }
                        let points = store.current?.adjustments.hueCurves[keyPath: store.hueCurveChannel.keyPath] ?? []
                        target = (Double(h), PeriodicCurve(points: points).evaluate(Double(h) / 360))
                        store.checkpoint()
                    }
                    guard let t = target else { return }
                    let y = t.startY - Double(g.translation.height) / 250
                    store.setHueCurve(at: t.hue, to: y)
                }
                .onEnded { _ in target = nil; dragStart = nil })
    }
}
