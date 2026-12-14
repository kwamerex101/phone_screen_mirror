// Parses `adb devices -l` into Android devices. Pure, so the app's presence poll
// and its tests need no adb. Wireless serials are dropped to match Phase 1
// (mcp-server/android_backend.py): mDNS names and host:port with a non-loopback host.

import Foundation

public struct AndroidDevice: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case device, unauthorized, offline
        case other(String)
    }

    public let serial: String
    public let model: String
    public let state: State

    public init(serial: String, model: String, state: State) {
        self.serial = serial
        self.model = model
        self.state = state
    }
}

public enum AndroidDeviceList {
    /// Shown when adb reports no `model:` field (typical for unauthorized devices).
    static let unknownModel = "Android"

    public static func parse(_ output: String) -> [AndroidDevice] {
        output.split(whereSeparator: \.isNewline).compactMap { rawLine in
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("*") || line.hasPrefix("List of devices") { return nil }
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard fields.count >= 2, isUsableSerial(fields[0]) else { return nil }
            let model = fields.dropFirst(2)
                .first(where: { $0.hasPrefix("model:") })
                .map { String($0.dropFirst("model:".count)).replacingOccurrences(of: "_", with: " ") }
            return AndroidDevice(serial: fields[0],
                                 model: (model?.isEmpty == false ? model : nil) ?? unknownModel,
                                 state: state(fields[1]))
        }
    }

    private static func state(_ word: String) -> AndroidDevice.State {
        switch word {
        case "device": return .device
        case "unauthorized": return .unauthorized
        case "offline": return .offline
        default: return .other(word)
        }
    }

    /// Phase 1 `_validate_serial`: a plain serial, or `host:port` with a loopback host.
    static func isUsableSerial(_ serial: String) -> Bool {
        if serial.contains("._adb-tls-") || serial.hasSuffix("._tcp") || serial.hasPrefix("[") { return false }
        guard serial.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:\-]*$"#, options: .regularExpression) != nil else {
            return false
        }
        if let colon = serial.lastIndex(of: ":") {
            return isLoopbackHost(String(serial[..<colon]))
        }
        return true
    }

    /// Mirrors Phase 1 `_is_loopback_host`: `localhost`, or an IP literal in a loopback range.
    static func isLoopbackHost(_ host: String) -> Bool {
        if host == "localhost" { return true }
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 {
            return UInt32(bigEndian: v4.s_addr) >> 24 == 127
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, host, &v6) == 1 {
            let bytes = withUnsafeBytes(of: v6) { Array($0) }
            if bytes == [UInt8](repeating: 0, count: 15) + [1] { return true }
            // IPv4-mapped loopback, ::ffff:127.x.x.x
            return bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff && bytes[12] == 127
        }
        return false
    }
}
