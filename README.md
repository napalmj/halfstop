# Halfstop

A fast, native photo editor and library for macOS, built with SwiftUI, Core Image and Metal.

Halfstop is a non-destructive editor aimed at responsive sliders, an
uncluttered interface and quick imports. Your photos are never modified or copied: Halfstop works on
them where they are and stores edits as small sidecar files next to them. The only time Halfstop
touches a photo file's name is the optional rename on import, which is off by default and revertible.

> **Status:** early (v0.1). It is usable day to day, but expect rough edges and changing file
> formats. Keep backups of photos you care about, as you would with any editor.

## Features

- **Import in place.** Add folders (optionally with subfolders) without copying anything. Skip
  duplicates by content, apply a preset, rename files with a pattern (revertible) and file the
  import into a collection. Imported folders are watched for new files, and moved folders can be
  relocated.
- **Library.** Sidebar with All photos, Last import, Folders and manual Collections. Thumbnail grid,
  star ratings, pick/reject flags, filters, multi-select and drag to collections.
- **Quick and Detailed editing.** Quick has the everyday sliders. Detailed adds full light and color,
  texture, clarity and dehaze, color grading wheels, tone curves (point curves for RGB, red, green and
  blue, plus region sliders), HSL with hue curves and a target-adjust tool, detail, grain and lens
  corrections.
- **Spot removal.** Click a dust spot or blemish; Halfstop picks a clean patch nearby and blends it in.
- **One-click auto.** ✦ Auto sets white balance, tone, whites and blacks, and vibrance in one undoable
  step. It reads the scene (well-exposed, low-key, high-key, night) and finds faces on your Mac to
  protect skin tones. Tone and WB do just those, and Auto straighten levels a tilted horizon.
- **Learns your style.** With Learn from my edits (on by default), ✦ Auto adapts to how you finish
  similar photos once you have edited 20, from your own edits only and entirely on your Mac.
- **Themes.** One-click looks (Cinematic, Golden hour, Vintage, Film, Moody, Bright and airy,
  Black and white) that read each photo first: where the light comes from, the faces and how bright
  the scene is. Each places its own glow and shade to suit the photo, then sets color and tone, with
  an Amount slider. Switching themes replaces the last one; taking one off keeps your own changes.
