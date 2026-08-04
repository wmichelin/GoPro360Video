# MAX Tracker — Flat Export Design

**Date:** 2026-08-03  
**Status:** Approved for planning  
**Scope:** Companion macOS app that tracks subjects on a stitched equirectangular clip, builds an editable camera keyframe path (with multi-subject handoffs), and exports a flat movie for Final Cut Pro.

## Goal

After Phase 1 stitching (`.360` → equirectangular `.mov`), the editor needs a **flat, framed shot** for a normal FCP timeline — without requiring an FxPlug.

Success looks like:

1. Open a stitched 360 `.mov` in **MAX Tracker**.
2. Click a subject; camera follows with keyframes.
3. At a later time, click a different subject; camera eases to the new path.
4. Optionally enable auto-zoom; choose aspect (preset or custom).
5. Export a flat ProRes/HEVC movie and drop it into FCP like any other clip.

## Non-goals (this phase)

- FxPlug / on-timeline reframe inside Final Cut
- FCPXML keyframe export driving a plugin
- Automatic subject handoff without a user click
- Tiny Planet / Panini as default export projections (rectilinear only)
- Replacing Final Cut as the NLE

FxPlug remains a possible later phase so moves stay re-editable on the original 360.

## Architecture

```
Stitched 360 .mov
        ↓
   Load + scrub (AVFoundation)
        ↓
 Click subject → Vision track (in flat preview space)
        ↓
 Camera keyframes (pan / tilt / optional fov) + segment list
        ↓
 Preview reframe (Metal / ReframeCore) at chosen aspect
        ↓
 Export flat movie → drop into FCP
```

**Components**

| Piece | Responsibility |
|--------|----------------|
| **TrackerApp** (SwiftUI) | UI: transport, preview, segments, keyframes, export |
| **ReframeCore** | Metal reframe, existing `SubjectTracker`, `KeyframeSynthesis`, pose types |
| **Export pipeline** | Decode equirect → per-frame reframe → `AVAssetWriter` flat movie + audio copy |

All projection/track math stays in `ReframeCore`. The app does not reimplement shaders.

## Tracking & keyframes

### Start a segment

- Scrub to a time; click the subject in the flat preview (or pick a detection box).
- Track forward with Vision (`VNTrackObjectRequest`).
- Each sample converts subject center → desired **pan/tilt** (and **FOV** if auto-zoom is on).
- Tracking runs in **flat reframe view space**, not raw equirect pixels, so the left/right wrap seam is not crossed in tracker space. When the subject nears the preview edge, the virtual camera recenters and the tracker is re-seeded.

### Subject handoff (required)

- User scrubs to handoff time and clicks a new subject.
- Segment 1 ends; segment 2 starts.
- A short **ease** blends pan/tilt(/fov) between segments (default **0.5 s**, user-adjustable).
- No automatic “switch to the other face” in v1.

### Keyframe editing

- Auto path becomes an editable keyframe list on a timeline strip.
- User can nudge poses, delete points, or re-track a time range.
- **Auto-zoom:** optional, **default off**. When on, FOV eases to keep subject apparent size roughly stable. When off, FOV is the user-set value for the segment/export.

### Failure behavior

- Lost track → stop extending the path; keep last good pose; mark a break in the UI; user re-clicks to continue.
- Cancelable long operations (full-clip track, export).

## Framing & export

### Aspect / resolution

- **Presets:** 16:9, 9:16, 1:1, 4:5  
- **Custom:** width × height (even dimensions; clamp to a sane maximum derived from source, e.g. long edge ≤ 3840 or ≤ source equirect width)  
- Preview uses the **same aspect** as the export settings so framing matches.

### Export

- For each output frame time: sample equirect → Metal rectilinear reframe at interpolated camera pose → append to writer.
- **Codecs:** ProRes 422 (default, FCP-friendly), HEVC (smaller).
- **Audio:** copy/passthrough from the stitched source (same interleave discipline as the stitcher: feed A/V together so the writer does not stall).
- Progress UI; cancel supported.
- Output is a **normal flat clip** (no spherical metadata required).

## Git checkpoints

Commits are made only when explicitly requested. Planned pause points:

| # | Checkpoint | Contents |
|---|------------|----------|
| 1 | **Phase 1 stitch solid** | Fixed EAC stitch kernel, working CLI, validated 360 output |
| 2 | **Tracker MVP** | Open clip, click-track one subject, live reframe preview |
| 3 | **Segments + ease** | Multi-subject handoff with adjustable ease |
| 4 | **Export** | Flat movie at chosen aspect/codec, audio intact |

Checkpoint 1 should land before substantial TrackerApp work so stitch regressions are easy to isolate.

## Testing / acceptance

- Track one subject for a full short clip; preview stays on subject without wild spins.
- Handoff: two segments with visible ease; no hard cut in pan/tilt.
- Auto-zoom off vs on produces expected FOV behavior.
- Export 16:9 and a custom size (e.g. 1080×1080); both open in FCP; A/V sync holds.
- Lost-track case shows a break and allows re-seed.

## Open follow-ups (not blocking)

- Projection picker (stereographic / panini) on export
- FxPlug + FCPXML for re-editable moves on the 360 timeline
- Stronger face-specific detectors vs generic object track
