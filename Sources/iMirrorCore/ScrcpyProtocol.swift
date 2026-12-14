// scrcpy wire protocol (server v5.1). Layouts: Tests/iMirrorCoreTests/Fixtures/scrcpy/control_vectors.md.
// Part 1: the video socket parser. Part 2 (control message encoder) is added below it.

import Foundation

public enum ScrcpyProtocol {
    public static let serverVersion = "5.1"
    /// Packets larger than this are treated as a corrupt stream.
    public static let maxPacketSize = 16 * 1024 * 1024
}

public enum ScrcpyProtocolError: Error, Equatable {
    case oversizedPacket
    case malformed
}

// MARK: - Video socket parser

public enum ScrcpyEvent: Equatable {
    case deviceName(String)
    case codec(UInt32)
    case session(width: Int, height: Int)
    /// `pts` is in microseconds and nil for config packets.
    case packet(pts: UInt64?, isConfig: Bool, isKey: Bool, data: Data)
}

/// Incremental parser for the video socket: optional dummy byte, 64-byte device name,
/// 4-byte codec id, then 12-byte packet headers each followed by a payload. Feed it
/// whatever chunks the socket delivers. After an error it keeps throwing.
public struct ScrcpyStreamParser {
    private enum State {
        case dummyByte
        case deviceName
        case codec
        case packetHeader
        case packetBody(pts: UInt64?, isConfig: Bool, isKey: Bool, size: Int)
        case failed(ScrcpyProtocolError)
    }

    private static let deviceNameLength = 64
    private static let headerLength = 12
    private static let sessionFlag: UInt32 = 0x8000_0000
    private static let configBit: UInt64 = 1 << 62
    private static let keyBit: UInt64 = 1 << 61
    private static let ptsMask: UInt64 = (1 << 61) - 1

    private var state: State
    private var buffer: [UInt8] = []
    private var head = 0

    public init(expectDummyByte: Bool) {
        state = expectDummyByte ? .dummyByte : .deviceName
    }

    public mutating func feed(_ data: Data) throws -> [ScrcpyEvent] {
        if case .failed(let error) = state { throw error }
        buffer.append(contentsOf: data)
        var events: [ScrcpyEvent] = []
        do {
            while try step(&events) {}
        } catch let error as ScrcpyProtocolError {
            state = .failed(error)
            buffer.removeAll()
            head = 0
            throw error
        }
        compact()
        return events
    }

    private var available: Int { buffer.count - head }

    /// Drops consumed bytes once they dominate the buffer, keeping feeds linear overall.
    private mutating func compact() {
        if head == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            head = 0
        } else if head > 4096 && head * 2 > buffer.count {
            buffer.removeFirst(head)
            head = 0
        }
    }

    private mutating func take(_ count: Int) -> ArraySlice<UInt8> {
        let slice = buffer[head..<head + count]
        head += count
        return slice
    }

    private static func be32<S: Collection>(_ bytes: S) -> UInt32 where S.Element == UInt8 {
        bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    private static func be64<S: Collection>(_ bytes: S) -> UInt64 where S.Element == UInt8 {
        bytes.reduce(0) { ($0 << 8) | UInt64($1) }
    }

    /// Advances one state if enough bytes are buffered. Returns false when it needs more input.
    private mutating func step(_ events: inout [ScrcpyEvent]) throws -> Bool {
        switch state {
        case .failed(let error):
            throw error
        case .dummyByte:
            guard available >= 1 else { return false }
            _ = take(1)
            state = .deviceName
        case .deviceName:
            guard available >= Self.deviceNameLength else { return false }
            let field = take(Self.deviceNameLength)
            let text = field.prefix { $0 != 0 }
            events.append(.deviceName(String(decoding: text, as: UTF8.self)))
            state = .codec
        case .codec:
            guard available >= 4 else { return false }
            let id = Self.be32(take(4))
            // 0 means the stream is disabled, 1 a server-side configuration error.
            guard id > 1 else { throw ScrcpyProtocolError.malformed }
            events.append(.codec(id))
            state = .packetHeader
        case .packetHeader:
            guard available >= Self.headerLength else { return false }
            let header = Array(take(Self.headerLength))
            let first = Self.be32(header[0..<4])
            if first & Self.sessionFlag != 0 {
                let width = Int(Self.be32(header[4..<8]))
                let height = Int(Self.be32(header[8..<12]))
                events.append(.session(width: width, height: height))
                return true
            }
            let ptsAndFlags = Self.be64(header[0..<8])
            let size = Int(Self.be32(header[8..<12]))
            guard size <= ScrcpyProtocol.maxPacketSize else { throw ScrcpyProtocolError.oversizedPacket }
            let isConfig = ptsAndFlags & Self.configBit != 0
            let isKey = ptsAndFlags & Self.keyBit != 0
            let pts = isConfig ? nil : ptsAndFlags & Self.ptsMask
            state = .packetBody(pts: pts, isConfig: isConfig, isKey: isKey, size: size)
        case .packetBody(let pts, let isConfig, let isKey, let size):
            guard available >= size else { return false }
            events.append(.packet(pts: pts, isConfig: isConfig, isKey: isKey, data: Data(take(size))))
            state = .packetHeader
        }
        return true
    }
}

