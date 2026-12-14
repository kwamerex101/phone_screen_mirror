import CoreMedia
import CoreVideo
import XCTest
import iMirrorCore
@testable import iMirror

// MARK: - Fakes

private final class FakeRunner: AdbCommandRunning {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    var devicesOutput = ""
    var code: Int32 = 0

    var calls: [[String]] { lock.lock(); defer { lock.unlock() }; return _calls }

    func run(_ args: [String], timeout: TimeInterval) -> (code: Int32, out: String, err: String) {
        lock.lock(); _calls.append(args); let out = devicesOutput, code = code; lock.unlock()
        return (code, out, "")
    }

    func start(_ args: [String]) throws -> ManagedChild { fatalError("controller never starts children") }
}

private final class FakeSession: AndroidSessionControlling {
    private let lock = NSLock()
    private var _sent: [ScrcpyControlMessage] = []
    private var _starts = 0, _stops = 0, _stopAndWaits = 0
    var onEvent: ((ScrcpyEvent) -> Void)?
    var onEnd: ((SessionEndReason) -> Void)?
    let serial: String

    init(serial: String) { self.serial = serial }

    var sent: [ScrcpyControlMessage] { lock.lock(); defer { lock.unlock() }; return _sent }
    var starts: Int { lock.lock(); defer { lock.unlock() }; return _starts }
    var stops: Int { lock.lock(); defer { lock.unlock() }; return _stops }
    var stopAndWaits: Int { lock.lock(); defer { lock.unlock() }; return _stopAndWaits }

    func start() { lock.lock(); _starts += 1; lock.unlock() }
    func send(_ message: ScrcpyControlMessage) { lock.lock(); _sent.append(message); lock.unlock() }
    func stop() { lock.lock(); _stops += 1; lock.unlock() }
    func stopAndWait(timeout: TimeInterval) { lock.lock(); _stopAndWaits += 1; lock.unlock() }

    func emit(_ event: ScrcpyEvent) { onEvent?(event) }
    func end(_ reason: SessionEndReason = .eof) { onEnd?(reason) }
}

private final class FakeDecoder: AndroidVideoDecoding {
    private let lock = NSLock()
    private var _configures = 0, _invalidates = 0
    private var _decoded: [Bool] = []
    var configureError: Error?
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onFailure: ((Error) -> Void)?

    var configures: Int { lock.lock(); defer { lock.unlock() }; return _configures }
    var invalidates: Int { lock.lock(); defer { lock.unlock() }; return _invalidates }
    /// The `isKey` flag of every packet passed to decode.
    var decoded: [Bool] { lock.lock(); defer { lock.unlock() }; return _decoded }

    func configure(config: Data) throws {
        lock.lock(); _configures += 1; lock.unlock()
        if let configureError { throw configureError }
    }
    func decode(packet: Data, pts: UInt64?, isKey: Bool) { lock.lock(); _decoded.append(isKey); lock.unlock() }
    func invalidate() { lock.lock(); _invalidates += 1; lock.unlock() }

    func emitFrame(_ buffer: CVPixelBuffer) { onFrame?(buffer, .zero) }
    func fail() { onFailure?(H264DecoderError.decode(-1)) }
}

/// Collects blocks; tests fire them by delay.
private final class ManualScheduler: SessionScheduler {
    private let lock = NSLock()
    private var items: [(delay: TimeInterval, block: () -> Void)] = []

    func after(_ delay: TimeInterval, _ block: @escaping () -> Void) {
        lock.lock(); items.append((delay, block)); lock.unlock()
    }

    /// Delays of everything waiting, in schedule order.
    var delays: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return items.map(\.delay) }

    /// Runs and removes the newest waiting block with this delay (the 2 s poll can coexist with a 2 s retry).
    @discardableResult
    func fire(_ delay: TimeInterval) -> Bool {
        lock.lock()
        guard let index = items.lastIndex(where: { abs($0.delay - delay) < 1e-9 }) else {
            lock.unlock(); return false
        }
        let block = items.remove(at: index).block
        lock.unlock()
        block()
        return true
    }
}

