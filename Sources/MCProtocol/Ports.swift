/// Where a session's listener accepts connections on the Studio. Only loopback and the
/// wildcard are ever reported: a listener bound to another address is not a dev server
/// this app forwards.
public enum ListenAddress: String, Codable, Sendable, Hashable, CaseIterable {
    case loopbackV4 = "127.0.0.1"
    case loopbackV6 = "::1"
    /// Every address (`0.0.0.0` or `::`), so loopback too.
    case any = "*"

    /// The `-L` target on the Studio's side: `[::1]` for an IPv6-only listener, else 127.0.0.1.
    public var forwardTarget: String {
        self == .loopbackV6 ? "[::1]" : "127.0.0.1"
    }
}

/// A TCP port a session's process tree listens on, on the Studio.
public struct SessionPort: Codable, Sendable, Hashable, Identifiable {
    /// Ports reported and forwarded: never a privileged one.
    public static let range: ClosedRange<Int> = 1024...65535

    public let sessionId: String
    public let port: Int
    /// The listening process's name (sanitized by the host, at most `maxNameLength`).
    public let processName: String
    public let address: ListenAddress

    public static let maxNameLength = 32

    public var id: String { sessionId + ":" + String(port) }

    public init(sessionId: String, port: Int, processName: String, address: ListenAddress) {
        self.sessionId = sessionId
        self.port = port
        self.processName = processName
        self.address = address
    }

    public static func isValid(port: Int) -> Bool {
        range.contains(port)
    }
}
