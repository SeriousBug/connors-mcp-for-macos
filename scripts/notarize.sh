#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

APP="${1:-}"
if [ -z "$APP" ]; then
    APP="build/Connor's MCP for MacOS.app"
fi
PROFILE="${NOTARY_PROFILE:-connors-notary}"

if [ ! -d "$APP" ]; then
    echo "App bundle not found: $APP" >&2
    exit 1
fi

codesign --verify --deep --strict --verbose=2 "$APP"

TMPDIR_NOTARY="$(mktemp -d "${TMPDIR:-/tmp}/connors-notarize.XXXXXX")"
trap 'rm -rf "$TMPDIR_NOTARY"' EXIT
ZIP="$TMPDIR_NOTARY/notarize.zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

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

echo "Submitting $APP to Apple notarization service…"
if ! xcrun notarytool submit "$ZIP" "${AUTH_ARGS[@]}" --wait; then
    cat >&2 <<EOF

Notarization failed. If the keychain profile '$PROFILE' does not exist yet, create it once with:

  xcrun notarytool store-credentials $PROFILE \\
      --apple-id "<your Apple ID>" \\
      --team-id 63QQLP356Q \\
      --password "<app-specific password>"

Then re-run this script.
EOF
    exit 1
fi

xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl --assess --type execute --verbose=2 "$APP"

echo "Notarized and stapled $APP"
