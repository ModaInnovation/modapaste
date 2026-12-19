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

    swift test
    swift build -c release
    ./build.sh

`./build.sh` creates an ad-hoc signed app bundle and a drag-to-Applications DMG under `~/agent-output/apps/modaPaste/`.

The app requires an Apple silicon Mac and macOS 15 or later. Pasting into another app uses macOS accessibility input events.

## License

Apache License 2.0
