# MAX Tracker Flat Export Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Finish MAX Tracker so a user can track subjects (with manual handoff + ease), optionally auto-zoom, pick aspect ratio, and export a flat ProRes/HEVC movie for Final Cut Pro.

**Architecture:** Extend `ReframeCore` with segment merging, framing presets, and a flat reframe export pipeline. Evolve `Apps/TrackerApp` from the current scaffold (open / detect / track / FCPXML) into the primary UX. No FxPlug in this phase.

**Tech Stack:** Swift 6, SwiftUI, AVFoundation, Metal (`ReframeEngine`), Vision (`SubjectTracker`), macOS 14+, SwiftPM (`Package.swift`).

## Global Constraints

- Build with Xcode toolchain: `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`
- Prefer `swift test` / `swift run validate`; footage under `GoPro Card Copy/` and `Reference/` / `output/` are gitignored
- Reuse `ReframeCore` types (`CameraPose`, `CameraKeyframe`, `SubjectSample`, `SubjectTracker`, `KeyframeSynthesis`) — do not duplicate math in the app
- Export audio must be pumped **concurrently** with video (same lesson as `VideoStitcher`)
- Rectilinear projection only for export in this phase
- Commit at the end of each task without asking (project rule)

---

## File map

| File | Role |
|------|------|
| `Sources/ReframeCore/Framing.swift` | Aspect presets + custom size → output width/height |
| `Sources/ReframeCore/TrackSegment.swift` | Segment model + merge-with-ease into keyframe list |
| `Sources/ReframeCore/KeyframeSynthesis.swift` | Add auto-zoom + pose-at-time interpolation helpers |
| `Sources/ReframeCore/FlatVideoExporter.swift` | Equirect `.mov` → flat reframe encode |
| `Sources/validate/main.swift` | Checks for framing, merge ease, exporter smoke |
| `Apps/TrackerApp/TrackerAppMain.swift` | UI: scrub, click-track, segments, aspect, export flat |
| `Tests/ReframeCoreTests/FramingTests.swift` | Unit tests for framing + segment merge |

---

### Task 1: Framing presets + custom size

**Files:**
- Create: `Sources/ReframeCore/Framing.swift`
- Create: `Tests/ReframeCoreTests/FramingTests.swift`
- Modify: `Sources/validate/main.swift` (add framing checks)

**Interfaces:**
- Produces:
  ```swift
  public enum AspectPreset: String, Sendable, CaseIterable {
      case sixteenNine, nineSixteen, oneOne, fourFive
  }
  public struct OutputFraming: Sendable, Equatable {
      public var width: Int
      public var height: Int
      public static func preset(_ p: AspectPreset, longEdge: Int) -> OutputFraming
      public static func custom(width: Int, height: Int) throws -> OutputFraming
  }
  ```
- `custom` throws if width/height < 16, odd, or long edge > 7680
- Presets force even dimensions; `sixteenNine` @ longEdge 1920 → 1920×1080

- [ ] **Step 1: Write failing tests**

```swift
import XCTest
@testable import ReframeCore

final class FramingTests: XCTestCase {
    func testSixteenNinePreset() {
        let f = OutputFraming.preset(.sixteenNine, longEdge: 1920)
        XCTAssertEqual(f.width, 1920)
        XCTAssertEqual(f.height, 1080)
    }

    func testCustomRejectsOdd() {
        XCTAssertThrowsError(try OutputFraming.custom(width: 1921, height: 1080))
    }
}
```

- [ ] **Step 2: Run tests — expect fail (types missing)**

```bash
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
cd /Users/wmichelinz/Code/GoPro360Video
swift test --filter FramingTests 2>&1 | tail -20
```

Expected: compile error or test failure (missing `OutputFraming`).

- [ ] **Step 3: Implement `Framing.swift`**

