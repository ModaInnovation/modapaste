#!/bin/zsh
set -euo pipefail

PROJECT_DIR="${0:A:h}"
OUTPUT_DIR="${MODAPASTE_OUTPUT_DIR:-$HOME/agent-output/apps/modaPaste}"
APP_DIR="$OUTPUT_DIR/modaPaste.app"
VERSION="$(plutil -extract CFBundleShortVersionString raw -o - "$PROJECT_DIR/Resources/Info.plist")"
DMG_PATH="$OUTPUT_DIR/modaPaste-$VERSION.dmg"
STAGING_DIR="$OUTPUT_DIR/.dmg-staging"

cd "$PROJECT_DIR"
BIN_DIR="$(swift build -c release --show-bin-path)"

if [[ -d "$APP_DIR" ]]; then
    rm -rf "$APP_DIR"
fi
if [[ -e "$DMG_PATH" ]]; then
    rm -f "$DMG_PATH"
fi
if [[ -d "$STAGING_DIR" ]]; then
    rm -rf "$STAGING_DIR"
fi
mkdir -p "$APP_DIR/Contents/MacOS" "$APP_DIR/Contents/Resources"
cp "$BIN_DIR/modaPaste" "$APP_DIR/Contents/MacOS/modaPaste"
cp "$PROJECT_DIR/Resources/Info.plist" "$APP_DIR/Contents/Info.plist"
chmod +x "$APP_DIR/Contents/MacOS/modaPaste"
codesign --force --deep --sign - "$APP_DIR" >/dev/null

mkdir -p "$STAGING_DIR"
ditto "$APP_DIR" "$STAGING_DIR/modaPaste.app"
ln -s /Applications "$STAGING_DIR/Applications"
hdiutil create -volname "modaPaste" -srcfolder "$STAGING_DIR" -ov -format UDZO "$DMG_PATH" >/dev/null
rm -rf "$STAGING_DIR"

echo "$APP_DIR"
echo "$DMG_PATH"
