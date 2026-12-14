import XCTest
@testable import iMirrorCore

final class MirrorTargetTests: XCTestCase {
    private func phone(_ serial: String, _ state: AndroidDevice.State = .device) -> AndroidDevice {
        AndroidDevice(serial: serial, model: "Model \(serial)", state: state)
    }

    func testOnlyIPhone() {
        XCTAssertEqual(chooseTarget(iPhonePresent: true, androids: [], preferred: nil), .iPhone)
    }

    func testOnlyAndroid() {
        XCTAssertEqual(chooseTarget(iPhonePresent: false, androids: [phone("A1")], preferred: nil),
                       .android(serial: "A1", model: "Model A1"))
    }

    func testBothPrefersPreferred() {
        let preferred = MirrorTarget.android(serial: "A1", model: "Model A1")
        XCTAssertEqual(chooseTarget(iPhonePresent: true, androids: [phone("A1")], preferred: preferred),
                       preferred)
    }

    func testBothDefaultsToIPhone() {
        XCTAssertEqual(chooseTarget(iPhonePresent: true, androids: [phone("A1")], preferred: nil), .iPhone)
    }

    func testPreferredGoneFallsBack() {
        let gone = MirrorTarget.android(serial: "GONE", model: "x")
        XCTAssertEqual(chooseTarget(iPhonePresent: true, androids: [phone("A1")], preferred: gone), .iPhone)
        XCTAssertEqual(chooseTarget(iPhonePresent: false, androids: [phone("A1")], preferred: gone),
                       .android(serial: "A1", model: "Model A1"))
        XCTAssertEqual(chooseTarget(iPhonePresent: false, androids: [phone("A1")], preferred: .iPhone),
                       .android(serial: "A1", model: "Model A1"))
    }

    func testSeveralAndroidsFirstBySerial() {
        let list = [phone("ZZ9"), phone("AA1"), phone("MM5")]
        XCTAssertEqual(chooseTarget(iPhonePresent: false, androids: list, preferred: nil),
                       .android(serial: "AA1", model: "Model AA1"))
        let preferred = MirrorTarget.android(serial: "MM5", model: "x")
        XCTAssertEqual(chooseTarget(iPhonePresent: false, androids: list, preferred: preferred),
                       .android(serial: "MM5", model: "Model MM5"))
    }

    func testNothingPresentIsNil() {
        XCTAssertNil(chooseTarget(iPhonePresent: false, androids: [], preferred: nil))
        XCTAssertNil(chooseTarget(iPhonePresent: false, androids: [], preferred: .iPhone))
    }

    func testUnauthorizedNotChosen() {
        XCTAssertNil(chooseTarget(iPhonePresent: false,
                                  androids: [phone("A1", .unauthorized), phone("A2", .offline)],
                                  preferred: nil))
        XCTAssertEqual(chooseTarget(iPhonePresent: true, androids: [phone("A1", .unauthorized)],
                                    preferred: .android(serial: "A1", model: "x")),
                       .iPhone)
    }

    func testCodableRoundTrip() throws {
        for target in [MirrorTarget.iPhone, .android(serial: "A1", model: "SM A546E")] {
            let data = try JSONEncoder().encode(target)
            XCTAssertEqual(try JSONDecoder().decode(MirrorTarget.self, from: data), target)
        }
    }
}
