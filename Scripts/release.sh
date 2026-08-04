#!/usr/bin/env bash
# Build release artifacts (unsigned). Does not create a GitHub Release or push.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export PATH="/opt/homebrew/opt/swift/bin:$PATH"
DIST="$ROOT/dist"
rm -rf "$DIST"
mkdir -p "$DIST"

cd "$ROOT"
swift build -c release

cp -f .build/release/stitcher "$DIST/stitcher"
cp -f .build/release/validate "$DIST/validate" 2>/dev/null || true
cp -f .build/release/StitcherDroplet "$DIST/StitcherDroplet" 2>/dev/null || true
cp -f .build/release/TrackerApp "$DIST/TrackerApp" 2>/dev/null || true

# Minimal .app wrappers for GUI tools
wrap_app() {
  local bin="$1" name="$2"
  local app="$DIST/${name}.app"
  mkdir -p "$app/Contents/MacOS"
  cp "$DIST/$bin" "$app/Contents/MacOS/$name"
  cat > "$app/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>${name}</string>
  <key>CFBundleIdentifier</key><string>com.gopro360kit.${name}</string>
  <key>CFBundleName</key><string>${name}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeExtensions</key><array><string>360</string></array>
      <key>CFBundleTypeName</key><string>GoPro MAX 360</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Owner</string>
    </dict>
  </array>
</dict>
</plist>
EOF
}

wrap_app StitcherDroplet StitcherDroplet
wrap_app TrackerApp TrackerApp

(
  cd "$DIST"
  zip -r "GoPro360Kit-unsigned.zip" stitcher StitcherDroplet.app TrackerApp.app
)

echo "Artifacts in $DIST"
echo "Note: unsigned apps need right-click → Open on first launch (Gatekeeper)."
ls -la "$DIST"
