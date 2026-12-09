import XCTest
@testable import iMirrorCore

final class EmbedProtocolTests: XCTestCase {
    private let token = String(repeating: "ab", count: 32)

    private func head(_ lines: [String]) -> EmbedRequestHead {
        let raw = Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        guard case .head(let h, _) = EmbedHTTP.parseHead(raw) else {
            XCTFail("did not parse: \(lines)"); fatalError()
        }
        return h
    }

    private func authed(port: UInt16 = 5000, extra: [String] = [], host: String? = nil) -> EmbedRequestHead {
        head(["GET /v1/status HTTP/1.1", "Host: \(host ?? "127.0.0.1:\(port)")",
              "Authorization: Bearer \(token)"] + extra)
    }

    // MARK: parsing

    func testParsesHeadAndBodyOffset() {
        let raw = Data("POST /v1/input?x=1 HTTP/1.1\r\nHost: a\r\nContent-Length: 4\r\n\r\nbody".utf8)
        guard case .head(let h, let offset) = EmbedHTTP.parseHead(raw) else { return XCTFail() }
        XCTAssertEqual(h.method, "POST")
        XCTAssertEqual(h.path, "/v1/input")
        XCTAssertEqual(h.query, "x=1")
        XCTAssertEqual(h.contentLength, 4)
        XCTAssertEqual(raw.subdata(in: offset..<raw.count), Data("body".utf8))
    }

    func testIncompleteHeadNeedsMore() {
        XCTAssertEqual(EmbedHTTP.parseHead(Data("GET / HTTP/1.1\r\nHost: a\r\n".utf8)), .needMore)
    }

    func testOversizedHeadIsRejected() {
        let junk = Data(repeating: 0x41, count: EmbedLimits.maxHeadBytes + 1)
        XCTAssertEqual(EmbedHTTP.parseHead(junk), .tooLarge)
    }

    func testMalformedRequests() {
        for bad in ["GARBAGE\r\n\r\n", "GET /v1/status\r\n\r\n", "GET v1 HTTP/1.1\r\n\r\n",
                    "GET / HTTP/1.1\r\nNoColon\r\n\r\n",
                    "GET / HTTP/1.1\r\nContent-Length: -1\r\n\r\n",
                    "GET / HTTP/1.1\r\nContent-Length: 1e3\r\n\r\n",
                    "GET / HTTP/1.1\r\nBad Name: x\r\n\r\n"] {
            XCTAssertEqual(EmbedHTTP.parseHead(Data(bad.utf8)), .malformed, bad)
        }
    }

    func testResponseFramingFor204HasNoBody() {
        let text = String(decoding: EmbedHTTP.response(status: 204, body: Data("x".utf8)), as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("HTTP/1.1 204 No Content\r\n"))
        XCTAssertFalse(text.contains("Content-Length"))
        XCTAssertTrue(text.hasSuffix("\r\n\r\n"))
    }

    // MARK: auth

    func testAuthAcceptsCorrectTokenAndHost() {
        XCTAssertNil(EmbedAuth.rejection(for: authed(), token: token, port: 5000))
        XCTAssertNil(EmbedAuth.rejection(for: authed(host: "LOCALHOST:5000"), token: token, port: 5000))
    }

    func testMissingOrWrongTokenIs401() {
        let none = head(["GET / HTTP/1.1", "Host: 127.0.0.1:5000"])
        XCTAssertEqual(EmbedAuth.rejection(for: none, token: token, port: 5000)?.status, 401)
        let wrong = head(["GET / HTTP/1.1", "Host: 127.0.0.1:5000", "Authorization: Bearer nope"])
        XCTAssertEqual(EmbedAuth.rejection(for: wrong, token: token, port: 5000)?.status, 401)
        let basic = head(["GET / HTTP/1.1", "Host: 127.0.0.1:5000", "Authorization: Basic \(token)"])
        XCTAssertEqual(EmbedAuth.rejection(for: basic, token: token, port: 5000)?.status, 401)
        let empty = head(["GET / HTTP/1.1", "Host: 127.0.0.1:5000", "Authorization: Bearer "])
        XCTAssertEqual(EmbedAuth.rejection(for: empty, token: token, port: 5000)?.status, 401)
    }

