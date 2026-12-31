<div align="center">
  <img src="Resources/modaPaste.png" width="84" alt="modaPaste app icon" />
  <h1>modaPaste</h1>
  <p>
    <strong>Free, open-source Paste alternative for Apple silicon Macs</strong><br />
    Search local clipboard history, drag a batch between apps with Drop Shelf, or paste items one at a time with Paste Stack.
  </p>
  <p>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-Apache_2.0-blue.svg" alt="License: Apache 2.0" /></a>
    <a href="#requirements--installation"><img src="https://img.shields.io/badge/macOS-15%2B_Apple_Silicon-black.svg" alt="macOS 15+ Apple Silicon" /></a>
    <a href="https://modainnovation.com/downloads/modapaste"><img src="https://img.shields.io/badge/Download-macOS_App-2ea44f.svg" alt="Download modaPaste for macOS" /></a>
    <a href="https://github.com/ModaInnovation/modapaste/actions/workflows/macos.yml"><img src="https://github.com/ModaInnovation/modapaste/actions/workflows/macos.yml/badge.svg" alt="macOS CI Status" /></a>
  </p>
  <p>
    <a href="https://modainnovation.com/downloads/modapaste"><strong>Download for Mac</strong></a> ·
    <a href="https://modainnovation.com/modapaste">Product Page</a> ·
    <a href="https://modainnovation.com/compare/paste-alternative">Compare with Paste</a> ·
    <a href="https://github.com/ModaInnovation/modapaste/releases/latest">Releases</a> ·
    <a href="README.zh-CN.md" lang="zh-CN">简体中文</a>
  </p>
  <p>
    <a href="#why-modapaste">Why modaPaste</a> ·
    <a href="#key-features">Key Features</a> ·
    <a href="#comparison">Comparison</a> ·
    <a href="#requirements--installation">Requirements &amp; Installation</a> ·
    <a href="#privacy--security">Privacy &amp; Security</a> ·
    <a href="#build-from-source--license">Build from Source</a> ·
    <a href="#part-of-the-moda-innovation-suite">Moda Suite</a>
  </p>
</div>

---

**modaPaste** is a native Swift/SwiftUI/AppKit clipboard manager for Apple silicon Macs running **macOS 15 (Sequoia) or later**. It stays in your menu bar, opens anywhere with **`⌥⌘V`**, keeps all history strictly local on your Mac, and gives developers fast keyboard workflows—including fuzzy search, Quick Look, Paste Stack, and built-in JSON, ANSI, and secret-redaction transforms.

## Why modaPaste

Keep the photos, links, and text for a project together while you move between apps.

- **Local-first by design, zero cloud sync**: Clipboard data often contains code, internal URLs, tokens, and screenshots. modaPaste stores everything on your Mac in a private SQLite database (`0600` files, `0700` directory) with no account, no cloud upload, and an optional ephemeral session mode that erases history on quit.
- **Secret-aware privacy protection out of the box**: Automatically skips concealed/transient pasteboard items, 14 built-in password managers and keychain apps, custom ignored apps, and high-confidence secrets (API keys, PEM private keys, and JWT tokens) by default.
- **Built for keyboard speed and developer text**: Open with `⌥⌘V`, fuzzy-search across text, filenames, color hex values, and source apps, cycle 7 type filters with `Tab`, paste immediately with `Return` or `⌘1`–`⌘9`, or transform copied text on the fly (`Format JSON`, `Strip ANSI`, `Redact & Paste`).
- **Free and open source**: Native Apple silicon Swift app under **Apache License 2.0**—no subscription, no telemetry, and full source visibility.

## Key Features

### Five Content Types with Smart Classification

modaPaste automatically classifies and deduplicates (via SHA-256 content hash) everything you copy:

- **Text & Rich Text**: Captures plain text (up to 1 MB) alongside RTF/HTML formatting (up to 4 MB rich payload). Detects code snippets for monospace preview and pastes either formatted (`Return`) or plain text (`⇧Return`).
- **Links**: Recognizes `http`, `https`, `ftp`, and `mailto` links with domain summaries and one-click **Open Link**.
- **Images**: Stores PNG, TIFF, and other image pasteboard types (up to 20 MB) off the main thread with fast thumbnails, pixel dimensions, byte size, color space badge in Quick Look, and **Save Image…** export to PNG.
- **Files**: Tracks copied Finder file URLs with file icons, full paths, missing-file checks, file sizes, and **Reveal in Finder**.
- **Colors**: Parses `#RGB`, `#RRGGBB`, `#RRGGBBAA`, `rgb()`/`rgba()`, and `hsl()`/`hsla()` into live swatches with one-click copy in **HEX**, **RGB**, or **HSL**.

