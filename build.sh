#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

export MODA_EXTRA_RESOURCES="${MODA_EXTRA_RESOURCES:-Outfit.ttf Outfit-OFL.txt}"
infra_ref="${MODA_INFRA_REF:-d0d83563a649076ff3b78412f9d2e6d39cd4a28e}"
infra_repo="${MODA_INFRA_REPO:-https://github.com/ModaInnovation/.github.git}"

find_infra() {
    local candidate
    for candidate in "${MODA_INFRA_DIR:-}" "$PWD/_moda-infra" "$PWD/../.github" "$PWD/.build/moda-infra"; do
        if [[ -n "$candidate" && -f "$candidate/scripts/macos/build.sh" ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

if ! infra=$(find_infra); then
    mkdir -p .build
    temp=$(mktemp -d .build/moda-infra.XXXXXX)
    trap 'rm -rf "$temp"' EXIT
    git init -q "$temp"
    git -C "$temp" remote add origin "$infra_repo"
    git -C "$temp" sparse-checkout set scripts/macos
    git -C "$temp" fetch --depth 1 --filter=blob:none origin "$infra_ref"
    git -C "$temp" checkout -q FETCH_HEAD
    mv "$temp" .build/moda-infra
    trap - EXIT
    infra="$PWD/.build/moda-infra"
fi

exec bash "$infra/scripts/macos/build.sh" "$@"