```swift
import Foundation

public enum AspectPreset: String, Sendable, CaseIterable, Identifiable {
    case sixteenNine = "16:9"
    case nineSixteen = "9:16"
    case oneOne = "1:1"
    case fourFive = "4:5"
    public var id: String { rawValue }
}

public enum FramingError: Error, LocalizedError {
    case invalidSize(String)
    public var errorDescription: String? {
        if case .invalidSize(let m) = self { return m }
        return nil
    }
}

public struct OutputFraming: Sendable, Equatable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public static func preset(_ p: AspectPreset, longEdge: Int = 1920) -> OutputFraming {
        let e = max(16, longEdge - (longEdge % 2))
        switch p {
        case .sixteenNine: return .init(width: e, height: even((e * 9) / 16))
        case .nineSixteen: return .init(width: even((e * 9) / 16), height: e)
        case .oneOne: return .init(width: e, height: e)
        case .fourFive:
            // long edge is height for portrait 4:5
            return .init(width: even((e * 4) / 5), height: e)
        }
    }

    public static func custom(width: Int, height: Int) throws -> OutputFraming {
        guard width >= 16, height >= 16 else {
            throw FramingError.invalidSize("min 16×16")
        }
        guard width % 2 == 0, height % 2 == 0 else {
            throw FramingError.invalidSize("width and height must be even")
        }
        guard max(width, height) <= 7680 else {
            throw FramingError.invalidSize("long edge must be ≤ 7680")
        }
        return .init(width: width, height: height)
    }

    private static func even(_ v: Int) -> Int { max(16, v - (v % 2)) }
}
```

- [ ] **Step 4: Run tests — expect pass**

```bash
swift test --filter FramingTests 2>&1 | tail -20
```

- [ ] **Step 5: Commit**

```bash
git add Sources/ReframeCore/Framing.swift Tests/ReframeCoreTests/FramingTests.swift Sources/validate/main.swift
git commit -m "Add output framing presets and custom size validation."
```

---

### Task 2: Track segments + ease merge

**Files:**
- Create: `Sources/ReframeCore/TrackSegment.swift`
- Modify: `Tests/ReframeCoreTests/FramingTests.swift` (or new `SegmentTests.swift`)
- Modify: `Sources/ReframeCore/KeyframeSynthesis.swift` — add `pose(at:in:)` interpolation

**Interfaces:**
- Produces:
  ```swift
  public struct TrackSegment: Sendable, Identifiable, Equatable {
      public var id: UUID
      public var startTime: Double
      public var endTime: Double
      public var keyframes: [CameraKeyframe]
  }
  public enum SegmentTimeline {
      /// Merge segments sorted by startTime. Between segment i end and i+1 start,
      /// insert ease over `easeSeconds` (default 0.5) blending last pose of i → first of i+1.
      /// Overlapping ranges: later segment wins after its startTime.
      public static func mergedKeyframes(
          segments: [TrackSegment],
          easeSeconds: Double = 0.5,
          sampleRate: Double = 30
      ) -> [CameraKeyframe]
  }
  public enum KeyframeSynthesis {
      public static func pose(at time: Double, in keys: [CameraKeyframe]) -> CameraPose
  }
  ```

- [ ] **Step 1: Write failing test for ease**

```swift
func testMergeEaseBlendsPan() {
    let a = TrackSegment(
        startTime: 0, endTime: 2,
        keyframes: [
            CameraKeyframe(timeSeconds: 0, pose: CameraPose(panDeg: 0, tiltDeg: 0, fovDeg: 90)),
            CameraKeyframe(timeSeconds: 2, pose: CameraPose(panDeg: 0, tiltDeg: 0, fovDeg: 90))
        ]
    )
    let b = TrackSegment(
        startTime: 2, endTime: 4,
        keyframes: [
            CameraKeyframe(timeSeconds: 2, pose: CameraPose(panDeg: 90, tiltDeg: 0, fovDeg: 90)),
            CameraKeyframe(timeSeconds: 4, pose: CameraPose(panDeg: 90, tiltDeg: 0, fovDeg: 90))
        ]
    )
    let keys = SegmentTimeline.mergedKeyframes(segments: [a, b], easeSeconds: 0.5, sampleRate: 10)
    let mid = keys.first { abs($0.timeSeconds - 2.25) < 0.06 }
    XCTAssertNotNil(mid)
    XCTAssertGreaterThan(mid!.pose.panDeg, 10)
    XCTAssertLessThan(mid!.pose.panDeg, 80)
}
```

