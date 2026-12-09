import Foundation
import iMirrorCore
import Network
import os

/// What the embed server needs from the app. Implementations may be called on any
/// thread and must hop to main themselves; completions may fire on any thread.
protocol EmbedBackend: AnyObject {
    func embedStatus(completion: @escaping (EmbedStatus) -> Void)
    func embedInput(_ input: EmbedInput, completion: @escaping (EmbedInputResult) -> Void)
    func embedSetActive(_ active: Bool, completion: @escaping () -> Void)
}

/// Token-protected HTTP/1.1 server on 127.0.0.1 (OS-assigned port). One request
/// per connection (`Connection: close`). All socket work happens on `queue`; UI and
/// control work is delegated to the backend, which hops to main.
final class EmbedServer {
    private static let log = Logger(subsystem: "com.local.imirror", category: "embed")
    private static let maxConnections = 64
    private static let requestDeadline: TimeInterval = 10

    fileprivate let queue = DispatchQueue(label: "imirror.embed.server", qos: .userInitiated)
    private let encodeQueue = DispatchQueue(label: "imirror.embed.encode", qos: .userInitiated)
    private let token: String
    private let frames: EmbedFrameStore
    private let watchdog: EmbedIdleWatchdog
    private weak var backend: EmbedBackend?
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: AnyObject] = [:]   // queue-confined; owns handlers
    private var retries = 0
    private var port: UInt16 = 0   // queue-confined
    var onReady: ((UInt16) -> Void)?

    init(token: String, frames: EmbedFrameStore, watchdog: EmbedIdleWatchdog, backend: EmbedBackend) {
        self.token = token
        self.frames = frames
        self.watchdog = watchdog
        self.backend = backend
    }

    func start() {
        queue.async { [self] in startListener() }
    }

    func stop() {
        queue.sync {
            listener?.cancel()
            listener = nil
        }
    }

    private func startListener() {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let listener: NWListener
        do {
            listener = try NWListener(using: params)
        } catch {
            Self.log.error("embed listener init failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener else { return }
            switch state {
            case .ready:
                guard let port = listener.port?.rawValue else { return }
                self.port = port
                self.retries = 0
                Self.log.info("embed server listening on 127.0.0.1:\(port)")
                self.onReady?(port)
            case .failed(let error):
                Self.log.error("embed listener failed: \(error.localizedDescription, privacy: .public)")
                listener.cancel()
                guard self.listener === listener, self.retries < 5 else { return }
                self.retries += 1
                self.queue.asyncAfter(deadline: .now() + 1) { self.startListener() }
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            guard self.connections.count < Self.maxConnections else { connection.cancel(); return }
            let handler = EmbedConnection(connection: connection, server: self)
            self.connections[ObjectIdentifier(handler)] = handler
            handler.start()
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    fileprivate func finished(_ handler: EmbedConnection) {
        queue.async { [self] in connections[ObjectIdentifier(handler)] = nil }
    }

    // MARK: Routing (called on `queue`)

    fileprivate func head(_ head: EmbedRequestHead) -> Data? {
        if let reject = EmbedAuth.rejection(for: head, token: token, port: port) {
            return EmbedHTTP.jsonError(reject.status, reject.message)
        }
        watchdog.touch(at: ProcessInfo.processInfo.systemUptime)
        if head.hasTransferEncoding { return EmbedHTTP.jsonError(400, "chunked bodies not supported") }
        if let length = head.contentLength, length > EmbedLimits.maxBodyBytes {
            return EmbedHTTP.jsonError(413, "body too large")
        }
        switch (head.method, head.path) {
        case ("GET", "/v1/status"), ("GET", "/v1/frame"), ("POST", "/v1/input"), ("POST", "/v1/embed"):
            return nil
        case (_, "/v1/status"), (_, "/v1/frame"), (_, "/v1/input"), (_, "/v1/embed"):
            return EmbedHTTP.jsonError(405, "method not allowed")
        default:
            return EmbedHTTP.jsonError(404, "not found")
        }
    }

    fileprivate func handle(_ head: EmbedRequestHead, body: Data, reply: @escaping (Data) -> Void) {
        guard let backend else { reply(EmbedHTTP.jsonError(409, "shutting down")); return }
        switch head.path {
        case "/v1/status":
            backend.embedStatus { status in
                reply(EmbedHTTP.jsonOK(status.json))
            }
        case "/v1/frame":
            handleFrame(head, reply: reply)
        case "/v1/input":
            switch EmbedBody.parseInput(body) {
            case .failure(let error):
                reply(EmbedHTTP.jsonError(400, error.message))
            case .success(let input):
                backend.embedInput(input) { result in
                    switch result {
                    case .ok: reply(EmbedHTTP.jsonOK())
                    case .controlNotReady: reply(EmbedHTTP.jsonError(409, "control not ready"))
                    case .geometryNotReady: reply(EmbedHTTP.jsonError(409, "frame geometry not ready"))
                    }
                }
            }
        case "/v1/embed":
            switch EmbedBody.parseEmbedActive(body) {
            case .failure(let error):
                reply(EmbedHTTP.jsonError(400, error.message))
            case .success(let active):
                backend.embedSetActive(active) { reply(EmbedHTTP.jsonOK()) }
            }
        default:
            reply(EmbedHTTP.jsonError(404, "not found"))
        }
    }

    private func handleFrame(_ head: EmbedRequestHead, reply: @escaping (Data) -> Void) {
        let query: EmbedFrameQuery
        switch EmbedQuery.parseFrame(head.query) {
        case .failure(let error): reply(EmbedHTTP.jsonError(400, error.message)); return
        case .success(let parsed): query = parsed
        }
        let respond: () -> Void = { [frames, encodeQueue] in
            encodeQueue.async {
                guard let frame = frames.jpeg(maxWidth: query.maxWidth) else {
                    reply(EmbedHTTP.response(status: 204)); return
                }
                reply(EmbedHTTP.response(status: 200, contentType: "image/jpeg",
                                         headers: [("X-Frame-Seq", String(frame.seq))], body: frame.data))
            }
        }
        guard let after = query.after else {
            respond()
            return
        }
        frames.waitForFrame(after: after, timeout: EmbedLimits.longPollTimeout, queue: queue) { seq in
            if seq == nil { reply(EmbedHTTP.response(status: 204)) } else { respond() }
        }
    }

    fileprivate var requestDeadline: TimeInterval { Self.requestDeadline }
}

/// One accepted socket: reads a request, answers once, closes. Everything except
/// `respond` runs on the server queue; `respond` may be called from any thread.
private final class EmbedConnection {
    private let connection: NWConnection
    private unowned let server: EmbedServer
    private var buffer = Data()
    private var parsedHead: (head: EmbedRequestHead, bodyOffset: Int)?
    private var finished = false
    private var ended = false
    private var deadline: DispatchWorkItem?

    init(connection: NWConnection, server: EmbedServer) {
        self.connection = connection
        self.server = server
    }

    func start() {
        connection.stateUpdateHandler = { [self] state in
            switch state {
            case .failed, .cancelled: end()
            default: break
            }
        }
        connection.start(queue: server.queue)
        let item = DispatchWorkItem { [self] in respondOnQueue(EmbedHTTP.jsonError(400, "request timeout")) }
        deadline = item
        server.queue.asyncAfter(deadline: .now() + server.requestDeadline, execute: item)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [self] data, _, isComplete, error in
            if let data { buffer.append(data) }
            if error != nil || (isComplete && data == nil) { end(); return }
            process()
        }
    }

    private func process() {
        guard !finished else { return }
        if parsedHead == nil {
            switch EmbedHTTP.parseHead(buffer) {
            case .needMore:
                receive()
                return
            case .tooLarge:
                respondOnQueue(EmbedHTTP.jsonError(431, "headers too large")); return
            case .malformed:
                respondOnQueue(EmbedHTTP.jsonError(400, "malformed request")); return
            case .head(let head, let offset):
                if let rejection = server.head(head) { respondOnQueue(rejection); return }
                parsedHead = (head, offset)
            }
        }
        guard let (head, offset) = parsedHead else { return }
        let needed = head.contentLength ?? 0
        guard buffer.count - offset >= needed else { receive(); return }
        let start = buffer.startIndex + offset
        let body = buffer.subdata(in: start..<(start + needed))
        // The request is complete; only the response deadline matters from here, and
        // a long-poll legitimately waits up to a second.
        server.handle(head, body: body) { [self] data in respond(data) }
    }

    func respond(_ data: Data) {
        server.queue.async { [self] in respondOnQueue(data) }
    }

    private func respondOnQueue(_ data: Data) {
        guard !finished else { return }
        finished = true
        deadline?.cancel()
        connection.send(content: data, contentContext: .finalMessage, isComplete: true,
                        completion: .contentProcessed { [self] _ in connection.cancel() })
    }

    private func end() {
        guard !ended else { return }
        ended = true
        deadline?.cancel()
        connection.stateUpdateHandler = nil
        server.finished(self)
    }
}
