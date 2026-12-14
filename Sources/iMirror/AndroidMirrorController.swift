import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import iMirrorCore

// Owns everything the Android mirror window needs from one phone: the adb device poll, the scrcpy
// session, the H.264 decoder, decode backpressure, recovery after a dropped session and input
// mapping. It is not tied to AppKit; the window (Task 8) feeds it activate/deactivate and draws
// what `onFrame` delivers.

// MARK: - Seams

/// The slice of `AndroidMirrorSession` the controller uses, so tests can substitute a fake.
protocol AndroidSessionControlling: AnyObject {
    var onEvent: ((ScrcpyEvent) -> Void)? { get set }
    var onEnd: ((SessionEndReason) -> Void)? { get set }
    func start()
    func send(_ message: ScrcpyControlMessage)
    func stop()
    func stopAndWait(timeout: TimeInterval)
}

extension AndroidMirrorSession: AndroidSessionControlling {}

/// The slice of `H264Decoder` the controller uses. Callbacks may arrive on any thread.
protocol AndroidVideoDecoding: AnyObject {
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)? { get set }
    var onFailure: ((Error) -> Void)? { get set }
    func configure(config: Data) throws
    func decode(packet: Data, pts: UInt64?, isKey: Bool)
    func invalidate()
}

extension H264Decoder: AndroidVideoDecoding {}

// MARK: - Controller

/// Threading: all mutable state lives on `queue` (serial). The public methods only enqueue (or take a
/// short lock), so they may be called from any thread, including from inside `onStatus`, `onDevices`
/// and `onFrame`. The blocking `adb devices` call runs on `pollQueue`, never on `queue`.
/// `onStatus`, `onDevices` and `onFrame` are delivered on `callbackQueue` (main by default); set them
/// before `startPolling()`. Frames are coalesced: a slow consumer sees the newest frame, not a backlog.
/// Callbacks from a replaced or stopped session or decoder are dropped by a generation check.
final class AndroidMirrorController {
    enum Status: Equatable {
        case adbMissing
        /// No scrcpy server file was found; no session is started and nothing is retried.
        case serverMissing
        case idle
        case unauthorized
        case connecting
        case live(width: Int, height: Int)
        case lost
    }

    static let pollInterval: TimeInterval = 2
    static let adbTimeout: TimeInterval = 3
    /// Delays before the 1st, 2nd and 3rd reconnect attempt; a further failure ends in `.lost`.
    static let retryDelays: [TimeInterval] = [1, 2, 4]
    /// More than this many undecoded packets makes the controller drop deltas until the next key frame.
    static let maxPendingPackets = 3
    /// Touch moves are paced at 120 Hz.
    static let dragInterval: TimeInterval = 1.0 / 120
    /// Trackpad points per scrcpy wheel notch; the result is clamped to scrcpy's +-16.
    static let scrollScale: Float = 0.1
    static let maxScroll: Float = 16
    /// After a decoder failure and `resetVideo`, this long without a decoded frame ends the session.
    static let resetWatchdog: TimeInterval = 5

    var onStatus: ((Status) -> Void)?
    var onDevices: (([AndroidDevice]) -> Void)?
    var onFrame: ((CVPixelBuffer) -> Void)?

    private let resolveAdb: () -> String?
    private let makeRunner: (String) -> AdbCommandRunning
    private let resolveServer: () -> String?
    private let makeSession: (_ adbPath: String, _ serial: String, _ serverPath: String) -> AndroidSessionControlling
    private let makeDecoder: () -> AndroidVideoDecoding
    private let scheduler: SessionScheduler
    private let queue: DispatchQueue
    private let pollQueue: DispatchQueue
    private let callbackQueue: DispatchQueue
    private let queueKey = DispatchSpecificKey<Void>()
    private let frames = USBVideoFrames()

    /// Shared with any thread.
    private let stateLock = NSLock()
    private var _frameSize: CGSize?
    private var pendingFrame: CVPixelBuffer?
    private var deliveryScheduled = false

