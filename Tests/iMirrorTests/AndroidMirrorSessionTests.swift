import XCTest
import iMirrorCore
@testable import iMirror

// MARK: - Fakes

private final class FakeRunner: AdbCommandRunning {
    private let lock = NSLock()
    private var _calls: [[String]] = []
    private var _started: [[String]] = []
    var handler: ([String]) -> (code: Int32, out: String, err: String) = { _ in (0, "", "") }
    let child = FakeChild()
    /// When set, start() blocks until it is signalled (simulates a slow adb call).
    var startGate: DispatchSemaphore?

    var calls: [[String]] { lock.lock(); defer { lock.unlock() }; return _calls }
    var started: [[String]] { lock.lock(); defer { lock.unlock() }; return _started }

    func run(_ args: [String], timeout: TimeInterval) -> (code: Int32, out: String, err: String) {
        lock.lock(); _calls.append(args); lock.unlock()
        return handler(args)
    }

    func start(_ args: [String]) throws -> ManagedChild {
        lock.lock(); _started.append(args); lock.unlock()
        startGate?.wait()
        return child
    }
}

private final class FakeChild: ManagedChild {
    private let lock = NSLock()
    private var _terminations = 0
    private var _onExit: ((Int32) -> Void)?
    var onExit: ((Int32) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onExit }
        set { lock.lock(); _onExit = newValue; lock.unlock() }
    }
    var terminations: Int { lock.lock(); defer { lock.unlock() }; return _terminations }
    func terminate() { lock.lock(); _terminations += 1; lock.unlock() }
    func exit(_ code: Int32) { onExit?(code) }
}

private enum Behavior {
    case eof
    case hang
    /// Delivers `data` in `chunk`-byte pieces, then EOF or a hang.
    case replay(Data, chunk: Int, thenEOF: Bool)
}

private final class FakeSocket: SocketConnection {
    private let lock = NSLock()
    private var script: [Data]
    private var eofWhenDrained: Bool
    private var pending: ((Data?) -> Void)?
    private(set) var written: [Data] = []
    private(set) var reads = 0
    private(set) var closed = false

    init(_ behavior: Behavior) {
        switch behavior {
        case .eof: script = []; eofWhenDrained = true
        case .hang: script = []; eofWhenDrained = false
        case .replay(let data, let chunk, let thenEOF):
            script = stride(from: 0, to: data.count, by: chunk).map { data.subdata(in: $0..<min($0 + chunk, data.count)) }
            eofWhenDrained = thenEOF
        }
    }

    func read(max: Int, _ done: @escaping (Data?) -> Void) {
        lock.lock()
        reads += 1
        if closed {
            lock.unlock(); done(nil); return
        }
        if !script.isEmpty {
            let next = script.removeFirst()
            lock.unlock(); done(next); return
        }
        if eofWhenDrained {
            lock.unlock(); done(nil); return
        }
        pending = done
        lock.unlock()
    }

    func write(_ data: Data) { lock.lock(); written.append(data); lock.unlock() }

    func close() {
        lock.lock()
        closed = true
        let waiting = pending
        pending = nil
        lock.unlock()
        waiting?(nil)
    }

    /// Delivers late data to a read that was already pending.
    func deliverLate(_ data: Data) {
        lock.lock(); let waiting = pending; pending = nil; lock.unlock()
        waiting?(data)
    }
}

private final class FakeNetwork {
    private let lock = NSLock()
    private var behaviors: [Behavior]
    private let fallback: Behavior
    private(set) var ports: [UInt16] = []
    private(set) var sockets: [FakeSocket] = []

    init(_ behaviors: [Behavior], fallback: Behavior = .hang) {
        self.behaviors = behaviors
        self.fallback = fallback
    }

    func connect(_ port: UInt16) -> SocketConnection {
        lock.lock(); defer { lock.unlock() }
        ports.append(port)
        let socket = FakeSocket(behaviors.isEmpty ? fallback : behaviors.removeFirst())
        sockets.append(socket)
        return socket
    }

    var connectCount: Int { lock.lock(); defer { lock.unlock() }; return ports.count }
    var allSockets: [FakeSocket] { lock.lock(); defer { lock.unlock() }; return sockets }
}

/// Virtual clock. `advance(by:)` runs due blocks in time order.
private final class FakeScheduler: SessionScheduler {
    private let lock = NSLock()
    private var now: TimeInterval = 0
    private var items: [(due: TimeInterval, seq: Int, block: () -> Void)] = []
    private var seq = 0



