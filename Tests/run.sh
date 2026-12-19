#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build
version=2.11.0
archive=".build/Sparkle-$version.zip"
checksum=f5328479d1cc4474e22ee872b4bba05f1db736490aedf9edfa50cf07f98a6c15
if [[ ! -f "$archive" ]]; then
    temp=$(mktemp .build/sparkle-zip.XXXXXX)
    trap 'rm -f "$temp"' EXIT
    curl -fsSL --retry 2 --proto '=https' \
        "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-for-Swift-Package-Manager.zip" -o "$temp"
    mv "$temp" "$archive"
fi
if [[ $(shasum -a 256 "$archive" | cut -d' ' -f1) != "$checksum" ]]; then
    echo "Sparkle 校验失败，请删除 $archive 后重试。" >&2
    exit 1
fi
MODAPASTE_SPARKLE_ARCHIVE="$archive" swift test "$@"