    func testWrongHostIs421() {
        for host in ["evil.example:5000", "127.0.0.1:5001", "127.0.0.1", "localhost"] {
            XCTAssertEqual(EmbedAuth.rejection(for: authed(host: host), token: token, port: 5000)?.status, 421, host)
        }
        let noHost = head(["GET / HTTP/1.1", "Authorization: Bearer \(token)"])
        XCTAssertEqual(EmbedAuth.rejection(for: noHost, token: token, port: 5000)?.status, 421)
    }

    func testOriginIs403EvenWithValidToken() {
        for origin in ["http://localhost:5000", "null"] {
            XCTAssertEqual(EmbedAuth.rejection(for: authed(extra: ["Origin: \(origin)"]), token: token, port: 5000)?.status, 403)
        }
    }

    func testTokenCheckPrecedesHostAndOrigin() {
        let h = head(["GET / HTTP/1.1", "Host: evil", "Origin: http://evil"])
        XCTAssertEqual(EmbedAuth.rejection(for: h, token: token, port: 5000)?.status, 401)
    }

    func testConstantTimeEqual() {
        XCTAssertTrue(EmbedAuth.constantTimeEqual("abc", "abc"))
        XCTAssertFalse(EmbedAuth.constantTimeEqual("abc", "abd"))
        XCTAssertFalse(EmbedAuth.constantTimeEqual("abc", "ab"))
        XCTAssertTrue(EmbedAuth.constantTimeEqual("", ""))
    }

