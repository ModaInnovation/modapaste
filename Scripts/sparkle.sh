#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=2.11.0
checksum=34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e
mkdir -p .build
archive=".build/Sparkle-$version.tar.xz"
# 每次解压到独立目录，允许测试和打包同时运行。
work=$(mktemp -d .build/sparkle.XXXXXX)
trap 'rm -rf "$work"' EXIT
if [[ ! -f "$archive" ]]; then
    curl --fail --silent --show-error --location --retry 2 --proto '=https' \
        "https://github.com/sparkle-project/Sparkle/releases/download/$version/Sparkle-$version.tar.xz" -o "$work/archive"
    mv "$work/archive" "$archive"
fi
if [[ $(shasum -a 256 "$archive" | cut -d' ' -f1) != "$checksum" ]]; then
    echo "Sparkle 校验失败，请删除 $archive 后重试。" >&2
    exit 1
fi
tar xf "$archive" -C "$work" ./Sparkle.framework ./LICENSE ./bin/sign_update
trap - EXIT
echo "$PWD/$work"
