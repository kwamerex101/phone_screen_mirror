import CoreGraphics
import ImageIO
import XCTest
@testable import iMirror

final class EmbedFrameStoreTests: XCTestCase {
    private func image(width: Int, height: Int) throws -> CGImage {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try XCTUnwrap(ctx.makeImage())
    }

    private func size(of jpeg: Data) throws -> (Int, Int) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return (props[kCGImagePropertyPixelWidth] as? Int ?? 0, props[kCGImagePropertyPixelHeight] as? Int ?? 0)
    }

    func testSeqAdvancesAndSurvivesClear() throws {
        let store = EmbedFrameStore()
        XCTAssertNil(store.info)
        store.submit(image: try image(width: 40, height: 80))
        XCTAssertEqual(store.info, .init(seq: 1, width: 40, height: 80))
        store.clear()
        XCTAssertNil(store.info)
        XCTAssertNil(store.jpeg(maxWidth: nil))
        store.submit(image: try image(width: 40, height: 80))
        XCTAssertEqual(store.info?.seq, 2)
    }

    func testJPEGScalesDownNeverUpAndCaches() throws {
        let store = EmbedFrameStore()
        store.submit(image: try image(width: 400, height: 800))
        let full = try XCTUnwrap(store.jpeg(maxWidth: nil))
        XCTAssertEqual(try size(of: full.data).0, 400)
        let small = try XCTUnwrap(store.jpeg(maxWidth: 100))
        XCTAssertEqual(try size(of: small.data).0, 100)
        XCTAssertEqual(try size(of: small.data).1, 200)
        let notUpscaled = try XCTUnwrap(store.jpeg(maxWidth: 4000))
        XCTAssertEqual(try size(of: notUpscaled.data).0, 400)
        XCTAssertEqual(try XCTUnwrap(store.jpeg(maxWidth: 100)).data, small.data)
    }

    func testWaitReturnsImmediatelyForNewerFrameAndTimesOutOtherwise() throws {
        let store = EmbedFrameStore()
        let queue = DispatchQueue(label: "test")
        store.submit(image: try image(width: 8, height: 8))

        let immediate = expectation(description: "newer")
        store.waitForFrame(after: 0, timeout: 1, queue: queue) { XCTAssertEqual($0, 1); immediate.fulfill() }
        wait(for: [immediate], timeout: 1)

        let timedOut = expectation(description: "timeout")
        let started = Date()
        store.waitForFrame(after: 1, timeout: 0.2, queue: queue) {
            XCTAssertNil($0)
            XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(started), 0.19)
            timedOut.fulfill()
        }
        wait(for: [timedOut], timeout: 2)
    }

    func testWaitWakesWhenFrameArrives() throws {
        let store = EmbedFrameStore()
        let queue = DispatchQueue(label: "test")
        store.submit(image: try image(width: 8, height: 8))
        let woke = expectation(description: "woke")
        store.waitForFrame(after: 1, timeout: 5, queue: queue) { XCTAssertEqual($0, 2); woke.fulfill() }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { [self] in
            store.submit(image: try! image(width: 8, height: 8))
        }
        wait(for: [woke], timeout: 2)
    }
}