    func after(_ delay: TimeInterval, _ block: @escaping () -> Void) {
        lock.lock(); items.append((now + delay, seq, block)); seq += 1; lock.unlock()
    }

    func advance(by delta: TimeInterval, settle: () -> Void) {
        lock.lock(); let target = now + delta; lock.unlock()
        while true {
            lock.lock()
            let due = items.filter { $0.due <= target + 1e-9 }.min { ($0.due, $0.seq) < ($1.due, $1.seq) }
            if let due {
                items.removeAll { $0.seq == due.seq }
                now = max(now, due.due)
            } else {
                now = target
            }
            lock.unlock()
            guard let due else { return }
            due.block()
            settle()
        }
    }
}

// MARK: - Tests

final class AndroidMirrorSessionTests: XCTestCase {
    private let serial = "TESTSERIAL"
    private let jar = "/data/local/tmp/scrcpy-server-imirror.jar"
    private let serverPath = "/tmp/scrcpy-server-v5.1"

    private var queue: DispatchQueue!
    private var runner: FakeRunner!
    private var scheduler: FakeScheduler!
    private var ends: [SessionEndReason] = []
    private var events: [ScrcpyEvent] = []
    private let resultLock = NSLock()

    override func setUp() {
        super.setUp()
        queue = DispatchQueue(label: "test.android.session")
        runner = FakeRunner()
        runner.handler = { args in
            if args.contains("forward"), args.contains("tcp:0") { return (0, "54361\n", "") }
            return (0, "", "")
        }
        scheduler = FakeScheduler()
        ends = []
        events = []
    }

    private var videoHead: Data {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("iMirrorCoreTests/Fixtures/scrcpy/video_head.bin")
        return try! Data(contentsOf: url)
    }

    private func makeSession(_ network: FakeNetwork) -> AndroidMirrorSession {
        let session = AndroidMirrorSession(
            adbPath: "/usr/bin/adb", serial: serial, serverPath: serverPath,
            runner: runner, connect: { network.connect($0) },
            scheduler: scheduler, queue: queue, makeScid: { 0x0123_4567 })
        session.onEvent = { [unowned self] event in
            resultLock.lock(); events.append(event); resultLock.unlock()
        }
        session.onEnd = { [unowned self] reason in
            resultLock.lock(); ends.append(reason); resultLock.unlock()
        }
        return session
    }

    private func settle() {
        for _ in 0..<200 { queue.sync {} }
    }

    private func tick(_ seconds: TimeInterval) {
        scheduler.advance(by: seconds, settle: settle)
    }

    private var eventSnapshot: [ScrcpyEvent] { resultLock.lock(); defer { resultLock.unlock() }; return events }
    private var endSnapshot: [SessionEndReason] { resultLock.lock(); defer { resultLock.unlock() }; return ends }

    private func happyNetwork(thenEOF: Bool = false) -> FakeNetwork {
        FakeNetwork([.replay(videoHead, chunk: 4096, thenEOF: thenEOF), .hang])
    }

    private let launchArgs = [
        "shell", "CLASSPATH=/data/local/tmp/scrcpy-server-imirror.jar", "app_process", "/",
        "--nice-name=scrcpy-imirror", "com.genymobile.scrcpy.Server", "5.1", "scid=01234567", "log_level=info", "tunnel_forward=true",
        "audio=false", "control=true", "video_codec=h264", "max_fps=60", "video_bit_rate=8000000",
        "stay_awake=false", "power_off_on_close=false", "clipboard_autosync=false", "cleanup=true",
        "send_device_meta=true", "send_frame_meta=true", "send_dummy_byte=true", "send_stream_meta=true",
    ]

    func testBringUpCommandOrder() {
        runner.handler = { [serial] args in
            if args.contains("pkill") { return (127, "", "pkill: not found") }
            if args == ["-s", serial, "shell", "pidof", "scrcpy-imirror"] { return (0, "4242 4300\n", "") }
            if args.contains("forward"), args.contains("tcp:0") { return (0, "54361\n", "") }
            return (0, "", "")
        }
        let network = happyNetwork()
        let session = makeSession(network)
        session.start()
        settle()
        session.stop()
        settle()

        let prefix = ["-s", serial]
        XCTAssertEqual(runner.calls, [
            prefix + ["shell", "pkill", "-f", "scrcpy-imirror"],
            prefix + ["shell", "pidof", "scrcpy-imirror"],
            prefix + ["shell", "kill", "4242"],
            prefix + ["shell", "kill", "4300"],
            prefix + ["push", serverPath, jar],
            prefix + ["forward", "tcp:0", "localabstract:scrcpy_01234567"],
            prefix + ["forward", "--remove", "tcp:54361"],
        ])
        XCTAssertEqual(runner.started, [prefix + launchArgs])
        XCTAssertEqual(network.ports, [54361, 54361])
    }

