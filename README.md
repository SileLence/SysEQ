# SysEQ

A native macOS system-wide parametric equalizer living in your menu bar, powered by Core Audio Process Taps and a 64-bit C DSP engine.

![macOS 14.2+](https://img.shields.io/badge/macOS-14.2%2B-blue)
![Swift](https://img.shields.io/badge/Swift-5-orange)
![C DSP](https://img.shields.io/badge/DSP-64--bit%20C-lightgrey)

![SysEQ Main Window](docs/gui.png)

## Features

- **System-Wide Audio Equalization** — Captures global macOS audio output via Core Audio Process Taps (`AudioHardwareCreateProcessTap`) and routes it through a private Aggregate Device with drift compensation—no virtual audio drivers (like BlackHole or Soundflower) required.
- **Up to 24 Parametric Bands** — Real-time, click-free parameter smoothing in a lock-free 64-bit (`double`) C DSP engine (`20 Hz – 20 kHz`, `±30 dB` gain, `Q 0.025 – 40.0`).
- **7 Filter Types & Variable Slopes** — `Bell`, `Low Shelf`, `High Shelf`, `Low Cut`, `High Cut`, `Notch`, and `Tilt Shelf`, with selectable slopes (`6`, `12`, `18`, `24`, `36`, `48 dB/oct`) for shelf and cut filters.
- **2× Elliptic Polyphase Oversampling** — Automatically engages at sample rates below `88.2 kHz` using Vicanek matched digital filter math for accurate high-frequency response near Nyquist.
- **Per-Band Channel Routing** — Process `Stereo`, `Left`, or `Right` independently, with dual L/R combined response curves displayed automatically when split channels are active.
- **Pre/Post Real-Time Spectrum Analyzer (RTA)** — 8192-point `vDSP` stereo average-power FFT backed by a lock-free C ring buffer.
- **Interactive Graph & Precision Controls** —
  - Click empty graph space to add a band (filter type defaults smartly by frequency)
  - Drag nodes to adjust frequency and gain (or resonance on pass filters)
  - Scroll over a node to adjust `Q` (or slope on cut filters)
  - Drag across empty space for marquee multi-band selection (bulk enable/bypass/delete)
  - Right-click nodes for quick filter/slope/channel changes, or right-click empty space to deselect
  - Click `FREQ`, `GAIN`, `Q`, or `OUT` values to type exact numbers, use `-`/`+` fine buttons, or scroll
  - Switch vertical scale (`±6 dB`, `±12 dB`, `±18 dB`, `±30 dB`)
- **Menu Bar Workflow & Presets** — Left-click the menu bar icon to open/focus the editor, or right-click for quick bypass, engine toggle, presets, **Always on Top**, and **Launch at Login** (`SMAppService`).

## Requirements

- **macOS 14.2 (Sonoma)** or later (Apple Silicon & Intel)
- **System Audio Recording permission (Required)** — SysEQ needs access to system audio recording (`NSAudioCaptureUsageDescription`) to capture and equalize macOS audio. **Without this permission, the app will not work.**

> **Note:** Because SysEQ uses Core Audio Process Taps (`com.apple.security.app-sandbox = false`), it runs unsandboxed. Release builds use ad-hoc signing (`CODE_SIGN_IDENTITY = "-"`).

## Installation & First Launch

1. Download `SysEQ.app` (from GitHub Releases or build it from source) and move it to `/Applications`.
2. **Remove Gatekeeper quarantine** (because the release is ad-hoc signed and not notarized with a paid Apple Developer ID):
   ```bash
   xattr -cr /Applications/SysEQ.app
   ```
   *(Alternatively, try opening the app once, then go to **System Settings → Privacy & Security** and click **Open Anyway**.)*
3. **Grant System Audio Recording access** when macOS prompts on first launch—or enable it manually in **System Settings → Privacy & Security → System Audio Recording Only** (you can also click the **Grant Access** button inside SysEQ). Without this permission, audio capture and equalization will not function.

## Building from Source

### Requirements
- Xcode 16+ (or Xcode command line tools with macOS SDK)

### Build `.app` (Release)

```bash
xcodebuild build \
  -project SysEQ.xcodeproj \
  -scheme SysEQ \
  -configuration Release \
  -derivedDataPath ./build/DerivedData \
  -destination 'generic/platform=macOS'
```

The built application bundle will be located at:
`./build/DerivedData/Build/Products/Release/SysEQ.app`

To install it locally, copy `SysEQ.app` to `/Applications`.

### Run Unit Tests

```bash
xcodebuild test \
  -project SysEQ.xcodeproj \
  -scheme SysEQ \
  -destination 'platform=macOS'
```

## Project Structure

```text
SysEQ/
├── App/          # Application entry point & lifecycle (SysEQApp.swift)
├── Audio/        # Core Audio Process Tap engine, DSP wrapper, vDSP RTA
├── DSP/          # 64-bit C DSP engine & lock-free stereo ring buffer
├── Models/       # EQ data models, constraints, observable store
├── Storage/      # JSON persistence (~/Library/Application Support/SysEQ/)
├── System/       # Menu bar controller & Launch at Login manager
├── UI/           # SwiftUI EQ graph, band inspector, precision controls
└── Assets.xcassets
SysEQTests/       # DSP, spectrum, coordinate space, and persistence unit tests
```

## Configuration Storage

User state (`state.json`) and presets (`presets.json`) are stored in:

```text
~/Library/Application Support/SysEQ/
```
