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
