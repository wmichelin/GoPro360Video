# GoPro360Kit

Open-source Swift toolkit for GoPro MAX `.360` footage on macOS — stitch dual-track EAC into leveled equirectangular video, reframe with cinematic camera moves, auto-track subjects, and export Final Cut Pro timelines.

**License:** MIT (see [LICENSE](LICENSE)). Vendored [gpmf-parser](https://github.com/gopro/gpmf-parser) is MIT/Apache-2.0 (see `Sources/CGPMF/`).

## Features

- **Stitcher** — `.360` → 4h×2h equirectangular ProRes 422 HQ (or HEVC), with optional GPMF horizon leveling
- **ReframeCore** — Metal EAC→equirect stitch + equirect→rectilinear/stereographic/panini/tiny-planet reframe (shared library)
- **TrackerApp** — click a subject, auto-track, synthesize camera keyframes, export `.fcpxml`
- **MAX Reframe FxPlug scaffold** — keyframable pan/tilt/roll/FOV for Final Cut Pro (requires Xcode + FxPlug SDK to build)

Multi-resolution: dimensions and fps are derived from the input tracks (not hardcoded to 5.6K/30).

## Requirements

- macOS 14+
- Apple Silicon recommended (Metal)
- [Homebrew Swift](https://formulae.brew.sh/formula/swift) **or** full Xcode (Apple Command Line Tools alone currently have a broken SwiftPM `PackageDescription` on macOS 26)
- Optional: Final Cut Pro for editing; `python3 -m spatialmedia` for spherical metadata injection

```bash
brew install swift
export PATH="/opt/homebrew/opt/swift/bin:$PATH"
```

## Build

```bash
git clone <your-fork-url> GoPro360Kit
cd GoPro360Kit
swift build
swift run validate          # unit checks (no XCTest required)
```

Release stitcher:

```bash
swift build -c release
.build/release/stitcher input.360 output_stitched.mov
# flags: --no-level   --hevc
```

Droplet / Tracker (SwiftUI executables):

```bash
swift run StitcherDroplet
swift run TrackerApp
```

## SwiftPM dependency

```swift
dependencies: [
    .package(url: "https://github.com/<you>/GoPro360Kit.git", from: "0.1.0")
],
targets: [
    .target(name: "MyApp", dependencies: ["ReframeCore"])
]
```

## Final Cut Pro workflow

1. Stitch: `stitcher GS010063.360 GS010063_stitched.mov`
2. Import the `.mov` into FCP
3. For **reframe-as-flat** editing: set clip **Projection Mode = Rectangular** in the Info inspector, add to a standard timeline, apply **MAX Reframe** (once the FxPlug is installed)
4. Or open the stitched clip in **TrackerApp**, track a subject, export `.fcpxml`, drag into FCP

If spherical metadata was not injected, set Projection = Equirectangular manually when you want FCP’s native 360 viewer instead of MAX Reframe.

## FxPlug install

Full Xcode + FxPlug SDK required. See [Apps/ReframePlugin/README.md](Apps/ReframePlugin/README.md), then:

```bash
Scripts/install_plugin.sh path/to/MAXReframe.pluginkit
```

Plugin installs to `~/Library/Plug-Ins/FxPlug/`.

## Development notes

- Metal shaders compile at **runtime** via `MTLDevice.makeLibrary(source:)` so builds work without the offline `metal` compiler.
- Stitch math is a **clean-room** EAC→equirect implementation (not copied from ffmpeg LGPL sources).
- `Reference/` and `GoPro Card Copy/` are gitignored — extract local fixtures with `Scripts/extract_reference.sh`.
- Horizon leveling sign convention is documented in `GPMFLeveling.swift`.

## Gatekeeper / notarization

Unsigned droplet/plugin builds may need **right-click → Open** the first time. Developer ID signing + notarization is the upgrade path if you enroll in the Apple Developer Program.

## Third-party credits

- GoPro [gpmf-parser](https://github.com/gopro/gpmf-parser) (MIT or Apache-2.0)
- GoPro public documentation on MAX EAC / overlap bands