    func testPkillPresentSkipsFallback() {
        let session = makeSession(happyNetwork())
        session.start()
        settle()
        session.stop()
        settle()
        XCTAssertFalse(runner.calls.contains { $0.contains("pidof") })
        XCTAssertEqual(runner.calls.count, 4)
    }

    func testForwardPortParsingIgnoresNoise() {
        runner.handler = { args in
            if args.contains("tcp:0") { return (0, "* daemon started successfully\n61234\n", "") }
            return (0, "", "")
        }
        let network = happyNetwork()
        let session = makeSession(network)
        session.start()
        settle()
        XCTAssertEqual(network.ports.first, 61234)
        session.stop()
        settle()
    }

    func testPushFailureEndsWithoutChild() {
        runner.handler = { args in args.contains("push") ? (1, "", "adb: error: no devices") : (0, "", "") }
        let network = happyNetwork()
        let session = makeSession(network)
        session.start()
        settle()
        guard case .protocolError(let message)? = endSnapshot.first else {
            return XCTFail("expected protocolError, got \(endSnapshot)")
        }
        XCTAssertTrue(message.contains("push"))
        XCTAssertTrue(runner.started.isEmpty)
        XCTAssertEqual(network.connectCount, 0)
    }

    func testForwardFailureEnds() {
        runner.handler = { args in args.contains("tcp:0") ? (1, "", "error") : (0, "", "") }
        let session = makeSession(happyNetwork())
        session.start()
        settle()
        XCTAssertEqual(endSnapshot.count, 1)
        XCTAssertTrue(runner.started.isEmpty)
        XCTAssertFalse(runner.calls.contains { $0.contains("--remove") })
    }

    func testRetriesUntilDummyByte() {
        let network = FakeNetwork([.eof, .eof, .replay(videoHead, chunk: 4096, thenEOF: false), .hang])
        let session = makeSession(network)
        session.start()
        settle()
        XCTAssertEqual(network.connectCount, 1)
        XCTAssertTrue(eventSnapshot.isEmpty)
        tick(0.05)
        XCTAssertEqual(network.connectCount, 1, "retry must wait the full 100 ms")
        tick(0.05)
        XCTAssertEqual(network.connectCount, 2)
        XCTAssertTrue(eventSnapshot.isEmpty)
        tick(0.1)
        XCTAssertEqual(network.connectCount, 4, "third video connection delivers, then control connects")
        let got = eventSnapshot
        XCTAssertEqual(got.first, .deviceName("SM-A546E"))
        XCTAssertTrue(got.contains(.codec(0x6832_3634)))
        XCTAssertTrue(got.contains(.session(width: 220, height: 480)))
        XCTAssertEqual(got.filter { if case .packet = $0 { return true } else { return false } }.count, 12)
        XCTAssertTrue(endSnapshot.isEmpty)
        // The two failed attempts were closed.
        XCTAssertTrue(network.allSockets[0].closed)
        XCTAssertTrue(network.allSockets[1].closed)
        session.stop()
        settle()
    }

    func testHandshakeTimeout() {
        let network = FakeNetwork([], fallback: .eof)
        let session = makeSession(network)
        session.start()
        settle()
        tick(9.9)
        XCTAssertTrue(endSnapshot.isEmpty, "still inside the 10 s budget")
        tick(0.2)
        XCTAssertEqual(endSnapshot, [.handshakeTimeout])
        let attempts = network.connectCount
        XCTAssertGreaterThan(attempts, 50)
        tick(5)
        XCTAssertEqual(network.connectCount, attempts, "no retries after the budget")
        XCTAssertTrue(eventSnapshot.isEmpty)
        XCTAssertEqual(runner.child.terminations, 1)
        XCTAssertTrue(runner.calls.contains(["-s", serial, "forward", "--remove", "tcp:54361"]))
        XCTAssertTrue(network.allSockets.allSatisfy { $0.closed })
    }

