import CoreGraphics
import XCTest
@testable import iMirrorCore

final class GeometryTests: XCTestCase {
    func testDisplayChangesFitWithoutDeviceProfiles() {
        // Synthetic surfaces cover a normal phone, wider opened surface,
        // rotation and closing again. These are not device specifications.
        var current = CGSize(width: 430, height: 880)
        let available = CGSize(width: 1200, height: 800)
        for frame in [CGSize(width: 1170, height: 2532), CGSize(width: 2100, height: 1800),
                      CGSize(width: 1800, height: 2100), CGSize(width: 2532, height: 1170),
                      CGSize(width: 1170, height: 2532)] {
            current = adaptedPreviewSize(current: current, frame: frame, available: available)
            XCTAssertEqual(current.width / current.height, frame.width / frame.height, accuracy: 0.0001)
            XCTAssertLessThanOrEqual(current.width, available.width)
            XCTAssertLessThanOrEqual(current.height, available.height)
        }
    }

    func testStaleTouchGeometryIsRejectedDuringRotationAndOpening() {
        let portrait = CGSize(width: 390, height: 844)
        XCTAssertTrue(displayShapesMatch(frame: CGSize(width: 1170, height: 2532), logical: portrait))
        XCTAssertFalse(displayShapesMatch(frame: CGSize(width: 2532, height: 1170), logical: portrait))
        XCTAssertFalse(displayShapesMatch(frame: CGSize(width: 2100, height: 1800), logical: portrait))
        XCTAssertTrue(displayShapesMatch(frame: CGSize(width: 2100, height: 1800), logical: CGSize(width: 700, height: 600)))
        XCTAssertFalse(displayShapesMatch(frame: .zero, logical: portrait))
    }

    func testMapCenter() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 200)
        let p = mapToDevice(viewPoint: CGPoint(x: 50, y: 100),
                            videoRect: rect, deviceSize: CGSize(width: 430, height: 932))
        XCTAssertEqual(p!.x, 215, accuracy: 0.01)
        XCTAssertEqual(p!.y, 466, accuracy: 0.01)   // center maps to center
    }

    func testYFlip() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 200)
        // Top of the view (y-up max) → top of the device (y == 0).
        let top = mapToDevice(viewPoint: CGPoint(x: 50, y: 200), videoRect: rect,
                              deviceSize: CGSize(width: 430, height: 932))
        XCTAssertEqual(top!.y, 0, accuracy: 0.01)
        // Bottom of the view (y == 0) → bottom of the device (y == height).
        let bottom = mapToDevice(viewPoint: CGPoint(x: 50, y: 0), videoRect: rect,
                                 deviceSize: CGSize(width: 430, height: 932))
        XCTAssertEqual(bottom!.y, 932, accuracy: 0.01)
    }

    func testLetterboxOffset() {
        // Video centered in a wider view with 20pt side bars.
        let rect = CGRect(x: 20, y: 0, width: 100, height: 200)
        XCTAssertNil(mapToDevice(viewPoint: CGPoint(x: 10, y: 100), videoRect: rect,
                                 deviceSize: CGSize(width: 430, height: 932)))  // in the bar
        let edge = mapToDevice(viewPoint: CGPoint(x: 20, y: 100), videoRect: rect,
                               deviceSize: CGSize(width: 430, height: 932))
        XCTAssertEqual(edge!.x, 0, accuracy: 0.01)   // left edge of video
    }

    func testOutsideReturnsNil() {
        let rect = CGRect(x: 0, y: 0, width: 100, height: 200)
        XCTAssertNil(mapToDevice(viewPoint: CGPoint(x: -1, y: 100), videoRect: rect,
                                 deviceSize: CGSize(width: 430, height: 932)))
    }

    func testEmptyVideoRect() {
        XCTAssertNil(mapToDevice(viewPoint: .zero, videoRect: .zero,
                                 deviceSize: CGSize(width: 430, height: 932)))
    }

    func testDownsampleCapsCount() {
        let pts = (0..<100).map { CGPoint(x: Double($0), y: 0) }
        let out = downsample(pts, max: 24)
        XCTAssertEqual(out.count, 24)
        XCTAssertEqual(out.first, pts.first)   // keeps endpoints
        XCTAssertEqual(out.last, pts.last)
    }

    func testDownsampleShortPathUnchanged() {
        let pts = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: 1)]
        XCTAssertEqual(downsample(pts, max: 24), pts)
    }
}