    // Everything below is touched only on `queue`.
    private var polling = false
    private var pollToken = 0
    private var havePolled = false
    private var adbMissing = false
    private var adbPath: String?
    private var latestDevices: [AndroidDevice] = []
    private var publishedDevices: [AndroidDevice]?
    private var status: Status = .idle

    private var activeSerial: String?
    private var session: AndroidSessionControlling?
    private var decoder: AndroidVideoDecoding?
    private var sessionGen = 0
    private var isLive = false
    private var pendingPackets = 0
    private var droppingUntilKey = false
    private var resetSent = false
    private var framesDecoded = 0

    private var gone = false
    private var exhausted = false
    private var retryIndex = 0
    private var recoveryPending = false
    private var recoveryToken = 0

    private var dragToken = 0
    private var dragLast: CGPoint?
    private var dragSize = CGSize.zero

    init(resolveAdb: @escaping () -> String? = AndroidMirrorController.defaultResolveAdb,
         makeRunner: @escaping (String) -> AdbCommandRunning = { ProcessAdbRunner(adbPath: $0) },
         resolveServer: @escaping () -> String? = AndroidMirrorController.defaultResolveServer,
         makeSession: @escaping (String, String, String) -> AndroidSessionControlling = AndroidMirrorController.defaultSession,
         makeDecoder: @escaping () -> AndroidVideoDecoding = { H264Decoder() },
         scheduler: SessionScheduler = DispatchSessionScheduler(),
         queue: DispatchQueue = DispatchQueue(label: "imirror.android.controller", qos: .userInitiated),
         pollQueue: DispatchQueue = DispatchQueue(label: "imirror.android.poll", qos: .utility),
         callbackQueue: DispatchQueue = .main) {
        self.resolveAdb = resolveAdb
        self.makeRunner = makeRunner
        self.resolveServer = resolveServer
        self.makeSession = makeSession
        self.makeDecoder = makeDecoder
        self.scheduler = scheduler
        self.queue = queue
        self.pollQueue = pollQueue
        self.callbackQueue = callbackQueue
        queue.setSpecific(key: queueKey, value: ())
    }

    // MARK: Defaults

    /// adb from the usual places, or nil when it is missing or the environment points adb at a remote server.
    static func resolveAdb(env: [String: String], isExecutable: (String) -> Bool, home: String) -> String? {
        guard AndroidADB.environmentIsLocal(env) else { return nil }
        return AndroidADB.locate(env: env, isExecutable: isExecutable, home: home)
    }

    static func defaultResolveAdb() -> String? {
        resolveAdb(env: ProcessInfo.processInfo.environment,
                   isExecutable: { FileManager.default.isExecutableFile(atPath: $0) },
                   home: NSHomeDirectory())
    }

    /// The scrcpy server jar: `IMIRROR_SCRCPY_SERVER` (if the file exists), then the app bundle's
    /// `tools/scrcpy-server.jar`, then the dev tree's `tools/scrcpy-server/scrcpy-server-v<version>`.
    static func resolveServerPath(env: [String: String], bundleResourcesPath: String?, cwd: String,
                                  fileExists: (String) -> Bool) -> String? {
        var candidates: [String] = []
        if let override = env["IMIRROR_SCRCPY_SERVER"], !override.isEmpty { candidates.append(override) }
        if let resources = bundleResourcesPath { candidates.append(resources + "/tools/scrcpy-server.jar") }
        candidates.append(cwd + "/tools/scrcpy-server/scrcpy-server-v\(ScrcpyProtocol.serverVersion)")
        return candidates.first(where: fileExists)
    }

    static func defaultResolveServer() -> String? {
        resolveServerPath(env: ProcessInfo.processInfo.environment,
                          bundleResourcesPath: Bundle.main.resourcePath,
                          cwd: FileManager.default.currentDirectoryPath,
                          fileExists: { FileManager.default.fileExists(atPath: $0) })
    }

