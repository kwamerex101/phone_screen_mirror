import XCTest
@testable import iMirrorCore

final class ScrcpyStreamParserTests: XCTestCase {
    private func fixture() throws -> Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/scrcpy/video_head.bin")
        return try Data(contentsOf: url)
    }

    private func be32(_ v: UInt32) -> [UInt8] {
        [UInt8(v >> 24), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
    }

    func testParsesRealHead() throws {
        var parser = ScrcpyStreamParser(expectDummyByte: true)
        let events = try parser.feed(try fixture())

        XCTAssertEqual(events[0], .deviceName("SM-A546E"))
        XCTAssertEqual(events[1], .codec(0x6832_3634))
        XCTAssertEqual(events[2], .session(width: 220, height: 480))

        guard case .packet(let configPts, let isConfig, let configKey, let config) = events[3] else {
            return XCTFail("expected config packet, got \(events[3])")
        }
        XCTAssertNil(configPts)
        XCTAssertTrue(isConfig)
        XCTAssertFalse(configKey)
        XCTAssertEqual(config.count, 37)
        XCTAssertEqual(Array(config.prefix(5)), [0, 0, 0, 1, 0x67])

        guard case .packet(let keyPts, let keyIsConfig, let isKey, let key) = events[4] else {
            return XCTFail("expected key packet, got \(events[4])")
        }
        XCTAssertEqual(keyPts, 6_373_757_308)
        XCTAssertFalse(keyIsConfig)
        XCTAssertTrue(isKey)
        XCTAssertEqual(key.count, 26_843)

        // 1 session + 1 config + 1 key + 10 delta, plus device name and codec.
        XCTAssertEqual(events.count, 2 + 1 + 1 + 1 + 10)
        let deltas = events.dropFirst(5).compactMap { event -> (Bool, Bool, Int)? in
            if case .packet(_, let c, let k, let d) = event { return (c, k, d.count) }
            return nil
        }
        XCTAssertEqual(deltas.count, 10)
        XCTAssertTrue(deltas.allSatisfy { !$0.0 && !$0.1 })
        XCTAssertEqual(deltas.first?.2, 1297)
    }

    func testByteByByteEqualsWhole() throws {
        let data = try fixture()
        var whole = ScrcpyStreamParser(expectDummyByte: true)
        let expected = try whole.feed(data)

        var incremental = ScrcpyStreamParser(expectDummyByte: true)
        var got: [ScrcpyEvent] = []
        for byte in data {
            got += try incremental.feed(Data([byte]))
        }
        XCTAssertEqual(got, expected)
    }

    func testOversizeRejected() throws {
        var parser = ScrcpyStreamParser(expectDummyByte: false)
        var bytes = [UInt8](repeating: 0, count: 64)
        bytes += be32(0x6832_3634)
        bytes += [0, 0, 0, 0, 0, 0, 0, 1]          // pts 1, no flags
        bytes += be32(16 * 1024 * 1024 + 1)
        XCTAssertThrowsError(try parser.feed(Data(bytes))) { error in
            XCTAssertEqual(error as? ScrcpyProtocolError, .oversizedPacket)
        }
    }

    func testMaxSizeAccepted() throws {
        var parser = ScrcpyStreamParser(expectDummyByte: false)
        var bytes = [UInt8](repeating: 0, count: 64)
        bytes += be32(0x6832_3634)
        bytes += [0, 0, 0, 0, 0, 0, 0, 1]
        bytes += be32(16 * 1024 * 1024)
        XCTAssertNoThrow(try parser.feed(Data(bytes)))
    }

    func testNoDummyByteMode() throws {
        let data = try fixture()
        var withDummy = ScrcpyStreamParser(expectDummyByte: true)
        let expected = try withDummy.feed(data)

        var without = ScrcpyStreamParser(expectDummyByte: false)
        XCTAssertEqual(try without.feed(data.dropFirst()), expected)
    }

    func testDisabledStreamIsMalformed() {
        var parser = ScrcpyStreamParser(expectDummyByte: false)
        let bytes = [UInt8](repeating: 0, count: 64) + be32(0)
        XCTAssertThrowsError(try parser.feed(Data(bytes))) { error in
            XCTAssertEqual(error as? ScrcpyProtocolError, .malformed)
        }
    }

    func testFailedParserKeepsFailing() {
        var parser = ScrcpyStreamParser(expectDummyByte: false)
        let bad = [UInt8](repeating: 0, count: 64) + be32(1)
        XCTAssertThrowsError(try parser.feed(Data(bad)))
        XCTAssertThrowsError(try parser.feed(Data([1, 2, 3])))
    }

    func testSessionPacketUpdatesSize() throws {
        var parser = ScrcpyStreamParser(expectDummyByte: false)
        var bytes = [UInt8](repeating: 0, count: 64) + be32(0x6832_3634)
        bytes += be32(0x8000_0000) + be32(1080) + be32(2340)
        bytes += be32(0x8000_0000) + be32(2340) + be32(1080)
        let events = try parser.feed(Data(bytes))
        XCTAssertEqual(events.suffix(2), [.session(width: 1080, height: 2340),
                                          .session(width: 2340, height: 1080)])
    }
}
