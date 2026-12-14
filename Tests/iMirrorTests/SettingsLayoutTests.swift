import XCTest
@testable import iMirror

final class SettingsLayoutTests: XCTestCase {
    func testAndroidActivePutsAndroidFirst() {
        let layout = SettingsLayout(androidActive: true)
        XCTAssertEqual(layout.order, [.android, .iPhone])
        XCTAssertEqual(layout.heading(.android), .init(text: "Android phone", isTitle: true))
        XCTAssertEqual(layout.heading(.iPhone), .init(text: "iPhone", isTitle: false))
        XCTAssertTrue(layout.showsAndroidIntro)
    }

    func testIPhoneOrNothingKeepsTodaysLayout() {
        let layout = SettingsLayout(androidActive: false)
        XCTAssertEqual(layout.order, [.iPhone, .android])
        XCTAssertEqual(layout.heading(.iPhone), .init(text: "iPhone mode", isTitle: true))
        XCTAssertEqual(layout.heading(.android), .init(text: "Android", isTitle: false))
        XCTAssertFalse(layout.showsAndroidIntro)
    }

    func testAndroidSettingsStatusLine() {
        XCTAssertEqual(AndroidStatusText.settingsLine(for: .live(width: 1080, height: 2340), model: "SM A546E"),
                       "Mirroring SM A546E over USB")
        XCTAssertEqual(AndroidStatusText.settingsLine(for: .lost, model: "SM A546E"), "Lost connection to the phone")
        XCTAssertEqual(AndroidStatusText.settingsLine(for: .idle, model: "SM A546E"), "Connecting to SM A546E…")
    }
}