    static func defaultSession(adbPath: String, serial: String, serverPath: String) -> AndroidSessionControlling {
        AndroidMirrorSession(adbPath: adbPath, serial: serial, serverPath: serverPath,
                             runner: ProcessAdbRunner(adbPath: adbPath),
                             connect: LoopbackSocketConnection.connectToLoopback)
    }

    // MARK: Public API

    /// Size of the current video in device pixels, nil until the session reports it.
    var frameSize: CGSize? { stateLock.lock(); defer { stateLock.unlock() }; return _frameSize }

    func screenshot() -> CGImage? { frames.screenshot() }

    /// Idempotent. Polls at once, then every 2 s.
    func startPolling() {
        queue.async { [self] in
            guard !polling else { return }
            polling = true
            pollToken += 1
            pollTick()
        }
    }

    /// Stops the device poll. A running session is left alone; use `deactivate()` for that.
    func stopPolling() {
        queue.async { [self] in
            polling = false
            pollToken += 1
        }
    }

    /// Mirrors `serial` once polling sees it as an authorized device. Needs polling on.
    func activate(serial: String) {
        queue.async { [self] in
            if activeSerial == serial, session != nil || recoveryPending { return }
            teardownSession(clearFrame: true, waiting: nil)
            cancelRecovery()
            activeSerial = serial
            gone = false
            exhausted = false
            retryIndex = 0
            reconcile()
        }
    }

    /// Idempotent. Stops the session, drops the decoder and clears the frame.
    func deactivate() {
        frames.clearImage()
        setFrameSize(nil)
        queue.async { [self] in
            deactivateOnQueue(waiting: nil)
        }
    }

