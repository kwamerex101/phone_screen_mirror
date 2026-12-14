// Finding adb on the Mac and refusing a remote adb server. Same order and loopback
// rule as Phase 1 (mcp-server/android_backend.py: find_adb, check_adb_env_local).

import Foundation

public enum AndroidADB {
    /// `IMIRROR_ADB`, then each PATH entry, then the fixed install paths.
    public static func locate(env: [String: String],
                              isExecutable: (String) -> Bool,
                              home: String) -> String? {
        if let override = env["IMIRROR_ADB"], !override.isEmpty, isExecutable(override) {
            return override
        }
        let onPath = (env["PATH"] ?? "").split(separator: ":").map { "\($0)/adb" }
        if let found = onPath.first(where: isExecutable) { return found }
        return MCPProfile.adbPath(isExecutable: isExecutable, home: home)
    }

    /// False when the environment would send adb to a non-loopback server.
    public static func environmentIsLocal(_ env: [String: String]) -> Bool {
        if let sock = env["ADB_SERVER_SOCKET"], !sock.isEmpty {
            let parts = sock.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
            if parts[0] == "tcp" {
                // "tcp:host:port" or "tcp:port"
                let host = parts.count >= 3 ? parts[1] : "localhost"
                if !AndroidDeviceList.isLoopbackHost(host) { return false }
            } else if !sock.hasPrefix("local") {
                return false
            }
        }
        if let addr = env["ANDROID_ADB_SERVER_ADDRESS"], !addr.isEmpty,
           !AndroidDeviceList.isLoopbackHost(addr) {
            return false
        }
        return true
    }
}