// MARK: - Control message encoder

/// Android `KeyEvent.ACTION_*` values for the keycode and back-or-screen-on messages.
public enum KeyAction: UInt8, Equatable {
    case down = 0
    case up = 1
}

/// Android `MotionEvent.ACTION_*` values (cancel is not used by iMirror).
public enum TouchAction: UInt8, Equatable {
    case down = 0
    case up = 1
    case move = 2
}

/// Android `KeyEvent.KEYCODE_*` values.
public enum AndroidKey: Int32, Equatable {
    case home = 3
    case back = 4
    case dpadUp = 19
    case dpadDown = 20
    case dpadLeft = 21
    case dpadRight = 22
    case tab = 61
    case enter = 66
    case del = 67
    case escape = 111
    case wakeup = 224
}

/// Client-to-server control messages. All integers are big-endian.
public enum ScrcpyControlMessage: Equatable {
    case keycode(action: KeyAction, key: AndroidKey, repeat: Int32, metaState: Int32)
    case text(String)
    /// `pressure` is in 0...1. `width` and `height` must equal the current video size or the server drops the event.
    case touch(action: TouchAction, pointerId: Int64, x: Int32, y: Int32, width: UInt16, height: UInt16,
               pressure: Float, actionButton: Int32, buttons: Int32)
    /// `hScroll` and `vScroll` are in -16...16, positive vScroll is wheel-up.
    case scroll(x: Int32, y: Int32, width: UInt16, height: UInt16, hScroll: Float, vScroll: Float, buttons: Int32)
    case backOrScreenOn(action: KeyAction)
    case resetVideo

    /// `SC_POINTER_ID_GENERIC_FINGER`.
    public static let fingerPointerId: Int64 = -2
    /// `SC_CONTROL_MSG_INJECT_TEXT_MAX_LENGTH`, in UTF-8 bytes.
    public static let maxTextBytes = 300

    /// Splits `text` into messages of at most `maxTextBytes` UTF-8 bytes each, cutting only between unicode scalars.
    public static func textMessages(_ text: String) -> [ScrcpyControlMessage] {
        var messages: [ScrcpyControlMessage] = []
        var chunk = String.UnicodeScalarView()
        var chunkBytes = 0
        for scalar in text.unicodeScalars {
            let size = String(scalar).utf8.count
            if chunkBytes + size > maxTextBytes {
                messages.append(.text(String(chunk)))
                chunk = String.UnicodeScalarView()
                chunkBytes = 0
            }
            chunk.append(scalar)
            chunkBytes += size
        }
        if chunkBytes > 0 { messages.append(.text(String(chunk))) }
        return messages
    }