### Instant Fuzzy Search, Filters, Preview & Quick Look

- **Multi-term fuzzy search**: Searches content, filenames, color hex codes, source app names, bundle IDs, and item types with inline match highlighting, word-boundary / camelCase scoring, CJK subsequence and bigram matching, and automatic SQLite **FTS5** fallback for larger histories.
- **7 category filters**: Switch between **All**, **Pinned**, **Text**, **Links**, **Images**, **Files**, and **Colors** via the filter menu or `Tab` / `⇧Tab`.
- **Pinned items**: Pin reusable snippets (`⌘P`) to keep them at the top of the list, protect them from accidental deletion (unpin required first), and preserve them during **Clear unpinned items** or capacity trimming.
- **Quick Look (`Space`)**: Press `Space` (or `⌘Y`) on the selected item for a large preview window with auto pretty-printed JSON, monospace code inspection, image color space (e.g. Display P3 / sRGB), and direct transform actions.
- **Bottom shelf or list**: Browse history as a row of cards along the bottom of the screen (default), or switch to the list layout centered on screen, near the cursor, or anchored to the menu bar icon, with an optional live preview pane.
- **Selection first**: The first card is selected as soon as the panel opens. Use the arrow keys, `Return`, or `Space` right away. Type to search by content or source app. While typing, use `⌘Y` to preview a match.

### Collect across apps with Drop Shelf

1. Press **`⌥⌘V`** and type `Preview` to find photos copied from Preview. Hold **⌘** and click individual cards, or **⇧** and click the end of a range. Checkmarks show which items will move together.
2. Drag the photos and shake the pointer or move it to a screen edge to open **Drop Shelf**. Drop the photos, then add a file from Finder. To open the shelf beside the pointer as soon as a drag starts, choose **Settings → Clipboard → Drop Shelf → When dragging**. **Manual only** opens it from the menu bar.
3. Drag **Drag all** into a Mail draft to attach the batch. You can also drag one item or a selection. The shelf removes items after a successful drop. Lock it to reuse them.

For a call sheet, collect the location, time, and props as text. Click the shelf header and press **Return** to add the batch to **Paste Stack**. If you selected shelf rows, Return adds just those rows. By default, the stack follows drop order, even when files from the same drop finish preparing out of order.

The floating panel highlights the next item and shows the remaining count and shortcut. Its default position is the bottom right. Choose from four positions in **Settings → Clipboard**. Locking the screen or putting the Mac to sleep clears both the shelf and the stack.

### Developer Workflows: Transforms & Paste Stack

- **One-keystroke text transforms** (from shortcuts, context menu, preview bar, or Quick Look):
  - **Format JSON (`⇧⌘J`)**: Validates and pretty-prints JSON with sorted keys and unescaped slashes.
  - **Strip ANSI (`⇧⌘A`)**: Strips terminal ANSI escape sequences before pasting.
  - **Redact & Paste (`⇧⌘R`)**: Detects and redacts embedded secrets before copying or pasting.
- **Paste Stack**: Queue up to 100 items and paste them sequentially in **FIFO** (First In, default) or **LIFO** (Last In) order. Press `⌥⇧⌘C` globally to start auto-queuing every copy (or press `⌥⇧⌘C` inside the panel to enqueue the selected item). Close history and focus the first field in another app. With auto-paste access and items in the stack, press `⌘V` once per field, moving the cursor between fields. If the floating panel shows `⌥⇧⌘V` instead, use that shortcut to take the next item. Without auto-paste access, follow it with a regular `⌘V`. When the stack empties or you cancel it, `⌘V` returns to normal. Privacy filters apply when queuing, and the stack resets on system sleep or screen lock.

### Keyboard Shortcuts

All three global shortcuts are customizable in **Settings → Clipboard** with one-click reset.

| Action | Default Shortcut |
| :--- | :--- |
| Open or close clipboard history | `⌥⌘V` |
| Toggle Paste Stack / add selected item to stack | `⌥⇧⌘C` |
| Paste next item from Paste Stack | `⌘V` with auto-paste access in other apps, or `⌥⇧⌘V` |
| Move selection | `←` / `→`, `↑` / `↓`, or `⌃P` / `⌃N` |
| Paste the focused history item (copy only without auto-paste access) | `Return` |
| Select individual items / a range for dragging | `⌘`-click / `⇧`-click |
| Add selected shelf rows or the entire shelf to Paste Stack | `Return` in Drop Shelf |
| Paste selected item as plain text | `⇧Return` |
| Quick-paste visible items 1–9 | `⌘1` – `⌘9` |
| Copy selected item without pasting | `⌘C` |
| Pin or unpin selected item | `⌘P` |
| Toggle Quick Look preview | `Space` or `⌘Y` (`Esc` also closes) |
| Search | Just start typing |
| Cycle category filters forward / backward | `Tab` / `⇧Tab` |
| Format JSON / Strip ANSI / Redact & Paste | `⇧⌘J` / `⇧⌘A` / `⇧⌘R` |
| Delete selected unpinned item | `⌘⌫` |
| Clear search query, then close panel | `Esc` |
| Open Settings | `⌘,` |