final class WDAParseTests: XCTestCase {
    func testSessionIdWrapped() {
        XCTAssertEqual(WDAParse.sessionId(["value": ["sessionId": "abc"]]), "abc")
    }
    func testSessionIdTopLevel() {
        XCTAssertEqual(WDAParse.sessionId(["sessionId": "xyz"]), "xyz")
    }
    func testSessionIdMissing() {
        XCTAssertNil(WDAParse.sessionId(["value": [:]]))
    }
    func testWindowSize() {
        let s = WDAParse.windowSize(["value": ["width": 430, "height": 932]])
        XCTAssertEqual(s, CGSize(width: 430, height: 932))
    }
    func testWindowSizeMissing() {
        XCTAssertNil(WDAParse.windowSize(["value": ["width": 430]]))
    }
    func testReady() {
        XCTAssertTrue(WDAParse.ready(["value": ["ready": true]]))
        XCTAssertFalse(WDAParse.ready(["value": ["ready": false]]))
        XCTAssertFalse(WDAParse.ready(nil))
    }
}

final class RunnerInstallTests: XCTestCase {
    func testClassifiesFailureAfterVerboseInstallProgress() {
        let progress = String(repeating: "uploading WebDriverAgent.ipa\n", count: 30)
        guard case .notProvisioned = classifyInstallError(progress + "ApplicationVerificationFailed: no valid provisioning profile") else {
            return XCTFail("Progress must not hide the actual install failure")
        }
        guard case .deviceLocked = classifyInstallError(progress + "Please unlock the device") else {
            return XCTFail("Progress must not hide the unlock instruction")
        }
    }

    func testClassifyNotProvisioned() {
        // go-ios surfaces the underlying MobileInstallation / signing text.
        for s in [
            "ApplicationVerificationFailed: no valid provisioning profile found",
            "The executable was signed with invalid entitlements",
            "This device is not eligible for the installed profile",
            "install failed: 0xe8008015 (A valid provisioning profile was not found)",
        ] {
            guard case .notProvisioned = classifyInstallError(s) else {
                return XCTFail("expected .notProvisioned for: \(s)")
            }
        }
    }

    func testClassifyDeviceLocked() {
        for s in ["The device is locked.", "Please unlock the device with your passcode"] {
            guard case .deviceLocked = classifyInstallError(s) else {
                return XCTFail("expected .deviceLocked for: \(s)")
            }
        }
    }

    func testClassifyOtherKeepsRaw() {
        guard case .other(let raw) = classifyInstallError("  something weird happened  ") else {
            return XCTFail("expected .other")
        }
        XCTAssertEqual(raw, "something weird happened")   // trimmed
    }

    func testClassifyCapsLongRaw() {
        let long = String(repeating: "x", count: 1000)
        guard case .other(let raw) = classifyInstallError(long) else { return XCTFail() }
        XCTAssertLessThanOrEqual(raw.count, 301)          // capped (+ ellipsis)
    }

    func testShouldSpawnRunwda() {
        XCTAssertTrue(shouldSpawnRunwda(after: .alreadyPresent))
        XCTAssertTrue(shouldSpawnRunwda(after: .installed))
        XCTAssertTrue(shouldSpawnRunwda(after: .noBundle))
        XCTAssertFalse(shouldSpawnRunwda(after: .failed(.deviceLocked(raw: "x"))))
        XCTAssertFalse(shouldSpawnRunwda(after: .failed(.other(raw: "x"))))
    }

    func testRunnerVersionParsing() {
        let id = "com.local.imirror.WebDriverAgentRunner.xctrunner"
        let list = """
        com.apple.Preferences Settings 1.0
        com.local.imirror.WebDriverAgentRunner iMirror Old 9.9.9
        \(id) iMirror Runner 16.14.2
        """
        XCTAssertEqual(runnerVersion(inAppsList: list, bundleId: id), "16.14.2")
        XCTAssertNil(runnerVersion(inAppsList: "com.apple.Preferences Settings 1.0", bundleId: id))
        XCTAssertEqual(runnerVersion(inAppsList: id, bundleId: id), "")
    }

    func testRunnerAction() {
        XCTAssertEqual(runnerAction(installed: nil, bundled: "16.14.2"), .install)
        XCTAssertEqual(runnerAction(installed: "1.0", bundled: nil), .keep)
        XCTAssertEqual(runnerAction(installed: "1.0", bundled: ""), .keep)
        XCTAssertEqual(runnerAction(installed: "1.0", bundled: "16.14.2"), .upgrade)
        XCTAssertEqual(runnerAction(installed: "16.14.2", bundled: "16.14.2"), .keep)
        XCTAssertEqual(runnerAction(installed: "17.0.0", bundled: "16.14.2"), .keep)
    }

    func testIsVersionOlderThan() {
        XCTAssertTrue(isVersion("1.0", olderThan: "16.14.2"))
        XCTAssertFalse(isVersion("16.14.2", olderThan: "16.14.2.0"))
        XCTAssertFalse(isVersion("16.14.2.0", olderThan: "16.14.2"))
        XCTAssertTrue(isVersion("", olderThan: "1"))
        XCTAssertFalse(isVersion("1", olderThan: ""))
        XCTAssertTrue(isVersion("9.9", olderThan: "10.0"))
        XCTAssertTrue(isVersion("1.x", olderThan: "1.1"))
    }
}