- [ ] **Step 2: Run test — expect fail**

```bash
swift test --filter testMergeEaseBlendsPan 2>&1 | tail -20
```

- [ ] **Step 3: Implement `TrackSegment.swift` + `pose(at:in:)`**

Ease: for `t` in `[handoff, handoff+ease]`, `u = smoothstep((t-handoff)/ease)`, lerp pan via shortest-arc, lerp tilt/fov linearly. Append remaining segment B keys after ease end (shift not required — times already absolute).

`pose(at:in:)`: binary-search neighboring keyframes; shortest-arc lerp pan; linear tilt/roll/fov.

- [ ] **Step 4: Run tests — expect pass**

```bash
swift test --filter SegmentTests 2>&1 | tail -20
# or FramingTests if tests live there
```

- [ ] **Step 5: Commit**

```bash
git add Sources/ReframeCore/TrackSegment.swift Sources/ReframeCore/KeyframeSynthesis.swift Tests/ReframeCoreTests/
git commit -m "Add track segments with eased handoff keyframe merge."
```

---

### Task 3: Optional auto-zoom in keyframe synthesis

**Files:**
- Modify: `Sources/ReframeCore/KeyframeSynthesis.swift`
- Modify: `Tests/ReframeCoreTests/` (add auto-zoom test)

**Interfaces:**
- Change `synthesize` signature to:
  ```swift
  public static func synthesize(
      track: [SubjectSample],
      fovDeg: Float = 90,
      autoZoom: Bool = false,
      targetBoxFraction: Float = 0.35,
      minFovDeg: Float = 35,
      maxFovDeg: Float = 120,
      deadZoneFraction: Float = 0.02,
      smoothTime: Float = 0.35,
      maxKeyframeInterval: Double = 1.0
  ) -> [CameraKeyframe]
  ```
- When `autoZoom == false`, behavior identical to today (`fovDeg` constant).
- When `true`, each sample sets target FOV from `boxSize` vs `targetBoxFraction`, clamped to `[minFovDeg, maxFovDeg]`, smoothed with same damper as pan/tilt.

- [ ] **Step 1: Failing test**

```swift
func testAutoZoomIncreasesWhenSubjectSmall() {
    let track = [
        SubjectSample(timeSeconds: 0, equirectUV: .init(0.5, 0.5), boxSize: .init(0.05, 0.05)),
        SubjectSample(timeSeconds: 1, equirectUV: .init(0.5, 0.5), boxSize: .init(0.05, 0.05))
    ]
    let keys = KeyframeSynthesis.synthesize(track: track, fovDeg: 90, autoZoom: true, targetBoxFraction: 0.35)
    XCTAssertLessThan(keys.last!.pose.fovDeg, 90) // zoom in (smaller FOV)
}
```

Exact FOV math: `targetFov = clamp(fovDeg * (max(box.x, box.y) / targetBoxFraction), min, max)` starting from base `fovDeg` as the FOV when box == targetBoxFraction.

- [ ] **Step 2: Run — expect fail/wrong FOV**

- [ ] **Step 3: Implement auto-zoom branch in `synthesize`**

- [ ] **Step 4: Run — expect pass; also run existing synthesize callers compile (`TrackerApp`)**

```bash
swift build -c release --product TrackerApp 2>&1 | tail -20
```

- [ ] **Step 5: Commit**

```bash
git add Sources/ReframeCore/KeyframeSynthesis.swift Tests/ReframeCoreTests/
git commit -m "Add optional auto-zoom to keyframe synthesis."
```

---

### Task 4: Flat video exporter

**Files:**
- Create: `Sources/ReframeCore/FlatVideoExporter.swift`
- Modify: `Sources/validate/main.swift` — optional smoke if `output/GS010063_fixed.mov` exists (SKIP if missing)

**Interfaces:**
```swift
public struct FlatExportOptions: Sendable {
    public var framing: OutputFraming
    public var useHEVC: Bool // false → ProRes 422
    public var progress: (@Sendable (Double) -> Void)?
    public init(framing: OutputFraming, useHEVC: Bool = false, progress: (@Sendable (Double) -> Void)? = nil)
}

public enum FlatVideoExporter {
    public static func export(
        equirectURL: URL,
        outputURL: URL,
        keyframes: [CameraKeyframe],
        options: FlatExportOptions
    ) async throws
}
```

