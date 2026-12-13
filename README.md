<img src="assets/icon.svg" width="64" height="64" alt="Velvet">

# Velvet

Native macOS (Tahoe 26+) now-playing app for your Lock Screen, Desktop, and Menu Bar. Works with YouTube Music in any browser, Spotify, Apple Music, and anything else that publishes to macOS Now Playing.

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

Requires macOS 26+ and Xcode 26+.

```sh
./scripts/build.sh
cp -R build/Velvet.app /Applications/Velvet.app
open /Applications/Velvet.app
```

Grant **System Audio Recording** when prompted so the live waveform reacts to playback.

## License

MIT — see [LICENSE](LICENSE).
