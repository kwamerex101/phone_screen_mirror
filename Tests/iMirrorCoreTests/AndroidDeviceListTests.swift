import XCTest
@testable import iMirrorCore

final class AndroidDeviceListTests: XCTestCase {
    func testParseDevicesL() {
        let out = """
        List of devices attached
        R5CT00000000\tdevice usb:1 product:a54xnsxx model:SM_A546E device:a54x transport_id:1

        """
        XCTAssertEqual(AndroidDeviceList.parse(out),
                       [AndroidDevice(serial: "R5CT00000000", model: "SM A546E", state: .device)])
    }

    func testUnauthorizedReported() {
        let out = "List of devices attached\nABC123\tunauthorized usb:1 transport_id:2\nDEF456\toffline\nGHI789\trecovery\n"
        XCTAssertEqual(AndroidDeviceList.parse(out).map(\.state),
                       [.unauthorized, .offline, .other("recovery")])
    }

    func testDaemonLinesIgnored() {
        let out = """
        * daemon not running; starting now at tcp:5037
        * daemon started successfully
        List of devices attached

        """
        XCTAssertEqual(AndroidDeviceList.parse(out), [])
        XCTAssertEqual(AndroidDeviceList.parse(""), [])
    }

    func testWirelessSerialsDropped() {
        let out = """
        List of devices attached
        adb-XXXX._adb-tls-connect._tcp\tdevice product:a model:A device:a transport_id:3
        foo._adb._tcp\tdevice
        adb-LEGACY._adb._tcp.\tdevice
        10.0.0.5:5555\tdevice product:a model:B device:a transport_id:4
        127.0.0.1:5555\tdevice product:a model:Local device:a transport_id:5
        emulator-5554\tdevice product:sdk model:sdk_gphone device:g transport_id:6
        """
        XCTAssertEqual(AndroidDeviceList.parse(out).map(\.serial), ["127.0.0.1:5555", "emulator-5554"])
    }
}