Algorithm:
1. `AVAsset` load duration, video + audio tracks, fps.
2. Reader: video `32BGRA`; optional audio passthrough on **same** writer session.
3. Writer: video sized to `framing`; ProRes 422 or HEVC; `expectsMediaDataInRealTime = false`.
4. Pump video + audio **concurrently** (copy pattern from `VideoStitcher`).
5. For each video frame at time `t`: `TextureIO`/`CVMetal` → `ReframeEngine.reframe(..., pose: KeyframeSynthesis.pose(at:t, in:keyframes))` → append pixel buffer.
6. If `keyframes` empty, use `CameraPose.default` for all frames.

- [ ] **Step 1: Add validate smoke (SKIP without file)**

```swift
static func checkFlatExportSmoke() async -> Int {
    let root = findRepoRoot()
    let src = root.appendingPathComponent("output/GS010063_fixed.mov")
    guard FileManager.default.fileExists(atPath: src.path) else {
        print("SKIP  flat export smoke (no output/GS010063_fixed.mov)")
        return 0
    }
    let out = root.appendingPathComponent("output/flat_smoke.mov")
    let framing = OutputFraming.preset(.sixteenNine, longEdge: 1280)
    let keys = [
        CameraKeyframe(timeSeconds: 0, pose: .default),
        CameraKeyframe(timeSeconds: 2, pose: CameraPose(panDeg: 30, tiltDeg: 0, fovDeg: 90))
    ]
    do {
        try await FlatVideoExporter.export(
            equirectURL: src, outputURL: out, keyframes: keys,
            options: FlatExportOptions(framing: framing, useHEVC: true)
        )
        return check("flat export smoke", FileManager.default.fileExists(atPath: out.path))
    } catch {
        return check("flat export smoke", false, error.localizedDescription)
    }
}
```

- [ ] **Step 2: Run validate — expect FAIL (missing exporter)**

```bash
swift run -c release validate 2>&1 | tail -30
```

- [ ] **Step 3: Implement `FlatVideoExporter.swift`**

Mirror writer/ready-callback structure from `VideoStitcher` (async Metal off writer queue; concurrent audio). Keep `maxInFlight` small (2).

- [ ] **Step 4: Run validate — expect PASS or SKIP**

```bash
swift run -c release validate 2>&1 | tail -30
```

If smoke file missing, manually:

```bash
swift build -c release --product stitcher
# ensure output/GS010063_fixed.mov exists from prior work, then re-run validate
```

- [ ] **Step 5: Commit**

```bash
git add Sources/ReframeCore/FlatVideoExporter.swift Sources/validate/main.swift
git commit -m "Add flat reframe video exporter for Tracker delivery."
```

---

### Task 5: TrackerApp MVP — scrub, click-track, aspect, one segment

**Files:**
- Modify: `Apps/TrackerApp/TrackerAppMain.swift` (split into extra files only if > ~400 lines; prefer `TrackerModel` + views in same target)

**Behavior:**
- Timeline slider `0...duration`; scrub updates `currentTime` and preview frame from asset.
- Click on preview: convert click → subject seed (use detection hit-test if near a box; else small default box around click mapped to equirect UV via existing `perspectivePointToEquirectUV` / inverse helpers — expose a public helper on `SubjectTracker` if needed: `equirectUV(fromPerspectivePoint:pose:aspect:)`).
- “Track from playhead” builds one `TrackSegment` and replaces `segments` / merged `keyframes`.
- Aspect picker: presets + custom width/height fields bound to `OutputFraming`.
- Auto-zoom toggle (default off) passed into `synthesize`.
- Preview size follows framing aspect (letterbox in UI).
- Replace primary export button: **Export Flat Movie…** calling `FlatVideoExporter` (keep FCPXML behind a secondary menu if cheap).

- [ ] **Step 1: Build current app baseline**

```bash
swift build -c release --product TrackerApp 2>&1 | tail -20
```

Expected: success (scaffold already builds).

