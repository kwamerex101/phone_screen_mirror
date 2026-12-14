import Foundation
import Network
import iMirrorCore

// scrcpy session lifecycle for one Android phone: kill stale servers, push the server, open an adb
// forward tunnel, start the server as a child process, connect the video then control sockets,
// and tear everything down exactly once. Spec: section 4 and 12 of
// docs/superpowers/specs/2026-12-14-android-mirror-phase2-design.md.

// MARK: - Seams

/// Runs adb. Every argument is one argv element; nothing goes through a host shell.
protocol AdbCommandRunning {
    /// Blocking. `code` is -1 when the process could not start or timed out.
    func run(_ args: [String], timeout: TimeInterval) -> (code: Int32, out: String, err: String)
    /// Starts a long-running adb child (the scrcpy server shell).
    func start(_ args: [String]) throws -> ManagedChild
}

protocol ManagedChild: AnyObject {
    /// Called once with the exit status when the child ends on its own. May run on any thread.
    var onExit: ((Int32) -> Void)? { get set }
    func terminate()
}

/// A connected TCP socket. `read` completes with nil on EOF or error and may call back on any thread.
protocol SocketConnection: AnyObject {
    func read(max: Int, _ done: @escaping (Data?) -> Void)
    func write(_ data: Data)
    func close()
}

/// Delayed execution, injected so tests control the 100 ms retry and the 10 s budget.
/// `block` runs on an arbitrary thread; the session hops onto its own queue.
protocol SessionScheduler {
    func after(_ delay: TimeInterval, _ block: @escaping () -> Void)
}

struct DispatchSessionScheduler: SessionScheduler {
    func after(_ delay: TimeInterval, _ block: @escaping () -> Void) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay, execute: block)
    }
}

enum SessionEndReason: Equatable {
    case stopped
    case eof
    case protocolError(String)
    case childExited(Int32)
    case handshakeTimeout
}

// MARK: - Session

/// One scrcpy session. Single use: after it ends, make a new one.
///
/// Threading: all state lives on `queue` (serial). `onEvent` and `onEnd` are called on that queue, so
/// they must be set before `start()` and should hop to the main thread themselves. `start()`, `send(_:)`
/// and `stop()` may be called from any thread, including from inside `onEvent` or `onEnd`, because they
/// only enqueue. Blocking adb calls also run on `queue`; each is bounded by a timeout.
final class AndroidMirrorSession {
    static let remoteJar = "/data/local/tmp/scrcpy-server-imirror.jar"
    static let niceName = "scrcpy-imirror"
    static let handshakeBudget: TimeInterval = 10
    static let retryInterval: TimeInterval = 0.1

    var onEvent: ((ScrcpyEvent) -> Void)?
    var onEnd: ((SessionEndReason) -> Void)?

    private let adbPath: String
    private let serial: String
    private let serverPath: String
    private let runner: AdbCommandRunning
    private let connect: (UInt16) -> SocketConnection
    private let scheduler: SessionScheduler
    private let queue: DispatchQueue
    private let makeScid: () -> UInt32

    /// Set synchronously by stop() so work already running on `queue` (an event batch, the blocking
    /// bring-up calls) notices before the queued teardown runs.
    private let stopLock = NSLock()
    private var stopFlag = false
    private var stopRequested: Bool { stopLock.lock(); defer { stopLock.unlock() }; return stopFlag }

    // Everything below is touched only on `queue`.
    private var started = false
    private var ended = false
    /// Resources are also taken by stopAndWait() from another thread, so they sit behind a lock.
    private let resLock = NSLock()
    private var _port: UInt16?
    private var _child: ManagedChild?
    private var _video: SocketConnection?
    private var _control: SocketConnection?
    private var port: UInt16? {
        get { resLock.lock(); defer { resLock.unlock() }; return _port }
        set { resLock.lock(); _port = newValue; resLock.unlock() }
    }
    private var child: ManagedChild? {
        get { resLock.lock(); defer { resLock.unlock() }; return _child }
        set { resLock.lock(); _child = newValue; resLock.unlock() }
    }
    private var video: SocketConnection? {
        get { resLock.lock(); defer { resLock.unlock() }; return _video }
        set { resLock.lock(); _video = newValue; resLock.unlock() }
    }
    private var control: SocketConnection? {
        get { resLock.lock(); defer { resLock.unlock() }; return _control }
        set { resLock.lock(); _control = newValue; resLock.unlock() }
    }
    private let queueKey = DispatchSpecificKey<Void>()
    private var parser = ScrcpyStreamParser(expectDummyByte: true)
    private var handshakeDone = false
    /// Bumped for every video connection attempt; late callbacks from older attempts are dropped.
    private var attempt = 0

