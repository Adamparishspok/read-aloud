#!/bin/zsh
# Writes appcast.xml, and patches from older versions, for the zips in folder $1.
# $2 is the web address the files will be served from. The rest goes to generate_appcast.
set -euo pipefail
DIR="$1"; PREFIX="$2"; shift 2
"$("$(dirname "$0")/sparkle.sh")/bin/generate_appcast" "$@" --download-url-prefix "$PREFIX" "$DIR"
# Patches are named after the app, with a space, which GitHub would change. The signature covers what is
# in a patch, not its name.
for f in "$DIR"/Read\ Aloud*.delta(N); do mv "$f" "$DIR/Read-Aloud-${${f:t}#Read Aloud}"; done
sed -i '' 's/Read%20Aloud\([0-9]\)/Read-Aloud-\1/g' "$DIR/appcast.xml"
