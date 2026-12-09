import Foundation
import Security

// Pure logic for the loopback embed API (see EmbedServer in the app target):
// request parsing, auth/Host/Origin checks, input validation and the discovery
// file. Nothing here touches the network or AppKit so it is unit-testable.

public enum EmbedLimits {
    public static let maxHeadBytes = 16 * 1024
    public static let maxBodyBytes = 64 * 1024
    public static let maxDragPoints = 1024
    public static let maxTextBytes = 8 * 1024
    public static let maxFrameWidth = 8192
    public static let idleTimeout: TimeInterval = 60
    public static let longPollTimeout: TimeInterval = 1
}

// MARK: - HTTP head

public struct EmbedRequestHead: Equatable {
    public let method: String
    public let path: String
    public let query: String?
    /// Header names are lowercased; the last duplicate wins.
    public let headers: [String: String]
    public let contentLength: Int?
    public let hasTransferEncoding: Bool
}

public enum EmbedHeadParse: Equatable {
    case needMore
    case tooLarge
    case malformed
    /// `bodyOffset` is the index in the buffer where the body starts.
    case head(EmbedRequestHead, bodyOffset: Int)
}

public enum EmbedHTTP {
    private static let terminator = Data([0x0D, 0x0A, 0x0D, 0x0A])

    public static func parseHead(_ buffer: Data) -> EmbedHeadParse {
        guard let end = buffer.range(of: terminator) else {
            return buffer.count > EmbedLimits.maxHeadBytes ? .tooLarge : .needMore
        }
        guard end.lowerBound <= EmbedLimits.maxHeadBytes else { return .tooLarge }
        guard let text = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8) else {
            return .malformed
        }
        var lines = text.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1."),
              !requestLine[0].isEmpty, requestLine[1].hasPrefix("/") else { return .malformed }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":"), colon != line.startIndex else { return .malformed }
            let name = line[line.startIndex..<colon].lowercased()
            guard !name.contains(where: { $0 == " " || $0 == "\t" }) else { return .malformed }
            headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        var contentLength: Int?
        if let raw = headers["content-length"] {
            guard !raw.isEmpty, raw.allSatisfy(\.isASCII), raw.allSatisfy(\.isNumber),
                  let value = Int(raw) else { return .malformed }
            contentLength = value
        }
        let target = String(requestLine[1])
        let split = target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let head = EmbedRequestHead(
            method: String(requestLine[0]).uppercased(),
            path: String(split[0]),
            query: split.count > 1 ? String(split[1]) : nil,
            headers: headers,
            contentLength: contentLength,
            hasTransferEncoding: headers["transfer-encoding"] != nil)
        return .head(head, bodyOffset: buffer.distance(from: buffer.startIndex, to: end.upperBound))
    }

    public static func statusText(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 421: return "Misdirected Request"
        case 431: return "Request Header Fields Too Large"
        default: return "Error"
        }
    }

    /// Serializes a complete `Connection: close` response.
    public static func response(status: Int, contentType: String? = nil,
                                headers: [(String, String)] = [], body: Data = Data()) -> Data {
        var head = "HTTP/1.1 \(status) \(statusText(status))\r\n"
        if let contentType { head += "Content-Type: \(contentType)\r\n" }
        for (name, value) in headers { head += "\(name): \(value)\r\n" }
        if status != 204 { head += "Content-Length: \(body.count)\r\n" }
        head += "Cache-Control: no-store\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        if status != 204 { out.append(body) }
        return out
    }

    public static func jsonError(_ status: Int, _ message: String) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": message], options: [.withoutEscapingSlashes])) ?? Data()
        return response(status: status, contentType: "application/json", body: body)
    }

    public static func jsonOK(_ object: [String: Any] = ["ok": true]) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return response(status: 200, contentType: "application/json", body: body)
    }
}

// MARK: - Auth

