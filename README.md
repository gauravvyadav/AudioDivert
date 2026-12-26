# Audio Divert

A native macOS menu bar utility for routing per-app audio to individual or multiple output devices simultaneously using **CoreAudio Process Taps** — with no virtual audio drivers and no Screen Recording permission.

<p>
  <img alt="macOS 14.2+" src="https://img.shields.io/badge/macOS-14.2+-0071E3?style=flat-square&logo=apple&logoColor=white" />
  <img alt="Swift 5" src="https://img.shields.io/badge/Swift-5-F05138?style=flat-square&logo=swift&logoColor=white" />
  <img alt="License: MIT" src="https://img.shields.io/badge/License-MIT-green?style=flat-square" />
</p>

---

## Overview

macOS only lets you choose one system-wide output device at a time. **Audio Divert** lives quietly in your menu bar and lets you send any running app to its own speaker, headphones, USB interface, or HDMI/DisplayPort display — or broadcast all system audio across multiple speakers at once with drift compensation.

Because it uses macOS 14.2's native `AudioHardwareCreateProcessTap` (`CATapDescription`) API and private CoreAudio Aggregate Devices, your system default output is never hijacked and no kernel extensions or virtual drivers (like BlackHole) are required.

## Screenshots

| Apps Routing | Multi-Speaker Selector | Speakers & Volume |
| :---: | :---: | :---: |
| ![Apps Routing](docs/screenshots/apps-routing.png) | ![Multi-Speaker Selector](docs/screenshots/multi-speaker-select.png) | ![Speakers](docs/screenshots/speakers.png) |

## Features

- **Per-App Output Routing** — Route individual apps (including Safari, Chrome, and Chromium PWAs) to one or multiple specific output devices using a multi-select speaker popover.
- **Multi-Speaker Mode** — Play system and app audio on all selected speakers simultaneously with hardware drift compensation. Toggling it off automatically restores each app's saved single-speaker route.
- **Per-App & Per-Speaker Volume** — Real-time volume sliders and mute controls for every routed app and speaker, including HDMI/DisplayPort displays via software gain scaling.
- **Global Mute** — Mute or unmute every app and output device in one click.
- **Active Audio Detection** — Detects apps currently playing audio (`kAudioProcessPropertyIsRunningOutput`), highlights them with a **Playing** badge, and floats them to the top.
- **Native macOS Design** — Adapts cleanly to Light and Dark Mode using standard macOS colors and controls.
- **Resilient & Lightweight** — Handles device hot-plugging, app termination, and sleep/wake cycles cleanly with zero third-party runtime dependencies.

## Requirements

- macOS 14.2 or later (Apple Silicon)
- Xcode or Apple Command Line Tools (`swiftc`) for building from source

## Installation

### Homebrew (Recommended)

```bash
brew tap gauravvyadav/tap
brew trust gauravvyadav/tap
brew install --cask gauravvyadav/tap/audiodivert
```

To update later:

```bash
brew upgrade --cask audiodivert
```

### Download Release

1. Download `AudioDivert.zip` from the [latest release](https://github.com/gauravvyadav/AudioDivert/releases/latest).
2. Unzip and move **AudioDivert.app** into `/Applications`.
3. If macOS displays a Gatekeeper warning (releases are ad-hoc signed rather than notarized), clear the quarantine attribute once:

   ```bash
   xattr -cr /Applications/AudioDivert.app
   ```

4. Launch **Audio Divert** and grant **System Audio Recording** permission when prompted.

### Build from Source

Open `AudioDivert.xcodeproj` in Xcode and build, or compile from the command line:

```bash
git clone https://github.com/gauravvyadav/AudioDivert.git
cd AudioDivert

mkdir -p build/AudioDivert.app/Contents/MacOS build/AudioDivert.app/Contents/Resources

swiftc -O -swift-version 5 \
  -sdk "$(xcrun --show-sdk-path)" \
  -target arm64-apple-macosx14.2 \
  -o build/AudioDivert.app/Contents/MacOS/AudioDivert \
  AudioDivert/*.swift

cp AudioDivert/Info.plist build/AudioDivert.app/Contents/Info.plist
codesign --force --deep --sign - --entitlements AudioDivert/AudioDivert.entitlements build/AudioDivert.app
open build/AudioDivert.app
```

> **Note:** On environments where the default Command Line Tools SDK requires Xcode's `SwiftUIMacros` plugin, pass `-sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk` to `swiftc`.

## Architecture

```text
AudioDivert/
├── AudioDivertApp.swift       # SwiftUI entry point
├── AppDelegate.swift          # Menu bar status item, popover, and lifecycle
├── ContentView.swift          # Native macOS popover interface
├── AudioManager.swift         # Devices, routes, persistence, and volume control
├── AudioRoutingEngine.swift   # Real-time safe CoreAudio Process Tap engine
├── AudioMonitor.swift         # Device hot-plug, app quit, and sleep/wake handling
├── CoreAudioHelpers.swift     # Safe CoreAudio property helpers and logging
├── UpdateManager.swift        # In-app version checking and updates
└── Assets.xcassets/           # App icon and accent color
```

## Contributing

Issues and pull requests are welcome. Please keep changes minimal, follow standard Swift/macOS conventions, and ensure the project builds cleanly without introducing external runtime dependencies.

## License

Licensed under the [MIT License](LICENSE).
