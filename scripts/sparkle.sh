#!/bin/zsh
# Downloads Sparkle, the updater, once, checks it, and prints where it is.
set -euo pipefail
VERSION=2.11.2
SHA=5bf1bedbee125ed4de7fa2499969976ba5bd8e2a5bd0c2e3a6ad8757178ac528
DIR="$(cd "$(dirname "$0")/.." && pwd)/.sparkle/$VERSION"
if [[ ! -d "$DIR" ]]; then
  TMP="$(mktemp -d)"
  trap 'rm -rf "$TMP"' EXIT
  curl -fsSL -o "$TMP/sparkle.tar.xz" "https://github.com/sparkle-project/Sparkle/releases/download/$VERSION/Sparkle-$VERSION.tar.xz"
  echo "$SHA  $TMP/sparkle.tar.xz" | shasum -a 256 -c - >&2
  mkdir -p "$TMP/out" "${DIR:h}"
  tar xf "$TMP/sparkle.tar.xz" -C "$TMP/out"
  mv "$TMP/out" "$DIR"
fi
echo "$DIR"
