#!/bin/bash
set -euo pipefail
sparkle=${1:?请提供 Sparkle 目录}
output=${2:?请提供可执行文件路径}
swiftc -O -whole-module-optimization -num-threads 3 -target arm64-apple-macos15.0 -swift-version 5 \
    -F "$sparkle" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    Sources/modaPaste/*.swift -o "$output"