    /// For app quit: stops polling and the session before returning (bounded by `timeout`).
    func stopAndWait(timeout: TimeInterval = 2) {
        let work = { [self] in
            polling = false
            pollToken += 1
            deactivateOnQueue(waiting: timeout)
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil {
            work()
            return
        }
        let finished = DispatchSemaphore(value: 0)
        queue.async {
            work()
            finished.signal()
        }
        _ = finished.wait(timeout: .now() + max(0, timeout) + 1)
    }

    // MARK: Input
    // Points are in video pixels (the coordinate space of `frameSize`, origin top left).

    func tap(at point: CGPoint) {
        queue.async { [self] in
            guard session != nil, let size = frameSize else { return }
            send(touch(.down, point, size))
            send(touch(.up, point, size))
        }
    }

    /// Down at the first point, a move per further point paced at 120 Hz, up at the last point.
    /// A new drag first lifts the finger of the one before it.
    func drag(path: [CGPoint]) {
        queue.async { [self] in
            guard session != nil, let size = frameSize, let first = path.first else { return }
            liftFinger()
            dragToken += 1
            let token = dragToken
            dragSize = size
            dragLast = first
            send(touch(.down, first, size))
            scheduleDragStep(path: path, index: 1, token: token)
        }
    }

    /// `delta` is a trackpad scroll delta in points (macOS `scrollingDeltaX/Y`, natural direction as
    /// delivered). Scaled by `scrollScale` and clamped to scrcpy's -16...16.
    func scroll(at point: CGPoint, delta: CGVector) {
        queue.async { [self] in
            guard session != nil, let size = frameSize else { return }
            let (w, h) = Self.screenSize(size)
            send(.scroll(x: Self.coordinate(point.x, limit: Int(w)), y: Self.coordinate(point.y, limit: Int(h)),
                         width: w, height: h,
                         hScroll: Self.scaledScroll(-delta.dx), vScroll: Self.scaledScroll(delta.dy), buttons: 0))
        }
    }

    func type(_ text: String) {
        queue.async { [self] in
            for message in ScrcpyControlMessage.textMessages(text) { send(message) }
        }
    }

    func press(_ key: AndroidKey) {
        queue.async { [self] in
            for action in [KeyAction.down, .up] {
                send(.keycode(action: action, key: key, repeat: 0, metaState: 0))
            }
        }
    }

    func back() {
        queue.async { [self] in
            for action in [KeyAction.down, .up] { send(.backOrScreenOn(action: action)) }
        }
    }

    // MARK: Polling (queue)

    private enum PollResult {
        case missing
        case failed
        case devices(adb: String, [AndroidDevice])
    }

    private func pollTick() {
        guard polling else { return }
        let token = pollToken
        let resolve = resolveAdb
        let runner = makeRunner
        pollQueue.async { [weak self] in
            let result: PollResult
            if let adb = resolve() {
                let run = runner(adb).run(["devices", "-l"], timeout: Self.adbTimeout)
                result = run.code == 0 ? .devices(adb: adb, AndroidDeviceList.parse(run.out)) : .failed
            } else {
                result = .missing
            }
            self?.queue.async { self?.pollFinished(token, result) }
        }
    }

    private func pollFinished(_ token: Int, _ result: PollResult) {
        guard polling, token == pollToken else { return }
        switch result {
        case .missing:
            adbMissing = true
            adbPath = nil
            latestDevices = []
            havePolled = true
        case .failed:
            // A transient adb failure must not look like an unplug; keep the last list.
            break
        case .devices(let adb, let devices):
            adbMissing = false
            adbPath = adb
            latestDevices = devices
            havePolled = true
        }
        if havePolled, publishedDevices != latestDevices {
            publishedDevices = latestDevices
            let devices = latestDevices
            callbackQueue.async { [weak self] in self?.onDevices?(devices) }
        }
        reconcile()
        scheduler.after(Self.pollInterval) { [weak self] in
            self?.queue.async {
                guard let self, self.polling, self.pollToken == token else { return }
                self.pollTick()
            }
        }
    }

    // MARK: State machine (queue)

    private func setStatus(_ new: Status) {
        guard new != status else { return }
        status = new
        callbackQueue.async { [weak self] in self?.onStatus?(new) }
    }

    /// Brings the session in line with the latest device list.
    private func reconcile() {
        guard let serial = activeSerial else {
            setStatus(adbMissing ? .adbMissing : .idle)
            return
        }
        guard havePolled else {
            setStatus(.connecting)
            return
        }
        if adbMissing {
            markGone()
            setStatus(.adbMissing)
            return
        }
        switch latestDevices.first(where: { $0.serial == serial })?.state {
        case .device?:
            if gone {
                gone = false
                exhausted = false
                retryIndex = 0
            }
            if session == nil, !recoveryPending, !exhausted {
                guard let server = resolveServer() else {
                    setStatus(.serverMissing)
                    return
                }
                startSession(serial: serial, serverPath: server)
            }
        case .unauthorized?:
            markGone()
            setStatus(.unauthorized)
        default:
            markGone()
            setStatus(.lost)
        }
    }

    /// The device is not usable right now. A later sighting as `.device` starts a fresh session.
    private func markGone() {
        teardownSession(clearFrame: true, waiting: nil)
        cancelRecovery()
        gone = true
    }

    private func cancelRecovery() {
        recoveryToken += 1
        recoveryPending = false
    }

    private func deactivateOnQueue(waiting: TimeInterval?) {
        activeSerial = nil
        gone = false
        exhausted = false
        retryIndex = 0
        cancelRecovery()
        teardownSession(clearFrame: true, waiting: waiting)
        setStatus(adbMissing ? .adbMissing : .idle)
    }

    private func startSession(serial: String, serverPath: String) {
        guard let adb = adbPath else { return }
        teardownSession(clearFrame: false, waiting: nil)
        let gen = sessionGen
        let decoder = makeDecoder()
        decoder.onFrame = { [weak self] buffer, _ in
            self?.queue.async { self?.decodedFrame(buffer, gen: gen) }
        }
        decoder.onFailure = { [weak self] _ in
            self?.queue.async { self?.decoderFailed(gen: gen) }
        }
        let session = makeSession(adb, serial, serverPath)
        session.onEvent = { [weak self] event in
            self?.queue.async { self?.handle(event, gen: gen) }
        }
        session.onEnd = { [weak self] reason in
            self?.queue.async { self?.sessionEnded(gen: gen, reason: reason) }
        }
        self.decoder = decoder
        self.session = session
        setStatus(.connecting)
        session.start()
    }

    /// Invalidates every callback of the current session and decoder (generation bump), stops them and
    /// resets the per-session counters. With `waiting`, the stop is synchronous and bounded.
    private func teardownSession(clearFrame: Bool, waiting: TimeInterval?) {
        sessionGen &+= 1
        let oldSession = session, oldDecoder = decoder
        session = nil
        decoder = nil
        isLive = false
        pendingPackets = 0
        droppingUntilKey = false
        resetSent = false
        framesDecoded = 0
        dragToken += 1
        dragLast = nil
        stateLock.lock()
        pendingFrame = nil
        stateLock.unlock()
        setFrameSize(nil)
        if clearFrame { frames.clearImage() }
        if let waiting { oldSession?.stopAndWait(timeout: waiting) } else { oldSession?.stop() }
        oldDecoder?.invalidate()
    }

    // MARK: Session events (queue)

    private func handle(_ event: ScrcpyEvent, gen: Int) {
        guard gen == sessionGen, session != nil else { return }
        switch event {
        case .deviceName, .codec:
            break
        case .session(let width, let height):
            setFrameSize(CGSize(width: width, height: height))
            if isLive { setStatus(.live(width: width, height: height)) }
        case .packet(let pts, let isConfig, let isKey, let data):
            if isConfig {
                do { try decoder?.configure(config: data) } catch { decoderFailed(gen: gen) }
                return
            }
            guard let decoder else { return }
            if !isKey, droppingUntilKey || pendingPackets > Self.maxPendingPackets {
                droppingUntilKey = true
                return
            }
            if isKey {
                droppingUntilKey = false
                pendingPackets = 0
            }
            pendingPackets += 1
            decoder.decode(packet: data, pts: pts, isKey: isKey)
        }
    }

    private func decodedFrame(_ buffer: CVPixelBuffer, gen: Int) {
        guard gen == sessionGen, session != nil else { return }
        pendingPackets = max(0, pendingPackets - 1)
        framesDecoded += 1
        resetSent = false   // a decoded frame proves the reset worked; a later failure gets its own
        frames.receive(buffer, at: ProcessInfo.processInfo.systemUptime)
        if !isLive {
            isLive = true
            retryIndex = 0
            let size = frameSize
            setStatus(.live(width: size.map { Int($0.width) } ?? CVPixelBufferGetWidth(buffer),
                            height: size.map { Int($0.height) } ?? CVPixelBufferGetHeight(buffer)))
        }
        deliver(buffer)
    }

    /// First failure: ask the server for a fresh config and key frame. A second failure, or no
    /// decoded frame in `resetWatchdog` seconds after the first, ends the session.
    private func decoderFailed(gen: Int) {
        guard gen == sessionGen, let session else { return }
        droppingUntilKey = true
        guard !resetSent else {
            endCurrentSession()
            return
        }
        resetSent = true
        session.send(.resetVideo)
        let framesAtReset = framesDecoded
        scheduler.after(Self.resetWatchdog) { [weak self] in
            self?.queue.async {
                guard let self, gen == self.sessionGen, self.framesDecoded == framesAtReset else { return }
                self.decoderFailed(gen: gen)
            }
        }
    }

    private func sessionEnded(gen: Int, reason: SessionEndReason) {
        guard gen == sessionGen, session != nil else { return }
        NSLog("iMirror: Android session ended: %@", Self.endLogText(reason, serial: activeSerial ?? ""))
        endCurrentSession()
    }

    /// Log text for a session end. The device serial is replaced by `<serial>` so logs stay anonymous.
    static func endLogText(_ reason: SessionEndReason, serial: String) -> String {
        let text: String
        switch reason {
        case .stopped: text = "stopped"
        case .eof: text = "stream ended"
        case .protocolError(let message): text = "protocol error: \(message)"
        case .childExited(let code): text = "server exited with code \(code)"
        case .handshakeTimeout: text = "handshake timeout"
        }
        return serial.isEmpty ? text : text.replacingOccurrences(of: serial, with: "<serial>")
    }

    /// Tears the current session down and decides between retrying and giving up.
    private func endCurrentSession() {
        teardownSession(clearFrame: false, waiting: nil)
        guard let serial = activeSerial else { return }
        guard !adbMissing, latestDevices.contains(where: { $0.serial == serial && $0.state == .device }) else {
            markGone()
            setStatus(.lost)
            return
        }
        guard retryIndex < Self.retryDelays.count else {
            exhausted = true
            setStatus(.lost)
            return
        }
        let delay = Self.retryDelays[retryIndex]
        retryIndex += 1
        recoveryToken += 1
        let token = recoveryToken
        recoveryPending = true
        setStatus(.connecting)
        scheduler.after(delay) { [weak self] in
            self?.queue.async {
                guard let self, token == self.recoveryToken, self.activeSerial == serial else { return }
                self.recoveryPending = false
                self.reconcile()
            }
        }
    }

    // MARK: Frames

    private func setFrameSize(_ size: CGSize?) {
        stateLock.lock()
        _frameSize = size
        stateLock.unlock()
    }

    private func deliver(_ buffer: CVPixelBuffer) {
        stateLock.lock()
        pendingFrame = buffer
        let schedule = !deliveryScheduled
        deliveryScheduled = true
        stateLock.unlock()
        guard schedule else { return }
        callbackQueue.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let latest = self.pendingFrame
            self.pendingFrame = nil
            self.deliveryScheduled = false
            self.stateLock.unlock()
            if let latest { self.onFrame?(latest) }
        }
    }

