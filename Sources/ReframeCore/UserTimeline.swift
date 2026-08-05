import Foundation
import AppKit

public enum UserKeyframeMode: String, Sendable, Equatable, CaseIterable {
    case hold
    case center
    case `static`
}

/// User-facing timeline keyframe: a moment where the camera perspective changes.
public struct UserKeyframe: Identifiable, Equatable {
    public var id: UUID
    public var timeSeconds: Double
    public var mode: UserKeyframeMode
    /// View at keyframe start (FOV / pan / tilt / projection).
    public var pose: CameraPose
    /// Ease duration FROM the previous keyframe’s end pose INTO this keyframe’s start (0 for first).
    public var transitionInSeconds: Double
    /// Tracking seed box in Vision-normalized coords (bottom-left origin).
    public var seedBoxVision: CGRect?
    /// UV path from Vision tracking; empty for static or until Hold/Center completes.
    public var trackSamples: [SubjectSample]
    /// Hold only: constant offset from centered look-at so seed screen framing is preserved.
    public var holdPanDeltaDeg: Float
    public var holdTiltDeltaDeg: Float
    /// Seed-frame thumbnail for the side list (UI only; ignored by Equatable).
    public var thumbnail: NSImage?

    public init(
        id: UUID = UUID(),
        timeSeconds: Double,
        mode: UserKeyframeMode,
        pose: CameraPose,
        transitionInSeconds: Double = 0.5,
        seedBoxVision: CGRect? = nil,
        trackSamples: [SubjectSample] = [],
        holdPanDeltaDeg: Float = 0,
        holdTiltDeltaDeg: Float = 0,
        thumbnail: NSImage? = nil
    ) {
        self.id = id
        self.timeSeconds = timeSeconds
        self.mode = mode
        self.pose = pose
        self.transitionInSeconds = max(0, transitionInSeconds)
        self.seedBoxVision = seedBoxVision
        self.trackSamples = trackSamples
        self.holdPanDeltaDeg = holdPanDeltaDeg
        self.holdTiltDeltaDeg = holdTiltDeltaDeg
        self.thumbnail = thumbnail
    }

    public static func == (lhs: UserKeyframe, rhs: UserKeyframe) -> Bool {
        lhs.id == rhs.id
            && lhs.timeSeconds == rhs.timeSeconds
            && lhs.mode == rhs.mode
            && lhs.pose == rhs.pose
            && lhs.transitionInSeconds == rhs.transitionInSeconds
            && lhs.seedBoxVision == rhs.seedBoxVision
            && lhs.trackSamples == rhs.trackSamples
            && lhs.holdPanDeltaDeg == rhs.holdPanDeltaDeg
            && lhs.holdTiltDeltaDeg == rhs.holdTiltDeltaDeg
    }
}

public enum UserTimeline {
    /// Compile user keyframes into a dense camera path for preview / flat export.
    ///
    /// - Static: hold `pose` until the next keyframe’s incoming transition.
    /// - Center: look-at smoothed UV so the subject stays centered.
    /// - Hold: look-at UV plus constant pan/tilt deltas so seed screen offset is locked.
    /// - Between keyframes: ease over `next.transitionInSeconds` from previous end → next start.
    public static func compile(
        keyframes: [UserKeyframe],
        duration: Double,
        sampleRate: Double = 30
    ) -> [CameraKeyframe] {
        let sorted = keyframes.sorted { $0.timeSeconds < $1.timeSeconds }
        guard !sorted.isEmpty else { return [] }
        let dt = 1.0 / max(sampleRate, 1)
        let clipEnd = max(duration, sorted.last!.timeSeconds)

        var result: [CameraKeyframe] = []

        for (index, kf) in sorted.enumerated() {
            let next = index + 1 < sorted.count ? sorted[index + 1] : nil
            let spanEnd: Double
            if let next {
                spanEnd = next.timeSeconds
            } else {
                spanEnd = clipEnd
            }

            // Incoming ease from previous end pose → this start.
            if index > 0 {
                let prevEndPose = result.last?.pose ?? sorted[index - 1].pose
                let ease = kf.transitionInSeconds
                let handoff = kf.timeSeconds
                let easeEnd = handoff + ease
                result.removeAll { $0.timeSeconds >= handoff - 1e-9 }
                if ease > 1e-6 {
                    var t = handoff
                    while t <= min(easeEnd, spanEnd) + 1e-9 {
                        let u = smoothstep(Float((t - handoff) / ease))
                        let pose = lerpPose(from: prevEndPose, to: startPose(for: kf), t: u)
                        result.append(CameraKeyframe(timeSeconds: t, pose: pose))
                        t += dt
                    }
                } else {
                    result.append(CameraKeyframe(timeSeconds: handoff, pose: startPose(for: kf)))
                }
            }

            let contentStart: Double
            if index == 0 {
                contentStart = kf.timeSeconds
            } else {
                contentStart = kf.timeSeconds + kf.transitionInSeconds
            }

            let contentEnd = spanEnd
            guard contentStart < contentEnd - 1e-9 || index == 0 else { continue }

            switch kf.mode {
            case .static:
                appendHold(
                    into: &result,
                    from: max(contentStart, kf.timeSeconds),
                    to: contentEnd,
                    pose: kf.pose,
                    dt: dt
                )
            case .hold, .center:
                appendTracking(
                    into: &result,
                    keyframe: kf,
                    from: max(contentStart, kf.timeSeconds),
                    to: contentEnd,
                    dt: dt
                )
            }
        }

        // Ensure coverage to clip end with last pose.
        if let last = result.last, last.timeSeconds < clipEnd - 1e-6 {
            result.append(CameraKeyframe(timeSeconds: clipEnd, pose: last.pose))
        }

        return result.sorted { $0.timeSeconds < $1.timeSeconds }
    }

