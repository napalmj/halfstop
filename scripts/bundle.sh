#!/bin/zsh
# Builds Halfstop and wraps the binary into a proper macOS .app bundle.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${1:-release}"
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Halfstop"
APP="build/Halfstop.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Halfstop"
# App icon (regenerate with: swift scripts/make-icon.swift [aperture|wheel|landscape])
if [ -f Resources/AppIcon.icns ]; then cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"; fi
# What this build is and where it came from, for Settings ▸ Versions and in-app updates.
xml() { print -r -- "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }
SOURCE="$(xml "$PWD")"
COMMIT="$(git rev-parse HEAD 2>/dev/null || true)"
BRANCH="$(xml "$(git rev-parse --abbrev-ref HEAD 2>/dev/null || true)")"
DIRTY="false"; [ -n "$(git status --porcelain 2>/dev/null)" ] && DIRTY="true"
BUILT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>Halfstop</string>
  <key>CFBundleDisplayName</key><string>Halfstop</string>
  <key>CFBundleIdentifier</key><string>dev.halfstop.app</string>
  <key>CFBundleExecutable</key><string>Halfstop</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIconName</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
  <key>HalfstopSourcePath</key><string>$SOURCE</string>
  <key>HalfstopCommit</key><string>$COMMIT</string>
  <key>HalfstopBranch</key><string>$BRANCH</string>
  <key>HalfstopLocalChanges</key><$DIRTY/>
  <key>HalfstopBuiltAt</key><string>$BUILT</string>
</dict>
</plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "Built $APP"
