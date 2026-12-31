#!/bin/zsh
# Checks that the app updates itself from a patch, not a full download. Builds two versions,
# serves the newer one from this Mac, opens the older one, quits it, and looks at what it became.
# Uses its own app name, port, folder and a throwaway key, so an installed Read Aloud is left alone.
set -euo pipefail
cd "$(dirname "$0")/.."
scripts/sparkle.sh >/dev/null
T="$(mktemp -d)"
ID="local.readaloud.updatetest"
PORT=4787
FEED_PORT=4788
APP="$T/installed/Read Aloud.app"
version() { plutil -extract CFBundleVersion raw -o - "$APP/Contents/Info.plist"; }
cleanup() {
  osascript -e "tell application id \"$ID\" to quit" >/dev/null 2>&1 || true
  [[ -n "${WEB:-}" ]] && kill $WEB 2>/dev/null || true
  defaults delete "$ID" >/dev/null 2>&1 || true
  rm -rf "$T" "$HOME/Library/Caches/$ID" "$HOME/Library/WebKit/$ID" "$HOME/Library/HTTPStorages/$ID"
}
trap cleanup EXIT

# A throwaway signing key: the last 32 bytes of each DER file are the raw key.
openssl genpkey -algorithm ed25519 -outform DER -out "$T/key.der"
openssl pkey -inform DER -in "$T/key.der" -pubout -outform DER -out "$T/pub.der"
tail -c 32 "$T/key.der" | base64 > "$T/key"
export PUBLIC_KEY="$(tail -c 32 "$T/pub.der" | base64)" BUNDLE_ID="$ID" FEED_URL="http://127.0.0.1:$FEED_PORT/appcast.xml"
export EXTRA_PLIST="<key>LSEnvironment</key><dict>
  <key>READ_ALOUD_PORT</key><string>$PORT</string><key>READ_ALOUD_DATA</key><string>$T/data</string>
  <key>VOICESTUDIO_URL</key><string>http://127.0.0.1:1</string><key>VOICESTUDIO_CLI</key><string>/usr/bin/false</string></dict>"

mkdir -p "$T/new-source" "$T/old" "$T/new" "$T/feed" "$T/installed"
cp -R app scripts server.py index.html portraits.jpg LICENSE VERSION .sparkle "$T/new-source/"
echo "<!-- the new version -->" >> "$T/new-source/index.html"
VERSION=0.0.1 scripts/bundle.sh "$T/old" 2>/dev/null & A=$!
VERSION=0.0.2 "$T/new-source/scripts/bundle.sh" "$T/new" 2>/dev/null & B=$!
wait $A; wait $B
ditto -c -k --keepParent "$T/old/Read Aloud.app" "$T/feed/Read-Aloud-0.0.1.zip"
ditto -c -k --keepParent "$T/new/Read Aloud.app" "$T/feed/Read-Aloud-0.0.2.zip"
scripts/feed.sh "$T/feed" "http://127.0.0.1:$FEED_PORT/" --ed-key-file "$T/key"
python3 -u -m http.server $FEED_PORT --bind 127.0.0.1 -d "$T/feed" >"$T/web.log" 2>&1 & WEB=$!

ditto "$T/old/Read Aloud.app" "$APP"
open -g "$APP"
for i in {1..60}; do grep -q '\.delta' "$T/web.log" && break; sleep 0.5; done
sleep 4   # time to unpack and check the patch
echo "Before: $(version)"
osascript -e "tell application id \"$ID\" to quit"
for i in {1..40}; do [[ "$(version 2>/dev/null)" == 0.0.2 ]] && break; sleep 0.5; done
echo "After:  $(version)"
echo "Fetched:"; grep GET "$T/web.log" | sed 's/.*"GET \([^ ]*\).*/  \1/'
ls -l "$T/feed" | awk '/zip|delta/ {print "  " $5, $NF}'
[[ "$(version)" == 0.0.2 ]] || { echo "FAILED: it did not update" >&2; exit 1; }
grep -q 'the new version' "$APP/Contents/Resources/index.html" || { echo "FAILED: the files are old" >&2; exit 1; }
! grep -q 'GET .*\.zip' "$T/web.log" || { echo "FAILED: it downloaded the full app" >&2; exit 1; }
codesign --verify --deep --strict "$APP"
echo "Passed: updated from the patch alone"