### Native macOS Polish

- **Bilingual UI**: Supports **English** and **简体中文** (Follow System or manual switch in **Settings → General**), plus **Appearance** (System / Light / Dark) and **Launch at Login**.
- **Power-safe polling**: Automatically suspends clipboard polling on system sleep, screen sleep, and screen lock, then syncs immediately on wake/unlock.

## Comparison

Objective comparison of **modaPaste** alongside **Paste** and **Maccy**:

| Feature | modaPaste | Paste | Maccy |
| :--- | :--- | :--- | :--- |
| **Pricing & License** | Free, open source (**Apache 2.0**) | Paid subscription (monthly/annual/lifetime) or Setapp (closed source) | Free, open source (**MIT License**; paid Mac App Store version available to support development) |
| **Storage & Sync** | 100% local SQLite + blobs on Mac; zero cloud sync; optional ephemeral session mode | Local + iCloud sync across Mac, iPhone, and iPad | 100% local on Mac; no cloud sync |
| **Content Types** | Text (plain + RTF/HTML), links, images, files, colors (HEX/RGB/HSL) | Text, links, images, files, colors | Text, images, files |
| **Search & Organization** | Multi-term fuzzy search + SQLite FTS5, 7 type filters (`Tab`), pinned items, split preview & Quick Look (`⌘Y`) | Keyword search, filters, visual cards, named Pinboards (multiple collections) | Exact, fuzzy, regex, and mixed search modes; pinned items with custom shortcuts; compact list + preview popover |
| **Queue & Transforms** | Drop Shelf, Paste Stack (FIFO/LIFO) + Format JSON (`⇧⌘J`), Strip ANSI (`⇧⌘A`), Redact & Paste (`⇧⌘R`) | Paste Stack + plain-text paste | Plain-text paste + macOS Shortcuts integration |
| **Privacy Controls** | 14 default password managers + custom ignored apps, concealed/transient markers, default-on API key/JWT/PEM filter, 15-min or indefinite pause | Ignored apps and sensitive-data rules | Respects password manager concealed/transient markers, custom ignored apps & pasteboard types, pause recording |
| **Platform** | macOS 15 (Sequoia)+, Apple Silicon (native Swift/SwiftUI/AppKit) | macOS 14+, Apple Silicon & Intel (+ iOS/iPadOS) | macOS 14 (Sonoma)+, Apple Silicon & Intel |

