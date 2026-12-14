// Which MCP server the installer is acting on. `device` drives a physical iPhone
// (WDA on 8100, no env); `simulator` drives a booted Simulator (WDA on 8201, with
// IMIRROR_TARGET=simulator so the server takes its simulator code paths); `android`
// drives an Android device over adb (IMIRROR_TARGET=android). Kept in
// iMirrorCore so the profile/env values are unit-testable.

import Foundation

public struct MCPProfile: Sendable, Equatable {
    public let serverName: String
    public let env: [String: String]

    public init(serverName: String, env: [String: String]) {
        self.serverName = serverName
        self.env = env
    }

    public static let device = MCPProfile(serverName: "imirror", env: [:])
    public static let simulator = MCPProfile(
        serverName: "imirror-sim",
        env: ["IMIRROR_TARGET": "simulator",
              "IMIRROR_WDA": "http://127.0.0.1:8201"])
    public static let android = MCPProfile(
        serverName: "imirror-android",
        env: ["IMIRROR_TARGET": "android"])

    /// A copy of this profile with `extra` merged over its env.
    public func withEnv(_ extra: [String: String]) -> MCPProfile {
        MCPProfile(serverName: serverName, env: env.merging(extra) { _, new in new })
    }

    /// First adb binary found in the usual macOS locations. A GUI app's PATH is
    /// minimal, so the server can't rely on finding adb itself.
    public static func adbPath(isExecutable: (String) -> Bool, home: String) -> String? {
        [
            "/opt/homebrew/bin/adb",
            "/usr/local/bin/adb",
            "\(home)/Library/Android/sdk/platform-tools/adb",
        ].first(where: isExecutable)
    }
}