// MARK: - Tests

final class AndroidMirrorControllerTests: XCTestCase {
    private let serial = "R5CT123"
    private let listed = "List of devices attached\nR5CT123\tdevice usb:1-1 product:p model:Pixel_8 device:d transport_id:1\n"
    private let unauthorized = "List of devices attached\nR5CT123\tunauthorized usb:1-1 transport_id:1\n"
    private let empty = "List of devices attached\n\n"

    private var queue: DispatchQueue!
    private var pollQueue: DispatchQueue!
    private var callbackQueue: DispatchQueue!
    private var runner: FakeRunner!
    private var scheduler: ManualScheduler!
    private var sessions: [FakeSession] = []
    private var decoders: [FakeDecoder] = []
    private var adbPath: String? = "/usr/bin/adb"
    private var serverPath: String? = "/srv/scrcpy-server.jar"
    private var controller: AndroidMirrorController!
    private let recordLock = NSLock()
    private var statuses: [AndroidMirrorController.Status] = []
    private var deviceLists: [[AndroidDevice]] = []
    private var frames: [CVPixelBuffer] = []

    override func setUp() {
        super.setUp()
        queue = DispatchQueue(label: "test.android.controller")
        pollQueue = DispatchQueue(label: "test.android.poll")
        callbackQueue = DispatchQueue(label: "test.android.callbacks")
        runner = FakeRunner()
        runner.devicesOutput = listed
        scheduler = ManualScheduler()
        sessions = []
        decoders = []
        adbPath = "/usr/bin/adb"
        serverPath = "/srv/scrcpy-server.jar"
        statuses = []
        deviceLists = []
        frames = []
        controller = AndroidMirrorController(
            resolveAdb: { [unowned self] in adbPath },
            makeRunner: { [unowned self] _ in runner },
            resolveServer: { [unowned self] in serverPath },
            makeSession: { [unowned self] _, serial, _ in
                let session = FakeSession(serial: serial)
                recordLock.lock(); sessions.append(session); recordLock.unlock()
                return session
            },
            makeDecoder: { [unowned self] in
                let decoder = FakeDecoder()
                recordLock.lock(); decoders.append(decoder); recordLock.unlock()
                return decoder
            },
            scheduler: scheduler, queue: queue, pollQueue: pollQueue, callbackQueue: callbackQueue)
        controller.onStatus = { [unowned self] in recordLock.lock(); statuses.append($0); recordLock.unlock() }
        controller.onDevices = { [unowned self] in recordLock.lock(); deviceLists.append($0); recordLock.unlock() }
        controller.onFrame = { [unowned self] in recordLock.lock(); frames.append($0); recordLock.unlock() }
    }

    // MARK: Helpers

    /// Lets queued work cascade through poll, controller and callback queues.
    private func settle() {
        for _ in 0..<4 {
            pollQueue.sync {}
            queue.sync {}
            callbackQueue.sync {}
        }
    }

    private var lastStatus: AndroidMirrorController.Status? {
        recordLock.lock(); defer { recordLock.unlock() }
        return statuses.last
    }

    private func fireNextPoll() {
        XCTAssertTrue(scheduler.fire(AndroidMirrorController.pollInterval))
        settle()
    }

