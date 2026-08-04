# Hold / Center / Static Keyframes Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace fixed/tracking keyframe modes with Hold, Center, and Static, driven from a green-box tooltip, with Hold locking seed screen offset and Center centering the subject.

**Architecture:** Extend `UserKeyframe` / `UserTimeline.compile` with three modes and Hold pan/tilt deltas. TrackerApp removes Track/Add static toolbar buttons; a bar under the seed box runs Hold/Center tracking, adds Static, or deletes box+selected keyframe. Preview/export still consume compiled `[CameraKeyframe]`.

**Tech Stack:** Swift 6, SwiftUI/AppKit, Vision tracking, existing `ReframeCore` (`UserTimeline`, `KeyframeSynthesis`, `SubjectTracker`).

## Global Constraints

- macOS 14+, Metal reframe, default export 16:9 @ 1920 HEVC on (unchanged).
- Do not edit the brainstorming plan file under `.cursor/plans/`.
- Spec: `docs/superpowers/specs/2026-08-03-hold-center-static-keyframes-design.md`.
- Prefer `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` for builds/tests.

## File map

| File | Role |
|------|------|
| `Sources/ReframeCore/UserTimeline.swift` | Modes `hold`/`center`/`static`; Hold deltas; compile paths |
| `Tests/ReframeCoreTests/UserTimelineTests.swift` | Center, Hold offset, Static, ease tests |
| `Apps/TrackerApp/TrackerAppMain.swift` | Box tooltip UI; create/delete flows; list badges |

---

### Task 1: Model + compile (Hold / Center / Static)

**Files:**
- Modify: `Sources/ReframeCore/UserTimeline.swift`
- Modify: `Tests/ReframeCoreTests/UserTimelineTests.swift`

**Interfaces:**
- Produces: `UserKeyframeMode` = `hold | center | static`
- Produces: `UserKeyframe.holdPanDeltaDeg: Float`, `holdTiltDeltaDeg: Float` (0 for non-Hold)
- Produces: `UserTimeline.compile` treats `static` like former `fixed`; `center` like former centered tracking; `hold` = look-at UV + deltas

- [ ] **Step 1: Update failing tests for new modes**

Replace / extend `UserTimelineTests`:

```swift
func testCenterPathLooksAtSubject() { /* mode: .center, pan follows UV */ }
func testHoldAppliesConstantOffsetFromCenter() {
  // Same samples as center; hold deltas (10, -5); hold pan ≈ center pan + 10
}
func testStaticHoldsPose() { /* mode: .static, no samples → constant pose */ }
func testEaseBetweenModes() { /* static → center ease blends */ }
```

- [ ] **Step 2: Run tests — expect compile / enum failures**

Run: `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer && swift test --filter UserTimelineTests`

- [ ] **Step 3: Implement modes + Hold compile**

```swift
public enum UserKeyframeMode: String, Sendable, Equatable, CaseIterable {
    case hold, center, `static`
}
// UserKeyframe: holdPanDeltaDeg, holdTiltDeltaDeg (default 0)
// appendTracking: lookAt(uv); if hold { pan += holdPanDeltaDeg; tilt += holdTiltDeltaDeg }
// switch: .static → appendHold; .hold/.center → appendTracking
```

- [ ] **Step 4: Run tests — expect PASS**

- [ ] **Step 5: Commit**

```bash
git add Sources/ReframeCore/UserTimeline.swift Tests/ReframeCoreTests/UserTimelineTests.swift
git commit -m "Add Hold/Center/Static modes to UserTimeline compile."
```

---

### Task 2: TrackerApp box tooltip + flows

**Files:**
- Modify: `Apps/TrackerApp/TrackerAppMain.swift`

**Interfaces:**
- Consumes: `UserKeyframeMode.hold/.center/.static`, Hold deltas
- Produces: `startTracking(mode:)`, `addStaticFromBox()`, `deleteBoxOrKeyframe()`, box tooltip view
- Computes Hold deltas at track complete: `centerPose = lookAt(firstUV)`; `delta = seedViewPose - centerPose` using shortest-angle pan (seed view is current `pose` when Track started — actually: delta so projected UV sits at seed box center)

Hold delta computation at track complete:

```swift
let lookCenter = KeyframeSynthesis.pose(fromEquirectUV: first.equirectUV, fovDeg: viewPose.fovDeg)
// Desired: subject at seed box center in view. Seed was tracked in viewPose.
// holdPan = viewPose.pan - lookCenter.pan (shortest), same for tilt
holdPanDeltaDeg = shortest(viewPose.panDeg - lookCenter.panDeg)
holdTiltDeltaDeg = viewPose.tiltDeg - lookCenter.tiltDeg
```

This freezes the framing offset of the seed view (where the box was drawn).

- [ ] **Step 1: Remove toolbar Track / Add static; wire model methods**

- [ ] **Step 2: Add `SeedBoxActionBar` under green box (Hold / Center / Static / trash)**

- [ ] **Step 3: List badges Hold/Center/Static; trash clears box + deletes selected keyframe**

- [ ] **Step 4: Build release TrackerApp and smoke-check compile**

Run: `swift build -c release --product TrackerApp`

- [ ] **Step 5: Commit**

```bash
git add Apps/TrackerApp/TrackerAppMain.swift
git commit -m "Add Hold/Center/Static box tooltip and keyframe flows."
```

---

## Spec coverage

| Spec item | Task |
|-----------|------|
| Modes hold/center/static | 1 |
| Hold offset / Center look-at / Static hold | 1 |
| Box tooltip Hold/Center/Static/🗑 | 2 |
| 🗑 deletes selected keyframe | 2 |
| Remove Track / Add static toolbar | 2 |
| List badges | 2 |
| Tests | 1 |

## Execution

Proceeding with **inline execution** in this session (user requested “do it”).
