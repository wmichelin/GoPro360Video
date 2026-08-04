import XCTest
@testable import ReframeCore

final class SegmentTests: XCTestCase {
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

    func testAutoZoomIncreasesWhenSubjectSmall() {
        let track = [
            SubjectSample(timeSeconds: 0, equirectUV: .init(0.5, 0.5), boxSize: .init(0.05, 0.05)),
            SubjectSample(timeSeconds: 1, equirectUV: .init(0.5, 0.5), boxSize: .init(0.05, 0.05))
        ]
        let keys = KeyframeSynthesis.synthesize(
            track: track, fovDeg: 90, autoZoom: true, targetBoxFraction: 0.35
        )
        XCTAssertLessThan(keys.last!.pose.fovDeg, 90)
    }

    func testPoseAtInterpolates() {
        let keys = [
            CameraKeyframe(timeSeconds: 0, pose: CameraPose(panDeg: 0, tiltDeg: 0, fovDeg: 90)),
            CameraKeyframe(timeSeconds: 2, pose: CameraPose(panDeg: 40, tiltDeg: 0, fovDeg: 90))
        ]
        let mid = KeyframeSynthesis.pose(at: 1, in: keys)
        XCTAssertEqual(mid.panDeg, 20, accuracy: 0.01)
    }
}
