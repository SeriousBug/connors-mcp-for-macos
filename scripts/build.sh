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

# Prefer a stable signing identity so macOS keeps TCC grants (Accessibility, Screen
# Recording) across rebuilds instead of treating each ad-hoc build as a new app.
IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Developer ID Application: .*\)"/\1/p' | head -1)"
if [ -z "$IDENTITY" ]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null | sed -n 's/.*"\(Apple Development: .*\)"/\1/p' | head -1)"
fi
if [ -n "$IDENTITY" ]; then
    codesign --force --sign "$IDENTITY" --timestamp=none "$APP"
else
    codesign --force --sign - --timestamp=none "$APP"
fi

echo "built $APP"
