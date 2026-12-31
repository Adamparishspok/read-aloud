#!/bin/zsh
# Builds "Read Aloud.app" from this folder and puts it in /Applications. Run again after a change.
# This local copy never updates itself. scripts/release.sh makes the one people download.
set -euo pipefail
cd "$(dirname "$0")"
APP="/Applications/Read Aloud.app"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
scripts/bundle.sh "$TMP"
osascript -e 'quit app "Read Aloud"' >/dev/null 2>&1 || true
rm -rf "$APP"
mv "$TMP/Read Aloud.app" "$APP"
/System/Library/CoreServices/pbs -update || true  # refresh the Services menu
echo "Built $APP"
