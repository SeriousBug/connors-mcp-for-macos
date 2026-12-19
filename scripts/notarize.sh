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

echo "Submitting $APP to Apple notarization service using keychain profile '$PROFILE'…"
if ! xcrun notarytool submit "$ZIP" --keychain-profile "$PROFILE" --wait; then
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