    init(adbPath: String, serial: String, serverPath: String,
         runner: AdbCommandRunning, connect: @escaping (UInt16) -> SocketConnection,
         scheduler: SessionScheduler = DispatchSessionScheduler(),
         queue: DispatchQueue = DispatchQueue(label: "imirror.android.session", qos: .userInitiated),
         makeScid: @escaping () -> UInt32 = { UInt32.random(in: 0..<(1 << 31)) }) {
        self.adbPath = adbPath
        self.serial = serial
        self.serverPath = serverPath
        self.runner = runner
        self.connect = connect
        self.scheduler = scheduler
        self.queue = queue
        self.makeScid = makeScid
        queue.setSpecific(key: queueKey, value: ())
    }

    func start() {
        queue.async { [self] in
            guard !started, !ended else { return }
            started = true
            bringUp()
        }
    }

    /// Writes one control message. Dropped until the control socket is connected and after the session ends.
    func send(_ message: ScrcpyControlMessage) {
        queue.async { [self] in
            guard !ended, let control else { return }
            control.write(message.encoded())
        }
    }

    /// Idempotent. Teardown finishes asynchronously, then `onEnd(.stopped)` fires if the session was still live.
    func stop() {
        stopLock.lock(); stopFlag = true; stopLock.unlock()
        queue.async { [self] in end(.stopped) }
    }

