import XCTest
@testable import ReframeCore

final class LookAtRoundTripTests: XCTestCase {
    func testLookAtCentersOffCenterSeed() {
        let pose = CameraPose(panDeg: 40, tiltDeg: -10, fovDeg: 55, projection: .stereographic)
        let aspect: Float = 16.0 / 9.0
        let pt = CGPoint(x: 0.25, y: 0.30) // Vision bottom-left origin
        let uv = SubjectTracker.perspectivePointToEquirectUV(pt, pose: pose, aspect: aspect)
        var look = KeyframeSynthesis.pose(fromEquirectUV: uv, fovDeg: 55)
        look.projection = .stereographic
        let back = SubjectTracker.equirectUVToPerspectivePoint(uv, pose: look, aspect: aspect)
        XCTAssertNotNil(back)
        XCTAssertEqual(back!.x, 0.5, accuracy: 0.08)
        XCTAssertEqual(back!.y, 0.5, accuracy: 0.08)
    }

    func testLookAtCentersViewCenter() {
        let pose = CameraPose(panDeg: -20, tiltDeg: 15, fovDeg: 55, projection: .stereographic)
        let aspect: Float = 16.0 / 9.0
        let pt = CGPoint(x: 0.5, y: 0.5)
        let uv = SubjectTracker.perspectivePointToEquirectUV(pt, pose: pose, aspect: aspect)
        var look = KeyframeSynthesis.pose(fromEquirectUV: uv, fovDeg: 55)
        look.projection = .stereographic
        XCTAssertEqual(look.panDeg, pose.panDeg, accuracy: 2.0)
        XCTAssertEqual(look.tiltDeg, pose.tiltDeg, accuracy: 2.0)
    }
}
