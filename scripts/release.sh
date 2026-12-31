#!/bin/zsh
# Publishes the version in VERSION: builds, signs, notarizes, makes small patches from the
# last few versions, and puts it all in a GitHub release. Installed copies then update themselves.
# Write what changed in notes/<version>.md first.
#   NOTARY_PROFILE   notarytool keychain profile (required)
#   DRY_RUN=1        stops before publishing; the files are left in dist/
set -euo pipefail
cd "$(dirname "$0")/.."
REPO="${REPO:-Adamparishspok/read-aloud}"
VERSION="$(cat VERSION)"
TAG="v$VERSION"
PROFILE="${NOTARY_PROFILE:?Set NOTARY_PROFILE to your notarytool keychain profile}"
KEY_ACCOUNT="${KEY_ACCOUNT:-read-aloud}"
NOTES="notes/$VERSION.md"
fail() { echo "release: $1" >&2; exit 1; }

[[ -f "$NOTES" ]] || fail "$NOTES is missing"
[[ -f scripts/update-key.pub ]] || fail "scripts/update-key.pub is missing. See Releasing in README.md"
if [[ -z "${DRY_RUN:-}" ]]; then
  [[ -z "$(git status --porcelain)" ]] || fail "commit your changes first"
  git fetch -q origin main
  [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || fail "push to main first"
  ! gh release view "$TAG" -R "$REPO" >/dev/null 2>&1 || fail "$TAG is already released"
fi
SIGN_ID="$(security find-identity -v -p codesigning | sed -n 's/.*"\(Developer ID Application:[^"]*\)".*/\1/p' | head -1)"
[[ -n "$SIGN_ID" ]] || fail "no Developer ID Application certificate"
SPARKLE="$(scripts/sparkle.sh)"
# The key in the app must match the one that signs updates, or nobody could update again.
PUBLIC_KEY="$(cat scripts/update-key.pub)"
[[ "$("$SPARKLE/bin/generate_keys" --account "$KEY_ACCOUNT" -p)" == "$PUBLIC_KEY" ]] || fail "the keychain's update key does not match scripts/update-key.pub"

rm -rf dist
mkdir -p dist/app dist/feed
# The last versions, to make patches from, and the feed that lists them.
for old in $(gh release list -R "$REPO" --exclude-drafts --exclude-pre-releases --limit 5 --json tagName --jq '.[].tagName'); do
  gh release download "$old" -R "$REPO" -D dist/feed -p "Read-Aloud-${old#v}.zip" &
done
wait
gh release download -R "$REPO" -D dist/feed -p appcast.xml 2>/dev/null || echo "First release: no earlier feed"

FEED_URL="https://github.com/$REPO/releases/latest/download/appcast.xml" PUBLIC_KEY="$PUBLIC_KEY" SIGN_ID="$SIGN_ID" scripts/bundle.sh dist/app
APP="dist/app/Read Aloud.app"
ditto -c -k --keepParent "$APP" dist/notarize.zip
xcrun notarytool submit dist/notarize.zip --keychain-profile "$PROFILE" --wait --output-format json > dist/notary.json
[[ "$(plutil -extract status raw -o - dist/notary.json)" == Accepted ]] || {
  xcrun notarytool log "$(plutil -extract id raw -o - dist/notary.json)" --keychain-profile "$PROFILE" >&2
  fail "Apple did not accept the build"
}
xcrun stapler staple "$APP"
spctl -a -vv -t exec "$APP"

ZIP="Read-Aloud-$VERSION.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "dist/feed/$ZIP"
cp "$NOTES" "dist/feed/Read-Aloud-$VERSION.md"
scripts/feed.sh dist/feed "https://github.com/$REPO/releases/download/$TAG/" \
  --account "$KEY_ACCOUNT" --embed-release-notes --maximum-versions 5 --link "https://github.com/$REPO"
grep -q "$ZIP" dist/feed/appcast.xml || fail "the feed does not list $ZIP"
cp "dist/feed/$ZIP" dist/Read-Aloud.zip   # a name that never changes, for the download button
ls -l dist/feed
if [[ -n "${DRY_RUN:-}" ]]; then echo "Dry run: nothing published"; exit 0; fi

# A draft until every file is up, so nobody sees a half-finished release.
DELTAS=(dist/feed/Read-Aloud-"$VERSION"-*.delta(N))
gh release create "$TAG" -R "$REPO" --draft --target "$(git rev-parse HEAD)" --title "Read Aloud $VERSION" --notes-file "$NOTES" \
  dist/Read-Aloud.zip "dist/feed/$ZIP" dist/feed/appcast.xml $DELTAS
gh release edit "$TAG" -R "$REPO" --draft=false --latest
echo "Released $TAG"
