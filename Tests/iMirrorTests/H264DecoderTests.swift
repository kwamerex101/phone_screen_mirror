import CoreMedia
import CoreVideo
import XCTest
import iMirrorCore
@testable import iMirror

final class H264DecoderTests: XCTestCase {
    private struct Fixture {
        var width: Int
        var height: Int
        var config: Data
        var packets: [(pts: UInt64?, isKey: Bool, data: Data)]
    }

    private func loadFixture() throws -> Fixture {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("iMirrorCoreTests/Fixtures/scrcpy/video_head.bin")
        var parser = ScrcpyStreamParser(expectDummyByte: true)
        var size: (Int, Int)?
        var config: Data?
        var packets: [(UInt64?, Bool, Data)] = []
        for event in try parser.feed(try Data(contentsOf: url)) {
            switch event {
            case .session(let w, let h): size = (w, h)
            case .packet(_, true, _, let data): config = data
            case .packet(let pts, false, let isKey, let data): packets.append((pts, isKey, data))
            default: break
            }
        }
        return Fixture(width: size!.0, height: size!.1, config: config!, packets: packets)
    }

    func testConfigureFromRealConfig() throws {
        let fixture = try loadFixture()
        let decoder = H264Decoder()
        try decoder.configure(config: fixture.config)
        let dims = try XCTUnwrap(decoder.formatDimensions)
        // The SPS may crop macroblock padding; the dimensions must equal the session size.
        XCTAssertEqual(Int(dims.width), fixture.width)
        XCTAssertEqual(Int(dims.height), fixture.height)
        decoder.invalidate()
    }

    func testDecodesRealKeyFrame() throws {
        let fixture = try loadFixture()
        let key = try XCTUnwrap(fixture.packets.first { $0.isKey })
        let decoder = H264Decoder()
        let frame = expectation(description: "frame")
        frame.assertForOverFulfill = false
        var received: CVPixelBuffer?
        decoder.onFrame = { buffer, _ in
            received = buffer
            frame.fulfill()
        }
        try decoder.configure(config: fixture.config)
        decoder.decode(packet: key.data, pts: key.pts, isKey: true)
        wait(for: [frame], timeout: 2)
        let buffer = try XCTUnwrap(received)
        XCTAssertEqual(CVPixelBufferGetPixelFormatType(buffer), kCVPixelFormatType_32BGRA)
        XCTAssertNotNil(CVPixelBufferGetIOSurface(buffer))
        let dims = try XCTUnwrap(decoder.formatDimensions)
        XCTAssertEqual(CVPixelBufferGetWidth(buffer), Int(dims.width))
        XCTAssertEqual(CVPixelBufferGetHeight(buffer), Int(dims.height))
        XCTAssertEqual(CVPixelBufferGetWidth(buffer), fixture.width)
        XCTAssertEqual(CVPixelBufferGetHeight(buffer), fixture.height)
        decoder.invalidate()
    }

    func testNewSPSRebuildsSession() throws {
        let fixture = try loadFixture()
        let decoder = H264Decoder()
        try decoder.configure(config: fixture.config)
        XCTAssertEqual(decoder.sessionGeneration, 1)

        try decoder.configure(config: fixture.config)
        XCTAssertEqual(decoder.sessionGeneration, 1, "same SPS must not rebuild")

        // Same stream, but with a different level_idc byte in the SPS (NAL header, profile,
        // constraints, level). The SPS bytes differ and VideoToolbox still accepts it.
        let sets = try XCTUnwrap(AnnexB.parameterSets(fixture.config))
        var sps = sets.sps
        let levelIndex = sps.startIndex + 3
        sps[levelIndex] = sps[levelIndex] == 0x34 ? 0x33 : 0x34
        var changed = Data([0, 0, 0, 1]) + sps
        changed += Data([0, 0, 0, 1]) + sets.pps
        try decoder.configure(config: changed)
        XCTAssertEqual(decoder.sessionGeneration, 2, "different SPS must rebuild")
        decoder.invalidate()
    }

    func testDropsDeltaBeforeKey() throws {
        let fixture = try loadFixture()
        let key = try XCTUnwrap(fixture.packets.first { $0.isKey })
        let deltas = fixture.packets.filter { !$0.isKey }
        XCTAssertFalse(deltas.isEmpty)

        let decoder = H264Decoder()
        var count = 0
        let first = expectation(description: "first frame")
        first.assertForOverFulfill = false
        decoder.onFrame = { _, _ in
            count += 1
            first.fulfill()
        }
        var failed = false
        decoder.onFailure = { _ in failed = true }
        try decoder.configure(config: fixture.config)

        for delta in deltas.prefix(4) {
            decoder.decode(packet: delta.data, pts: delta.pts, isKey: false)
        }
        decoder.decode(packet: key.data, pts: key.pts, isKey: true)
        wait(for: [first], timeout: 2)
        // Drain the decoder queue so any stray earlier output has been delivered.
        _ = decoder.sessionGeneration
        XCTAssertEqual(count, 1, "only the key frame should have produced output")
        XCTAssertFalse(failed)
        decoder.invalidate()
    }
}