final class MCPConfigTests: XCTestCase {
    private func parse(_ d: Data) -> [String: Any] {
        try! JSONSerialization.jsonObject(with: d) as! [String: Any]
    }

    func testMergeIntoEmptyCreatesEntry() throws {
        let out = try MCPConfig.merged(into: nil, name: "imirror",
                                       command: "/venv/python", args: ["/x/imirror_mcp.py"])
        let servers = parse(out)["mcpServers"] as! [String: Any]
        let entry = servers["imirror"] as! [String: Any]
        XCTAssertEqual(entry["command"] as? String, "/venv/python")
        XCTAssertEqual(entry["args"] as? [String], ["/x/imirror_mcp.py"])
    }

    func testMergePreservesExistingServers() throws {
        let existing = #"{"mcpServers":{"other":{"command":"x"}},"theme":"dark"}"#.data(using: .utf8)
        let out = try MCPConfig.merged(into: existing, name: "imirror",
                                       command: "/venv/python", args: ["/s.py"])
        let root = parse(out)
        XCTAssertEqual(root["theme"] as? String, "dark")             // unrelated key kept
        let servers = root["mcpServers"] as! [String: Any]
        XCTAssertNotNil(servers["other"])                            // other server kept
        XCTAssertNotNil(servers["imirror"])                          // ours added
    }

    func testMergeReplacesOwnEntry() throws {
        let first = try MCPConfig.merged(into: nil, name: "imirror", command: "/old", args: [])
        let second = try MCPConfig.merged(into: first, name: "imirror", command: "/new", args: ["/s.py"])
        let entry = (parse(second)["mcpServers"] as! [String: Any])["imirror"] as! [String: Any]
        XCTAssertEqual(entry["command"] as? String, "/new")          // updated in place, not duplicated
    }

    func testRemovedDropsEntryAndKeepsOthers() throws {
        let existing = #"{"mcpServers":{"other":{"command":"x"},"imirror":{"command":"y"}}}"#.data(using: .utf8)
        let out = try MCPConfig.removed(from: existing, name: "imirror")
        XCTAssertNotNil(out)
        let servers = parse(out!)["mcpServers"] as! [String: Any]
        XCTAssertNil(servers["imirror"])
        XCTAssertNotNil(servers["other"])
    }

    func testRemovedReturnsNilWhenAbsent() throws {
        XCTAssertNil(try MCPConfig.removed(from: nil, name: "imirror"))
        let noneOfOurs = #"{"mcpServers":{"other":{}}}"#.data(using: .utf8)
        XCTAssertNil(try MCPConfig.removed(from: noneOfOurs, name: "imirror"))
    }

