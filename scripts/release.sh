#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

PUBLISH=0
case "${1:-}" in
    "") ;;
    --publish) PUBLISH=1 ;;
    *)
        echo "usage: $0 [--publish]" >&2
        exit 2
        ;;
esac

VERSION="${APP_VERSION:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' Resources/Info.plist)}"
BUILD="${APP_BUILD:-$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' Resources/Info.plist)}"
REPO="${GITHUB_REPO:-SeriousBug/connors-mcp-for-macos}"
TAG="v$VERSION"
ARCHIVE_NAME="Connors-MCP-$VERSION.zip"
APP="build/Connor's MCP for MacOS.app"
DIST="dist"
UPDATES="$DIST/updates"

APP_VERSION="$VERSION" APP_BUILD="$BUILD" ./scripts/build.sh --distribution
./scripts/notarize.sh "$APP"

SPARKLE_BIN="$(find .build/artifacts -path '*/Sparkle/bin/generate_appcast' -print -quit | xargs dirname)"
if [ -z "$SPARKLE_BIN" ] || [ ! -x "$SPARKLE_BIN/generate_appcast" ]; then
    echo "Sparkle generate_appcast tool not found under .build/artifacts" >&2
    exit 1
fi

mkdir -p "$DIST" "$UPDATES"
ARCHIVE="$DIST/$ARCHIVE_NAME"
rm -f "$ARCHIVE"
# ditto preserves framework symlinks and code signatures; keep only the .app in the zip.
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ARCHIVE"
cp "$ARCHIVE" "$UPDATES/$ARCHIVE_NAME"

"$SPARKLE_BIN/generate_appcast" \
    --download-url-prefix "https://github.com/$REPO/releases/download/$TAG/" \
    --link "https://github.com/$REPO" \
    "$UPDATES"

echo
echo "Release artifacts:"
echo "  $ARCHIVE"
echo "  $UPDATES/appcast.xml"

if [ "$PUBLISH" = 1 ]; then
    shopt -s nullglob
    assets=("$UPDATES"/*.zip "$UPDATES"/*.delta "$UPDATES"/appcast.xml)
    if ! gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
        gh release create "$TAG" "${assets[@]}" \
            --repo "$REPO" \
            --title "Connor's MCP for MacOS $VERSION" \
            --generate-notes
    else
        gh release upload "$TAG" "${assets[@]}" --repo "$REPO" --clobber
    fi
    echo "Published $TAG to https://github.com/$REPO/releases/tag/$TAG"
fi
