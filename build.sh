#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

output_dir="${MODAPASTE_OUTPUT_DIR:-$HOME/agent-output/apps/modaPaste}"
signing_dir=$(git config --local --get modapaste.signingDir 2>/dev/null || true)
signing_dir="${MODAPASTE_SIGNING_DIR:-${signing_dir:-$HOME/agent-output/secrets/modaPaste/build}}"
identity="${MODAPASTE_SIGN_IDENTITY:-}"
if [[ -z "$identity" && ! -f "$signing_dir/identity.sha1" ]]; then
    echo "首次构建请先运行 ./setup-signing.sh。" >&2
    exit 1
fi

mkdir -p "$output_dir"
work=$(mktemp -d "$output_dir/.modaPaste.XXXXXX")
sparkle=$(bash Scripts/sparkle.sh)
trap 'rm -rf "$work" "$sparkle"' EXIT

app="$work/disk/modaPaste.app"
icons="$work/modaPaste.iconset"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks" "$icons"
executable="$app/Contents/MacOS/modaPaste"
if [[ -n "${MODAPASTE_PREBUILT:-}" ]]; then
    [[ $(lipo -archs "$MODAPASTE_PREBUILT") == arm64 ]]
    install -m 755 "$MODAPASTE_PREBUILT" "$executable"
else
    bash Scripts/compile.sh "$sparkle" "$executable"
fi
for size in 16 32 128 256 512; do
    sips -s format png -z "$size" "$size" Resources/modaPaste.png --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -s format png -z "$((size * 2))" "$((size * 2))" Resources/modaPaste.png --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$app/Contents/Resources/modaPaste.icns"
cp -X Resources/Info.plist "$app/Contents/Info.plist"
cp -X Resources/Outfit.ttf Resources/Outfit-OFL.txt "$app/Contents/Resources/"
ditto --noextattr --norsrc --arch arm64 "$sparkle/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
cp -X "$sparkle/LICENSE" "$app/Contents/Resources/Sparkle-LICENSE.txt"
codesign --verify --strict --deep "$app/Contents/Frameworks/Sparkle.framework"

if [[ -n "$identity" ]]; then
    codesign --force --options runtime --timestamp --sign "$identity" "$app"
else
    identity=$(<"$signing_dir/identity.sha1")
    [[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]]
    keychain="$signing_dir/modaPaste.keychain-db"
    requirement="identifier \"com.modainnovation.modapaste\" and certificate leaf = H\"$identity\""
    (
        security unlock-keychain -p "$(<"$signing_dir/unlock")" "$keychain"
        trap 'security lock-keychain "$keychain"' EXIT
        codesign --force --timestamp=none --keychain "$keychain" --sign "$identity" \
            -r="designated => $requirement" "$app"
    )
    codesign --verify --strict -R="$requirement" "$app"
fi
codesign --verify --strict --deep "$app"

ln -s /Applications "$work/disk/Applications"
version=$(plutil -extract CFBundleShortVersionString raw "$app/Contents/Info.plist")
name="modaPaste-$version-arm64.dmg"
hdiutil create -quiet -volname modaPaste -srcfolder "$work/disk" -format UDZO -fs HFS+ "$work/$name"
hdiutil verify -quiet "$work/$name"

if [[ -e "$output_dir/modaPaste.app" ]]; then
    mv "$output_dir/modaPaste.app" "$work/previous.app"
fi
if ! mv "$app" "$output_dir/modaPaste.app"; then
    if [[ -d "$work/previous.app" ]]; then
        mv "$work/previous.app" "$output_dir/modaPaste.app"
    fi
    exit 1
fi
mv "$work/$name" "$output_dir/$name"
echo "$output_dir/modaPaste.app"
echo "$output_dir/$name"