    func testContains() {
        let has = #"{"mcpServers":{"imirror":{}}}"#.data(using: .utf8)
        XCTAssertTrue(MCPConfig.contains(has, name: "imirror"))
        XCTAssertFalse(MCPConfig.contains(#"{}"#.data(using: .utf8), name: "imirror"))
        XCTAssertFalse(MCPConfig.contains(nil, name: "imirror"))
    }

    func testEntryReadsCommandAndArgs() {
        let cfg = #"{"mcpServers":{"imirror":{"command":"/venv/python","args":["/old/x.py"]}}}"#.data(using: .utf8)
        let e = MCPConfig.entry(cfg, name: "imirror")
        XCTAssertEqual(e?.command, "/venv/python")
        XCTAssertEqual(e?.args, ["/old/x.py"])          // used to detect a stale registration
        XCTAssertNil(MCPConfig.entry(cfg, name: "nope"))
    }

    func testEntryEnvReadsEnvBack() throws {
        let out = try MCPConfig.merged(into: nil, name: "imirror-sim",
                                       command: "/py", args: ["/s.py"],
                                       env: ["IMIRROR_TARGET": "simulator",
                                             "IMIRROR_WDA": "http://127.0.0.1:8201"])
        let env = MCPConfig.entryEnv(out, name: "imirror-sim")
        XCTAssertEqual(env["IMIRROR_TARGET"], "simulator")
        XCTAssertEqual(env["IMIRROR_WDA"], "http://127.0.0.1:8201")
    }

    func testEntryEnvEmptyWhenNoEnvOrAbsent() throws {
        let out = try MCPConfig.merged(into: nil, name: "imirror",
                                       command: "/py", args: ["/s.py"])
        XCTAssertEqual(MCPConfig.entryEnv(out, name: "imirror"), [:])
        XCTAssertEqual(MCPConfig.entryEnv(out, name: "nope"), [:])
        XCTAssertEqual(MCPConfig.entryEnv(nil, name: "imirror"), [:])
    }
}

final class MCPProfileTests: XCTestCase {
    func testDeviceProfile() {
        XCTAssertEqual(MCPProfile.device.serverName, "imirror")
        XCTAssertTrue(MCPProfile.device.env.isEmpty)
    }

    func testSimulatorProfile() {
        XCTAssertEqual(MCPProfile.simulator.serverName, "imirror-sim")
        XCTAssertEqual(MCPProfile.simulator.env["IMIRROR_TARGET"], "simulator")
        XCTAssertEqual(MCPProfile.simulator.env["IMIRROR_WDA"], "http://127.0.0.1:8201")
    }

    func testAndroidProfile() {
        XCTAssertEqual(MCPProfile.android.serverName, "imirror-android")
        XCTAssertEqual(MCPProfile.android.env["IMIRROR_TARGET"], "android")
    }

    func testAdbPathOrder() {
        let home = "/Users/me"
        XCTAssertEqual(MCPProfile.adbPath(isExecutable: { $0 == "/usr/local/bin/adb" }, home: home),
                       "/usr/local/bin/adb")
        XCTAssertEqual(MCPProfile.adbPath(isExecutable: { _ in true }, home: home),
                       "/opt/homebrew/bin/adb")
        XCTAssertEqual(MCPProfile.adbPath(
            isExecutable: { $0 == "/Users/me/Library/Android/sdk/platform-tools/adb" }, home: home),
            "/Users/me/Library/Android/sdk/platform-tools/adb")
        XCTAssertNil(MCPProfile.adbPath(isExecutable: { _ in false }, home: home))
    }

    func testWithEnvMerges() {
        let p = MCPProfile.android.withEnv(["IMIRROR_ADB": "/x/adb"])
        XCTAssertEqual(p.serverName, "imirror-android")
        XCTAssertEqual(p.env["IMIRROR_TARGET"], "android")
        XCTAssertEqual(p.env["IMIRROR_ADB"], "/x/adb")
        XCTAssertNil(MCPProfile.android.env["IMIRROR_ADB"])
    }
}

final class SimctlParsingTests: XCTestCase {
    private let json = """
    {"devices":{
      "com.apple.CoreSimulator.SimRuntime.iOS-26-5":[
        {"udid":"AAA","name":"iPhone 17 Pro","state":"Booted","isAvailable":true},
        {"udid":"BBB","name":"iPhone 17","state":"Shutdown","isAvailable":true}
      ],
      "com.apple.CoreSimulator.SimRuntime.watchOS-11-0":[
        {"udid":"WWW","name":"Apple Watch","state":"Shutdown","isAvailable":true}
      ]
    }}
    """.data(using: .utf8)!

    func testParsesAndSortsBootedFirst() {
        let sims = SimctlParsing.parseSimulators(json)
        XCTAssertEqual(sims.map(\.udid), ["AAA", "BBB"])
        XCTAssertEqual(sims[0], SimDevice(udid: "AAA", name: "iPhone 17 Pro",
                                          runtime: "iOS 26.5", isBooted: true))
    }

    func testRuntimeHumanized() {
        let sims = SimctlParsing.parseSimulators(json)
        XCTAssertEqual(sims.first(where: { $0.udid == "BBB" })?.runtime, "iOS 26.5")
    }

    func testSkipsNonIOSRuntimes() {
        let sims = SimctlParsing.parseSimulators(json)
        XCTAssertNil(sims.first(where: { $0.udid == "WWW" }))   // watchOS can't run the sim WDA
    }

    func testEmptyOnGarbage() {
        XCTAssertEqual(SimctlParsing.parseSimulators(Data("nonsense".utf8)), [])
    }
}

final class StageMarkerTests: XCTestCase {
    func testCurrentWhenMarkerMatches() {
        XCTAssertTrue(StageMarker.isCurrent(marker: "20260708", appBuild: "20260708"))
    }
    func testStaleWhenMarkerDiffers() {
        XCTAssertFalse(StageMarker.isCurrent(marker: "20260101", appBuild: "20260708"))
    }
    func testStaleWhenMarkerNil() {
        XCTAssertFalse(StageMarker.isCurrent(marker: nil, appBuild: "20260708"))
    }
}

// MARK: - Capture watchdog liveness
//
// Regression cover for the 2026-07-17 livelock: after the iPhone's CMIO device
// re-enumerated (Dying 46 -> Publishing 48), each recovery's producer teardown
// took ~12.2s. markActive() reset the liveness clock *before* that blocking
// teardown, so by the time StartStream landed the clock already read ~12s --
// past the 5s stall threshold. The watchdog then killed the stream ~2.8s later,
// before the phone could deliver its first frame, and looped forever.
//
// Measured from the real log:
//   11:15:38.787 StopStream  -> 12.19s teardown
//   11:15:50.977 StartStream -> stream alive
//   11:15:53.790 StopStream  (killed 2.81s in, no frame yet)
final class CaptureLivenessTests: XCTestCase {

    private func state(visible: Bool = true,
                       hasInput: Bool = true,
                       sessionRunning: Bool = true,
                       secondsSinceLastFrame: TimeInterval,
                       secondsSinceRecoveryStarted: TimeInterval?,
                       consecutiveFailedRecoveries: Int = 0) -> CaptureWatchdogState {
        CaptureWatchdogState(visible: visible,
                             hasInput: hasInput,
                             sessionRunning: sessionRunning,
                             secondsSinceLastFrame: secondsSinceLastFrame,
                             secondsSinceRecoveryStarted: secondsSinceRecoveryStarted,
                             consecutiveFailedRecoveries: consecutiveFailedRecoveries)
    }

    /// The exact failing cycle: a recovery began 15s ago, its 12.2s teardown ate
    /// the clock, and the freshly started stream has not delivered a frame yet.
    /// The watchdog must NOT kill it -- that is what made the loop permanent.
    func testDoesNotPreemptAnInFlightRecovery() {
        let d = captureWatchdogDecision(state(secondsSinceLastFrame: 15, secondsSinceRecoveryStarted: 15))
        XCTAssertEqual(d.action, .idle,
                       "watchdog preempted its own recovery before the first frame could land")
    }

    /// A stream still frameless past the grace window is genuinely stuck --
    /// recovery must still fire, or a real stall would never heal.
    func testRecoversWhenStalledPastGrace() {
        let d = captureWatchdogDecision(state(secondsSinceLastFrame: 30, secondsSinceRecoveryStarted: 30))
        XCTAssertEqual(d.action, .recover(reason: "no frames >5s"))
    }

    /// First stall of a session (no prior recovery) must fire immediately.
    func testRecoversOnFirstStallWithNoPriorRecovery() {
        let d = captureWatchdogDecision(state(secondsSinceLastFrame: 6, secondsSinceRecoveryStarted: nil))
        XCTAssertEqual(d.action, .recover(reason: "no frames >5s"))
    }

    /// A healthy stream is left alone and reported healthy.
    func testHealthyStreamIsIdle() {
        let d = captureWatchdogDecision(state(secondsSinceLastFrame: 1, secondsSinceRecoveryStarted: nil))
        XCTAssertEqual(d.action, .idle)
        XCTAssertTrue(d.sourceHealthy)
        XCTAssertFalse(d.sourceLikelyDead)
    }

    /// Hidden window pauses frame delivery -- never recover, never call it dead.
    func testHiddenWindowIsIdle() {
        let d = captureWatchdogDecision(state(visible: false,
                                              secondsSinceLastFrame: 99,
                                              secondsSinceRecoveryStarted: nil,
                                              consecutiveFailedRecoveries: 9))
        XCTAssertEqual(d.action, .idle)
        XCTAssertFalse(d.sourceHealthy)
        XCTAssertFalse(d.sourceLikelyDead)
    }

    // MARK: dead-source detection (issue #31)

    /// After deadAfterFailedRecoveries frameless recoveries, the source is dead:
    /// surface replug guidance instead of claiming to mirror.
    func testDeclaresSourceDeadAfterThreshold() {
        let d = captureWatchdogDecision(state(secondsSinceLastFrame: 40,
                                              secondsSinceRecoveryStarted: 100,
                                              consecutiveFailedRecoveries: 3))
        XCTAssertTrue(d.sourceLikelyDead)
    }

    /// Just below the threshold is NOT dead yet -- still ordinary recovery.
    func testNotDeadJustBelowThreshold() {
        let d = captureWatchdogDecision(state(secondsSinceLastFrame: 40,
                                              secondsSinceRecoveryStarted: 100,
                                              consecutiveFailedRecoveries: 2))
        XCTAssertFalse(d.sourceLikelyDead)
        XCTAssertEqual(d.action, .recover(reason: "no frames >5s"))
    }

    /// A dead source retries slowly: within deadRetryInterval it stays idle (no
    /// thrash) but keeps reporting dead so the message stays up.
    func testDeadSourceRetriesSlowly() {
        let d = captureWatchdogDecision(state(secondsSinceLastFrame: 40,
                                              secondsSinceRecoveryStarted: 30,
                                              consecutiveFailedRecoveries: 5))
        XCTAssertEqual(d.action, .idle, "dead source should not rebind every grace window")
        XCTAssertTrue(d.sourceLikelyDead)
    }

    /// Past deadRetryInterval a dead source DOES retry once -- so a replug that
    /// re-inits the endpoint heals on its own without an app restart.
    func testDeadSourceRetriesAfterInterval() {
        let d = captureWatchdogDecision(state(secondsSinceLastFrame: 40,
                                              secondsSinceRecoveryStarted: 65,
                                              consecutiveFailedRecoveries: 5))
        XCTAssertEqual(d.action, .recover(reason: "no frames >5s"))
        XCTAssertTrue(d.sourceLikelyDead)
    }

    /// The false-alarm guard: a transient stall recovers within the grace window,
    /// so the counter never climbs to the dead threshold. A frame arriving after
    /// even many prior failures reports healthy, so the caller resets to 0.
    func testFrameArrivalReportsHealthyRegardlessOfHistory() {
        let d = captureWatchdogDecision(state(secondsSinceLastFrame: 1,
                                              secondsSinceRecoveryStarted: 2,
                                              consecutiveFailedRecoveries: 5))
        XCTAssertTrue(d.sourceHealthy)
        XCTAssertFalse(d.sourceLikelyDead)
        XCTAssertEqual(d.action, .idle)
    }

    /// A stopped session (not merely frameless) still recovers, with its own reason.
    func testStoppedSessionRecovers() {
        let d = captureWatchdogDecision(state(sessionRunning: false,
                                              secondsSinceLastFrame: 1,
                                              secondsSinceRecoveryStarted: nil))
        XCTAssertEqual(d.action, .recover(reason: "session stopped"))
    }

    // MARK: regression — recovery must not fake the liveness clock (2026-07-24)
    //
    // A phone on an active call stops delivering frames. The watchdog rebinds, but
    // the rebind used to call markActive(), stamping a fresh frame time. The next
    // tick then read secondsSinceLastFrame ~= 0, reported healthy, and reset the
    // failed-recovery counter to 0 — so it never reached the dead threshold and the
    // mirror rebind-stormed forever behind a black screen still labelled "Mirroring".
    // Frames now come only from real delivery, so a frameless source climbs to dead.

    /// Drives the watchdog tick-by-tick over simulated time against a source that
    /// never delivers a real frame. `fakesFrameOnRecovery` reproduces the old
    /// markActive()-on-rebind behaviour; the fixed code passes false.
    private func reachesDead(fakesFrameOnRecovery: Bool) -> Bool {
        let tick: TimeInterval = 3
        var t: TimeInterval = 0
        var lastRealFrame: TimeInterval = -100   // no real frame ever arrives
        var lastRecovery: TimeInterval? = nil
        var failures = 0
        while t < 600 {                          // 10 min, far past the ~60s dead threshold
            let d = captureWatchdogDecision(
                state(secondsSinceLastFrame: t - lastRealFrame,
                      secondsSinceRecoveryStarted: lastRecovery.map { t - $0 },
                      consecutiveFailedRecoveries: failures))
            if d.sourceLikelyDead { return true }
            if d.sourceHealthy { failures = 0 }
            if case .recover = d.action {
                failures += 1
                lastRecovery = t
                if fakesFrameOnRecovery { lastRealFrame = t }   // the bug
            }
            t += tick
        }
        return false
    }

    func testFramelessSourceReachesDeadWhenRecoveryDoesNotFakeFrames() {
        XCTAssertTrue(reachesDead(fakesFrameOnRecovery: false),
                      "a source delivering no frames must eventually be declared dead")
    }

    func testFakingAFrameOnRecoveryHidesADeadSourceForever() {
        XCTAssertFalse(reachesDead(fakesFrameOnRecovery: true),
                       "regression: markActive() on recovery reset the counter and hid the dead source")
    }
}

// MARK: - Frame-content-aware capture liveness (I3)
//
// Advisory-only content signal: it may only select which waiting-overlay copy
// is shown, and must never be able to change captureWatchdogDecision's
// recover/idle/dead outcome. See CaptureLiveness.swift for the design rationale.
final class FrameContentSamplingTests: XCTestCase {

    func testIdenticalSamplesProduceTheSameFingerprint() {
        let samples: [UInt8] = [10, 20, 30, 40, 200, 5, 60, 70]
        let a = FrameContentSampling.fingerprint(samples: samples)
        let b = FrameContentSampling.fingerprint(samples: samples)
        XCTAssertEqual(a, b)
    }

    func testChangedSamplesProduceADifferentFingerprint() {
        let a = FrameContentSampling.fingerprint(samples: [10, 20, 30, 40])
        let b = FrameContentSampling.fingerprint(samples: [11, 20, 30, 40])
        XCTAssertNotEqual(a.hash, b.hash)
    }

    func testAllDarkSamplesAreNearBlack() {
        let fp = FrameContentSampling.fingerprint(samples: [UInt8](repeating: 2, count: 256))
        XCTAssertTrue(fp.nearBlack)
    }

    func testBrightSamplesAreNotNearBlack() {
        let fp = FrameContentSampling.fingerprint(samples: [UInt8](repeating: 200, count: 256))
        XCTAssertFalse(fp.nearBlack)
    }

    func testMixedDarkAndBrightAveragesAboveThresholdIsNotNearBlack() {
        // Half black, half bright -- the average sits well above the threshold, so
        // this must not be misread as a black frame.
        let samples = [UInt8](repeating: 0, count: 128) + [UInt8](repeating: 255, count: 128)
        let fp = FrameContentSampling.fingerprint(samples: samples)
        XCTAssertFalse(fp.nearBlack)
    }
}

final class CaptureWaitingReasonTests: XCTestCase {

    private func state(consecutiveStaticFrames: Int,
                       nearBlack: Bool,
                       interruptionActive: Bool) -> CaptureWatchdogState {
        CaptureWatchdogState(visible: true,
                             hasInput: true,
                             sessionRunning: true,
                             secondsSinceLastFrame: 1,
                             secondsSinceRecoveryStarted: nil,
                             consecutiveFailedRecoveries: 0,
                             consecutiveStaticFrames: consecutiveStaticFrames,
                             nearBlack: nearBlack,
                             interruptionActive: interruptionActive)
    }

    /// Changing frames (no static run at all) never produce an advisory.
    func testNoneWhenFramesAreChanging() {
        let reason = captureWaitingReason(state(consecutiveStaticFrames: 0, nearBlack: false, interruptionActive: false))
        XCTAssertEqual(reason, .none)
    }

    /// Outage-vs-blip: a single static/near-black tick must not trigger anything.
    func testNoneOnASingleStaticTick() {
        let reason = captureWaitingReason(state(consecutiveStaticFrames: 1, nearBlack: true, interruptionActive: false))
        XCTAssertEqual(reason, .none)
    }

    /// Sustained static + near-black content corroborated by an active telephony
    /// interruption reads as a call/occlusion, not a hard failure.
    func testCallOrOcclusionWhenSustainedAndInterruptionActive() {
        let reason = captureWaitingReason(state(consecutiveStaticFrames: CaptureLiveness.staticFrameGate,
                                                nearBlack: true,
                                                interruptionActive: true))
        XCTAssertEqual(reason, .callOrOcclusion)
    }

    /// The same sustained static/near-black content with no corroborating
    /// interruption reads as a generic stalled source instead.
    func testStaticSourceWhenSustainedWithoutInterruption() {
        let reason = captureWaitingReason(state(consecutiveStaticFrames: CaptureLiveness.staticFrameGate,
                                                nearBlack: true,
                                                interruptionActive: false))
        XCTAssertEqual(reason, .staticSource)
    }

    /// Counter-reset behavior (I3 requirement 7): a fresh bind/markActive resets
    /// consecutiveStaticFrames to 0, which must read back as no advisory even if
    /// the tick happens to be near-black (e.g. a recovery landing on the same
    /// still-dark screen it left).
    func testResetCounterProducesNoAdvisoryEvenIfNearBlack() {
        let reason = captureWaitingReason(state(consecutiveStaticFrames: 0, nearBlack: true, interruptionActive: true))
        XCTAssertEqual(reason, .none)
    }
}

// MARK: - ManagedProcess readiness-deadline boundary

final class ManagedProcessLivenessTests: XCTestCase {
    func testBelowDeadlineDoesNotKill() {
        XCTAssertFalse(managedProcessShouldKillForUnreadiness(uptime: 1.4, readySeen: false, readyWithin: 1.5))
    }

    func testAtDeadlineKills() {
        XCTAssertTrue(managedProcessShouldKillForUnreadiness(uptime: 1.5, readySeen: false, readyWithin: 1.5))
    }

    func testAboveDeadlineKills() {
        XCTAssertTrue(managedProcessShouldKillForUnreadiness(uptime: 3.0, readySeen: false, readyWithin: 1.5))
    }

    func testReadySeenNeverKillsEvenPastDeadline() {
        XCTAssertFalse(managedProcessShouldKillForUnreadiness(uptime: 10, readySeen: true, readyWithin: 1.5))
    }

    func testDeadlineDisabledWhenReadyWithinIsZero() {
        XCTAssertFalse(managedProcessShouldKillForUnreadiness(uptime: 100, readySeen: false, readyWithin: 0))
    }

    func testDeadlineDisabledWhenReadyWithinIsNegative() {
        XCTAssertFalse(managedProcessShouldKillForUnreadiness(uptime: 100, readySeen: false, readyWithin: -1))
    }
}

// MARK: - Chain-level and MJPEG recovery ladders

final class ChainRecoveryActionTests: XCTestCase {
    func testBelowGraceWaitsAtStageZero() {
        XCTAssertEqual(nextChainRecoveryAction(downForSec: 30, stage: 0, graceSec: 55), .wait)
    }

    func testBelowGraceWaitsAtStageOne() {
        XCTAssertEqual(nextChainRecoveryAction(downForSec: 30, stage: 1, graceSec: 55), .wait)
    }

    func testAtGraceAtStageZeroRestartsChain() {
        XCTAssertEqual(nextChainRecoveryAction(downForSec: 55, stage: 0, graceSec: 55), .restartChain)
    }

    func testAboveGraceAtStageZeroRestartsChain() {
        XCTAssertEqual(nextChainRecoveryAction(downForSec: 90, stage: 0, graceSec: 55), .restartChain)
    }

    func testAtGraceAtStageOneGivesUp() {
        XCTAssertEqual(nextChainRecoveryAction(downForSec: 55, stage: 1, graceSec: 55), .giveUp)
    }

    func testAboveGraceAtStageOneGivesUp() {
        XCTAssertEqual(nextChainRecoveryAction(downForSec: 120, stage: 1, graceSec: 55), .giveUp)
    }
}

final class ChainRecoveryGraceSecTests: XCTestCase {
    func testStageZeroPostConnectionOutageEscalatesQuickly() {
        XCTAssertEqual(chainRecoveryGraceSec(stage: 0, postConnectionOutage: true), 30)
    }

    func testStageZeroInitialBootGetsFullBootWindow() {
        XCTAssertEqual(chainRecoveryGraceSec(stage: 0, postConnectionOutage: false), 90)
    }

    func testStageOneGetsFullBootWindowRegardlessOfPostConnectionOutage() {
        XCTAssertEqual(chainRecoveryGraceSec(stage: 1, postConnectionOutage: true), 90)
        XCTAssertEqual(chainRecoveryGraceSec(stage: 1, postConnectionOutage: false), 90)
    }
}

final class MjpegRecoveryActionTests: XCTestCase {
    func testBelowThresholdWaits() {
        XCTAssertEqual(nextMjpegRecoveryAction(noFrameForSec: 19.9, alreadyBounced: false, thresholdSec: 20), .wait)
    }

    func testBelowThresholdWaitsEvenAlreadyBounced() {
        XCTAssertEqual(nextMjpegRecoveryAction(noFrameForSec: 5, alreadyBounced: true, thresholdSec: 20), .wait)
    }

    func testAtThresholdNotYetBouncedBouncesForward() {
        XCTAssertEqual(nextMjpegRecoveryAction(noFrameForSec: 20, alreadyBounced: false, thresholdSec: 20), .bounceForward)
    }

    func testAboveThresholdNotYetBouncedBouncesForward() {
        XCTAssertEqual(nextMjpegRecoveryAction(noFrameForSec: 45, alreadyBounced: false, thresholdSec: 20), .bounceForward)
    }

    func testAtThresholdAlreadyBouncedEscalates() {
        XCTAssertEqual(nextMjpegRecoveryAction(noFrameForSec: 20, alreadyBounced: true, thresholdSec: 20), .escalate)
    }

    func testAboveThresholdAlreadyBouncedEscalates() {
        XCTAssertEqual(nextMjpegRecoveryAction(noFrameForSec: 41, alreadyBounced: true, thresholdSec: 20), .escalate)
    }
}

final class CaptureContentSignalDoesNotAffectRecoveryTests: XCTestCase {

    private func decisionsMatch(visible: Bool = true,
                                hasInput: Bool = true,
                                sessionRunning: Bool = true,
                                secondsSinceLastFrame: TimeInterval,
                                secondsSinceRecoveryStarted: TimeInterval?,
                                consecutiveFailedRecoveries: Int = 0) {
        let baseline = captureWatchdogDecision(CaptureWatchdogState(
            visible: visible, hasInput: hasInput, sessionRunning: sessionRunning,
            secondsSinceLastFrame: secondsSinceLastFrame,
            secondsSinceRecoveryStarted: secondsSinceRecoveryStarted,
            consecutiveFailedRecoveries: consecutiveFailedRecoveries))
        let withContentSignal = captureWatchdogDecision(CaptureWatchdogState(
            visible: visible, hasInput: hasInput, sessionRunning: sessionRunning,
            secondsSinceLastFrame: secondsSinceLastFrame,
            secondsSinceRecoveryStarted: secondsSinceRecoveryStarted,
            consecutiveFailedRecoveries: consecutiveFailedRecoveries,
            consecutiveStaticFrames: CaptureLiveness.staticFrameGate + 5,
            nearBlack: true,
            interruptionActive: true))
        XCTAssertEqual(baseline, withContentSignal,
                       "content signal must never change the recover/idle/dead decision")
    }

    /// Guard test: representative states across healthy, mid-recovery, past-grace
    /// recover, and dead-source retry-cadence must all produce identical
    /// decisions with and without the static/near-black/interruption signal set.
    func testHealthyStreamIsUnaffected() {
        decisionsMatch(secondsSinceLastFrame: 1, secondsSinceRecoveryStarted: nil)
    }

    func testInFlightRecoveryIsUnaffected() {
        decisionsMatch(secondsSinceLastFrame: 15, secondsSinceRecoveryStarted: 15)
    }

    func testPastGraceRecoveryIsUnaffected() {
        decisionsMatch(secondsSinceLastFrame: 30, secondsSinceRecoveryStarted: 30)
    }

    func testDeadSourceRetryCadenceIsUnaffected() {
        decisionsMatch(secondsSinceLastFrame: 40, secondsSinceRecoveryStarted: 30, consecutiveFailedRecoveries: 5)
    }

    func testDeadSourceRetryAfterIntervalIsUnaffected() {
        decisionsMatch(secondsSinceLastFrame: 40, secondsSinceRecoveryStarted: 65, consecutiveFailedRecoveries: 5)
    }

    func testHiddenWindowIsUnaffected() {
        decisionsMatch(visible: false, secondsSinceLastFrame: 99, secondsSinceRecoveryStarted: nil, consecutiveFailedRecoveries: 9)
    }
}