    // MARK: - Spans

    private static func startPose(for kf: UserKeyframe) -> CameraPose {
        switch kf.mode {
        case .static:
            return kf.pose
        case .hold, .center:
            if let first = kf.trackSamples.sorted(by: { $0.timeSeconds < $1.timeSeconds }).first {
                return lookAtPose(uv: first.equirectUV, keyframe: kf)
            }
            return kf.pose
        }
    }

    private static func lookAtPose(uv: SIMD2<Float>, keyframe kf: UserKeyframe) -> CameraPose {
        var pose = KeyframeSynthesis.pose(fromEquirectUV: uv, fovDeg: kf.pose.fovDeg)
        pose.projection = kf.pose.projection
        if kf.mode == .hold {
            pose.panDeg += kf.holdPanDeltaDeg
            pose.tiltDeg = min(89, max(-89, pose.tiltDeg + kf.holdTiltDeltaDeg))
        }
        return pose
    }

    private static func appendHold(
        into result: inout [CameraKeyframe],
        from start: Double,
        to end: Double,
        pose: CameraPose,
        dt: Double
    ) {
        var t = start
        if result.last.map({ abs($0.timeSeconds - start) < 1e-6 }) != true {
            result.append(CameraKeyframe(timeSeconds: start, pose: pose))
            t += dt
        }
        while t < end - 1e-9 {
            result.append(CameraKeyframe(timeSeconds: t, pose: pose))
            t += dt
        }
        if result.last.map({ $0.timeSeconds < end - 1e-6 }) != false {
            result.append(CameraKeyframe(timeSeconds: end, pose: pose))
        }
    }

    private static func appendTracking(
        into result: inout [CameraKeyframe],
        keyframe kf: UserKeyframe,
        from start: Double,
        to end: Double,
        dt: Double
    ) {
        let samples = kf.trackSamples.sorted { $0.timeSeconds < $1.timeSeconds }
        guard !samples.isEmpty else {
            appendHold(into: &result, from: start, to: end, pose: kf.pose, dt: dt)
            return
        }

        // Heavy UV EMA + critically-damped look-at so Vision jitter does not shake the camera.
        let smoothed = smoothUV(samples, tauSeconds: 0.55)
        let withProj = smoothLookAtPath(samples: smoothed, keyframe: kf)

        let trackEnd = samples.last!.timeSeconds
        let pathEnd = min(trackEnd, end)
        for key in withProj where key.timeSeconds >= start - 1e-9 && key.timeSeconds <= pathEnd + 1e-9 {
            if let last = result.last, abs(last.timeSeconds - key.timeSeconds) < 1e-6 {
                result[result.count - 1] = key
            } else if result.isEmpty || result.last!.timeSeconds < key.timeSeconds - 1e-9 {
                result.append(key)
            }
        }

        var hold = withProj.last?.pose ?? lookAtPose(uv: samples.last!.equirectUV, keyframe: kf)
        hold.projection = kf.pose.projection

        let holdFrom = max(start, min(trackEnd, end))
        if holdFrom < end - 1e-6 {
            appendHold(into: &result, from: holdFrom, to: end, pose: hold, dt: dt)
        }
    }

