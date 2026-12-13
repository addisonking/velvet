<img src="assets/icon.svg" width="64" height="64" alt="Velvet">

# Velvet

Native macOS (Tahoe 26+) and Windows 11 (x64 / ARM64) now-playing app for your Lock Screen, Desktop, and Menu Bar / Taskbar. Works with YouTube Music in any browser, Spotify, Apple Music, and anything else that publishes to system media controls.

![Lock Screen](assets/promo-lock.png)

| Lock Screen Lyrics | Desktop |
| --- | --- |
| ![Lock Screen Lyrics](assets/promo-lyrics.png) | ![Desktop](assets/promo-desktop.png) |

![Desktop Lyrics](assets/promo-desktop-lyrics.png)

## Features

- **Lock Screen** — full-screen artwork, system clock, glass player, synced lyrics, and optional display keep-awake.
- **Desktop** — drifting blurred artwork backdrop and centered artwork card with hover controls and side-by-side lyrics.
- **Menu Bar** — the current song; click for a Liquid Glass now playing panel (artwork, lyrics, controls, output), right-click for toggles.
- **Lyrics & Waveform** — time-synced lyrics via LRCLIB and a real-time FFT audio waveform.
- **Music-only filter** — ignores regular browser videos and video players by default.

## Build & Run

### macOS

Requires macOS 26+ and Xcode 26+.

```sh
./scripts/build.sh
cp -R build/Velvet.app /Applications/Velvet.app
open /Applications/Velvet.app
```

Grant **System Audio Recording** when prompted so the live waveform reacts to playback.

### Windows 11

Download `Velvet-Setup-x64.exe` (or `-arm64`) from the [latest release](https://github.com/addisonking/velvet/releases/latest) and run it. It installs per user, no admin needed. The installer isn't code signed yet, so SmartScreen asks first: **More info → Run anyway**.

To build it yourself (Tauri v2, Rust + WebView2), on Windows with `bun` and Rust:

```powershell
.\windows\scripts\build.ps1 -Arch x64
.\windows\build\Velvet-Setup-x64.exe
```

Or cross-compile from macOS (with `bun`, `cargo-xwin`, `llvm`, `lld` and `makensis`):

```sh
./windows/scripts/build.sh x64
```

## Updates

Velvet checks GitHub releases on launch, and on demand from **Check for Updates…** in the app menu or Settings. Updates are signed (ed25519; the key never leaves the maintainer's keychain) and install in place, so keep Velvet in `/Applications`. On Windows it also checks every 12 hours and installs from the tray menu or Settings. Copies from before the updater shipped update by hand, once.

## Releasing

Merge a `feat`/`fix`/`perf` PR to `main`, then run `./scripts/release.sh`. CI builds an unsigned draft on every push to main; the script waits for it, signs it locally, and publishes it. See [AGENTS.md](AGENTS.md).

## License

MIT — see [LICENSE](LICENSE).