Need iCloud sync across iPhone/iPad or multiple named Pinboards? **Paste** is designed for that workflow. Need Intel Mac or macOS 14 support, or an ultra-minimal menu list with regex search? **Maccy** is a great MIT-licensed option. Want a free, Apache 2.0 local-first clipboard manager for Apple silicon Macs with split preview, Quick Look, Paste Stack, developer text transforms, and default-on secret filtering? **modaPaste** is built for that workflow. See the full [modaPaste vs. Paste comparison](https://modainnovation.com/compare/paste-alternative).

## Requirements & Installation

### Requirements

- **macOS 15 (Sequoia) or later**
- **Apple Silicon** (M1 or newer)

### Install via Moda Hub

Want one place to install and update all Moda apps? Download [Moda Hub](https://modainnovation.com/modahub/download) or browse all releases at [modainnovation.com/downloads](https://modainnovation.com/downloads).

### Standalone Download

1. Download the latest release from the [modaPaste Download Page](https://modainnovation.com/downloads/modapaste) ([direct DMG](https://modainnovation.com/modapaste/download)) or [GitHub Releases](https://github.com/ModaInnovation/modapaste/releases/latest).
2. Open the `.dmg` and drag **modaPaste** into **Applications**.
3. Launch **modaPaste** from **Applications** and press **`⌥⌘V`** to open your clipboard history.

### Auto-Paste Permission (Optional)

- **Works without extra permissions**: Recording history, searching, previewing, and copying selected items work immediately—press `Return` to copy and `⌘V` to paste.
- **Direct auto-paste**: Grant macOS Accessibility / input event permission during onboarding or in **Settings → Clipboard → Auto-paste into the previous app** so pressing `Return` or `⌘1`–`⌘9` pastes directly into your active app.

## Privacy & Security

- **100% local, zero telemetry**: No accounts, no cloud sync, and no analytics. Persistent history is stored only on your Mac at `~/Library/Application Support/modaPaste/` (`history.sqlite`, `blobs/`, and `thumbs/`) with owner-only permissions (`0700` directories, `0600` files).
- **Ephemeral session mode & secure delete**: Turn off **Keep history between launches** in **Settings → Clipboard** to run in an in-memory SQLite database with an ephemeral temporary session directory that is erased on quit. Clearing history uses SQLite `PRAGMA secure_delete = ON` and `PRAGMA wal_checkpoint(TRUNCATE)`. History capacity defaults to **200 items** (configurable: `50`, `100`, `200`, or `500`).
- **Built-in password manager & pasteboard filtering** (on by default): Automatically skips standard concealed/transient/auto-generated pasteboard markers (`org.nspasteboard.ConcealedType`, `TransientType`, `AutoGeneratedType`, etc.) and **14 default protected apps** (Apple Passwords, Keychain Access, 1Password, 1Password Nightly, 1Password 7, Bitwarden, KeePassXC, Strongbox, Proton Pass, NordPass, Yubico Authenticator, LastPass, Dashlane, and Enpass), plus any **custom ignored apps** you add.
- **Default-on API key & secret filter**: Automatically skips high-confidence secrets on copy—PEM private keys, Stripe (`sk_live_`/`sk_test_`), Anthropic (`sk-ant-`), OpenAI (`sk-proj-`/`sk-svcacct-`/`sk-`), OpenRouter (`sk-or-v1-`), GitHub (`ghp_`/`github_pat_`), AWS (`AKIA...`), Google (`AIza...`), Hugging Face (`hf_`), npm (`npm_`), Slack (`xox*`), and JWT tokens. Toggleable in **Settings → Clipboard**.
- **Timed or manual pause**: Right-click the menu bar icon to **Pause for 15 minutes** (auto-resumes) or **Pause until resumed**.
- **Privacy-first diagnostics & optional updates**: Local diagnostic exports contain only aggregate counts and configuration flags—never clipboard text, images, source apps, or file paths. The only network activity is optional signed **Sparkle** update checking (`SUEnableSystemProfiling` disabled), which can be turned off in **Settings → Updates**.

## Build from Source & License

### Build Locally

Requires an **Apple Silicon Mac** running **macOS 15 or later** with **Swift 6.0 / Xcode developer tools** installed.

```bash
git clone https://github.com/ModaInnovation/modapaste.git
cd modapaste

# Run the test suite
bash Tests/run.sh

# Build the release binary
swift build -c release
```

### Contributing

Bug reports and pull requests are welcome on [GitHub](https://github.com/ModaInnovation/modapaste).

### License

Licensed under the [Apache License 2.0](LICENSE).

## Part of the Moda Innovation Suite

**modaPaste** is part of [Moda Innovation](https://modainnovation.com) — a free, open-source suite of native Apple Silicon macOS utilities, installable individually or together via [Moda Hub](https://modainnovation.com/modahub/download).

| App | What it does | Links |
| :--- | :--- | :--- |
| **modaPaste** | Local clipboard history, Drop Shelf, and Paste Stack | [Website](https://modainnovation.com/modapaste) · [GitHub](https://github.com/ModaInnovation/modapaste) |
| **modaBar** | Menu bar icon manager with search, notch support, and multi-display handling | [Website](https://modainnovation.com/modabar) · [GitHub](https://github.com/ModaInnovation/modabar) |
| **modaShot** | Native screenshot, scrolling capture, annotation, OCR, GIF, and screen recording tool | [Website](https://modainnovation.com/modashot) · [GitHub](https://github.com/ModaInnovation/modashot) |
| **modaTile** | Window manager with drag snapping, keyboard shortcuts, custom layouts, and window groups | [Website](https://modainnovation.com/modatile) · [GitHub](https://github.com/ModaInnovation/modatile) |
| **modaNitor** | Mac system monitor that explains why your Mac is slow, won't sleep, or lacks power | [Website](https://modainnovation.com/modanitor) · [GitHub](https://github.com/ModaInnovation/modanitor) |
| **modaClean** | Developer & AI coding disk cleaner, folder size map, and related-file app uninstaller | [Website](https://modainnovation.com/modaclean) · [GitHub](https://github.com/ModaInnovation/modaclean) |
| **Moda Hub** | Unified installer and updater for the Moda suite | [Downloads](https://modainnovation.com/downloads) |

---

<sub>Other product names are trademarks of their respective owners. Moda Innovation is not affiliated with them.</sub>
