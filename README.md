# Tuner

A native macOS IPTV client built with **SwiftUI + AppKit**, designed around **Xtream Codes**.

## Features

- **Xtream Codes First**: Full support for `player_api.php`, Live TV (`get_live_*`), Movies (`get_vod_*` + `get_vod_info`), Series (`get_series*` + `get_series_info` with seasons & episodes), fast per-channel Short EPG (`get_short_epg`), full schedule & archive (`get_simple_data_table`), XMLTV timeline guide (`xmltv.php`, gzipped or plain), and Timeshift / Catch-up playback (`/timeshift/...`).
- **Multi-Account + Keychain Security**: Add, test, edit, switch, and refresh multiple Xtream servers. Passwords are stored in **macOS Keychain** (`Security.framework`), never in plaintext files.
- **Native macOS Player**: Hardware-accelerated `AVPlayer` with auto-hiding HUD, live badge, audio & subtitle track switching, aspect ratio cycling, VOD scrubbing & resume progress, stream diagnostics popover (resolution, indicated/observed bitrate, dropped frames, stalls), and automatic reconnect for live drops.
- **Floating Mini-Player**: Always-on-top 16:9 AppKit `NSPanel` (`⌘P`).
- **External Player Handoff**: One-click open in **IINA**, **VLC**, or **mpv** for raw `.ts`, `.mkv`, or codecs not supported by `AVPlayer` (with optional auto-fallback in Settings).
- **Local Caching**: Disk + memory image cache for channel logos and posters, plus cached Xtream catalogs for instant launch.

## Project Structure

- `Sources/TunerCore/` — Pure `Foundation` models, Xtream Codes REST client, XMLTV streaming parser, and gzip decompressor.
- `Sources/Tuner/` — macOS SwiftUI + AppKit app (Keychain, persistence, `AVPlayer` engine, floating mini-player, views).
- `Tests/TunerCoreTests/` — Unit tests for URL normalization, stream/timeshift URL builders, base64 EPG decoding, account expiry helpers, and XMLTV parsing.
- `build.sh` — Builds `dist/Tuner.app` with iconset and ad-hoc codesigning on macOS.
- `.github/workflows/build.yml` — Runs `swift test` and builds `Tuner-macOS.zip` on `macos-latest`.

## Building on macOS

Requires **macOS 14 (Sonoma)** or later and Xcode 15+ (or Xcode Command Line Tools).

```bash
# Run unit tests
swift test

# Build & bundle dist/Tuner.app
chmod +x build.sh
./build.sh release

# Open directly in Xcode
open Package.swift
```

## Stream Format Tip

- **HLS (`.m3u8`)** *(default)* plays natively inside Tuner via `AVPlayer`.
- **MPEG-TS (`.ts`)** works best via **IINA**, **VLC**, or **mpv** — toggle auto-handoff in **Settings → External Player Handoff** if your provider only serves `.ts`.

## Keyboard Shortcuts

Shortcuts are handled by a single local key monitor and work in the main window, the mini-player and fullscreen. They are ignored when nothing is loaded, in any other window (Settings, Keyboard Shortcuts), while typing in a text field, while a list/sidebar or control has focus, or when a sheet, alert, popover, menu or detail overlay is open. Tab, Return/Enter and ⌘/⌃/⌥ combinations are never handled. The full, generated list is also available from **Help → Keyboard Shortcuts** and **Settings → Keyboard Shortcuts**.

| Action | Shortcut |
|---|---|
| Play / Pause (Retry if failed, Replay if ended) | `Space` / `K` |
| Stop Playback | `⌘.` |
| Floating Mini-Player | `P` / `⌘P` |
| Video Fullscreen | `F` |
| Exit Fullscreen | `Esc` |
| Stream Info | `I` |
| Seek −10s / +10s (movies & episodes) | `←` / `→` |
| Seek −60s / +60s (movies & episodes) | `⇧←` / `⇧→` |
| Seek −30s / +30s (movies & episodes) | `J` / `L` |
| Jump to 0%–90% (movies & episodes) | `0`–`9` |
| Jump to Start | `Home` |
| Playback Speed Up / Down (VOD) | `]` / `[`, `>` / `<`, `.` / `,` |
| Reset Playback Speed (1×) | `\` |
| Volume +5% / −5% | `=` / `+` / `−`, `⇧↑` / `⇧↓` |
| Volume +5% / −5% (movies & episodes) | `↑` / `↓` |
| Mute / Unmute | `M` |
| Cycle Subtitles (including Off) | `C` |
| Cycle Audio Tracks | `A` |
| Cycle Aspect Ratio | `Z` / `⇧⌘A` |
| Previous / Next Channel (Live) | `↑` / `↓`, `N` / `⇧N` |
| Previous Live Channel | `Delete` |
| Start / Stop Recording (Live, VLCKit) | `R` |
| Next / Previous Episode | `N` / `⇧N` |
| Refresh Active Account | `⌘R` |
| Add Xtream Account | `⌘N` |
| Open in External Player | `⇧⌘O` |
| Switch Section | `⌘1` – `⌘7` |
