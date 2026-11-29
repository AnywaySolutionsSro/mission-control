import Foundation
import MCHost

public enum LaunchOptionsError: Error, Equatable, Sendable {
    /// `MC_HOST_ROOT` (read only with `--host-only`) is empty, relative or contains NUL.
    case invalidHostRoot
    /// `MC_TMUX_SERVER` (read only with `--host-only`) is not a safe tmux server name.
    case invalidTmuxServer
    /// `MC_INITIATIVE` (read only with `--host-only`) is neither `on` nor `off`.
    case invalidInitiative

    /// Safe to show; names the variable to fix.
    public var message: String {
        switch self {
        case .invalidHostRoot:
            "\(LaunchOptions.hostRootVariable) must be an absolute path"
        case .invalidTmuxServer:
            "\(LaunchOptions.tmuxServerVariable) must be 1 to 64 of A-Z, a-z, 0-9, _ and -, not starting with -"
        case .invalidInitiative:
            "\(LaunchOptions.initiativeVariable) must be on or off"
        }
    }
}

/// How the app was launched. `--host-only` runs the host headless (no window), for tests
/// and e2e. With `--host-only` only, `MC_HOST_ROOT` moves the host's directory (temporary
/// roots in tests), `MC_TMUX_SERVER` names a private tmux server instead of the app's own,
/// and `MC_INITIATIVE=off` turns off the supervisor's initiative checks (e2e never runs
/// brew, npm, pnpm, pip or softwareupdate).
public struct LaunchOptions: Equatable, Sendable {
    public static let hostOnlyFlag = "--host-only"
    public static let hostRootVariable = "MC_HOST_ROOT"
    public static let tmuxServerVariable = "MC_TMUX_SERVER"
    public static let initiativeVariable = "MC_INITIATIVE"
    /// Variables honoured only with `--host-only`, in the order they are reported.
    public static let testOnlyVariables = [hostRootVariable, tmuxServerVariable, initiativeVariable]
    static let maxTmuxServerBytes = 64

    public let hostOnly: Bool
    public let hostRoot: URL?
    /// nil means the app's own tmux server.
    public let tmuxServer: String?
    /// Test-only variables that were set but ignored because this is not `--host-only`.
    public let ignoredVariables: [String]
    /// Whether the host runs the supervisor's initiative checks: always for the windowed
    /// app, and for `--host-only` unless `MC_INITIATIVE=off`.
    public let runsInitiative: Bool

    public init(
        hostOnly: Bool, hostRoot: URL?, tmuxServer: String? = nil, ignoredVariables: [String] = [], runsInitiative: Bool = true
    ) {
        self.hostOnly = hostOnly
        self.hostRoot = hostRoot
        self.tmuxServer = tmuxServer
        self.ignoredVariables = ignoredVariables
        self.runsInitiative = runsInitiative
    }

    /// `arguments[0]` is the program. Other unknown arguments (such as AppKit's
    /// `-NSDocumentRevisionsDebugMode YES`) are ignored. `MC_HOST_ROOT` and `MC_TMUX_SERVER`
    /// are test-only: they are honoured (and validated) only with `--host-only`, and otherwise
    /// listed in `ignoredVariables` without being validated, so the windowed app always uses
    /// the standard folder and its own tmux server.
    public static func parse(arguments: [String], environment: [String: String]) throws(LaunchOptionsError) -> LaunchOptions {
        let hostOnly = arguments.dropFirst().contains(hostOnlyFlag)
        guard hostOnly else {
            let ignored = testOnlyVariables.filter { environment[$0] != nil }
            return LaunchOptions(hostOnly: false, hostRoot: nil, ignoredVariables: ignored)
        }
        var root: URL?
        if let raw = environment[hostRootVariable] {
            guard raw.hasPrefix("/"), !raw.utf8.contains(0) else { throw .invalidHostRoot }
            root = URL(fileURLWithPath: raw).standardizedFileURL
        }
        var server: String?
        if let raw = environment[tmuxServerVariable] {
            guard isSafeTmuxServer(raw) else { throw .invalidTmuxServer }
            server = raw
        }
        var initiative = true
        if let raw = environment[initiativeVariable] {
            guard raw == "on" || raw == "off" else { throw .invalidInitiative }
            initiative = raw == "on"
        }
        return LaunchOptions(hostOnly: true, hostRoot: root, tmuxServer: server, runsInitiative: initiative)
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

    /// With no folder given: the standard one in `support`, after moving the folder from
    /// before the rename (`DataFolderMigration`), or the old folder if that move failed.
    /// Called once, by the app's entry point, before anything opens the folder.
    public func withStandardFolder(support: URL, log: (String) -> Void) -> LaunchOptions {
        guard hostRoot == nil else { return self }
        let result = DataFolderMigration.run(support: support)
        if let message = result.outcome.message { log(message) }
        return LaunchOptions(
            hostOnly: hostOnly, hostRoot: result.root, tmuxServer: tmuxServer, ignoredVariables: ignoredVariables,
            runsInitiative: runsInitiative)
    }
}
