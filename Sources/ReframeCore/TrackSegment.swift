import Foundation

public struct TrackSegment: Sendable, Identifiable, Equatable {
    public var id: UUID
    public var startTime: Double
    public var endTime: Double
    public var keyframes: [CameraKeyframe]

    public init(
        id: UUID = UUID(),
        startTime: Double,
        endTime: Double,
        keyframes: [CameraKeyframe]
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.keyframes = keyframes
    }
}

public enum SegmentTimeline {
    /// Merge segments sorted by startTime. At each handoff, ease over `easeSeconds`
    /// from the previous segment's last pose to the next segment's first pose.
    /// When ranges overlap, the later segment wins after its `startTime`.
    public static func mergedKeyframes(
        segments: [TrackSegment],
        easeSeconds: Double = 0.5,
        sampleRate: Double = 30
    ) -> [CameraKeyframe] {
        let sorted = segments.sorted { $0.startTime < $1.startTime }
        guard !sorted.isEmpty else { return [] }
        guard sorted.count > 1 else {
            return sorted[0].keyframes.sorted { $0.timeSeconds < $1.timeSeconds }
        }

        var result: [CameraKeyframe] = []
        let ease = max(0, easeSeconds)
        let dt = 1.0 / max(sampleRate, 1)

        for (index, segment) in sorted.enumerated() {
            let keys = segment.keyframes.sorted { $0.timeSeconds < $1.timeSeconds }
            guard let first = keys.first, let last = keys.last else { continue }

            if index == 0 {
                result.append(contentsOf: keys)
                continue
            }

            let prevLast = result.last?.pose ?? last.pose
            let handoff = segment.startTime
            let easeEnd = handoff + ease

            // Drop prior keys that overlap this segment's ownership window.
            result.removeAll { $0.timeSeconds >= handoff }

            if ease > 0 {
                var t = handoff
                while t <= easeEnd + 1e-9 {
                    let u = smoothstep(Float((t - handoff) / ease))
                    let pose = lerpPose(from: prevLast, to: first.pose, t: u)
                    result.append(CameraKeyframe(timeSeconds: t, pose: pose))
                    t += dt
                }
            }

            for key in keys where key.timeSeconds > easeEnd {
                result.append(key)
            }
            if keys.last!.timeSeconds <= easeEnd {
                // Ensure segment end pose is represented.
                result.append(CameraKeyframe(timeSeconds: max(easeEnd, last.timeSeconds), pose: last.pose))
            }
        }

        return result.sorted { $0.timeSeconds < $1.timeSeconds }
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