public enum EmbedAuth {
    /// Constant-time equality for equal-length secrets; unequal lengths fail fast
    /// (the token length is public).
    public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }

    /// Order: bearer token (401), Host (421), Origin (403). Returns nil when the
    /// request may proceed.
    public static func rejection(for head: EmbedRequestHead, token: String, port: UInt16) -> (status: Int, message: String)? {
        guard let auth = head.headers["authorization"], isBearer(auth),
              constantTimeEqual(String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces), token) else {
            return (401, "unauthorized")
        }
        let host = (head.headers["host"] ?? "").lowercased()
        guard host == "127.0.0.1:\(port)" || host == "localhost:\(port)" else {
            return (421, "bad host")
        }
        if head.headers["origin"] != nil { return (403, "origin not allowed") }
        return nil
    }

    private static func isBearer(_ value: String) -> Bool {
        value.count > 7 && value.prefix(7).lowercased() == "bearer "
    }

    /// 32 random bytes as 64 lowercase hex characters.
    public static func generateToken() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Query + input validation

public struct EmbedFrameQuery: Equatable {
    public var after: UInt64?
    public var maxWidth: Int?
}

public enum EmbedValidationError: Error, Equatable {
    case invalid(String)
    public var message: String { if case .invalid(let m) = self { return m }; return "invalid" }
}

public enum EmbedQuery {
    public static func parseFrame(_ query: String?) -> Result<EmbedFrameQuery, EmbedValidationError> {
        var out = EmbedFrameQuery()
        guard let query, !query.isEmpty else { return .success(out) }
        var components = URLComponents()
        components.percentEncodedQuery = query
        for item in components.queryItems ?? [] {
            switch item.name {
            case "after":
                guard let v = item.value, let n = UInt64(v) else { return .failure(.invalid("bad after")) }
                out.after = n
            case "maxWidth":
                guard let v = item.value, let n = Int(v), (1...EmbedLimits.maxFrameWidth).contains(n) else {
                    return .failure(.invalid("bad maxWidth"))
                }
                out.maxWidth = n
            default:
                continue
            }
        }
        return .success(out)
    }
}

public enum EmbedInput: Equatable {
    case tap(x: Double, y: Double)
    case drag(points: [(x: Double, y: Double)], durationMs: Int, flick: Bool)
    case scroll(x: Double, y: Double, dx: Double, dy: Double)
    case text(String)
    case home

    public static func == (lhs: EmbedInput, rhs: EmbedInput) -> Bool {
        switch (lhs, rhs) {
        case let (.tap(a, b), .tap(c, d)): return a == c && b == d
        case let (.drag(p, d, f), .drag(q, e, g)):
            return d == e && f == g && p.count == q.count
                && zip(p, q).allSatisfy { $0.x == $1.x && $0.y == $1.y }
        case let (.scroll(a, b, c, d), .scroll(e, f, g, h)): return a == e && b == f && c == g && d == h
        case let (.text(a), .text(b)): return a == b
        case (.home, .home): return true
        default: return false
        }
    }
}

public enum EmbedBody {
    private struct RawInput: Decodable {
        var type: String
        var x: Double?
        var y: Double?
        var dx: Double?
        var dy: Double?
        var points: [[Double]]?
        var durationMs: Int?
        var flick: Bool?
        var text: String?
    }

    private struct RawEmbed: Decodable { var active: Bool }

    public static func parseInput(_ body: Data) -> Result<EmbedInput, EmbedValidationError> {
        guard let raw = try? JSONDecoder().decode(RawInput.self, from: body) else {
            return .failure(.invalid("malformed JSON"))
        }
        func unit(_ v: Double?) -> Double? {
            guard let v, v.isFinite, (0...1).contains(v) else { return nil }
            return v
        }
        switch raw.type {
        case "tap":
            guard let x = unit(raw.x), let y = unit(raw.y) else { return .failure(.invalid("x/y must be 0...1")) }
            return .success(.tap(x: x, y: y))
        case "drag":
            guard let pts = raw.points, (2...EmbedLimits.maxDragPoints).contains(pts.count) else {
                return .failure(.invalid("points must hold 2...\(EmbedLimits.maxDragPoints) entries"))
            }
            var out: [(x: Double, y: Double)] = []
            for pair in pts {
                guard pair.count == 2, let x = unit(pair[0]), let y = unit(pair[1]) else {
                    return .failure(.invalid("points must be [x,y] within 0...1"))
                }
                out.append((x, y))
            }
            let duration = raw.durationMs ?? 300
            guard (1...10_000).contains(duration) else { return .failure(.invalid("bad durationMs")) }
            return .success(.drag(points: out, durationMs: duration, flick: raw.flick ?? false))
        case "scroll":
            guard let x = unit(raw.x), let y = unit(raw.y) else { return .failure(.invalid("x/y must be 0...1")) }
            guard let dx = raw.dx, let dy = raw.dy, dx.isFinite, dy.isFinite,
                  abs(dx) <= 2, abs(dy) <= 2 else { return .failure(.invalid("bad dx/dy")) }
            return .success(.scroll(x: x, y: y, dx: dx, dy: dy))
        case "text":
            guard let text = raw.text, !text.isEmpty, text.utf8.count <= EmbedLimits.maxTextBytes else {
                return .failure(.invalid("bad text"))
            }
            return .success(.text(text))
        case "home":
            return .success(.home)
        default:
            return .failure(.invalid("unknown type"))
        }
    }

