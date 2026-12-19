#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-development}"
DISTRIBUTION=0
case "$MODE" in
    development) ;;
    --distribution|distribution) DISTRIBUTION=1 ;;
    *)
        echo "usage: $0 [development|--distribution]" >&2
        exit 2
        ;;
esac

APP="build/Connor's MCP for MacOS.app"

swift build -c release --product Connors

SPARKLE_FRAMEWORK="$(find .build/artifacts -path '*/Sparkle.framework' -type d -print -quit)"
if [ -z "$SPARKLE_FRAMEWORK" ]; then
    echo "Sparkle.framework not found under .build/artifacts" >&2
    exit 1
fi

rm -rf "$APP" build/Connors.app
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

BIN="$(swift build -c release --show-bin-path)/Connors"
cp "$BIN" "$APP/Contents/MacOS/Connors"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

if [ -n "${APP_VERSION:-}" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$APP/Contents/Info.plist"
fi
if [ -n "${APP_BUILD:-}" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $APP_BUILD" "$APP/Contents/Info.plist"
fi

# Preserve Sparkle's framework symlinks; a copied framework must keep Versions/Current.
ditto "$SPARKLE_FRAMEWORK" "$APP/Contents/Frameworks/Sparkle.framework"

# || true: grep exits 1 when no identity exists (e.g. CI), which would abort the script under pipefail.
IDENTITY_LINE="$(security find-identity -v -p codesigning 2>/dev/null | grep '"Developer ID Application: ' | head -1 || true)"
if [ -z "$IDENTITY_LINE" ]; then
    IDENTITY_LINE="$(security find-identity -v -p codesigning 2>/dev/null | grep '"Apple Development: ' | head -1 || true)"
fi
IDENTITY="$(printf '%s\n' "$IDENTITY_LINE" | awk '{print $2}')"

if [ "$DISTRIBUTION" = 1 ] && [ -z "$IDENTITY" ]; then
    echo "A distribution build requires a Developer ID Application signing identity." >&2
    exit 1
fi

sign() {
    local target="$1"
    if [ -n "$IDENTITY" ]; then
        if [ "$DISTRIBUTION" = 1 ]; then
            codesign --force --options runtime --timestamp --sign "$IDENTITY" "$target"
        else
            # Prefer a stable signing identity so macOS keeps TCC grants across rebuilds.
            codesign --force --sign "$IDENTITY" --timestamp=none "$target"
        fi
    else
        codesign --force --sign - --timestamp=none "$target"
    fi
}

FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
for nested in \
    "$FRAMEWORK/Versions/B/XPCServices/Downloader.xpc" \
    "$FRAMEWORK/Versions/B/XPCServices/Installer.xpc" \
    "$FRAMEWORK/Versions/B/Updater.app" \
    "$FRAMEWORK/Versions/B/Autoupdate"; do
    if [ -e "$nested" ]; then
        sign "$nested"
    fi
done
sign "$FRAMEWORK"
sign "$APP"

echo "built $APP"
