#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

APP="${1:-}"
OUT="${2:-}"
if [ -z "$APP" ]; then
    APP="build/Connor's MCP for MacOS.app"
fi
if [ -z "$OUT" ]; then
    echo "usage: $0 <app-path> <output-dmg>" >&2
    exit 2
fi
if [ ! -d "$APP" ]; then
    echo "App bundle not found: $APP" >&2
    exit 1
fi

mkdir -p "$(dirname "$OUT")"
STAGE="$(mktemp -d "${TMPDIR:-/tmp}/connors-dmg.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT

# Keep the notarized bundle intact alongside the usual /Applications shortcut.
ditto "$APP" "$STAGE/$(basename "$APP")"
ln -s /Applications "$STAGE/Applications"

rm -f "$OUT"
hdiutil create \
    -volname "Connor's MCP for MacOS" \
    -srcfolder "$STAGE" \
    -ov -format UDZO \
    "$OUT"

echo "built $OUT"
