import Foundation
import MCHost

public enum LaunchOptionsError: Error, Equatable, Sendable {
    /// `MC_HOST_ROOT` is empty, relative or contains NUL.
    case invalidHostRoot
    /// `MC_TMUX_SERVER` (read only with `--host-only`) is not a safe tmux server name.
    case invalidTmuxServer

    /// Safe to show; names the variable to fix.
    public var message: String {
        switch self {
        case .invalidHostRoot:
            "\(LaunchOptions.hostRootVariable) must be an absolute path"
        case .invalidTmuxServer:
            "\(LaunchOptions.tmuxServerVariable) must be 1 to 64 of A-Z, a-z, 0-9, _ and -, not starting with -"
        }
    }
}

/// How the app was launched. `--host-only` runs the host headless (no window), for tests
/// and e2e; `MC_HOST_ROOT` moves the host's directory (temporary roots in tests), and, with
/// `--host-only` only, `MC_TMUX_SERVER` names a private tmux server instead of the app's own.
public struct LaunchOptions: Equatable, Sendable {
    public static let hostOnlyFlag = "--host-only"
    public static let hostRootVariable = "MC_HOST_ROOT"
    public static let tmuxServerVariable = "MC_TMUX_SERVER"
    static let maxTmuxServerBytes = 64

    public let hostOnly: Bool
    public let hostRoot: URL?
    /// nil means the app's own tmux server.
    public let tmuxServer: String?

    public init(hostOnly: Bool, hostRoot: URL?, tmuxServer: String? = nil) {
        self.hostOnly = hostOnly
        self.hostRoot = hostRoot
        self.tmuxServer = tmuxServer
    }

    /// `arguments[0]` is the program. Other unknown arguments (such as AppKit's
    /// `-NSDocumentRevisionsDebugMode YES`) are ignored.
    public static func parse(arguments: [String], environment: [String: String]) throws(LaunchOptionsError) -> LaunchOptions {
        var root: URL?
        if let raw = environment[hostRootVariable] {
            guard raw.hasPrefix("/"), !raw.utf8.contains(0) else { throw .invalidHostRoot }
            root = URL(fileURLWithPath: raw).standardizedFileURL
        }
        let hostOnly = arguments.dropFirst().contains(hostOnlyFlag)
        var server: String?
        if hostOnly, let raw = environment[tmuxServerVariable] {
            guard isSafeTmuxServer(raw) else { throw .invalidTmuxServer }
            server = raw
        }
        return LaunchOptions(hostOnly: hostOnly, hostRoot: root, tmuxServer: server)
    }

    /// `[A-Za-z0-9_-]{1,64}`, not starting with `-` (it names a socket file and a `-L` argument).
    private static func isSafeTmuxServer(_ name: String) -> Bool {
        guard (1...maxTmuxServerBytes).contains(name.utf8.count), !name.hasPrefix("-") else { return false }
        return name.utf8.allSatisfy { byte in
            (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
                || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
                || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
                || byte == UInt8(ascii: "_") || byte == UInt8(ascii: "-")
        }
    }

    public static func current() throws(LaunchOptionsError) -> LaunchOptions {
        try parse(arguments: ProcessInfo.processInfo.arguments, environment: ProcessInfo.processInfo.environment)
    }

    /// The host's directory: `MC_HOST_ROOT` when set, else the standard one.
    public var paths: HostPaths {
        hostRoot.map(HostPaths.init(root:)) ?? .standard()
    }
}