    public func encoded() -> Data {
        var out: [UInt8] = []
        switch self {
        case .keycode(let action, let key, let repeatCount, let metaState):
            out.append(0)
            out.append(action.rawValue)
            Self.put(UInt32(bitPattern: key.rawValue), into: &out)
            Self.put(UInt32(bitPattern: repeatCount), into: &out)
            Self.put(UInt32(bitPattern: metaState), into: &out)
        case .text(let string):
            // Callers are expected to chunk with textMessages; an oversized string is truncated on a scalar boundary.
            let bytes = Self.truncatedUTF8(string, maxBytes: Self.maxTextBytes)
            out.append(1)
            Self.put(UInt32(bytes.count), into: &out)
            out.append(contentsOf: bytes)
        case .touch(let action, let pointerId, let x, let y, let width, let height, let pressure, let actionButton, let buttons):
            out.append(2)
            out.append(action.rawValue)
            Self.put(UInt64(bitPattern: pointerId), into: &out)
            Self.put(UInt32(bitPattern: x), into: &out)
            Self.put(UInt32(bitPattern: y), into: &out)
            Self.put(width, into: &out)
            Self.put(height, into: &out)
            Self.put(Self.pressureFixedPoint(pressure), into: &out)
            Self.put(UInt32(bitPattern: actionButton), into: &out)
            Self.put(UInt32(bitPattern: buttons), into: &out)
        case .scroll(let x, let y, let width, let height, let hScroll, let vScroll, let buttons):
            out.append(3)
            Self.put(UInt32(bitPattern: x), into: &out)
            Self.put(UInt32(bitPattern: y), into: &out)
            Self.put(width, into: &out)
            Self.put(height, into: &out)
            Self.put(UInt16(bitPattern: Self.scrollFixedPoint(hScroll)), into: &out)
            Self.put(UInt16(bitPattern: Self.scrollFixedPoint(vScroll)), into: &out)
            Self.put(UInt32(bitPattern: buttons), into: &out)
        case .backOrScreenOn(let action):
            out.append(4)
            out.append(action.rawValue)
        case .resetVideo:
            out.append(17)
        }
        return Data(out)
    }

    private static func put(_ value: UInt16, into out: inout [UInt8]) {
        out.append(UInt8(value >> 8))
        out.append(UInt8(value & 0xff))
    }

    private static func put(_ value: UInt32, into out: inout [UInt8]) {
        for shift in stride(from: 24, through: 0, by: -8) { out.append(UInt8((value >> UInt32(shift)) & 0xff)) }
    }

    private static func put(_ value: UInt64, into out: inout [UInt8]) {
        for shift in stride(from: 56, through: 0, by: -8) { out.append(UInt8((value >> UInt64(shift)) & 0xff)) }
    }

    /// Unsigned 16-bit fixed point, `int(f * 65536)` capped at 0xFFFF so 1.0 becomes 0xFFFF. NaN becomes 0.
    private static func pressureFixedPoint(_ value: Float) -> UInt16 {
        guard !value.isNaN else { return 0 }
        return UInt16(min(max(value, 0) * 65536, 65535))
    }

    /// Signed 16-bit fixed point after dividing by 16 and clamping to -1...1. NaN becomes 0.
    private static func scrollFixedPoint(_ value: Float) -> Int16 {
        guard !value.isNaN else { return 0 }
        let scaled = min(max(value / 16, -1), 1) * 32768
        return Int16(min(max(scaled, -32768), 32767))
    }

    private static func truncatedUTF8(_ string: String, maxBytes: Int) -> [UInt8] {
        let all = Array(string.utf8)
        guard all.count > maxBytes else { return all }
        var end = maxBytes
        // Back up over UTF-8 continuation bytes (10xxxxxx) so the cut lands on a character start.
        while end > 0 && all[end] & 0xC0 == 0x80 { end -= 1 }
        return Array(all[..<end])
    }
}
