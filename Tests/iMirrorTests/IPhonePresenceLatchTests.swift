import XCTest
@testable import iMirror

final class IPhonePresenceLatchTests: XCTestCase {
    func testUnsampledAtStart() {
        let latch = IPhonePresenceLatch(startedAt: 0)
        XCTAssertFalse(latch.isSampled)
        XCTAssertFalse(latch.isPresent)
    }

    func testPositiveEvidenceIsASample() {
        var latch = IPhonePresenceLatch(startedAt: 0)
        latch.observe(evidence: true, authoritative: false)
        XCTAssertTrue(latch.isSampled)
        XCTAssertTrue(latch.isPresent)
    }

    func testNegativeCheckWithoutCameraPermissionIsNotASample() {
        var latch = IPhonePresenceLatch(startedAt: 0)
        latch.observe(evidence: false, authoritative: false)
        XCTAssertFalse(latch.isSampled, "a false check that cannot see devices proves nothing")
    }

    func testAuthorizedNegativeCheckIsASample() {
        var latch = IPhonePresenceLatch(startedAt: 0)
        latch.observe(evidence: false, authoritative: true)
        XCTAssertTrue(latch.isSampled)
        XCTAssertFalse(latch.isPresent)
    }

    func testGoIOSPresentAndAbsentAreSamplesButUnavailableIsNot() {
        var latch = IPhonePresenceLatch(startedAt: 0)
        latch.observe(goIOS: .unavailable)
        XCTAssertFalse(latch.isSampled)
        latch.observe(goIOS: .present)
        XCTAssertTrue(latch.isSampled)
        XCTAssertTrue(latch.isPresent)
        latch.observe(goIOS: .unavailable)
        XCTAssertTrue(latch.isPresent, "unavailable never clears presence")
        latch.observe(goIOS: .absent)
        XCTAssertFalse(latch.isPresent)

        var absentFirst = IPhonePresenceLatch(startedAt: 0)
        absentFirst.observe(goIOS: .absent)
        XCTAssertTrue(absentFirst.isSampled)
    }

    func testBoundedFallbackMarksSampled() {
        var latch = IPhonePresenceLatch(startedAt: 100)
        latch.fallBackIfDue(now: 100 + IPhonePresenceLatch.sampleFallback - 0.1)
        XCTAssertFalse(latch.isSampled)
        latch.fallBackIfDue(now: 100 + IPhonePresenceLatch.sampleFallback)
        XCTAssertTrue(latch.isSampled)
        XCTAssertFalse(latch.isPresent)
        XCTAssertEqual(IPhonePresenceLatch.sampleFallback, 6)
    }

    func testStaysPresentAfterSuspendWithoutEvidence() {
        var latch = IPhonePresenceLatch(startedAt: 0)
        latch.observe(evidence: true, authoritative: true)
        // Suspended iPhone path: no frames, no WDA, camera discovery false (with or without permission).
        for authoritative in [false, true, false] { latch.observe(evidence: false, authoritative: authoritative) }
        latch.fallBackIfDue(now: 1000)
        XCTAssertTrue(latch.isPresent, "missing evidence alone must not clear presence")
    }

    func testClearedOnlyByExplicitAbsence() {
        var latch = IPhonePresenceLatch(startedAt: 0)
        latch.observe(evidence: true, authoritative: true)
        latch.observeAbsence()
        XCTAssertFalse(latch.isPresent)
        latch.observe(evidence: false, authoritative: true)
        XCTAssertFalse(latch.isPresent)
        latch.observe(evidence: true, authoritative: false)
        XCTAssertTrue(latch.isPresent, "a later sighting sets it again")
    }

    func testCaptureDisconnectCountsAsASample() {
        var latch = IPhonePresenceLatch(startedAt: 0)
        latch.observeAbsence()
        XCTAssertTrue(latch.isSampled)
        XCTAssertFalse(latch.isPresent)
    }
}
