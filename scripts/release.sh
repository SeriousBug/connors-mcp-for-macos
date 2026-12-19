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
DMG_NAME="Connors-MCP-$VERSION.dmg"
PROFILE="${NOTARY_PROFILE:-connors-notary}"
APP="build/Connor's MCP for MacOS.app"
DIST="dist"
UPDATES="$DIST/updates"

APP_VERSION="$VERSION" APP_BUILD="$BUILD" ./scripts/build.sh --distribution
./scripts/notarize.sh "$APP"

IDENTITY_LINE="$(security find-identity -v -p codesigning 2>/dev/null | grep '"Developer ID Application: ' | head -1 || true)"
IDENTITY="$(printf '%s\n' "$IDENTITY_LINE" | awk '{print $2}')"
if [ -z "$IDENTITY" ]; then
    echo "A Developer ID Application signing identity is required to sign the DMG." >&2
    exit 1
fi

DMG="$DIST/$DMG_NAME"
./scripts/make_dmg.sh "$APP" "$DMG"
codesign --force --sign "$IDENTITY" --timestamp "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$PROFILE" --wait
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl --assess --type open --context context:primary-signature --verbose=2 "$DMG"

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

# By default generate_appcast reads the EdDSA private key from the login keychain.
# Set SPARKLE_PRIVATE_KEY_FILE to a PEM key file instead (used by CI, see .github/workflows/release.yml).
SPARKLE_ARGS=()
if [ -n "${SPARKLE_PRIVATE_KEY_FILE:-}" ]; then
    SPARKLE_ARGS+=("--ed-key-file" "$SPARKLE_PRIVATE_KEY_FILE")
fi

"$SPARKLE_BIN/generate_appcast" \
    --download-url-prefix "https://github.com/$REPO/releases/download/$TAG/" \
    --link "https://github.com/$REPO" \
    "${SPARKLE_ARGS[@]+"${SPARKLE_ARGS[@]}"}" \
    "$UPDATES"

echo
echo "Release artifacts:"
echo "  $ARCHIVE"
echo "  $DMG"
echo "  $UPDATES/appcast.xml"

if [ "$PUBLISH" = 1 ]; then
    shopt -s nullglob
    assets=("$UPDATES"/*.zip "$UPDATES"/*.delta "$UPDATES"/appcast.xml "$DMG")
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