    /// For app quit: closes the sockets, terminates the child and removes the forward on the calling
    /// thread right away (forward removal capped at 1 s), then waits up to `timeout` for the session
    /// queue to finish and deliver `onEnd(.stopped)`. Returns within the bound even if the queue is
    /// stuck in an adb call. Safe to repeat, after stop(), and from inside a callback.
    func stopAndWait(timeout: TimeInterval = 2) {
        stopLock.lock(); stopFlag = true; stopLock.unlock()
        releaseResources(forwardTimeout: 1)
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            end(.stopped)
            return
        }
        let finished = DispatchSemaphore(value: 0)
        queue.async { [self] in
            end(.stopped)
            finished.signal()
        }
        _ = finished.wait(timeout: .now() + max(0, timeout))
    }

    // MARK: Bring-up

    private func adb(_ args: [String], timeout: TimeInterval = 10) -> (code: Int32, out: String, err: String) {
        runner.run(["-s", serial] + args, timeout: timeout)
    }

    private func bringUp() {
        // Kill before push: a stale server's cleanup deletes the jar and could remove a fresh push.
        killStaleServer()
        guard !stopRequested else { return }
        let push = adb(["push", serverPath, Self.remoteJar], timeout: 60)
        guard push.code == 0 else { return end(.protocolError("adb push failed: \(push.err)")) }
        guard !stopRequested else { return }

        let scid = makeScid()
        let forward = adb(["forward", "tcp:0", "localabstract:scrcpy_" + String(format: "%08x", scid)])
        guard forward.code == 0, let port = Self.parseForwardPort(forward.out) else {
            return end(.protocolError("adb forward failed: \(forward.err) \(forward.out)"))
        }
        self.port = port
        guard !stopRequested else { return }

        do {
            let child = try runner.start(["-s", serial] + Self.serverArguments(scid: scid))
            self.child = child
            child.onExit = { [weak self] code in
                self?.queue.async { self?.end(.childExited(code)) }
            }
        } catch {
            return end(.protocolError("could not start the server: \(error.localizedDescription)"))
        }
        // A stop() that arrived while the blocking calls above ran is already queued behind this block.
        scheduler.after(Self.handshakeBudget) { [weak self] in
            self?.queue.async {
                guard let self, !self.ended, !self.handshakeDone else { return }
                self.end(.handshakeTimeout)
            }
        }
        connectVideo()
    }

    /// The server is started with `--nice-name=scrcpy-imirror`, so that name is both its process name and
    /// in its argv (the jar path is only in the CLASSPATH environment, which `pkill -f` cannot see).
    /// `pkill -f` first; images without pkill (exit 127) fall back to `pidof` and `kill <pid>`.
    /// Failures are ignored: "no process" is the normal case.
    private func killStaleServer() {
        let pkill = adb(["shell", "pkill", "-f", Self.niceName])
        guard pkill.code == 127 else { return }
        let pidof = adb(["shell", "pidof", Self.niceName])
        guard pidof.code == 0 else { return }
        for pid in Self.pids(fromPidof: pidof.out) {
            _ = adb(["shell", "kill", String(pid)])
        }
    }

    /// `pidof` prints space-separated pids on one line.
    static func pids(fromPidof output: String) -> [Int] {
        var seen = Set<Int>()
        return output.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
            .filter { $0 > 1 && seen.insert($0).inserted }
    }

    /// adb prints the chosen port on the last line; earlier lines may be daemon start-up chatter.
    static func parseForwardPort(_ output: String) -> UInt16? {
        let last = output.split(whereSeparator: \.isNewline).last.map { $0.trimmingCharacters(in: .whitespaces) }
        return last.flatMap { UInt16($0) }.flatMap { $0 > 0 ? $0 : nil }
    }

    static func serverArguments(scid: UInt32) -> [String] {
        ["shell", "CLASSPATH=" + remoteJar, "app_process", "/", "--nice-name=" + niceName, "com.genymobile.scrcpy.Server",
         ScrcpyProtocol.serverVersion, "scid=" + String(format: "%08x", scid),
         "log_level=info", "tunnel_forward=true", "audio=false", "control=true", "video_codec=h264",
         "max_fps=60", "video_bit_rate=8000000", "stay_awake=false", "power_off_on_close=false",
         "clipboard_autosync=false", "cleanup=true", "send_device_meta=true", "send_frame_meta=true",
         "send_dummy_byte=true", "send_stream_meta=true"]
    }

    // MARK: Video socket

    /// A forward tunnel accepts the local connection before the server listens, so "connected"
    /// proves nothing: the dummy byte is the readiness signal. EOF before it means retry.
    private func connectVideo() {
        guard !ended, let port else { return }
        attempt += 1
        let mine = attempt
        let socket = connect(port)
        video = socket
        readVideo(socket, attempt: mine)
    }

    private func readVideo(_ socket: SocketConnection, attempt mine: Int) {
        socket.read(max: 64 * 1024) { [weak self] data in
            self?.queue.async { self?.videoRead(data, socket: socket, attempt: mine) }
        }
    }

    private func videoRead(_ data: Data?, socket: SocketConnection, attempt mine: Int) {
        guard !ended, !stopRequested, mine == attempt else { return }
        guard let data, !data.isEmpty else {
            guard handshakeDone else { return retryVideo(closing: socket) }
            return end(.eof)
        }
        if !handshakeDone {
            handshakeDone = true
            connectControl()
        }
        do {
            for event in try parser.feed(data) {
                guard !ended, !stopRequested, mine == attempt else { return }
                onEvent?(event)
            }
        } catch {
            return end(.protocolError("\(error)"))
        }
        guard !ended, !stopRequested, mine == attempt else { return }
        readVideo(socket, attempt: mine)
    }

    private func retryVideo(closing socket: SocketConnection) {
        socket.close()
        video = nil
        let expected = attempt
        scheduler.after(Self.retryInterval) { [weak self] in
            self?.queue.async {
                guard let self, !self.ended, !self.handshakeDone, self.attempt == expected else { return }
                self.connectVideo()
            }
        }
    }

    // MARK: Control socket

    private func connectControl() {
        guard let port else { return }
        let socket = connect(port)
        control = socket
        // Spec 12.4: wake the screen, never Back.
        for action in [KeyAction.down, .up] {
            socket.write(ScrcpyControlMessage.keycode(action: action, key: .wakeup, repeat: 0, metaState: 0).encoded())
        }
        drainControl(socket)
    }

    /// The server may send clipboard and ack messages; read and discard them for the session's life so
    /// its socket never fills. EOF here only stops draining: the video socket decides when the session ends.
    private func drainControl(_ socket: SocketConnection) {
        socket.read(max: 4096) { [weak self] data in
            guard data != nil else { return }
            self?.queue.async {
                guard let self, !self.ended, self.control === socket else { return }
                self.drainControl(socket)
            }
        }
    }

    // MARK: Teardown

    /// Takes ownership of the live resources (so each is released once, whichever thread gets here
    /// first), closes the sockets, terminates the child and removes the forward.
    private func releaseResources(forwardTimeout: TimeInterval) {
        resLock.lock()
        let (child, video, control, port) = (_child, _video, _control, _port)
        _child = nil; _video = nil; _control = nil; _port = nil
        resLock.unlock()
        child?.onExit = nil
        video?.close()
        control?.close()
        child?.terminate()
        if let port {
            let removed = adb(["forward", "--remove", "tcp:\(port)"], timeout: forwardTimeout)
            if removed.code != 0 { NSLog("iMirror: adb forward --remove tcp:\(port) failed: \(removed.err)") }
        }
    }

    private func end(_ reason: SessionEndReason) {
        guard !ended else { return }
        ended = true
        releaseResources(forwardTimeout: 5)
        onEnd?(reason)
    }
}

