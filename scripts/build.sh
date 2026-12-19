#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

APP="build/Connor's MCP for MacOS.app"

swift build -c release --product Connors

rm -rf "$APP" build/Connors.app
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

BIN="$(swift build -c release --show-bin-path)/Connors"
cp "$BIN" "$APP/Contents/MacOS/Connors"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

# Prefer a stable signing identity so macOS keeps TCC grants (Accessibility, Screen
# Recording) across rebuilds instead of treating each ad-hoc build as a new app.
IDENTITY_LINE="$(security find-identity -v -p codesigning 2>/dev/null | grep '"Developer ID Application: ' | head -1)"
if [ -z "$IDENTITY_LINE" ]; then
    IDENTITY_LINE="$(security find-identity -v -p codesigning 2>/dev/null | grep '"Apple Development: ' | head -1)"
fi
IDENTITY="$(printf '%s\n' "$IDENTITY_LINE" | awk '{print $2}')"
if [ -n "$IDENTITY" ]; then
    codesign --force --sign "$IDENTITY" --timestamp=none "$APP"
else
    codesign --force --sign - --timestamp=none "$APP"
fi

echo "built $APP"