    /// Critically damp pan/tilt toward each look-at sample for butter-smooth follow.
    private static func smoothLookAtPath(
        samples: [SubjectSample],
        keyframe kf: UserKeyframe,
        smoothTime: Float = 0.65
    ) -> [CameraKeyframe] {
        guard let first = samples.first else { return [] }
        var current = lookAtPose(uv: first.equirectUV, keyframe: kf)
        var velPan: Float = 0
        var velTilt: Float = 0
        var out: [CameraKeyframe] = [
            CameraKeyframe(timeSeconds: first.timeSeconds, pose: current)
        ]
        var prevT = first.timeSeconds
        for sample in samples.dropFirst() {
            let dt = Float(max(sample.timeSeconds - prevT, 1.0 / 120.0))
            prevT = sample.timeSeconds
            let target = lookAtPose(uv: sample.equirectUV, keyframe: kf)
            let dPan = shortestAngleDelta(from: current.panDeg, to: target.panDeg)
            criticallyDamp(
                current: &current.panDeg,
                velocity: &velPan,
                targetDelta: dPan,
                smoothTime: smoothTime,
                dt: dt
            )
            criticallyDamp(
                current: &current.tiltDeg,
                velocity: &velTilt,
                targetDelta: target.tiltDeg - current.tiltDeg,
                smoothTime: smoothTime,
                dt: dt
            )
            current.tiltDeg = min(89, max(-89, current.tiltDeg))
            current.fovDeg = kf.pose.fovDeg
            current.projection = kf.pose.projection
            current.rollDeg = 0
            out.append(CameraKeyframe(timeSeconds: sample.timeSeconds, pose: current))
        }
        return out
    }

    /// Strong UV EMA to kill Vision jitter before camera follow.
    private static func smoothUV(_ track: [SubjectSample], tauSeconds: Double = 0.55) -> [SubjectSample] {
        guard let first = track.first else { return [] }
        var out: [SubjectSample] = [first]
        var u = first.equirectUV
        var box = first.boxSize
        var prevT = first.timeSeconds
        for s in track.dropFirst() {
            let dt = max(s.timeSeconds - prevT, 1e-4)
            prevT = s.timeSeconds
            let a = Float(1 - exp(-dt / max(tauSeconds, 1e-3)))
            var su = s.equirectUV.x
            if su - u.x > 0.5 { su -= 1 }
            if u.x - su > 0.5 { su += 1 }
            u.x += a * (su - u.x)
            u.y += a * (s.equirectUV.y - u.y)
            if u.x < 0 { u.x += 1 }
            if u.x >= 1 { u.x -= 1 }
            box += a * (s.boxSize - box)
            out.append(SubjectSample(timeSeconds: s.timeSeconds, equirectUV: u, boxSize: box))
        }
        return out
    }

    private static func criticallyDamp(
        current: inout Float,
        velocity: inout Float,
        targetDelta: Float,
        smoothTime: Float,
        dt: Float
    ) {
        let target = current + targetDelta
        let omega = 2 / max(smoothTime, 1e-3)
        let x = omega * dt
        let exp = 1 / (1 + x + 0.48 * x * x + 0.235 * x * x * x)
        let change = current - target
        let temp = (velocity + omega * change) * dt
        velocity = (velocity - omega * temp) * exp
        current = target + (change + temp) * exp
    }

    private static func smoothstep(_ x: Float) -> Float {
        let t = min(1, max(0, x))
        return t * t * (3 - 2 * t)
    }

    private static func lerpPose(from a: CameraPose, to b: CameraPose, t: Float) -> CameraPose {
        let pan = a.panDeg + shortestAngleDelta(from: a.panDeg, to: b.panDeg) * t
        return CameraPose(
            panDeg: pan,
            tiltDeg: a.tiltDeg + (b.tiltDeg - a.tiltDeg) * t,
            rollDeg: a.rollDeg + (b.rollDeg - a.rollDeg) * t,
            fovDeg: a.fovDeg + (b.fovDeg - a.fovDeg) * t,
            projection: b.projection
        )
    }

    private static func shortestAngleDelta(from: Float, to: Float) -> Float {
        var d = to - from
        while d > 180 { d -= 360 }
        while d < -180 { d += 360 }
        return d
    }
}