- [ ] **Step 2: Implement scrub + frame refresh**

On slider change: `AVAssetImageGenerator` at `currentTime` → equirect texture → `refreshPreview()`.

- [ ] **Step 3: Click-to-seed + track into single segment**

Wire `onTapGesture` location in preview coordinates → normalized perspective point → equirect UV → `SubjectTracker.trackSubject` from `currentTime` → `KeyframeSynthesis.synthesize(autoZoom:)` → `TrackSegment` → `keyframes = SegmentTimeline.mergedKeyframes(segments:)`.

- [ ] **Step 4: Aspect controls + preview aspect**

- [ ] **Step 5: Manual run**

```bash
swift run -c release TrackerApp
```

Open `output/GS010063_fixed.mov`, scrub, click subject, confirm preview follows after track.

- [ ] **Step 6: Commit (Checkpoint 2)**

```bash
git add Apps/TrackerApp Sources/ReframeCore/SubjectTracker.swift
git commit -m "Checkpoint 2: Tracker MVP with scrub, click-track, and aspect preview."
```

---

### Task 6: Multi-segment handoff + ease UI

**Files:**
- Modify: `Apps/TrackerApp/TrackerAppMain.swift`
- Ensure `TrackSegment` list visible (colored ranges on timeline)

**Behavior:**
- “Track from playhead” **appends** a segment starting at playhead (does not wipe earlier segments unless user hits Clear).
- Ease duration control (default 0.5s) recomputes `mergedKeyframes`.
- Clear Segments button.
- Status shows segment count + ease.

- [ ] **Step 1: Append-segment logic + UI controls**

- [ ] **Step 2: Manual test handoff**

Track subject A from t=0; scrub to mid clip; track subject B; confirm merged path eases in preview when scrubbing across handoff.

- [ ] **Step 3: Commit (Checkpoint 3)**

```bash
git add Apps/TrackerApp
git commit -m "Checkpoint 3: Multi-segment tracking with adjustable ease handoff."
```

---

### Task 7: Export flat movie from TrackerApp

**Files:**
- Modify: `Apps/TrackerApp/TrackerAppMain.swift`
- Modify: `README.md` — Tracker usage section

**Behavior:**
- Export panel: choose destination; use current framing + HEVC/ProRes toggle.
- Progress in `status`; cancel via `Task` cancellation if straightforward (otherwise document cancel = quit for v1).
- On success, reveal in Finder.

- [ ] **Step 1: Wire Export Flat Movie…**

```swift
try await FlatVideoExporter.export(
    equirectURL: url,
    outputURL: out,
    keyframes: keyframes,
    options: FlatExportOptions(framing: framing, useHEVC: useHEVC) { p in
        Task { @MainActor in self.status = String(format: "Export… %.0f%%", p * 100) }
    }
)
```

- [ ] **Step 2: End-to-end**

Export 1280×720 HEVC from tracked clip; open in QuickTime/FCP; confirm framing and audio.

- [ ] **Step 3: Update README Tracker section** (open / track / handoff / export)

- [ ] **Step 4: Commit (Checkpoint 4)**

```bash
git add Apps/TrackerApp README.md
git commit -m "Checkpoint 4: Flat movie export from Tracker at chosen aspect."
```

---

## Spec coverage checklist

| Spec requirement | Task |
|------------------|------|
| Open stitched 360, scrub | 5 |
| Click-track → keyframes | 5 |
| Manual handoff + ease | 2, 6 |
| Optional auto-zoom default off | 3, 5 |
| Presets + custom aspect | 1, 5, 7 |
| Flat ProRes/HEVC export + audio | 4, 7 |
| Git checkpoints 2–4 | 5, 6, 7 commits |
| No FxPlug this phase | honored |
| Lost-track keeps last pose | existing `SubjectTracker` break; surface in UI status in Task 5/6 |

## Execution handoff

Plan complete and saved to `docs/superpowers/plans/2026-08-03-tracker-flat-export.md`.

**Two execution options:**

1. **Subagent-Driven (recommended)** — fresh subagent per task, review between tasks  
2. **Inline Execution** — execute tasks in this session with executing-plans  

Which approach?
