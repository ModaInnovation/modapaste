# modaPaste

<p align="center">
  <strong>A native clipboard history for Mac</strong><br>
  Search what you copied, pin what you reuse and paste it back with one shortcut.
</p>

<p align="center">
  <a href="https://modainnovation.com/downloads/modapaste"><strong>Download for Mac</strong></a> ·
  <a href="https://modainnovation.com/modapaste">Website</a> ·
  <a href="README.zh-CN.md" lang="zh-CN">简体中文</a>
</p>

Looking for a free, open-source **Paste alternative**? See [how modaPaste compares with Paste](https://modainnovation.com/compare/paste-alternative). It’s part of Moda, a free and open-source [Setapp alternative](https://github.com/ModaInnovation).

modaPaste is a small, local-first clipboard manager for Apple silicon Macs running macOS 15 or later. It lives in the menu bar and opens with **⌥⌘V**.

## Features

- Keeps recent text, links and images in a searchable history.
- Use ↑ and ↓ to select an item, then press Return to paste it into the app you were using. The first match is selected by default.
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

The [macOS workflow](.github/workflows/macos.yml) tests and builds branch pushes and pull requests in parallel. It checks signing, packaging and version increments. Once the commit passes CI on `main`, push an increasing `vMAJOR.MINOR.PATCH` tag.

With the repository variable `MODAPASTE_LOCAL_SIGNING=true`, sign and publish from the same commit locally. Set `MODAPASTE_OUTPUT_DIR` to the output directory and run `local-release.sh` from [`ModaInnovation/.github`](https://github.com/ModaInnovation/.github) with the tag and the previous `appcast.xml` path (use `--first` for the first release). The workflow verifies the public downloads after publication.

For GitHub-hosted signing, remove that variable and configure `MODAPASTE_KEYCHAIN_BASE64`, `MODAPASTE_KEYCHAIN_PASSWORD`, `MODAPASTE_SIGNING_CERT_SHA256` and `SPARKLE_PRIVATE_KEY` in the `macos-release` environment. Pushing the tag then triggers automatic publication.

The app requires an Apple silicon Mac and macOS 15 or later. Pasting into another app uses macOS accessibility input events.

## License

Apache License 2.0

Other product names are trademarks of their owners. Moda Innovation isn’t affiliated with them.
