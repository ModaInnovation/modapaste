#!/bin/bash
set -euo pipefail
[[ "${RUNNER_ENVIRONMENT:-}" == github-hosted && "${RUNNER_OS:-}" == macOS ]] || exit 1

keychain="$MODAPASTE_SIGNING_DIR/modaPaste.keychain-db"
certificate="$RUNNER_TEMP/modaPaste.cer"
identity=$(<"$MODAPASTE_SIGNING_DIR/identity.sha1")
[[ "$identity" =~ ^[A-Fa-f0-9]{40}$ ]] || exit 1

# 仅在一次性跑机中配置自签证书的代码签名信任。
security list-keychains -d user -s "$keychain" "$HOME/Library/Keychains/login.keychain-db"
security unlock-keychain -p "$(<"$MODAPASTE_SIGNING_DIR/unlock")" "$keychain"
security find-certificate -c 'modaPaste Build Signing' -p "$keychain" > "$certificate"
sudo -n security add-trusted-cert -d -r trustRoot -p codeSign -k /Library/Keychains/System.keychain "$certificate"
security find-identity -v -p codesigning "$keychain" | grep -F "$identity" >/dev/null
