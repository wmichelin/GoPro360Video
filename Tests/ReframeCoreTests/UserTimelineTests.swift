import XCTest
@testable import ReframeCore

final class UserTimelineTests: XCTestCase {
    func testStaticToStaticEaseBlendsPan() {
        let a = UserKeyframe(
            timeSeconds: 0,
            mode: .static,
            pose: CameraPose(panDeg: 0, tiltDeg: 0, fovDeg: 90),
            transitionInSeconds: 0
        )
        let b = UserKeyframe(
            timeSeconds: 2,
            mode: .static,
            pose: CameraPose(panDeg: 90, tiltDeg: 0, fovDeg: 90),
            transitionInSeconds: 0.5
        )
        let keys = UserTimeline.compile(keyframes: [a, b], duration: 4, sampleRate: 10)
        let mid = keys.first { abs($0.timeSeconds - 2.25) < 0.06 }
        XCTAssertNotNil(mid)
        XCTAssertGreaterThan(mid!.pose.panDeg, 10)
        XCTAssertLessThan(mid!.pose.panDeg, 80)
    }

    func testCenterPathLooksAtSubject() {
        // Longer drift so heavy follow smoothing still reaches the subject.
        let samples = (0..<90).map { i -> SubjectSample in
            let t = Double(i) / 30.0
            let u = Float(0.5 + Double(i) * 0.004)
            return SubjectSample(timeSeconds: t, equirectUV: .init(u, 0.5), boxSize: .init(0.08, 0.1))
        }
        let kf = UserKeyframe(
            timeSeconds: 0,
            mode: .center,
            pose: CameraPose(panDeg: 0, tiltDeg: 0, fovDeg: 55, projection: .stereographic),
            transitionInSeconds: 0,
            trackSamples: samples
        )
        let keys = UserTimeline.compile(keyframes: [kf], duration: 4, sampleRate: 30)
        XCTAssertFalse(keys.isEmpty)
        let late = keys.first { abs($0.timeSeconds - 2.5) < 0.05 } ?? keys.last!
        XCTAssertGreaterThan(late.pose.panDeg, 15)
        XCTAssertEqual(late.pose.fovDeg, 55, accuracy: 0.1)
        let early = keys.first { abs($0.timeSeconds - 0.1) < 0.05 } ?? keys.first!
        XCTAssertGreaterThan(late.pose.panDeg, early.pose.panDeg)
    }

    func testTrackingPathIsSmootherThanRawSamples() {
        // Inject Vision-like jitter; compiled path frame-to-frame pan steps must stay small.
        var samples: [SubjectSample] = []
        for i in 0..<60 {
            let t = Double(i) / 30.0
            let jitter = Float((i % 2 == 0) ? 0.012 : -0.012)
            let u = Float(0.5 + Double(i) * 0.002) + jitter
            samples.append(SubjectSample(timeSeconds: t, equirectUV: .init(u, 0.5), boxSize: .init(0.1, 0.1)))
        }
        let kf = UserKeyframe(
            timeSeconds: 0,
            mode: .center,
            pose: CameraPose(panDeg: 0, tiltDeg: 0, fovDeg: 55),
            transitionInSeconds: 0,
            trackSamples: samples
        )
        let keys = UserTimeline.compile(keyframes: [kf], duration: 3, sampleRate: 30)
            .filter { $0.timeSeconds <= 2.0 }
        XCTAssertGreaterThan(keys.count, 10)
        var maxStep: Float = 0
        for i in 1..<keys.count {
            let d = abs(keys[i].pose.panDeg - keys[i - 1].pose.panDeg)
            maxStep = max(maxStep, d)
        }
        // Raw ±0.012 UV ≈ ±4.3° per frame; smoothed must be far below that.
        XCTAssertLessThan(maxStep, 1.5)
    }

    func testHoldAppliesConstantOffsetFromCenter() {
        let samples = driftingSamples()
        let centerKF = UserKeyframe(
            timeSeconds: 0,
            mode: .center,
            pose: CameraPose(panDeg: 0, tiltDeg: 0, fovDeg: 55),
            transitionInSeconds: 0,
            trackSamples: samples
        )
        let holdKF = UserKeyframe(
            timeSeconds: 0,
            mode: .hold,
            pose: CameraPose(panDeg: 0, tiltDeg: 0, fovDeg: 55),
            transitionInSeconds: 0,
            trackSamples: samples,
            holdPanDeltaDeg: 12,
            holdTiltDeltaDeg: -6
        )
        let centerKeys = UserTimeline.compile(keyframes: [centerKF], duration: 2, sampleRate: 30)
        let holdKeys = UserTimeline.compile(keyframes: [holdKF], duration: 2, sampleRate: 30)
        let t = 0.5
        let c = centerKeys.first { abs($0.timeSeconds - t) < 0.04 }!
        let h = holdKeys.first { abs($0.timeSeconds - t) < 0.04 }!
        XCTAssertEqual(h.pose.panDeg, c.pose.panDeg + 12, accuracy: 1.5)
        XCTAssertEqual(h.pose.tiltDeg, c.pose.tiltDeg - 6, accuracy: 1.5)
    }

    func testStaticHoldsPose() {
        let kf = UserKeyframe(
            timeSeconds: 0,
            mode: .static,
            pose: CameraPose(panDeg: 33, tiltDeg: -12, fovDeg: 55),
            transitionInSeconds: 0
        )
        let keys = UserTimeline.compile(keyframes: [kf], duration: 3, sampleRate: 10)
        let mid = keys.first { abs($0.timeSeconds - 1.5) < 0.08 }!
        XCTAssertEqual(mid.pose.panDeg, 33, accuracy: 0.01)
        XCTAssertEqual(mid.pose.tiltDeg, -12, accuracy: 0.01)
    }

    func testLostTrackHoldsLastLookAt() {
        let samples = [
            SubjectSample(timeSeconds: 1.0, equirectUV: .init(0.6, 0.5), boxSize: .init(0.1, 0.1)),
            SubjectSample(timeSeconds: 1.5, equirectUV: .init(0.65, 0.5), boxSize: .init(0.1, 0.1)),
        ]
        let track = UserKeyframe(
            timeSeconds: 1.0,
            mode: .center,
            pose: CameraPose(panDeg: 0, tiltDeg: 0, fovDeg: 55),
            transitionInSeconds: 0,
            trackSamples: samples
        )
        let next = UserKeyframe(
            timeSeconds: 4.0,
            mode: .static,
            pose: CameraPose(panDeg: -40, tiltDeg: 0, fovDeg: 55),
            transitionInSeconds: 0.5
        )
        let keys = UserTimeline.compile(keyframes: [track, next], duration: 5, sampleRate: 10)
        let hold = keys.first { abs($0.timeSeconds - 3.0) < 0.08 }
        XCTAssertNotNil(hold)
        XCTAssertGreaterThan(hold!.pose.panDeg, 10)
    }

    private func driftingSamples() -> [SubjectSample] {
        (0..<30).map { i -> SubjectSample in
            let t = Double(i) / 30.0
            let u = Float(0.5 + Double(i) * 0.005)
            return SubjectSample(timeSeconds: t, equirectUV: .init(u, 0.5), boxSize: .init(0.08, 0.1))
        }
    }
}
