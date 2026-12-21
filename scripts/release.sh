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
# Keep asset names versionless so https://github.com/$REPO/releases/latest/download/<asset>
# is a stable link (Sparkle reads the version from the app bundle, not the filename).
ARCHIVE_NAME="Connors-MCP.zip"
DMG_NAME="Connors-MCP.dmg"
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

# Notarization auth, in order of preference: App Store Connect API key, Apple ID +
# app-specific password (used by CI; store-credentials crashes on GitHub runners),
# otherwise the local keychain profile.
if [ -n "${NOTARIZE_API_KEY_PATH:-}" ]; then
    AUTH_ARGS=(-k "$NOTARIZE_API_KEY_PATH" -d "${NOTARIZE_API_KEY_ID:?set NOTARIZE_API_KEY_ID}")
    if [ -n "${NOTARIZE_API_KEY_ISSUER:-}" ]; then
        AUTH_ARGS+=(-i "$NOTARIZE_API_KEY_ISSUER")
    fi
elif [ -n "${NOTARIZE_APPLE_ID:-}" ]; then
    AUTH_ARGS=(--apple-id "$NOTARIZE_APPLE_ID" --team-id "${NOTARIZE_TEAM_ID:?set NOTARIZE_TEAM_ID}" --password "${NOTARIZE_PASSWORD:?set NOTARIZE_PASSWORD}")
else
    AUTH_ARGS=(-p "$PROFILE")
fi

DMG="$DIST/$DMG_NAME"
./scripts/make_dmg.sh "$APP" "$DMG"
codesign --force --sign "$IDENTITY" --timestamp "$DMG"
xcrun notarytool submit "$DMG" "${AUTH_ARGS[@]}" --wait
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
            --generate-notes \
            --draft
    else
        gh release upload "$TAG" "${assets[@]}" --repo "$REPO" --clobber
    fi
    echo "Uploaded assets for $TAG to a draft release: https://github.com/$REPO/releases/tag/$TAG"
fi
