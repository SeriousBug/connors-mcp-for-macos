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

codesign --force --sign - --timestamp=none "$APP"

echo "built $APP"
