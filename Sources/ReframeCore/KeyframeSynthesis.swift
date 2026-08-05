import Foundation

public struct CameraKeyframe: Sendable, Equatable, Identifiable {
    public var id: UUID
    public var timeSeconds: Double
    public var pose: CameraPose

    public init(id: UUID = UUID(), timeSeconds: Double, pose: CameraPose) {
        self.id = id
        self.timeSeconds = timeSeconds
        self.pose = pose
    }
}

public struct SubjectSample: Sendable, Equatable {
    public var timeSeconds: Double
    /// Subject center in equirect UV [0,1]^2
    public var equirectUV: SIMD2<Float>
    public var boxSize: SIMD2<Float>

    public init(timeSeconds: Double, equirectUV: SIMD2<Float>, boxSize: SIMD2<Float> = .init(0.05, 0.05)) {
        self.timeSeconds = timeSeconds
        self.equirectUV = equirectUV
        self.boxSize = boxSize
    }
}

public enum KeyframeSynthesis {
    /// Convert equirect UV to a camera pose that **looks at** that direction (image center).
    ///
    /// Must match `Reframe.metal` / `SubjectTracker.rotateYPR`: look direction is
    /// `(sin(pan)·cos(tilt), -sin(tilt), cos(pan)·cos(tilt))`, so `tilt = -lat`.
    public static func pose(fromEquirectUV uv: SIMD2<Float>, fovDeg: Float = 90) -> CameraPose {
        let pan = (uv.x - 0.5) * 360
        let tilt = (uv.y - 0.5) * 180
        return CameraPose(
            panDeg: pan,
            tiltDeg: min(89, max(-89, tilt)),
            rollDeg: 0,
            fovDeg: fovDeg
        )
    }

    /// Interpolate a pose at `time` from a sorted (or unsorted) keyframe list.
    public static func pose(at time: Double, in keys: [CameraKeyframe]) -> CameraPose {
        let sorted = keys.sorted { $0.timeSeconds < $1.timeSeconds }
        guard let first = sorted.first else { return .default }
        if time <= first.timeSeconds { return first.pose }
        guard let last = sorted.last else { return first.pose }
        if time >= last.timeSeconds { return last.pose }

        var lo = 0
        var hi = sorted.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if sorted[mid].timeSeconds <= time { lo = mid } else { hi = mid }
        }
        let a = sorted[lo]
        let b = sorted[hi]
        let span = max(b.timeSeconds - a.timeSeconds, 1e-9)
        let t = Float((time - a.timeSeconds) / span)
        let pan = a.pose.panDeg + shortestAngleDelta(from: a.pose.panDeg, to: b.pose.panDeg) * t
        return CameraPose(
            panDeg: pan,
            tiltDeg: a.pose.tiltDeg + (b.pose.tiltDeg - a.pose.tiltDeg) * t,
            rollDeg: a.pose.rollDeg + (b.pose.rollDeg - a.pose.rollDeg) * t,
            fovDeg: a.pose.fovDeg + (b.pose.fovDeg - a.pose.fovDeg) * t,
            projection: b.pose.projection
        )
    }

    /// Dead-zone + critically-damped smoothing toward tracked subject centers.
    public static func synthesize(
        track: [SubjectSample],
        fovDeg: Float = 90,
        autoZoom: Bool = false,
        targetBoxFraction: Float = 0.35,
        minFovDeg: Float = 35,
        maxFovDeg: Float = 120,
        deadZoneFraction: Float = 0.04,
        smoothTime: Float = 0.85,
        maxKeyframeInterval: Double = 0.75
    ) -> [CameraKeyframe] {
        guard !track.isEmpty else { return [] }
        let track = smoothUV(track)

        var poses: [(Double, CameraPose)] = []
        var current = pose(fromEquirectUV: track[0].equirectUV, fovDeg: fovDeg)
        var velocityPan: Float = 0
        var velocityTilt: Float = 0
        var velocityFov: Float = 0
        var lastTime = track[0].timeSeconds

        for sample in track {
            let dt = Float(max(sample.timeSeconds - lastTime, 1.0 / 120.0))
            lastTime = sample.timeSeconds
            var target = pose(fromEquirectUV: sample.equirectUV, fovDeg: fovDeg)
            if autoZoom {
                let box = max(sample.boxSize.x, sample.boxSize.y)
                let frac = max(box, 1e-4)
                let zoomed = fovDeg * (frac / max(targetBoxFraction, 1e-4))
                target.fovDeg = min(maxFovDeg, max(minFovDeg, zoomed))
            }

            let dPan = shortestAngleDelta(from: current.panDeg, to: target.panDeg)
            let dTilt = target.tiltDeg - current.tiltDeg

            // Dead-zone in degrees ≈ fraction of FOV
            let dead = deadZoneFraction * current.fovDeg
            let adjPan = abs(dPan) < dead ? 0 : dPan
            let adjTilt = abs(dTilt) < dead ? 0 : dTilt

            criticallyDamp(
                current: &current.panDeg,
                velocity: &velocityPan,
                targetDelta: adjPan,
                smoothTime: smoothTime,
                dt: dt
            )
            criticallyDamp(
                current: &current.tiltDeg,
                velocity: &velocityTilt,
                targetDelta: adjTilt,
                smoothTime: smoothTime,
                dt: dt
            )
            if autoZoom {
                criticallyDamp(
                    current: &current.fovDeg,
                    velocity: &velocityFov,
                    targetDelta: target.fovDeg - current.fovDeg,
                    smoothTime: smoothTime,
                    dt: dt
                )
            } else {
                current.fovDeg = fovDeg
            }
            poses.append((sample.timeSeconds, current))
        }

        // Emit keyframes at local extrema + max spacing.
        // Need ≥3 samples for an interior extremum; `1..<(count-1)` traps when count < 2.
        var keys: [CameraKeyframe] = []
        keys.append(CameraKeyframe(timeSeconds: poses[0].0, pose: poses[0].1))
        var lastKeyTime = poses[0].0
        if poses.count >= 3 {
            for i in 1..<(poses.count - 1) {
                let prev = poses[i - 1].1.panDeg
                let cur = poses[i].1.panDeg
                let next = poses[i + 1].1.panDeg
                let extremum = (cur - prev) * (next - cur) < 0
                let spaced = poses[i].0 - lastKeyTime >= maxKeyframeInterval
                if extremum || spaced {
                    keys.append(CameraKeyframe(timeSeconds: poses[i].0, pose: poses[i].1))
                    lastKeyTime = poses[i].0
                }
            }
        }
        if poses.count > 1, let last = poses.last {
            keys.append(CameraKeyframe(timeSeconds: last.0, pose: last.1))
        }
        return keys
    }

    /// EMA on equirect UV / box size to kill Vision jitter before camera follow.
    private static func smoothUV(_ track: [SubjectSample], tauSeconds: Double = 0.28) -> [SubjectSample] {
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

    private static func shortestAngleDelta(from: Float, to: Float) -> Float {
        var d = to - from
        while d > 180 { d -= 360 }
        while d < -180 { d += 360 }
        return d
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
}
