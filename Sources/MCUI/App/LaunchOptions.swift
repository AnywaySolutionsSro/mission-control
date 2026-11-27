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
    /// Test-only variables that were set but ignored because this is not `--host-only`.
    public let ignoredVariables: [String]

    public init(hostOnly: Bool, hostRoot: URL?, ignoredVariables: [String] = []) {
        self.hostOnly = hostOnly
        self.hostRoot = hostRoot
        self.ignoredVariables = ignoredVariables
    }

    /// `arguments[0]` is the program. Other unknown arguments (such as AppKit's
    /// `-NSDocumentRevisionsDebugMode YES`) are ignored. `MC_HOST_ROOT` is test-only: it is
    /// honoured (and validated) only with `--host-only`, and otherwise listed in
    /// `ignoredVariables`, so the windowed app always uses the standard folder.
    public static func parse(arguments: [String], environment: [String: String]) throws(LaunchOptionsError) -> LaunchOptions {
        let hostOnly = arguments.dropFirst().contains(hostOnlyFlag)
        guard let raw = environment[hostRootVariable] else {
            return LaunchOptions(hostOnly: hostOnly, hostRoot: nil)
        }
        guard hostOnly else {
            return LaunchOptions(hostOnly: false, hostRoot: nil, ignoredVariables: [hostRootVariable])
        }
        guard raw.hasPrefix("/"), !raw.utf8.contains(0) else { throw .invalidHostRoot }
        return LaunchOptions(hostOnly: true, hostRoot: URL(fileURLWithPath: raw).standardizedFileURL)
    }

    public static func current() throws(LaunchOptionsError) -> LaunchOptions {
        try parse(arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment)
    }

    /// The host's directory: `MC_HOST_ROOT` when set, else the standard one.
    public var paths: HostPaths {
        hostRoot.map(HostPaths.init(root:)) ?? .standard()
    }
}
