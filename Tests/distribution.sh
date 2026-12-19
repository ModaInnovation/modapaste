#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tag=${1:?请提供已发布的版本标签}
dmg="modaPaste-${tag#v}-arm64.dmg"
feed=$(plutil -extract SUFeedURL raw Resources/Info.plist)
assets=$(gh release view "$tag" --json assets)
unset GH_TOKEN
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# 按用户实际访问的地址下载，和发布时已验签的两个文件逐一核对。
check_download() {
    local url=$1 name=$2 expected actual attempt
    expected=$(jq -er --arg name "$name" '.assets[] | select(.name == $name) | .digest' <<< "$assets")
    for attempt in {1..9}; do
        if curl -fsSL --proto '=https' --proto-redir '=https' --max-time 30 "$url" -o "$work/$name"; then
            actual="sha256:$(shasum -a 256 "$work/$name" | cut -d' ' -f1)"
            if [[ "$actual" == "$expected" ]]; then
                echo "$url → ${name}，$actual"
                return 0
            fi
        fi
        # 官网缓存最新版本两分钟，发布后短时间内可能仍返回上一版。
        if (( attempt < 9 )); then sleep 20; fi
    done
    echo "未能从 $url 取得 $tag 的 ${name}。" >&2
    return 1
}

check_download "$feed" appcast.xml
url=$(xmllint --nonet --xpath 'string(/rss/channel/item[1]/enclosure/@url)' "$work/appcast.xml")
[[ "$url" == "${feed%/latest/download/appcast.xml}/download/$tag/$dmg" ]]
check_download "$url" "$dmg"
