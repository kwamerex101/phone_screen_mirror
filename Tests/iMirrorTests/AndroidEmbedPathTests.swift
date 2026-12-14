import CoreGraphics
import XCTest
@testable import iMirror

final class AndroidEmbedPathTests: XCTestCase {
    func testInterpolatesEvenlySpacedPointsKeepingEnds() {
        let path = AndroidEmbedPath.interpolated(from: CGPoint(x: 0, y: 0), to: CGPoint(x: 110, y: 220), count: 12)
        XCTAssertEqual(path.count, 12)
        XCTAssertEqual(path.first, CGPoint(x: 0, y: 0))
        XCTAssertEqual(path.last, CGPoint(x: 110, y: 220))
        XCTAssertEqual(path[1].x, 10, accuracy: 1e-9)
        XCTAssertEqual(path[1].y, 20, accuracy: 1e-9)
        XCTAssertEqual(path[5].x, 50, accuracy: 1e-9)
    }

    func testCountBelowTwoStillYieldsStartAndEnd() {
        let path = AndroidEmbedPath.interpolated(from: .zero, to: CGPoint(x: 4, y: 4), count: 1)
        XCTAssertEqual(path, [.zero, CGPoint(x: 4, y: 4)])
    }

    func testDensifyExpandsATwoPointDragAndLeavesRichPathsAlone() {
        let two = [CGPoint(x: 0, y: 0), CGPoint(x: 11, y: 0)]
        XCTAssertEqual(AndroidEmbedPath.densified(two, count: 12).count, 12)
        let rich = (0..<30).map { CGPoint(x: Double($0), y: 0) }
        XCTAssertEqual(AndroidEmbedPath.densified(rich, count: 12), rich)
        XCTAssertEqual(AndroidEmbedPath.densified([CGPoint(x: 1, y: 1)], count: 12), [CGPoint(x: 1, y: 1)])
    }
}
