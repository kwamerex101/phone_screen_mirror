import XCTest
@testable import iMirrorCore

final class IPhonePresenceLatchTests: XCTestCase {
    func testUnsampledUntilFirstObservation() {
        var latch = IPhonePresenceLatch()
        XCTAssertFalse(latch.isSampled)
        XCTAssertFalse(latch.isPresent)
        latch.observe(evidence: false)
        XCTAssertTrue(latch.isSampled)
        XCTAssertFalse(latch.isPresent)
    }

    func testPresentWhileMirroring() {
        var latch = IPhonePresenceLatch()
        latch.observe(evidence: true)
        XCTAssertTrue(latch.isPresent)
    }

    func testStaysPresentAfterSuspendWithoutEvidence() {
        var latch = IPhonePresenceLatch()
        latch.observe(evidence: true)
        // Suspended iPhone path: no frames, no WDA, camera discovery false (e.g. no permission).
        for _ in 0..<10 { latch.observe(evidence: false) }
        XCTAssertTrue(latch.isPresent, "missing evidence alone must not clear presence")
    }

    func testClearedOnlyByExplicitAbsence() {
        var latch = IPhonePresenceLatch()
        latch.observe(evidence: true)
        latch.observeAbsence()
        XCTAssertFalse(latch.isPresent)
        latch.observe(evidence: false)
        XCTAssertFalse(latch.isPresent)
        latch.observe(evidence: true)
        XCTAssertTrue(latch.isPresent, "a later sighting sets it again")
    }

    func testAbsenceCountsAsASample() {
        var latch = IPhonePresenceLatch()
        latch.observeAbsence()
        XCTAssertTrue(latch.isSampled)
        XCTAssertFalse(latch.isPresent)
    }
}
