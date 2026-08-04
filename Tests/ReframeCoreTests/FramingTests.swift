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