    func testHandshakeTimeoutWhenConnectionStaysSilent() {
        let network = FakeNetwork([.hang], fallback: .hang)
        let session = makeSession(network)
        session.start()
        settle()
        tick(10.1)
        XCTAssertEqual(endSnapshot, [.handshakeTimeout])
        XCTAssertTrue(network.allSockets[0].closed)
    }

    func testEOFTearsDownForwardAndChild() {
        let network = happyNetwork(thenEOF: true)
        let session = makeSession(network)
        session.start()
        settle()
        XCTAssertEqual(endSnapshot, [.eof])
        XCTAssertEqual(runner.child.terminations, 1)
        XCTAssertEqual(runner.calls.filter { $0.contains("--remove") }, [["-s", serial, "forward", "--remove", "tcp:54361"]])
        XCTAssertTrue(network.allSockets.allSatisfy { $0.closed })
        XCTAssertNil(runner.child.onExit)
    }

    func testMalformedStreamEndsWithProtocolError() {
        // Dummy byte, 64-byte name, then codec id 0 (disabled stream).
        var bytes = Data([0])
        bytes.append(Data(repeating: 0x41, count: 64))
        bytes.append(Data(repeating: 0, count: 4))
        let network = FakeNetwork([.replay(bytes, chunk: 1000, thenEOF: false), .hang])
        let session = makeSession(network)
        session.start()
        settle()
        guard case .protocolError? = endSnapshot.first else { return XCTFail("got \(endSnapshot)") }
        XCTAssertEqual(runner.child.terminations, 1)
    }

    func testChildExitEndsSession() {
        let network = happyNetwork()
        let session = makeSession(network)
        session.start()
        settle()
        XCTAssertTrue(endSnapshot.isEmpty)
        runner.child.exit(3)
        settle()
        XCTAssertEqual(endSnapshot, [.childExited(3)])
        XCTAssertTrue(runner.calls.contains(["-s", serial, "forward", "--remove", "tcp:54361"]))
        XCTAssertTrue(network.allSockets.allSatisfy { $0.closed })
    }

    func testChildExitDuringHandshakeEndsSession() {
        let network = FakeNetwork([], fallback: .eof)
        let session = makeSession(network)
        session.start()
        settle()
        runner.child.exit(1)
        settle()
        XCTAssertEqual(endSnapshot, [.childExited(1)])
        let attempts = network.connectCount
        tick(1)
        XCTAssertEqual(network.connectCount, attempts)
    }

    func testSendWritesEncodedBytes() {
        let network = happyNetwork()
        let session = makeSession(network)
        session.start()
        settle()
        let control = network.allSockets[1]
        // Spec 12.4: a wake-up key press is the first thing sent.
        let wake = [ScrcpyControlMessage.keycode(action: .down, key: .wakeup, repeat: 0, metaState: 0),
                    .keycode(action: .up, key: .wakeup, repeat: 0, metaState: 0)].map { $0.encoded() }
        XCTAssertEqual(control.written, wake)
        let message = ScrcpyControlMessage.text("hi")
        session.send(message)
        session.send(.resetVideo)
        settle()
        XCTAssertEqual(Array(control.written.dropFirst(2)), [message.encoded(), ScrcpyControlMessage.resetVideo.encoded()])
        XCTAssertTrue(network.allSockets[0].written.isEmpty)
        session.stop()
        settle()
        session.send(.resetVideo)
        settle()
        XCTAssertEqual(control.written.count, 4, "nothing is written after stop")
    }

    func testSendBeforeControlConnectedIsDropped() {
        let network = FakeNetwork([.eof, .replay(videoHead, chunk: 4096, thenEOF: false), .hang])
        let session = makeSession(network)
        session.start()
        settle()
        session.send(.resetVideo)
        settle()
        tick(0.1)
        let control = network.allSockets[2]
        XCTAssertFalse(control.written.contains(ScrcpyControlMessage.resetVideo.encoded()))
        session.stop()
        settle()
    }

    func testControlReaderDrains() {
        let network = FakeNetwork([.replay(videoHead, chunk: 4096, thenEOF: false),
                                   .replay(Data(repeating: 7, count: 300), chunk: 100, thenEOF: false)])
        let session = makeSession(network)
        session.start()
        settle()
        let control = network.allSockets[1]
        XCTAssertEqual(control.reads, 4, "three chunks drained, then one pending read")
        XCTAssertTrue(endSnapshot.isEmpty)
        // Control bytes never reach the video parser.
        XCTAssertEqual(eventSnapshot.filter { if case .packet = $0 { return true } else { return false } }.count, 12)
        session.stop()
        settle()
    }

