import Foundation
import MCHost

public enum LaunchOptionsError: Error, Equatable, Sendable {
    /// `MC_HOST_ROOT` is empty, relative or contains NUL.
    case invalidHostRoot
}

/// How the app was launched. `--host-only` runs the host headless (no window), for tests
/// and e2e; `MC_HOST_ROOT` moves the host's directory (temporary roots in tests).
public struct LaunchOptions: Equatable, Sendable {
    public static let hostOnlyFlag = "--host-only"
    public static let hostRootVariable = "MC_HOST_ROOT"

    public let hostOnly: Bool
    public let hostRoot: URL?

    public init(hostOnly: Bool, hostRoot: URL?) {
        self.hostOnly = hostOnly
        self.hostRoot = hostRoot
    }

    /// `arguments[0]` is the program. Other unknown arguments (such as AppKit's
    /// `-NSDocumentRevisionsDebugMode YES`) are ignored.
    public static func parse(arguments: [String], environment: [String: String]) throws(LaunchOptionsError) -> LaunchOptions {
        var root: URL?
        if let raw = environment[hostRootVariable] {
            guard raw.hasPrefix("/"), !raw.utf8.contains(0) else { throw .invalidHostRoot }
            root = URL(fileURLWithPath: raw).standardizedFileURL
        }
        return LaunchOptions(hostOnly: arguments.dropFirst().contains(hostOnlyFlag), hostRoot: root)
    }

    public static func current() throws(LaunchOptionsError) -> LaunchOptions {
        try parse(arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment)
    }

    /// The host's directory: `MC_HOST_ROOT` when set, else the standard one.
    public var paths: HostPaths {
        hostRoot.map(HostPaths.init(root:)) ?? .standard()
    }
}
