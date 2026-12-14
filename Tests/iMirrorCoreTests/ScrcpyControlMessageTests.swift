// Byte vectors in this file are copied or derived from scrcpy (Genymobile/scrcpy,
// app/tests/test_control_msg_serialize.c at tag v5.1), Apache License 2.0,
// Copyright (C) Genymobile and contributors. https://www.apache.org/licenses/LICENSE-2.0

import XCTest
@testable import iMirrorCore

final class ScrcpyControlMessageTests: XCTestCase {
    private func bytes(_ message: ScrcpyControlMessage) -> [UInt8] { [UInt8](message.encoded()) }

    func testKeycodeVector() {
        // verbatim: ENTER up, repeat 5, SHIFT_ON | SHIFT_LEFT_ON
        XCTAssertEqual(
            bytes(.keycode(action: .up, key: .enter, repeat: 5, metaState: 0x41)),
            [0x00, 0x01, 0x00, 0x00, 0x00, 0x42, 0x00, 0x00, 0x00, 0x05, 0x00, 0x00, 0x00, 0x41])
        XCTAssertEqual(
            bytes(.keycode(action: .down, key: .home, repeat: 0, metaState: 0)),
            [0, 0, 0, 0, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertEqual(
            bytes(.keycode(action: .down, key: .wakeup, repeat: 0, metaState: 0)),
            [0, 0, 0, 0, 0, 0xe0, 0, 0, 0, 0, 0, 0, 0, 0])
    }

    func testTextVector() {
        XCTAssertEqual(
            bytes(.text("hello, world!")),
            [0x01, 0x00, 0x00, 0x00, 0x0d, 0x68, 0x65, 0x6c, 0x6c, 0x6f, 0x2c, 0x20,
             0x77, 0x6f, 0x72, 0x6c, 0x64, 0x21])
        XCTAssertEqual(bytes(.text("\u{e9}")), [0x01, 0, 0, 0, 0x02, 0xc3, 0xa9])
        let long = bytes(.text(String(repeating: "a", count: 300)))
        XCTAssertEqual(long.count, 305)
        XCTAssertEqual(Array(long.prefix(5)), [0x01, 0x00, 0x00, 0x01, 0x2c])
        XCTAssertTrue(long.dropFirst(5).allSatisfy { $0 == 0x61 })
    }

    func testTouchVector() {
        XCTAssertEqual(
            bytes(.touch(action: .down, pointerId: 0x1234_5678_8765_4321, x: 100, y: 200,
                         width: 1080, height: 1920, pressure: 1.0, actionButton: 1, buttons: 1)),
            [0x02, 0x00, 0x12, 0x34, 0x56, 0x78, 0x87, 0x65, 0x43, 0x21, 0x00, 0x00, 0x00, 0x64,
             0x00, 0x00, 0x00, 0xc8, 0x04, 0x38, 0x07, 0x80, 0xff, 0xff, 0x00, 0x00, 0x00, 0x01,
             0x00, 0x00, 0x00, 0x01])
        XCTAssertEqual(ScrcpyControlMessage.fingerPointerId, -2)
        XCTAssertEqual(
            bytes(.touch(action: .down, pointerId: ScrcpyControlMessage.fingerPointerId, x: 540, y: 1170,
                         width: 1080, height: 2340, pressure: 1.0, actionButton: 0, buttons: 0)),
            [0x02, 0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe, 0x00, 0x00, 0x02, 0x1c,
             0x00, 0x00, 0x04, 0x92, 0x04, 0x38, 0x09, 0x24, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00,
             0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(
            bytes(.touch(action: .move, pointerId: ScrcpyControlMessage.fingerPointerId, x: 540, y: 1000,
                         width: 1080, height: 2340, pressure: 1.0, actionButton: 0, buttons: 0)),
            [0x02, 0x02, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe, 0x00, 0x00, 0x02, 0x1c,
             0x00, 0x00, 0x03, 0xe8, 0x04, 0x38, 0x09, 0x24, 0xff, 0xff, 0x00, 0x00, 0x00, 0x00,
             0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(
            bytes(.touch(action: .up, pointerId: ScrcpyControlMessage.fingerPointerId, x: 540, y: 900,
                         width: 1080, height: 2340, pressure: 0.0, actionButton: 0, buttons: 0)),
            [0x02, 0x01, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xfe, 0x00, 0x00, 0x02, 0x1c,
             0x00, 0x00, 0x03, 0x84, 0x04, 0x38, 0x09, 0x24, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
             0x00, 0x00, 0x00, 0x00])
    }

    func testScrollVector() {
        // verbatim: hscroll +16 (clamps to 0x7fff), vscroll -16 (0x8000)
        XCTAssertEqual(
            bytes(.scroll(x: 260, y: 1026, width: 1080, height: 1920, hScroll: 16, vScroll: -16, buttons: 1)),
            [0x03, 0x00, 0x00, 0x01, 0x04, 0x00, 0x00, 0x04, 0x02, 0x04, 0x38, 0x07, 0x80,
             0x7f, 0xff, 0x80, 0x00, 0x00, 0x00, 0x00, 0x01])
        // Sign pin: +1.0 vScroll is wheel-up and encodes 1/16 as 0x0800.
        XCTAssertEqual(
            bytes(.scroll(x: 540, y: 1170, width: 1080, height: 2340, hScroll: 0, vScroll: 1.0, buttons: 0)),
            [0x03, 0x00, 0x00, 0x02, 0x1c, 0x00, 0x00, 0x04, 0x92, 0x04, 0x38, 0x09, 0x24,
             0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(
            bytes(.scroll(x: 540, y: 1170, width: 1080, height: 2340, hScroll: 0, vScroll: -1.0, buttons: 0)),
            [0x03, 0x00, 0x00, 0x02, 0x1c, 0x00, 0x00, 0x04, 0x92, 0x04, 0x38, 0x09, 0x24,
             0x00, 0x00, 0xf8, 0x00, 0x00, 0x00, 0x00, 0x00])
    }

    func testBackOrScreenOnVector() {
        XCTAssertEqual(bytes(.backOrScreenOn(action: .up)), [0x04, 0x01])
        XCTAssertEqual(bytes(.backOrScreenOn(action: .down)), [0x04, 0x00])
    }

    func testResetVideoVector() {
        XCTAssertEqual(bytes(.resetVideo), [0x11])
    }

    func testTextChunkingRespectsUTF8() {
        // Mixed ASCII and 3-byte characters, built in code, 700+ bytes.
        var text = ""
        var index = 0
        while text.utf8.count < 700 {
            text += index % 3 == 0 ? "\u{20ac}" : "ab"
            index += 1
        }
        let messages = ScrcpyControlMessage.textMessages(text)
        XCTAssertGreaterThan(messages.count, 2)
        var rejoined = ""
        for message in messages {
            let raw = bytes(message)
            XCTAssertEqual(raw[0], 1)
            let length = Int(raw[1]) << 24 | Int(raw[2]) << 16 | Int(raw[3]) << 8 | Int(raw[4])
            XCTAssertEqual(length, raw.count - 5)
            XCTAssertLessThanOrEqual(length, 300)
            guard let chunk = String(bytes: raw.dropFirst(5), encoding: .utf8) else {
                return XCTFail("chunk is not valid UTF-8")
            }
            rejoined += chunk
        }
        XCTAssertEqual(rejoined, text)
    }

    func testTextChunkingHandlesCombiningMarksAndEmoji() {
        // 150 (e + combining acute) pairs, 3 bytes each, then a 4-byte emoji.
        let text = String(repeating: "e\u{301}", count: 150) + "\u{1F600}"
        let messages = ScrcpyControlMessage.textMessages(text)
        for message in messages {
            XCTAssertLessThanOrEqual(bytes(message).count - 5, 300)
        }
        let rejoined = messages.compactMap { m -> String? in
            if case .text(let s) = m { return s } else { return nil }
        }.joined()
        XCTAssertEqual(rejoined, text)
    }

    func testEmptyTextYieldsNoMessages() {
        XCTAssertTrue(ScrcpyControlMessage.textMessages("").isEmpty)
    }
}
