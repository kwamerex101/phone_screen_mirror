import XCTest
@testable import iMirrorCore

final class AnnexBTests: XCTestCase {
    func testNalSplit() {
        // 4-byte start code, 3-byte start code, then 4-byte again.
        let stream = Data([0, 0, 0, 1, 0x67, 0xAA, 0xBB,
                           0, 0, 1, 0x68, 0xCC,
                           0, 0, 0, 1, 0x65, 0xDD, 0xEE, 0xFF])
        XCTAssertEqual(AnnexB.nalUnits(stream), [
            Data([0x67, 0xAA, 0xBB]),
            Data([0x68, 0xCC]),
            Data([0x65, 0xDD, 0xEE, 0xFF]),
        ])
    }

    func testNalSplitEdgeCases() {
        XCTAssertEqual(AnnexB.nalUnits(Data()), [])
        XCTAssertEqual(AnnexB.nalUnits(Data([1, 2, 3])), [])
        // Back-to-back start codes yield no empty NAL.
        XCTAssertEqual(AnnexB.nalUnits(Data([0, 0, 1, 0, 0, 1, 0x41, 9])), [Data([0x41, 9])])
        // Slice of a larger Data (non-zero startIndex).
        let big = Data([9, 9, 0, 0, 1, 0x41, 7])
        XCTAssertEqual(AnnexB.nalUnits(big.dropFirst(2)), [Data([0x41, 7])])
    }

    func testParameterSetsFromRealConfigPacket() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/scrcpy/video_head.bin")
        var parser = ScrcpyStreamParser(expectDummyByte: true)
        let events = try parser.feed(try Data(contentsOf: url))
        let config = events.compactMap { event -> Data? in
            if case .packet(_, true, _, let d) = event { return d }
            return nil
        }.first
        let sets = try XCTUnwrap(config.flatMap(AnnexB.parameterSets))
        XCTAssertEqual(sets.sps.first, 0x67)
        XCTAssertEqual(Array(sets.sps.prefix(4)), [0x67, 0x64, 0x00, 0x1e])
        XCTAssertEqual(sets.pps.first, 0x68)
        // 37 bytes = 4 + sps + 4 + pps
        XCTAssertEqual(sets.sps.count + sets.pps.count + 8, 37)
    }

    func testParameterSetsMissing() {
        XCTAssertNil(AnnexB.parameterSets(Data([0, 0, 0, 1, 0x67, 1, 2])))
        XCTAssertNil(AnnexB.parameterSets(Data([0, 0, 0, 1, 0x65, 1, 2])))
    }

    func testToAVCCLengths() {
        let stream = Data([0, 0, 0, 1, 0x65, 1, 2, 3,
                           0, 0, 1, 0x41, 9])
        XCTAssertEqual(AnnexB.toAVCC(stream),
                       Data([0, 0, 0, 4, 0x65, 1, 2, 3,
                             0, 0, 0, 2, 0x41, 9]))
        XCTAssertEqual(AnnexB.toAVCC(Data()), Data())
    }
}