- **Command-line tool.** `halfstop info`, `set`, `masks`, `theme`, `auto`, `straighten`, `undo` and `render` read
  and edit photos from Terminal, so an AI agent with a shell, such as Claude Code, can edit with you.
  Every change is an undoable step, and the open app shows it right away. See
  [Editing from the command line](docs/USER-GUIDE.md#editing-from-the-command-line--with-an-ai-agent).
- **Masks.** Brush, linear, radial, subject (Apple Vision), sky and teeth masks, each with its own sliders.
  Combine several gradients (add, subtract, intersect), pick individual subjects, grow, shrink and
  soften automatic masks, refine any mask with brush strokes, and limit it to a brightness range or a
  picked color. **Whiten teeth** in the Quick panel takes the yellow out of smiles with one slider.
- **Crop and straighten** with aspect presets.
- **Edit history.** Every edit is a named step you can return to, plus named snapshots. Saved per photo.
- **Virtual copies.** Duplicate a photo (⌘D) to keep several versions with their own edits, without copying the file.
- **Presets, copy/paste settings, undo/redo.**
- **Export** to JPEG, HEIC or 16-bit TIFF.
- **RAW support** through Core Image: whatever macOS can decode (DNG, CR2/CR3, NEF, ARW, RAF, ORF and more).
  JPEG, PNG, HEIC, TIFF, WebP and AVIF are supported too.
- **Safe deleting.** Photos are moved to the macOS Trash, never erased.

## Requirements

- macOS 14 (Sonoma) or later. Apple Silicon is recommended for editing large RAW files.
- To build from source: the Swift 6 toolchain. Xcode 16 or later, or just the Xcode command line
  tools (`xcode-select --install`), is enough. Full Xcode is not required.

## Install

Halfstop is distributed as source. Build it yourself in a minute:

```bash
git clone https://github.com/napalmj/halfstop.git halfstop
cd halfstop
./scripts/bundle.sh
```

This builds a release binary and wraps it in `build/Halfstop.app`. Run it with:

```bash
open build/Halfstop.app
```

To keep it, drag `build/Halfstop.app` into `/Applications`.

After that, Halfstop updates itself from the folder you built it in. When the branch you built has
new commits, an **Update ready** chip appears in the top bar: **Update and Restart** pulls them
(fast-forward only, so your own commits and changes are never merged or lost), rebuilds, and
restarts into the new version. **Settings ▸ Versions** shows which commit you're running, rebuilds
on demand, and keeps your last five builds so you can roll back without building.

The app is ad-hoc signed, not notarized. An app you build yourself opens normally. If you copy the
`.app` to another Mac and macOS refuses to open it, right-click it, choose **Open**, then confirm.

A debug build (faster to compile, much slower to run) is available with `./scripts/bundle.sh debug`.

### The `halfstop` command (optional)

The same app is also a command-line tool. To use it from Terminal, link it into a folder on your
`PATH` (no administrator rights needed; Settings ▸ Command-line tool shows this line with the app's
actual location and a Copy button):

```bash
mkdir -p ~/.local/bin && ln -sf /Applications/Halfstop.app/Contents/MacOS/Halfstop ~/.local/bin/halfstop
halfstop --help
```

If `halfstop` isn't found, add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc` and open a new
Terminal window. Edits go to Halfstop's sidecar files, never to the photos, and can be undone in the
app. See the [user guide](docs/USER-GUIDE.md#editing-from-the-command-line--with-an-ai-agent) for
using it with an AI agent such as Claude Code.

## Quick start

1. Open Halfstop and press **⌘I** (or drop a folder onto the window) to import a folder of photos.
2. Rate and flag in the library with **1–5**, **P** (pick) and **X** (reject). Arrow keys move around.
3. Press **E** or **Return** to edit a photo. Use the **Quick** tab, press **D** for **Detailed**.
4. Press **\\** to compare before and after. Press **C** for crop, **O** to show a mask overlay.
5. Press **⇧⌘E** to export. Edits save automatically (**⌘S** saves immediately).

Press **⌘?** (Help ▸ Halfstop Help) for a searchable list of every shortcut. More detail is in the
[user guide](docs/USER-GUIDE.md).

## Keyboard shortcuts

| Key | Action |
| --- | --- |
| ← → (↑ ↓ in grid) | Previous / next photo |
| 0–5 | Rate |
| P / X / U | Pick / reject / unflag |
| ⇧ + rating or flag key | Rate or flag, then go to the next photo (Photo ▸ Auto Advance makes it the default) |
| G / E | Library / edit |
| C or R | Crop |
| \\ | Before / after |
| D | Toggle Quick / Detailed |
| J | Show clipping (red = blown, blue = crushed) |
| W | Pick white balance from a neutral spot |
| Q | Remove spots (⌥-click or Delete removes one; [ ] size) |
| T | Target adjust: drag up or down on a color to bend the hue curve |
| ↑ ↓ over a slider | Nudge it (⇧ = bigger steps); click its value to type one |
| O | Mask overlay |
| [ ] | Brush size (⌥ while painting erases), or spot size while removing spots |
| Esc | Leave a tool (crop, spots, target adjust, mask) / back to library |
| ⌘Z / ⇧⌘Z | Undo / redo |
| ⇧⌘C / ⇧⌘V | Copy / paste settings |
| ⌥⇧⌘V | Paste only selected settings |
| ⇧⌘E | Export |
| ⌘I | Import photos |
| B | Add selection to the target collection |
| Delete | In a collection: remove from it. Elsewhere in the grid: move to Trash (asks first) |
| ⌘⌫ | Move selected photos to Trash (asks first) |
| ⇧⌘S | Show / hide the sidebar (library) or history (editor) |
| ⌘S | Save now |
| ⌘, | Settings (Learn from my edits, command-line tool) |

## Where your data lives

| What | Where |
| --- | --- |
| Your photos | Wherever they already are. Halfstop never copies them or changes their contents (export writes new files). |
| Edits, ratings, flags, history | `<photo folder>/.halfstop/<filename>.json` plus `<filename>.history.json`, small JSON sidecars per photo |
| Library index (folders, collections, what ✦ Auto learned from your edits) | `~/Library/Application Support/Halfstop/catalog.json` |
| Presets | `~/Library/Application Support/Halfstop/presets.json` |
| Thumbnail cache | `~/Library/Caches/Halfstop/Thumbnails` (safe to delete; kept under 1 GB) |

To back up your work, back up your photo folders (hidden `.halfstop` folders included) and the
`Halfstop` folder in Application Support.

**Privacy.** Nothing is uploaded anywhere: Halfstop makes no network requests to outside services.
Face detection and "Learn from my edits" run on your Mac. The `halfstop` command-line tool only
reads and writes local files: your photos (read only) and Halfstop's own edit files.

## Development

The project is a Swift package with a single executable target and no third-party dependencies.

```bash
swift build                 # debug build
./scripts/bundle.sh         # release build wrapped in build/Halfstop.app
```

Halfstop has built-in command line checks, run through the built app bundle:

```bash
# Pipeline and library assertions. Prints EVERYTHING PASSED and exits 0 on success.
build/Halfstop.app/Contents/MacOS/Halfstop --selftest /tmp/halfstop-test

# Write synthetic sample photos to try the app with.
build/Halfstop.app/Contents/MacOS/Halfstop --make-samples /tmp/halfstop-samples

# Time a live-preview frame while a control is dragged.
build/Halfstop.app/Contents/MacOS/Halfstop --bench /tmp/halfstop-bench [--file photo.jpg]

# Capture window snapshots of the main UI states against a throwaway catalog.
build/Halfstop.app/Contents/MacOS/Halfstop --snapshot /tmp/halfstop-snap --catalog /tmp/snap-catalog.json --samples /tmp/halfstop-samples
```

See [ARCHITECTURE.md](docs/ARCHITECTURE.md) for how the code is organized and
[CONTRIBUTING.md](CONTRIBUTING.md) for how to send changes.

## Contributing

Bug reports, ideas and pull requests are welcome. Please read [CONTRIBUTING.md](CONTRIBUTING.md)
first, and note the [Code of Conduct](CODE_OF_CONDUCT.md). Security issues: see
[SECURITY.md](SECURITY.md).

## License

Halfstop is released under the [MIT License](LICENSE).
