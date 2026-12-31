#!/bin/zsh
# Builds "Read Aloud.app" into the folder given as $1. build.sh and release.sh call this.
#   FEED_URL     where the app looks for updates; left out, the app never looks (local builds)
#   PUBLIC_KEY   the key updates are checked against; needed with FEED_URL
#   SIGN_ID      signing identity; left out, the build is signed for this Mac only
#   VERSION, BUNDLE_ID, EXTRA_PLIST   for test builds
set -euo pipefail
cd "$(dirname "$0")/.."
OUT="$1/Read Aloud.app"
VERSION="${VERSION:-$(cat VERSION)}"
BUNDLE_ID="${BUNDLE_ID:-local.readaloud.app}"
SIGN_ID="${SIGN_ID:--}"
EXTRA_PLIST="${EXTRA_PLIST:-}"
SPARKLE="$(scripts/sparkle.sh)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

UPDATES=""
if [[ -n "${FEED_URL:-}" ]]; then
  UPDATES="  <key>SUFeedURL</key><string>$FEED_URL</string>
  <key>SUPublicEDKey</key><string>${PUBLIC_KEY:?PUBLIC_KEY is needed with FEED_URL}</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAutomaticallyUpdate</key><true/>"
fi

# Draws the icon at every size, while the app compiles.
make_icon() {
  swift app/make_icon.swift "$TMP/icon.png"
  mkdir "$TMP/AppIcon.iconset"
  for s in 16 32 128 256 512; do
    sips -z $s $s "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}.png" >/dev/null
    sips -z $((s*2)) $((s*2)) "$TMP/icon.png" --out "$TMP/AppIcon.iconset/icon_${s}x${s}@2x.png" >/dev/null
  done
  iconutil -c icns "$TMP/AppIcon.iconset" -o "$OUT/Contents/Resources/AppIcon.icns"
}

rm -rf "$OUT"
mkdir -p "$OUT/Contents/MacOS" "$OUT/Contents/Resources" "$OUT/Contents/Frameworks"
make_icon & ICON=$!
swiftc -O -target arm64-apple-macos13.3 -F "$SPARKLE" -framework Sparkle \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks app/main.swift -o "$OUT/Contents/MacOS/Read Aloud"
wait $ICON
cp server.py index.html portraits.jpg LICENSE "$OUT/Contents/Resources/"
cp "$SPARKLE/LICENSE" "$OUT/Contents/Resources/Sparkle-LICENSE"

# Sparkle, less what this app has no use for: headers, Intel code, and the helpers for sandboxed apps.
FW="$OUT/Contents/Frameworks/Sparkle.framework"
ditto --arch arm64 "$SPARKLE/Sparkle.framework" "$FW"
for part in Headers PrivateHeaders Modules XPCServices; do rm -rf "$FW/$part" "$FW/Versions/B/$part"; done

cat > "$OUT/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Read Aloud</string>
  <key>CFBundleDisplayName</key><string>Read Aloud</string>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleExecutable</key><string>Read Aloud</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>13.3</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key><dict><key>NSAllowsLocalNetworking</key><true/></dict>
  <key>NSServices</key><array><dict>
    <key>NSMenuItem</key><dict><key>default</key><string>Read Aloud</string></dict>
    <key>NSMessage</key><string>readSelectionService</string>
    <key>NSPortName</key><string>Read Aloud</string>
    <key>NSRequiredContext</key><dict/>
    <key>NSSendTypes</key><array><string>public.utf8-plain-text</string><string>NSStringPboardType</string></array>
  </dict></array>
  <key>CFBundleDocumentTypes</key><array>
    <dict>
      <key>CFBundleTypeName</key><string>Text or PDF document</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>LSItemContentTypes</key><array><string>public.plain-text</string><string>net.daringfireball.markdown</string><string>com.adobe.pdf</string></array>
    </dict>
    <dict>
      <key>CFBundleTypeName</key><string>Markdown document</string>
      <key>CFBundleTypeRole</key><string>Viewer</string>
      <key>LSHandlerRank</key><string>Alternate</string>
      <key>CFBundleTypeExtensions</key><array><string>md</string><string>markdown</string></array>
    </dict>
  </array>
$UPDATES
$EXTRA_PLIST
</dict></plist>
PLIST
plutil -lint -s "$OUT/Contents/Info.plist"

# Inner code first, then the app.
SIGN=(codesign --force --sign "$SIGN_ID")
if [[ "$SIGN_ID" != "-" ]]; then SIGN+=(--options runtime --timestamp); fi
"${SIGN[@]}" "$FW/Versions/B/Autoupdate"
"${SIGN[@]}" "$FW/Versions/B/Updater.app"
"${SIGN[@]}" "$FW"
"${SIGN[@]}" "$OUT"
codesign --verify --deep --strict "$OUT"