// MARK: - Real implementations

/// `NWConnection` to 127.0.0.1 only. WDA-style adb forwards are unauthenticated, so the only way in
/// is `make`, which refuses every other host.
final class LoopbackSocketConnection: SocketConnection {
    private let connection: NWConnection

    static func make(host: String, port: UInt16) -> SocketConnection? {
        guard host == "127.0.0.1", let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let connection = NWConnection(host: .ipv4(.loopback), port: nwPort,
                                      using: NWParameters(tls: nil, tcp: tcp))
        let socket = LoopbackSocketConnection(connection)
        connection.start(queue: DispatchQueue(label: "imirror.android.socket"))
        return socket
    }

    /// Factory the session uses: the host is fixed here, not a parameter.
    static func connectToLoopback(_ port: UInt16) -> SocketConnection {
        make(host: "127.0.0.1", port: port) ?? ClosedSocketConnection()
    }

    private init(_ connection: NWConnection) { self.connection = connection }

    func read(max: Int, _ done: @escaping (Data?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, _, error in
            if let data, !data.isEmpty { done(data) } else { done(nil) }
        }
    }

    func write(_ data: Data) {
        connection.send(content: data, completion: .contentProcessed { error in
            if let error { NSLog("iMirror: android socket write failed: \(error)") }
        })
    }

    func close() { connection.cancel() }
}

/// Stand-in for a port that cannot be represented; reads as an immediate EOF.
private final class ClosedSocketConnection: SocketConnection {
    func read(max: Int, _ done: @escaping (Data?) -> Void) { done(nil) }
    func write(_ data: Data) {}
    func close() {}
}

/// Runs the real adb. stdin is /dev/null for both modes.
struct ProcessAdbRunner: AdbCommandRunning {
    let adbPath: String

    func run(_ args: [String], timeout: TimeInterval) -> (code: Int32, out: String, err: String) {
        // BoundedProcessRunner merges stderr into the captured text, so on failure the same text is
        // reported as `err`; on success `err` is empty and `out` may carry adb chatter (parsers cope).
        let result = BoundedProcessRunner.run(adbPath, args, timeout: timeout)
        return (result.code, result.out, result.code == 0 ? "" : result.out)
    }

    func start(_ args: [String]) throws -> ManagedChild {
        try ProcessChild(adbPath: adbPath, args: args)
    }
}

/// A long-running child: stdin /dev/null, output to the app log, SIGTERM on terminate.
/// An exit that happens before `onExit` is set is remembered and delivered when it is set.
final class ProcessChild: ManagedChild {
    private let process = Process()
    private let lock = NSLock()
    private var handler: ((Int32) -> Void)?
    private var exitStatus: Int32?
    private var delivered = false

    var onExit: ((Int32) -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return handler }
        set {
            lock.lock()
            handler = newValue
            let fire = newValue != nil && exitStatus != nil && !delivered
            if fire { delivered = true }
            let status = exitStatus
            lock.unlock()
            if fire, let status { newValue?(status) }
        }
    }

    init(adbPath: String, args: [String]) throws {
        process.executableURL = URL(fileURLWithPath: adbPath)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            if let text = String(data: data, encoding: .utf8) {
                NSLog("iMirror: scrcpy server: \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
            }
        }
        process.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.lock.lock()
            self.exitStatus = finished.terminationStatus
            let callback = self.delivered ? nil : self.handler
            if callback != nil { self.delivered = true }
            self.lock.unlock()
            callback?(finished.terminationStatus)
        }
        try process.run()
    }

    func terminate() {
        guard process.isRunning else { return }
        process.terminate()
    }
}
