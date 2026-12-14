import XCTest
@testable import iMirrorCore

final class ScrcpyVersionPinTests: XCTestCase {
    func testServerVersionMatchesFetchScript() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let script = try String(contentsOf: root.appendingPathComponent("scripts/fetch-scrcpy-server.sh"),
                                encoding: .utf8)
        let line = try XCTUnwrap(script.split(separator: "\n").first { $0.hasPrefix("VERSION=\"") },
                                 "no VERSION=\"...\" line in fetch-scrcpy-server.sh")
        let pinned = line.dropFirst("VERSION=\"".count).prefix { $0 != "\"" }
        XCTAssertEqual(String(pinned), ScrcpyProtocol.serverVersion)
    }
}
