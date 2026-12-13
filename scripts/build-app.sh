#!/bin/bash
# Builds "Mission Control Rename.app" into ./build.
#
#   scripts/build-app.sh                 # ad-hoc signed
#   SIGN_IDENTITY="Developer ID Application: …" scripts/build-app.sh
#
# Accessibility permission is tied to the app's code signature. With ad-hoc signing,
# every rebuild is a "new" app as far as macOS is concerned, so you may need to toggle
# the app off and on again in System Settings › Privacy & Security › Accessibility.
set -euo pipefail

cd "$(dirname "$0")/.."
APP_NAME="Mission Control Rename"
EXECUTABLE="MissionControlRename"
OUT_DIR="build"
APP="$OUT_DIR/$APP_NAME.app"

swift build -c release --arch arm64 --arch x86_64 2>/dev/null \
    || swift build -c release
BIN_DIR="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path 2>/dev/null || true)"
if [[ -z "$BIN_DIR" || ! -x "$BIN_DIR/$EXECUTABLE" ]]; then
    BIN_DIR="$(swift build -c release --show-bin-path)"
fi

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/$EXECUTABLE" "$APP/Contents/MacOS/$EXECUTABLE"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
printf 'APPL????' > "$APP/Contents/PkgInfo"

if [[ -n "${SIGN_IDENTITY:-}" ]]; then
    codesign --force --options runtime --timestamp=none --sign "$SIGN_IDENTITY" "$APP"
else
    # Ad-hoc signatures are tied to the exact binary, so macOS would treat every rebuild
    # as a new app and drop its Accessibility and Screen Recording grants. A designated
    # requirement on the bundle identifier keeps those grants across rebuilds.
    BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' Resources/Info.plist)"
    codesign --force --options runtime --timestamp=none --sign - \
        --requirements "=designated => identifier \"$BUNDLE_ID\"" "$APP"
fi
codesign --verify --strict "$APP"

echo "Built $APP"
