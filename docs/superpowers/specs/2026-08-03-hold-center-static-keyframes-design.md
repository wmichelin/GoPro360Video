# Hold / Center / Static Keyframe Modes

Date: 2026-08-03  
Status: Approved for planning  
Related: User Keyframe Timeline redesign (`UserTimeline`, TrackerApp)

## Problem

After tracking, the green subject rectangle often sits off-center in the framed viewport. Users need explicit control over whether the camera **keeps that framing offset**, **centers the subject**, or **ignores tracking** and holds a manual pan/FOV.

## Goals

- Three user-facing keyframe modes: **Hold**, **Center**, **Static**.
- Mode choice happens on a tooltip under the green seed box (before tracking runs for Hold/Center).
- Compile path keeps Hold framing offset locked on screen; Center puts subject at viewport center; Static freezes pose with no Vision track.
- Trash deletes the associated keyframe (and clears the box); seed-only trash clears the box.

## Non-goals

- Re-editing an old tracking box after the fact (delete + re-place).
- Per-list FOV editing of past keyframes (FOV slider still affects current working pose; new keyframes capture it).
- Changing Hold ↔ Center after Track without re-tracking (mode is chosen when creating).

## Product model

```swift
enum UserKeyframeMode { case hold, center, static }

struct UserKeyframe {
  id, timeSeconds
  mode: UserKeyframeMode
  pose: CameraPose                 // Static: held view; Hold/Center: seed view + FOV
  transitionInSeconds: Double      // ease FROM previous → this start (0 for first)
  seedBoxVision: CGRect?           // Hold/Center seed (Vision coords)
  seedBoxUI: CGRect?               // Hold: normalized UI box used as screen-offset lock
  trackSamples: [SubjectSample]    // empty for Static; filled after Hold/Center Track
  thumbnail: NSImage?
}
```

Rename today’s `fixed` → `static`, `tracking` → split into `hold` | `center`.

### Semantics

| Mode | Creation | Camera path |
|------|----------|-------------|
| **Hold** | Tooltip Hold → run Vision track from box | Follow subject UV so the **seed box’s screen position stays fixed** (subject locked off-center if drawn that way) |
| **Center** | Tooltip Center → run Vision track from box | Follow subject UV so the subject stays at **viewport center** |
| **Static** | Tooltip Static → **no** Vision track | Hold captured `pose` until next keyframe’s incoming transition; remove green box; add list row |

Between keyframes: ease over `next.transitionInSeconds` from previous end pose → next start pose (unchanged).

When track samples end (lost subject): hold last compiled look-at until the next keyframe’s transition. Hide green overlay past last sample.

## Hold offset math

At seed time, record the subject’s perspective-normalized point from the seed box center (UI → Vision → already available), relative to viewport center `(0.5, 0.5)`:

```
offsetN = seedCenterN - (0.5, 0.5)   // in Vision-normalized coords, y bottom-up
```

For each track sample UV, compute the camera pose that places that UV at:

```
targetN = (0.5, 0.5) + offsetN
```

Implementation approach (recommended):

1. Convert sample `equirectUV` to a world look direction.
2. Build a pose whose reframe maps that UV to `targetN` (equivalent to: start from center look-at via `KeyframeSynthesis.pose(fromEquirectUV:)`, then adjust pan/tilt by the angular equivalent of `offsetN` given current FOV and aspect).

Practical compile recipe matching existing center path:

- **Center:** `pose = lookAt(uv)` (current `pose(fromEquirectUV:)`).
- **Hold:** `pose = lookAt(uv)` then apply constant pan/tilt delta so that at seed time the projected seed UV lands at the seed box center on screen. Store that delta (`holdPanDelta`, `holdTiltDelta`) on the keyframe (or recompute from `seedBoxVision` + seed UV once at compile).

Prefer storing explicit `holdPanDeltaDeg` / `holdTiltDeltaDeg` computed once when Track completes (stable, testable).

## UI

### Box tooltip

When `seedBoxUI != nil`, show a compact bar **under** the green rectangle:

- **Hold** — start tracking in Hold mode  
- **Center** — start tracking in Center mode  
- **Static** — add Static keyframe at playhead with current pose; clear box; no track  
- **🗑** — clear the green box; **also delete** the currently selected keyframe if one is selected. If nothing is selected (seed-only), only the box is removed. 

Remove toolbar **Track** and **Add static**.

Keep toolbar: Open · Detect · Clear keyframes · Export Flat · status. Keep FOV slider, drag-to-look, Detect click-to-place box, Play/buffer, list transitions.

### Keyframes list

- Badges: `Hold` / `Center` / `Static`
- Thumbnail, time, delete (list delete also removes keyframe)
- Between-row transition controls unchanged
- Tap row → scrub to time + load pose

## Data flow

```
UserKeyframe list
  → UserTimeline.compile (hold/center/static + per-gap ease)
  → [CameraKeyframe]
  → preview cache / scrub / FlatVideoExporter
```

Overlay: project track UV with the **same** live (scrub/drag) or play compiled pose + stereographic projection so the box stays on the subject.

## Tests

- Center path: subject UV → pan/tilt toward center (existing coverage).
- Hold path: with non-center seed offset, compiled poses differ from Center by ~constant pan/tilt delta; at seed time projected UV matches seed box center.
- Static: no samples → hold pose; trash deletes keyframe + clears box.
- Fixed→fixed-style ease still works between any mode pair.

## Out of scope

- Switching Hold ↔ Center on an existing keyframe without re-track.
- Editing FOV on past keyframes from the list.
