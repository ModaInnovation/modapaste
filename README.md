# modaPaste

<p align="center">
  <strong>A native clipboard history for Mac</strong><br>
  Search what you copied, pin what you reuse and paste it back with one shortcut.
</p>

modaPaste is a small, local-first clipboard manager for Apple silicon Macs running macOS 15 or later. It lives in the menu bar and opens with **⌥⌘V**.

## Features

- Keeps recent text, links and images in a searchable history.
- Press Return to paste the first matching item into the app you were using.
- Pin items that should stay at the top.
- Pause recording before copying sensitive content.
- Choose how much history to keep and whether to save it between launches.
- Supports English and Simplified Chinese through the system language.

## Build from source

modaPaste uses Swift, AppKit, SwiftUI and Sparkle 2.11.0. Use an Apple silicon Mac with Xcode 26.3 or newer and the macOS 15 SDK or later.

    bash Tests/run.sh
    ./setup-signing.sh
    ./build.sh

The first build creates a local signing identity. Later builds reuse the identity. The signing files go to `~/agent-output/secrets/modaPaste/build` and the app and DMG go to `~/agent-output/apps/modaPaste`. Override these paths with `MODAPASTE_SIGNING_DIR` and `MODAPASTE_OUTPUT_DIR`.

The [macOS workflow](.github/workflows/macos.yml) runs tests and compilation in parallel on branch pushes and pull requests. It validates temporary app signing, DMG creation, Sparkle signatures, first-release setup, version upgrades and download integrity. Push an increasing `vMAJOR.MINOR.PATCH` tag after the corresponding `main` commit passes CI to create a GitHub Release.

The `macos-release` environment uses `MODAPASTE_KEYCHAIN_BASE64`, `MODAPASTE_KEYCHAIN_PASSWORD`, `MODAPASTE_SIGNING_CERT_SHA256` and `SPARKLE_PRIVATE_KEY`.

The app requires an Apple silicon Mac and macOS 15 or later. Pasting into another app uses macOS accessibility input events.

## License

Apache License 2.0