    func testControlEOFDoesNotEndSession() {
        let network = FakeNetwork([.replay(videoHead, chunk: 4096, thenEOF: false), .eof])
        let session = makeSession(network)
        session.start()
        settle()
        XCTAssertTrue(endSnapshot.isEmpty)
        session.stop()
        settle()
    }

    func testStopIsIdempotent() {
        let network = happyNetwork()
        let session = makeSession(network)
        session.start()
        settle()
        session.stop()
        session.stop()
        settle()
        session.stop()
        settle()
        XCTAssertEqual(endSnapshot, [.stopped])
        XCTAssertEqual(runner.child.terminations, 1)
        XCTAssertEqual(runner.calls.filter { $0.contains("--remove") }.count, 1)
    }

    func testStopBeforeStartAndStartAfterStop() {
        let network = happyNetwork()
        let session = makeSession(network)
        session.stop()
        session.start()
        settle()
        XCTAssertEqual(endSnapshot, [.stopped])
        XCTAssertTrue(runner.calls.isEmpty)
        XCTAssertEqual(network.connectCount, 0)
    }

    func testStartTwiceBringsUpOnce() {
        let session = makeSession(happyNetwork())
        session.start()
        session.start()
        settle()
        XCTAssertEqual(runner.started.count, 1)
        session.stop()
        settle()
    }

    func testStopFromInsideEventCallbackAndLateDataDropped() {
        let network = FakeNetwork([.replay(videoHead, chunk: 4096, thenEOF: false), .hang])
        let session = AndroidMirrorSession(
            adbPath: "/usr/bin/adb", serial: serial, serverPath: serverPath,
            runner: runner, connect: { network.connect($0) },
            scheduler: scheduler, queue: queue, makeScid: { 1 })
        var count = 0
        session.onEvent = { [unowned self] _ in
            resultLock.lock(); count += 1; resultLock.unlock()
            session.stop()
        }
        session.onEnd = { [unowned self] reason in
            resultLock.lock(); ends.append(reason); resultLock.unlock()
        }
        session.start()
        settle()
        XCTAssertEqual(endSnapshot, [.stopped])
        resultLock.lock(); let seen = count; resultLock.unlock()
        XCTAssertEqual(seen, 1, "events after stop() are dropped")
        network.allSockets[0].deliverLate(Data(repeating: 1, count: 10))
        settle()
        resultLock.lock(); let after = count; resultLock.unlock()
        XCTAssertEqual(after, 1)
        XCTAssertEqual(runner.child.terminations, 1)
    }

    func testLateCallbacksFromEndedSessionAreDropped() {
        let network = FakeNetwork([.replay(videoHead, chunk: 1_000_000, thenEOF: false), .hang])
        let session = makeSession(network)
        session.start()
        settle()
        let before = eventSnapshot.count
        session.stop()
        settle()
        network.allSockets[0].deliverLate(videoHead)
        settle()
        XCTAssertEqual(eventSnapshot.count, before)
        XCTAssertEqual(endSnapshot, [.stopped])
    }

    func testStopAndWaitTearsDownSynchronously() {
        let network = happyNetwork()
        let session = makeSession(network)
        session.start()
        settle()
        session.stopAndWait()
        // No settle(): everything is done when it returns.
        XCTAssertEqual(runner.child.terminations, 1)
        XCTAssertTrue(network.allSockets.allSatisfy { $0.closed })
        XCTAssertEqual(runner.calls.filter { $0.contains("--remove") }.count, 1)
        XCTAssertEqual(endSnapshot, [.stopped])
        session.stopAndWait()
        session.stop()
        settle()
        XCTAssertEqual(runner.child.terminations, 1)
        XCTAssertEqual(runner.calls.filter { $0.contains("--remove") }.count, 1)
        XCTAssertEqual(endSnapshot, [.stopped])
    }