    // MARK: Input helpers (queue)

    private func send(_ message: ScrcpyControlMessage) {
        session?.send(message)
    }

    private func touch(_ action: TouchAction, _ point: CGPoint, _ size: CGSize) -> ScrcpyControlMessage {
        let (w, h) = Self.screenSize(size)
        return .touch(action: action, pointerId: ScrcpyControlMessage.fingerPointerId,
                      x: Self.coordinate(point.x, limit: Int(w)), y: Self.coordinate(point.y, limit: Int(h)),
                      width: w, height: h, pressure: action == .up ? 0 : 1, actionButton: 0, buttons: 0)
    }

    private func scheduleDragStep(path: [CGPoint], index: Int, token: Int) {
        scheduler.after(Self.dragInterval) { [weak self] in
            self?.queue.async {
                guard let self, token == self.dragToken, self.session != nil else { return }
                if index < path.count {
                    self.dragLast = path[index]
                    self.send(self.touch(.move, path[index], self.dragSize))
                    self.scheduleDragStep(path: path, index: index + 1, token: token)
                } else {
                    self.liftFinger()
                }
            }
        }
    }

    /// Ends a drag in progress at its last point so no finger stays down.
    private func liftFinger() {
        guard let last = dragLast else { return }
        dragLast = nil
        dragToken += 1
        send(touch(.up, last, dragSize))
    }

    private static func screenSize(_ size: CGSize) -> (UInt16, UInt16) {
        (UInt16(clamping: max(0, Int(size.width.isFinite ? size.width : 0))),
         UInt16(clamping: max(0, Int(size.height.isFinite ? size.height : 0))))
    }

    /// Rounds into 0...limit-1; non-finite input becomes 0.
    private static func coordinate(_ value: CGFloat, limit: Int) -> Int32 {
        guard value.isFinite else { return 0 }
        let rounded = Int(max(-1, min(value.rounded(), CGFloat(limit))))
        return Int32(min(max(rounded, 0), max(limit - 1, 0)))
    }

    private static func scaledScroll(_ value: CGFloat) -> Float {
        guard value.isFinite else { return 0 }
        return min(max(Float(value) * scrollScale, -maxScroll), maxScroll)
    }
}