    private func pixelBuffer(width: Int = 8, height: Int = 8) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        return buffer!
    }

    private func pollAndActivate() {
        controller.startPolling()
        settle()
        controller.activate(serial: serial)
        settle()
    }

    /// Starts a session and gets it to `.live` at 1080x2400.
    @discardableResult
    private func goLive() -> (FakeSession, FakeDecoder) {
        pollAndActivate()
        let session = sessions.last!, decoder = decoders.last!
        session.emit(.session(width: 1080, height: 2400))
        session.emit(.packet(pts: nil, isConfig: true, isKey: false, data: Data([1])))
        session.emit(.packet(pts: 0, isConfig: false, isKey: true, data: Data([2])))
        settle()
        decoder.emitFrame(pixelBuffer())
        settle()
        return (session, decoder)
    }

    private func touch(_ action: TouchAction, x: Int32, y: Int32, w: UInt16 = 1080, h: UInt16 = 2400,
                       pressure: Float) -> ScrcpyControlMessage {
        .touch(action: action, pointerId: ScrcpyControlMessage.fingerPointerId, x: x, y: y,
               width: w, height: h, pressure: pressure, actionButton: 0, buttons: 0)
    }

    private func isWakeup(_ message: ScrcpyControlMessage) -> Bool {
        if case .keycode(_, .wakeup, _, _) = message { return true }
        return false
    }

    // MARK: Polling and status

    func testAdbMissingStatus() {
        adbPath = nil
        controller.startPolling()
        settle()
        XCTAssertEqual(statuses, [.adbMissing])
        XCTAssertTrue(runner.calls.isEmpty)
    }

    // MARK: Server path

    private func resolve(env: [String: String] = [:], resources: String? = "/App/Contents/Resources",
                         existing: Set<String>) -> String? {
        AndroidMirrorController.resolveServerPath(env: env, bundleResourcesPath: resources, cwd: "/repo",
                                                  fileExists: { existing.contains($0) })
    }

    func testServerPathPrefersEnvOverride() {
        let all: Set = ["/x/server", "/App/Contents/Resources/tools/scrcpy-server.jar",
                        "/repo/tools/scrcpy-server/scrcpy-server-v5.1"]
        XCTAssertEqual(resolve(env: ["IMIRROR_SCRCPY_SERVER": "/x/server"], existing: all), "/x/server")
    }

    func testServerPathIgnoresMissingEnvOverride() {
        let all: Set = ["/App/Contents/Resources/tools/scrcpy-server.jar"]
        XCTAssertEqual(resolve(env: ["IMIRROR_SCRCPY_SERVER": "/gone"], existing: all),
                       "/App/Contents/Resources/tools/scrcpy-server.jar")
    }

    func testServerPathUsesBundleThenDevTree() {
        let bundled = "/App/Contents/Resources/tools/scrcpy-server.jar"
        let dev = "/repo/tools/scrcpy-server/scrcpy-server-v\(ScrcpyProtocol.serverVersion)"
        XCTAssertEqual(resolve(existing: [bundled, dev]), bundled)
        XCTAssertEqual(resolve(existing: [dev]), dev)
        XCTAssertEqual(resolve(resources: nil, existing: [bundled, dev]), dev)
    }

    func testServerPathMissing() {
        XCTAssertNil(resolve(existing: []))
        XCTAssertNil(resolve(env: ["IMIRROR_SCRCPY_SERVER": ""], resources: nil, existing: []))
    }

    func testServerMissingDoesNotStartSessionOrRetry() {
        serverPath = nil
        pollAndActivate()
        XCTAssertEqual(lastStatus, .serverMissing)
        XCTAssertTrue(sessions.isEmpty)
        XCTAssertEqual(scheduler.delays.filter { $0 != AndroidMirrorController.pollInterval }, [])
        // Once the file appears the next poll starts the session.
        serverPath = "/srv/scrcpy-server.jar"
        fireNextPoll()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(lastStatus, .connecting)
    }

    func testResolveAdbRefusesRemoteServer() {
        let env = ["ANDROID_ADB_SERVER_ADDRESS": "10.0.0.5", "IMIRROR_ADB": "/opt/adb"]
        XCTAssertNil(AndroidMirrorController.resolveAdb(env: env, isExecutable: { _ in true }, home: "/h"))
        XCTAssertEqual(AndroidMirrorController.resolveAdb(env: ["IMIRROR_ADB": "/opt/adb"],
                                                           isExecutable: { $0 == "/opt/adb" }, home: "/h"),
                       "/opt/adb")
    }

    func testPollListsDevicesOncePerChange() {
        controller.startPolling()
        settle()
        XCTAssertEqual(runner.calls, [["devices", "-l"]])
        XCTAssertEqual(deviceLists, [[AndroidDevice(serial: serial, model: "Pixel 8", state: .device)]])
        XCTAssertEqual(statuses, [])
        fireNextPoll()
        XCTAssertEqual(deviceLists.count, 1, "unchanged list is not republished")
        XCTAssertEqual(runner.calls.count, 2)
    }

    func testUnauthorizedDoesNotStartSession() {
        runner.devicesOutput = unauthorized
        pollAndActivate()
        XCTAssertEqual(lastStatus, .unauthorized)
        XCTAssertTrue(sessions.isEmpty)
    }

    func testStopPollingStopsTheTimer() {
        controller.startPolling()
        settle()
        controller.stopPolling()
        settle()
        scheduler.fire(AndroidMirrorController.pollInterval)
        settle()
        XCTAssertEqual(runner.calls.count, 1)
    }

    // MARK: Session start and live

    func testActivateStartsSessionWithoutSendingSecondWakeup() {
        pollAndActivate()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions[0].starts, 1)
        XCTAssertEqual(lastStatus, .connecting)
        // The session itself wakes the screen on control connect (Task 6); the controller adds nothing.
        XCTAssertFalse(sessions[0].sent.contains(where: isWakeup))
        XCTAssertTrue(sessions[0].sent.isEmpty)
    }

    func testLiveAfterFirstFrame() {
        pollAndActivate()
        let session = sessions[0], decoder = decoders[0]
        session.emit(.deviceName("Pixel"))
        session.emit(.codec(0x6832_3634))
        session.emit(.session(width: 1080, height: 2400))
        session.emit(.packet(pts: nil, isConfig: true, isKey: false, data: Data([1])))
        session.emit(.packet(pts: 0, isConfig: false, isKey: true, data: Data([2])))
        settle()
        XCTAssertEqual(lastStatus, .connecting, "no frame yet")
        XCTAssertEqual(decoder.configures, 1)
        XCTAssertEqual(decoder.decoded, [true])
        XCTAssertEqual(controller.frameSize, CGSize(width: 1080, height: 2400))

        decoder.emitFrame(pixelBuffer())
        settle()
        XCTAssertEqual(lastStatus, .live(width: 1080, height: 2400))
        XCTAssertEqual(frames.count, 1)
        XCTAssertNotNil(controller.screenshot())
    }

    func testBackpressureDropsDeltasUntilKey() {
        pollAndActivate()
        let session = sessions[0], decoder = decoders[0]
        func packet(key: Bool) { session.emit(.packet(pts: 1, isConfig: false, isKey: key, data: Data([3]))) }
        session.emit(.session(width: 1080, height: 2400))
        session.emit(.packet(pts: nil, isConfig: true, isKey: false, data: Data([1])))
        packet(key: true)
        packet(key: false)
        packet(key: false)
        packet(key: false)
        settle()
        XCTAssertEqual(decoder.decoded, [true, false, false, false], "four packets waiting")
        packet(key: false)
        settle()
        XCTAssertEqual(decoder.decoded.count, 4, "fifth packet is dropped")

        // Even after the decoder catches up, deltas stay dropped until a key frame.
        for _ in 0..<4 { decoder.emitFrame(pixelBuffer()) }
        settle()
        packet(key: false)
        settle()
        XCTAssertEqual(decoder.decoded.count, 4)

        packet(key: true)
        packet(key: false)
        settle()
        XCTAssertEqual(decoder.decoded, [true, false, false, false, true, false])
    }

    // MARK: Decoder failure

    func testDecoderFailureSendsResetVideoThenEnds() {
        let (session, decoder) = goLive()
        decoder.fail()
        settle()
        XCTAssertEqual(session.sent.filter { $0 == .resetVideo }.count, 1)
        XCTAssertEqual(session.stops, 0, "first failure only asks for a fresh stream")

        decoder.fail()
        settle()
        XCTAssertEqual(session.sent.filter { $0 == .resetVideo }.count, 1, "reset is sent once")
        XCTAssertEqual(session.stops, 1)
        XCTAssertEqual(decoder.invalidates, 1)
        XCTAssertEqual(lastStatus, .connecting, "recovery takes over")
        XCTAssertTrue(scheduler.delays.contains(1))
    }

    func testNoFrameAfterResetEndsSession() {
        let (session, decoder) = goLive()
        decoder.fail()
        settle()
        XCTAssertTrue(scheduler.fire(AndroidMirrorController.resetWatchdog))
        settle()
        XCTAssertEqual(session.stops, 1)
    }

    func testFrameAfterResetKeepsSessionAlive() {
        let (session, decoder) = goLive()
        decoder.fail()
        settle()
        decoder.emitFrame(pixelBuffer())
        settle()
        scheduler.fire(AndroidMirrorController.resetWatchdog)
        settle()
        XCTAssertEqual(session.stops, 0)
    }

    func testSecondDecoderFailureLaterInSessionGetsItsOwnReset() {
        let (session, decoder) = goLive()
        decoder.fail()
        settle()
        decoder.emitFrame(pixelBuffer())
        settle()
        decoder.fail()
        settle()
        XCTAssertEqual(session.sent.filter { $0 == .resetVideo }.count, 2)
        XCTAssertEqual(session.stops, 0)
    }

    func testEndLogTextScrubsTheSerial() {
        let text = AndroidMirrorController.endLogText(
            .protocolError("adb forward failed: error: device 'R5CT00000000' not found"), serial: "R5CT00000000")
        XCTAssertEqual(text, "protocol error: adb forward failed: error: device '<serial>' not found")
        XCTAssertEqual(AndroidMirrorController.endLogText(.childExited(1), serial: "R5CT"), "server exited with code 1")
        XCTAssertEqual(AndroidMirrorController.endLogText(.handshakeTimeout, serial: "R5CT"), "handshake timeout")
        XCTAssertEqual(AndroidMirrorController.endLogText(.eof, serial: "R5CT"), "stream ended")
        XCTAssertEqual(AndroidMirrorController.endLogText(.stopped, serial: "R5CT"), "stopped")
    }

    func testEndLogTextWithEmptySerialLeavesTextAlone() {
        XCTAssertEqual(AndroidMirrorController.endLogText(.protocolError("x"), serial: ""), "protocol error: x")
    }

    func testConfigureErrorCountsAsDecoderFailure() {
        pollAndActivate()
        let session = sessions[0]
        decoders[0].configureError = H264DecoderError.missingParameterSets
        session.emit(.packet(pts: nil, isConfig: true, isKey: false, data: Data([1])))
        settle()
        XCTAssertEqual(session.sent, [.resetVideo])
    }

    // MARK: Recovery

    func testRecoveryBackoffThenLost() {
        pollAndActivate()
        for (index, delay) in AndroidMirrorController.retryDelays.enumerated() {
            sessions[index].end()
            settle()
            XCTAssertEqual(lastStatus, .connecting)
            XCTAssertEqual(sessions.count, index + 1, "no retry before the delay")
            XCTAssertTrue(scheduler.delays.contains(delay), "retry \(index + 1) waits \(delay) s")
            XCTAssertTrue(scheduler.fire(delay))
            settle()
            XCTAssertEqual(sessions.count, index + 2)
            XCTAssertEqual(sessions[index + 1].starts, 1)
        }
        sessions[3].end()
        settle()
        XCTAssertEqual(lastStatus, .lost)
        XCTAssertEqual(sessions.count, 4, "no fifth session")
        // The poll keeps running but the device is still listed: stay lost until it is re-sighted.
        fireNextPoll()
        XCTAssertEqual(sessions.count, 4)
        XCTAssertEqual(lastStatus, .lost)
    }

    func testGoingLiveResetsBackoff() {
        pollAndActivate()
        sessions[0].end()
        settle()
        scheduler.fire(1)
        settle()
        sessions[1].emit(.session(width: 10, height: 20))
        settle()
        decoders[1].emitFrame(pixelBuffer())
        settle()
        sessions[1].end()
        settle()
        XCTAssertTrue(scheduler.delays.contains(1), "backoff starts over after a live session")
    }

    func testUnplugThenReplugStartsNewSession() {
        pollAndActivate()
        let first = sessions[0]
        runner.devicesOutput = empty
        fireNextPoll()
        XCTAssertEqual(lastStatus, .lost)
        XCTAssertEqual(first.stops, 1)

        // The old session reporting its end late must not trigger a retry.
        first.end()
        settle()
        XCTAssertEqual(sessions.count, 1)

        runner.devicesOutput = listed
        fireNextPoll()
        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions[1].starts, 1)
        XCTAssertEqual(lastStatus, .connecting)
    }

    func testReplugAfterLostStartsFreshBackoff() {
        pollAndActivate()
        for index in 0..<3 {
            sessions[index].end(); settle()
            scheduler.fire(AndroidMirrorController.retryDelays[index]); settle()
        }
        sessions[3].end(); settle()
        XCTAssertEqual(lastStatus, .lost)
        runner.devicesOutput = empty
        fireNextPoll()
        runner.devicesOutput = listed
        fireNextPoll()
        XCTAssertEqual(sessions.count, 5)
        sessions[4].end(); settle()
        XCTAssertTrue(scheduler.delays.contains(1), "retries start at 1 s again")
    }

    func testStaleSessionEventsAreIgnoredAfterDeactivate() {
        let (session, decoder) = goLive()
        controller.deactivate()
        settle()
        let statusCount = statuses.count
        session.emit(.session(width: 5, height: 5))
        session.end()
        decoder.emitFrame(pixelBuffer())
        settle()
        XCTAssertEqual(statuses.count, statusCount)
        XCTAssertNil(controller.frameSize)
        XCTAssertEqual(sessions.count, 1)
    }

    // MARK: Input

    func testSessionSizeUpdatesTouchSize() {
        let (session, _) = goLive()
        session.emit(.session(width: 1200, height: 800))
        settle()
        XCTAssertEqual(lastStatus, .live(width: 1200, height: 800))
        controller.tap(at: CGPoint(x: 100, y: 50))
        settle()
        XCTAssertEqual(session.sent.first, touch(.down, x: 100, y: 50, w: 1200, h: 800, pressure: 1))
    }

    func testTapEncodesDownUp() {
        let (session, _) = goLive()
        controller.tap(at: CGPoint(x: 540.4, y: 1200))
        settle()
        XCTAssertEqual(session.sent, [touch(.down, x: 540, y: 1200, pressure: 1),
                                      touch(.up, x: 540, y: 1200, pressure: 0)])
    }

    func testTapIsClampedAndIgnoresNonFinitePoints() {
        let (session, _) = goLive()
        controller.tap(at: CGPoint(x: 5000, y: -20))
        controller.tap(at: CGPoint(x: CGFloat.nan, y: CGFloat.infinity))
        settle()
        XCTAssertEqual(session.sent[0], touch(.down, x: 1079, y: 0, pressure: 1))
        XCTAssertEqual(session.sent[2], touch(.down, x: 0, y: 0, pressure: 1))
    }

    func testTapBeforeLiveIsIgnored() {
        pollAndActivate()
        controller.tap(at: CGPoint(x: 1, y: 1))
        settle()
        XCTAssertTrue(sessions[0].sent.isEmpty)
    }

    func testDragPacesMovesAndLiftsAtTheEnd() {
        let (session, _) = goLive()
        controller.drag(path: [CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 30), CGPoint(x: 30, y: 60)])
        settle()
        XCTAssertEqual(session.sent, [touch(.down, x: 10, y: 10, pressure: 1)])
        XCTAssertEqual(scheduler.delays.filter { $0 == AndroidMirrorController.dragInterval }.count, 1)
        for _ in 0..<3 {
            scheduler.fire(AndroidMirrorController.dragInterval)
            settle()
        }
        XCTAssertEqual(session.sent, [touch(.down, x: 10, y: 10, pressure: 1),
                                      touch(.move, x: 20, y: 30, pressure: 1),
                                      touch(.move, x: 30, y: 60, pressure: 1),
                                      touch(.up, x: 30, y: 60, pressure: 0)])
        XCTAssertEqual(AndroidMirrorController.dragInterval, 1.0 / 120, accuracy: 1e-12)
    }

    func testNewDragLiftsThePreviousOne() {
        let (session, _) = goLive()
        controller.drag(path: [CGPoint(x: 10, y: 10), CGPoint(x: 20, y: 20)])
        settle()
        controller.drag(path: [CGPoint(x: 50, y: 50), CGPoint(x: 60, y: 60)])
        settle()
        XCTAssertEqual(session.sent, [touch(.down, x: 10, y: 10, pressure: 1),
                                      touch(.up, x: 10, y: 10, pressure: 0),
                                      touch(.down, x: 50, y: 50, pressure: 1)])
        // Two steps are waiting: the new drag's (fired first, it is the newest) and the first drag's stale one.
        scheduler.fire(AndroidMirrorController.dragInterval)
        scheduler.fire(AndroidMirrorController.dragInterval)
        settle()
        XCTAssertEqual(session.sent.dropFirst(3).map { $0 }, [touch(.move, x: 60, y: 60, pressure: 1)],
                       "the stale step sends nothing")
    }

    func testScrollClamped() {
        let (session, _) = goLive()
        controller.scroll(at: CGPoint(x: 100, y: 200), delta: CGVector(dx: 100_000, dy: 100_000))
        controller.scroll(at: CGPoint(x: 100, y: 200), delta: CGVector(dx: -100_000, dy: -100_000))
        controller.scroll(at: CGPoint(x: 100, y: 200), delta: CGVector(dx: 0, dy: 20))
        settle()
        func scroll(_ h: Float, _ v: Float) -> Data {
            ScrcpyControlMessage.scroll(x: 100, y: 200, width: 1080, height: 2400,
                                        hScroll: h, vScroll: v, buttons: 0).encoded()
        }
        XCTAssertEqual(session.sent.map { $0.encoded() },
                       [scroll(-16, 16), scroll(16, -16), scroll(0, 2)])
    }

    func testTypePressAndBack() {
        let (session, _) = goLive()
        controller.type(String(repeating: "a", count: 301))
        controller.press(.enter)
        controller.back()
        settle()
        XCTAssertEqual(session.sent, ScrcpyControlMessage.textMessages(String(repeating: "a", count: 301)) + [
            .keycode(action: .down, key: .enter, repeat: 0, metaState: 0),
            .keycode(action: .up, key: .enter, repeat: 0, metaState: 0),
            .backOrScreenOn(action: .down), .backOrScreenOn(action: .up),
        ])
    }

    // MARK: Teardown

    func testDeactivateStopsSessionAndClearsFrame() {
        let (session, decoder) = goLive()
        XCTAssertNotNil(controller.screenshot())
        controller.deactivate()
        controller.deactivate()
        settle()
        XCTAssertEqual(session.stops, 1)
        XCTAssertEqual(decoder.invalidates, 1)
        XCTAssertNil(controller.screenshot())
        XCTAssertNil(controller.frameSize)
        XCTAssertEqual(lastStatus, .idle)
        // A poll after deactivation does not bring it back.
        fireNextPoll()
        XCTAssertEqual(sessions.count, 1)
    }

    func testStopAndWaitStopsEverythingSynchronously() {
        let (session, decoder) = goLive()
        controller.stopAndWait(timeout: 0.5)
        XCTAssertEqual(session.stopAndWaits, 1)
        XCTAssertEqual(decoder.invalidates, 1)
        XCTAssertNil(controller.frameSize)
        controller.stopAndWait(timeout: 0.5)
        settle()
        scheduler.fire(AndroidMirrorController.pollInterval)
        settle()
        XCTAssertEqual(runner.calls.count, 1, "polling stopped")
        XCTAssertEqual(sessions.count, 1)
    }

    func testActivateAgainWithSameSerialKeepsTheSession() {
        pollAndActivate()
        controller.activate(serial: serial)
        settle()
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions[0].stops, 0)
    }
}
