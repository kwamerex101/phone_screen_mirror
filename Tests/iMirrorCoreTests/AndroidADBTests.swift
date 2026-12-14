import XCTest
@testable import iMirrorCore

final class AndroidADBTests: XCTestCase {
    func testLocateOrder() {
        let home = "/Users/x"
        let all: Set<String> = ["/custom/adb", "/path/bin/adb", "/opt/homebrew/bin/adb"]
        let exec: (String) -> Bool = { all.contains($0) }
        XCTAssertEqual(AndroidADB.locate(env: ["IMIRROR_ADB": "/custom/adb", "PATH": "/path/bin"],
                                         isExecutable: exec, home: home), "/custom/adb")
        XCTAssertEqual(AndroidADB.locate(env: ["PATH": "/nope:/path/bin"], isExecutable: exec, home: home),
                       "/path/bin/adb")
        XCTAssertEqual(AndroidADB.locate(env: ["IMIRROR_ADB": "/missing/adb", "PATH": "/nope"],
                                         isExecutable: exec, home: home), "/opt/homebrew/bin/adb")
        XCTAssertEqual(AndroidADB.locate(env: [:], isExecutable: { $0 == "/Users/x/Library/Android/sdk/platform-tools/adb" },
                                         home: home), "/Users/x/Library/Android/sdk/platform-tools/adb")
    }

    func testLocateReturnsNilWhenMissing() {
        XCTAssertNil(AndroidADB.locate(env: ["PATH": "/a:/b", "IMIRROR_ADB": "/c/adb"],
                                       isExecutable: { _ in false }, home: "/Users/x"))
        XCTAssertNil(AndroidADB.locate(env: [:], isExecutable: { _ in false }, home: "/Users/x"))
    }

    func testRemoteAdbServerRefused() {
        XCTAssertTrue(AndroidADB.environmentIsLocal([:]))
        XCTAssertFalse(AndroidADB.environmentIsLocal(["ADB_SERVER_SOCKET": "tcp:10.0.0.5:5037"]))
        XCTAssertTrue(AndroidADB.environmentIsLocal(["ADB_SERVER_SOCKET": "tcp:127.0.0.1:5037"]))
        XCTAssertTrue(AndroidADB.environmentIsLocal(["ADB_SERVER_SOCKET": "tcp:localhost:5037"]))
        XCTAssertTrue(AndroidADB.environmentIsLocal(["ADB_SERVER_SOCKET": "tcp:5037"]))
        XCTAssertTrue(AndroidADB.environmentIsLocal(["ADB_SERVER_SOCKET": "local:/tmp/adb.sock"]))
        XCTAssertFalse(AndroidADB.environmentIsLocal(["ADB_SERVER_SOCKET": "vsock:5037"]))
        XCTAssertFalse(AndroidADB.environmentIsLocal(["ADB_SERVER_SOCKET": "tcp:example.com:5037"]))
        XCTAssertTrue(AndroidADB.environmentIsLocal(["ANDROID_ADB_SERVER_ADDRESS": "127.0.0.1"]))
        XCTAssertTrue(AndroidADB.environmentIsLocal(["ANDROID_ADB_SERVER_ADDRESS": "localhost"]))
        XCTAssertFalse(AndroidADB.environmentIsLocal(["ANDROID_ADB_SERVER_ADDRESS": "192.168.1.9"]))
        XCTAssertTrue(AndroidADB.environmentIsLocal(["ADB_SERVER_SOCKET": "", "ANDROID_ADB_SERVER_ADDRESS": ""]))
    }
}
