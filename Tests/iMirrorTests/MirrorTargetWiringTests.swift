import AppKit
import XCTest
import iMirrorCore
@testable import iMirror

final class MirrorTargetWiringTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var calls: [String] = []

    override func setUp() {
        super.setUp()
        suiteName = "imirror.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        calls = []
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private func makeCoordinator() -> MirrorTargetCoordinator {
        MirrorTargetCoordinator(defaults: defaults,
                                startIPhone: { [unowned self] in calls.append("startIPhone") },
                                stopIPhone: { [unowned self] in calls.append("stopIPhone") },
                                startAndroid: { [unowned self] in calls.append("startAndroid(\($0))") },
                                stopAndroid: { [unowned self] in calls.append("stopAndroid") })
    }

    private let pixel = AndroidDevice(serial: "R5CW", model: "Galaxy A54", state: .device)
    private let other = AndroidDevice(serial: "ZX1", model: "Pixel 8", state: .device)

    func testAndroidPlugInStopsIPhoneFirst() {
        let coordinator = makeCoordinator()
        coordinator.update(iPhonePresent: false)
        coordinator.update(androids: [pixel])
        XCTAssertEqual(calls, ["stopIPhone", "startAndroid(R5CW)"])
        XCTAssertEqual(coordinator.active, .android(serial: "R5CW", model: "Galaxy A54"))
        XCTAssertTrue(coordinator.isAndroidActive)
    }

    func testSwitchBackRestartsIPhone() {
        let coordinator = makeCoordinator()
        coordinator.update(iPhonePresent: true)
        coordinator.update(androids: [pixel])
        // Both present and nothing preferred: the iPhone keeps the window.
        XCTAssertEqual(calls, [])
        XCTAssertEqual(coordinator.available, [.iPhone, .android(serial: "R5CW", model: "Galaxy A54")])

        coordinator.select(.android(serial: "R5CW", model: "Galaxy A54"))
        XCTAssertEqual(calls, ["stopIPhone", "startAndroid(R5CW)"])

        calls = []
        coordinator.select(.iPhone)
        XCTAssertEqual(calls, ["stopAndroid", "startIPhone"])
        XCTAssertEqual(coordinator.active, .iPhone)

        // Unplugging the Android phone while it is active hands the window back to the iPhone path.
        coordinator.select(.android(serial: "R5CW", model: "Galaxy A54"))
        calls = []
        coordinator.update(androids: [])
        XCTAssertEqual(calls, ["stopAndroid", "startIPhone"])

        // Switching between two Android phones stops the first before starting the second.
        coordinator.update(iPhonePresent: false)
        coordinator.update(androids: [pixel, other])
        calls = []
        coordinator.select(.android(serial: "ZX1", model: "Pixel 8"))
        XCTAssertEqual(calls, ["stopAndroid", "startAndroid(ZX1)"])
    }

    func testPreferenceStored() throws {
        let coordinator = makeCoordinator()
        coordinator.select(.android(serial: "R5CW", model: "Galaxy A54"))
        let data = try XCTUnwrap(defaults.data(forKey: MirrorTargetCoordinator.defaultsKey))
        XCTAssertEqual(try JSONDecoder().decode(MirrorTarget.self, from: data),
                       .android(serial: "R5CW", model: "Galaxy A54"))

        let reloaded = makeCoordinator()
        XCTAssertEqual(reloaded.preferred, .android(serial: "R5CW", model: "Galaxy A54"))
        calls = []
        reloaded.update(iPhonePresent: true)
        reloaded.update(androids: [pixel])
        XCTAssertEqual(calls, ["stopIPhone", "startAndroid(R5CW)"], "a stored Android preference beats the iPhone")

        defaults.set(Data("not json".utf8), forKey: MirrorTargetCoordinator.defaultsKey)
        XCTAssertNil(makeCoordinator().preferred, "a corrupt preference is ignored")
    }

    func testNoAndroidLeavesIPhoneUntouched() {
        let coordinator = makeCoordinator()
        for present in [false, true, true, false, true] {
            coordinator.update(iPhonePresent: present)
            coordinator.update(androids: [])
        }
        // An unauthorized or offline Android phone is not a target either.
        coordinator.update(androids: [AndroidDevice(serial: "R5CW", model: "Android", state: .unauthorized),
                                      AndroidDevice(serial: "ZX1", model: "Android", state: .offline)])
        coordinator.update(iPhonePresent: false)
        XCTAssertEqual(calls, [])
        XCTAssertFalse(coordinator.isAndroidActive)
        XCTAssertEqual(coordinator.available, [])
    }

    func testChangeIsReportedOnlyWhenSomethingVisibleChanges() {
        let coordinator = makeCoordinator()
        var changes = 0
        coordinator.onChange = { changes += 1 }
        coordinator.update(iPhonePresent: false)
        coordinator.update(androids: [])
        XCTAssertEqual(changes, 0)
        coordinator.update(androids: [pixel])
        XCTAssertEqual(changes, 1)
        coordinator.update(androids: [pixel])
        XCTAssertEqual(changes, 1)
    }

    func testUnsampledIPhonePresenceBlocksAndroidAutoChoice() {
        let coordinator = makeCoordinator()
        coordinator.update(androids: [pixel])
        XCTAssertEqual(calls, [], "no Android auto-choice before the iPhone was sampled once")
        XCTAssertFalse(coordinator.isAndroidActive)
        coordinator.update(iPhonePresent: false)   // first sample, same value as the initial one
        XCTAssertEqual(calls, ["stopIPhone", "startAndroid(R5CW)"])
    }

    func testAndroidStatusWording() {
        XCTAssertEqual(AndroidStatusText.line(for: .adbMissing, model: "A54"),
                       "Install adb to mirror Android: brew install --cask android-platform-tools")
        XCTAssertEqual(AndroidStatusText.line(for: .unauthorized, model: "A54"), "Accept USB debugging on the phone")
        XCTAssertEqual(AndroidStatusText.line(for: .lost, model: "A54"), "Lost connection to the phone")
        XCTAssertEqual(AndroidStatusText.line(for: .serverMissing, model: "A54"),
                       "scrcpy server not found: run scripts/fetch-scrcpy-server.sh")
        XCTAssertNil(AndroidStatusText.line(for: .idle, model: "A54"))
        let all: [AndroidMirrorController.Status] = [.adbMissing, .serverMissing, .idle, .unauthorized,
                                                     .connecting, .live(width: 1080, height: 2340), .lost]
        for status in all {
            let texts = [AndroidStatusText.line(for: status, model: "A54") ?? "",
                         AndroidStatusText.emptyState(for: status, model: "A54").title,
                         AndroidStatusText.emptyState(for: status, model: "A54").hint]
            for text in texts {
                XCTAssertFalse(text.contains("\u{2014}") || text.contains("\u{2013}"), "no em or en dash: \(text)")
            }
        }
    }

    func testAndroidKeyMapping() {
        XCTAssertEqual(AndroidTypedInput.classify("\u{8}"), .key(.del))
        XCTAssertEqual(AndroidTypedInput.classify("\n"), .key(.enter))
        XCTAssertEqual(AndroidTypedInput.classify("\t"), .key(.tab))
        XCTAssertEqual(AndroidTypedInput.classify("\u{1B}"), .key(.escape))
        XCTAssertEqual(AndroidTypedInput.classify(String(Character(UnicodeScalar(NSUpArrowFunctionKey)!))), .key(.dpadUp))
        XCTAssertEqual(AndroidTypedInput.classify(String(Character(UnicodeScalar(NSDownArrowFunctionKey)!))), .key(.dpadDown))
        XCTAssertEqual(AndroidTypedInput.classify(String(Character(UnicodeScalar(NSLeftArrowFunctionKey)!))), .key(.dpadLeft))
        XCTAssertEqual(AndroidTypedInput.classify(String(Character(UnicodeScalar(NSRightArrowFunctionKey)!))), .key(.dpadRight))
        XCTAssertEqual(AndroidTypedInput.classify("hé"), .text("hé"))
        // Forward delete and other function keys have no mapping and are dropped.
        XCTAssertEqual(AndroidTypedInput.classify("\u{7F}"), .ignored)
        XCTAssertEqual(AndroidTypedInput.classify(String(Character(UnicodeScalar(NSF5FunctionKey)!))), .ignored)
        XCTAssertEqual(AndroidTypedInput.classify(""), .ignored)
    }
}