    func testStopAndWaitReturnsWhileQueueIsBlockedInAdb() {
        let gate = DispatchSemaphore(value: 0)
        runner.startGate = gate
        let network = happyNetwork()
        let session = makeSession(network)
        session.start()
        // Wait until the queue is inside the blocked start() (forward already created).
        let deadline = Date().addingTimeInterval(2)
        while runner.started.isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.01) }
        XCTAssertEqual(runner.started.count, 1)
        let began = Date()
        session.stopAndWait(timeout: 0.2)
        XCTAssertLessThan(Date().timeIntervalSince(began), 1.5)
        XCTAssertTrue(runner.calls.contains(["-s", serial, "forward", "--remove", "tcp:54361"]),
                      "forward removed even though the queue is stuck")
        gate.signal()
        settle()
        XCTAssertEqual(endSnapshot, [.stopped])
        XCTAssertEqual(runner.calls.filter { $0.contains("--remove") }.count, 1)
        XCTAssertEqual(network.connectCount, 0, "no sockets after the stop request")
        XCTAssertEqual(runner.child.terminations, 1, "the child that finished starting late is still killed")
    }

    func testStopAndWaitFromInsideCallbackDoesNotDeadlock() {
        let network = FakeNetwork([.replay(videoHead, chunk: 4096, thenEOF: false), .hang])
        let session = makeSession(network)
        session.onEvent = { _ in session.stopAndWait() }
        session.start()
        settle()
        XCTAssertEqual(endSnapshot, [.stopped])
    }

    func testPidsFromPidof() {
        XCTAssertEqual(AndroidMirrorSession.pids(fromPidof: "4242 4300 4242\n"), [4242, 4300])
        XCTAssertEqual(AndroidMirrorSession.pids(fromPidof: ""), [])
        XCTAssertEqual(AndroidMirrorSession.pids(fromPidof: "1 abc 0 77"), [77])
    }

    func testProcessChildReportsExitThatHappenedBeforeHandlerWasSet() throws {
        let child = try ProcessChild(adbPath: "/usr/bin/false", args: [])
        Thread.sleep(forTimeInterval: 0.5)
        let got = expectation(description: "exit delivered")
        var status: Int32?
        child.onExit = { code in status = code; got.fulfill() }
        wait(for: [got], timeout: 3)
        XCTAssertEqual(status, 1)
    }

    func testProcessChildReportsExitAfterHandlerSetOnce() throws {
        let child = try ProcessChild(adbPath: "/bin/sleep", args: ["30"])
        let got = expectation(description: "exit delivered")
        got.assertForOverFulfill = true
        child.onExit = { _ in got.fulfill() }
        child.terminate()
        wait(for: [got], timeout: 3)
        child.onExit = { _ in XCTFail("delivered twice") }
        Thread.sleep(forTimeInterval: 0.2)
    }

    func testOnlyLoopbackConnect() {
        XCTAssertNil(LoopbackSocketConnection.make(host: "192.168.1.20", port: 5555))
        XCTAssertNil(LoopbackSocketConnection.make(host: "localhost", port: 5555))
        XCTAssertNil(LoopbackSocketConnection.make(host: "::1", port: 5555))
        XCTAssertNil(LoopbackSocketConnection.make(host: "0.0.0.0", port: 5555))
        XCTAssertNil(LoopbackSocketConnection.make(host: "127.0.0.2", port: 5555))
        XCTAssertNil(LoopbackSocketConnection.make(host: "example.com", port: 5555))
        let ok = LoopbackSocketConnection.make(host: "127.0.0.1", port: 9)
        XCTAssertNotNil(ok)
        ok?.close()
    }

    func testLoopbackSocketRoundTrip() throws {
        let server = try LoopbackEchoServer()
        defer { server.stop() }
        let socket = try XCTUnwrap(LoopbackSocketConnection.make(host: "127.0.0.1", port: server.port))
        defer { socket.close() }
        let got = expectation(description: "echo")
        socket.write(Data([1, 2, 3]))
        socket.read(max: 16) { data in
            XCTAssertEqual(data, Data([1, 2, 3]))
            got.fulfill()
        }
        wait(for: [got], timeout: 5)
        let closed = expectation(description: "eof after close")
        socket.close()
        socket.read(max: 16) { data in
            XCTAssertNil(data)
            closed.fulfill()
        }
        wait(for: [closed], timeout: 5)
    }
}

import Network

private final class LoopbackEchoServer {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.echo")
    private(set) var port: UInt16 = 0

    init() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            func pump() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) { data, _, done, error in
                    if let data, !data.isEmpty {
                        connection.send(content: data, completion: .contentProcessed { _ in })
                    }
                    if done || error != nil { connection.cancel() } else { pump() }
                }
            }
            pump()
        }
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.signal() }
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 5) == .success, let p = listener.port?.rawValue else {
            throw NSError(domain: "echo", code: 1)
        }
        port = p
    }

    func stop() { listener.cancel() }
}