    public static func parseEmbedActive(_ body: Data) -> Result<Bool, EmbedValidationError> {
        guard let raw = try? JSONDecoder().decode(RawEmbed.self, from: body) else {
            return .failure(.invalid("body must be {\"active\": bool}"))
        }
        return .success(raw.active)
    }
}

// MARK: - Status payload

public enum EmbedInputResult: Equatable {
    case ok
    case controlNotReady
    case geometryNotReady
}

public struct EmbedStatus: Equatable {
    public var connected: Bool
    public var width: Int
    public var height: Int
    /// "none", "wda" or "coredevice".
    public var control: String
    public var controlReady: Bool
    public var frameSeq: UInt64

    public init(connected: Bool, width: Int, height: Int, control: String, controlReady: Bool, frameSeq: UInt64) {
        self.connected = connected; self.width = width; self.height = height
        self.control = control; self.controlReady = controlReady; self.frameSeq = frameSeq
    }

    public var json: [String: Any] {
        ["connected": connected, "width": width, "height": height, "control": control,
         "controlReady": controlReady, "frameSeq": frameSeq]
    }
}

// MARK: - Idle watchdog

/// Tracks the last authorized request. Thread-safe: the server queue touches it
/// while the main thread polls it.
public final class EmbedIdleWatchdog: @unchecked Sendable {
    private let lock = NSLock()
    private let timeout: TimeInterval
    private var lastTouch: TimeInterval
    private var running = false

    public init(timeout: TimeInterval = EmbedLimits.idleTimeout, now: TimeInterval) {
        self.timeout = timeout
        self.lastTouch = now
    }

    public func start(at now: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        running = true
        lastTouch = now
    }

    public func stop() {
        lock.lock(); defer { lock.unlock() }
        running = false
    }

    public func touch(at now: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        lastTouch = now
    }

    public func isExpired(at now: TimeInterval) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running && now - lastTouch >= timeout
    }
}

// MARK: - Discovery file

public struct EmbedDiscovery: Equatable, Codable {
    public var version = 1
    public var port: Int
    public var token: String
    public var pid: Int32

    public init(port: Int, token: String, pid: Int32) {
        self.port = port; self.token = token; self.pid = pid
    }
}

public enum EmbedDiscoveryFile {
    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/iMirror", isDirectory: true)
    }

    public static func fileURL(in directory: URL) -> URL { directory.appendingPathComponent("embed.json") }

    /// Creates the directory (0700) and atomically replaces `embed.json` (0600).
    /// The temp file is created 0600 from the start so the token is never
    /// world-readable, even briefly.
    public static func write(_ info: EmbedDiscovery, in directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let json = "{\"version\": \(info.version), \"port\": \(info.port), \"token\": \"\(info.token)\", \"pid\": \(info.pid)}\n"
        let final = fileURL(in: directory)
        let temp = directory.appendingPathComponent(".embed.json.\(info.pid).tmp")
        unlink(temp.path)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let bytes = Array(json.utf8)
        var written = 0
        while written < bytes.count {
            let n = bytes[written...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n < 0 {
                let code = errno
                close(fd); unlink(temp.path)
                throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
            }
            written += n
        }
        close(fd)
        guard rename(temp.path, final.path) == 0 else {
            let code = errno
            unlink(temp.path)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    /// Removes `embed.json` only if it still belongs to `pid`, so a newer
    /// instance's file is never deleted by an older one shutting down.
    public static func remove(in directory: URL, ifOwnedBy pid: Int32) {
        let url = fileURL(in: directory)
        guard let data = try? Data(contentsOf: url),
              let info = try? JSONDecoder().decode(EmbedDiscovery.self, from: data),
              info.pid == pid else { return }
        unlink(url.path)
    }
}