    func testGeneratedTokenIs64HexAndFresh() throws {
        let a = try XCTUnwrap(EmbedAuth.generateToken())
        let b = try XCTUnwrap(EmbedAuth.generateToken())
        XCTAssertEqual(a.count, 64)
        XCTAssertTrue(a.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        XCTAssertNotEqual(a, b)
    }

    // MARK: query

    func testFrameQuery() {
        XCTAssertEqual(try? EmbedQuery.parseFrame(nil).get(), EmbedFrameQuery())
        XCTAssertEqual(try? EmbedQuery.parseFrame("after=12&maxWidth=640").get(),
                       EmbedFrameQuery(after: 12, maxWidth: 640))
        for bad in ["after=-1", "after=x", "maxWidth=0", "maxWidth=99999", "maxWidth=1.5", "after="] {
            XCTAssertThrowsError(try EmbedQuery.parseFrame(bad).get(), bad)
        }
    }

    // MARK: input validation

    private func input(_ json: String) -> Result<EmbedInput, EmbedValidationError> {
        EmbedBody.parseInput(Data(json.utf8))
    }

    func testValidInputs() throws {
        XCTAssertEqual(try input(#"{"type":"tap","x":0.5,"y":0.4}"#).get(), .tap(x: 0.5, y: 0.4))
        XCTAssertEqual(try input(#"{"type":"tap","x":0,"y":1}"#).get(), .tap(x: 0, y: 1))
        XCTAssertEqual(try input(#"{"type":"home"}"#).get(), .home)
        XCTAssertEqual(try input(#"{"type":"text","text":"hi"}"#).get(), .text("hi"))
        XCTAssertEqual(try input(#"{"type":"scroll","x":0.5,"y":0.5,"dx":0,"dy":-0.1}"#).get(),
                       .scroll(x: 0.5, y: 0.5, dx: 0, dy: -0.1))
        XCTAssertEqual(try input(#"{"type":"drag","points":[[0.1,0.2],[0.3,0.4]],"durationMs":250,"flick":true}"#).get(),
                       .drag(points: [(0.1, 0.2), (0.3, 0.4)], durationMs: 250, flick: true))
        XCTAssertEqual(try input(#"{"type":"drag","points":[[0,0],[1,1]]}"#).get(),
                       .drag(points: [(0, 0), (1, 1)], durationMs: 300, flick: false))
    }

    func testInvalidInputs() {
        let bad = [
            "", "[]", "{}", #"{"type":"nope"}"#,
            #"{"type":"tap","x":1.1,"y":0.5}"#, #"{"type":"tap","x":-0.1,"y":0.5}"#,
            #"{"type":"tap","x":0.5}"#, #"{"type":"tap","x":"0.5","y":0.5}"#,
            #"{"type":"tap","x":true,"y":0.5}"#,
            #"{"type":"drag","points":[[0.1,0.2]]}"#, #"{"type":"drag","points":[[0.1],[0.2,0.3]]}"#,
            #"{"type":"drag","points":[[0.1,2],[0.3,0.4]]}"#,
            #"{"type":"drag","points":[[0,0],[1,1]],"durationMs":0}"#,
            #"{"type":"scroll","x":0.5,"y":0.5,"dx":0}"#,
            #"{"type":"scroll","x":0.5,"y":0.5,"dx":99,"dy":0}"#,
            #"{"type":"text","text":""}"#, #"{"type":"text"}"#,
        ]
        for json in bad {
            XCTAssertThrowsError(try input(json).get(), json)
        }
    }

    func testDragPointCapAndTextCap() {
        let many = (0..<(EmbedLimits.maxDragPoints + 1)).map { _ in "[0.5,0.5]" }.joined(separator: ",")
        XCTAssertThrowsError(try input(#"{"type":"drag","points":[\#(many)]}"#).get())
        let text = String(repeating: "a", count: EmbedLimits.maxTextBytes + 1)
        XCTAssertThrowsError(try input(#"{"type":"text","text":"\#(text)"}"#).get())
    }

    func testEmbedActiveBody() {
        XCTAssertEqual(try? EmbedBody.parseEmbedActive(Data(#"{"active":false}"#.utf8)).get(), false)
        XCTAssertEqual(try? EmbedBody.parseEmbedActive(Data(#"{"active":true}"#.utf8)).get(), true)
        for bad in ["", "{}", #"{"active":1}"#, #"{"active":"yes"}"#] {
            XCTAssertThrowsError(try EmbedBody.parseEmbedActive(Data(bad.utf8)).get(), bad)
        }
    }

    // MARK: watchdog

    func testWatchdogExpiresOnlyWhileRunningAndIdle() {
        let dog = EmbedIdleWatchdog(timeout: 60, now: 0)
        XCTAssertFalse(dog.isExpired(at: 1000), "not running until started")
        dog.start(at: 100)
        XCTAssertFalse(dog.isExpired(at: 159))
        dog.touch(at: 150)
        XCTAssertFalse(dog.isExpired(at: 209))
        XCTAssertTrue(dog.isExpired(at: 210))
        dog.stop()
        XCTAssertFalse(dog.isExpired(at: 10_000))
    }

    // MARK: discovery file

    func testDiscoveryFileModesAtomicWriteAndOwnedRemoval() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("imirror-embed-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try EmbedDiscoveryFile.write(EmbedDiscovery(port: 51234, token: token, pid: 1234), in: dir)
        try EmbedDiscoveryFile.write(EmbedDiscovery(port: 51235, token: token, pid: 1234), in: dir)

        let file = EmbedDiscoveryFile.fileURL(in: dir)
        let fileMode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        let dirMode = try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int
        XCTAssertEqual(fileMode, 0o600)
        XCTAssertEqual(dirMode, 0o700)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(leftovers, ["embed.json"], "temp file must not linger")

        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
        XCTAssertEqual(object?["version"] as? Int, 1)
        XCTAssertEqual(object?["port"] as? Int, 51235)
        XCTAssertEqual(object?["token"] as? String, token)
        XCTAssertEqual(object?["pid"] as? Int, 1234)

        EmbedDiscoveryFile.remove(in: dir, ifOwnedBy: 999)
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "another pid's file is kept")
        EmbedDiscoveryFile.remove(in: dir, ifOwnedBy: 1234)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
}
