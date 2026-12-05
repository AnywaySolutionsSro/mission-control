import Darwin
import Foundation

/// What is at a tmux server's socket path.
public enum TmuxSocketState: Equatable, Sendable {
    /// Nothing there, or a file nothing listens on: no server runs.
    case absent
    /// A server took the connection.
    case live
    /// Another answer: whether a server runs is not known.
    case unknown
}

/// How a tmux server's socket is looked at: by a connection to it, never by its file alone.
public struct TmuxSocketProbe: Sendable {
    public var state: @Sendable (String) -> TmuxSocketState

    public init(state: @escaping @Sendable (String) -> TmuxSocketState) {
        self.state = state
    }

    /// Looks at nothing and says a server runs: a listing that fails stays a failure.
    public static let assumeLive = TmuxSocketProbe { _ in .live }

    /// A `connect()` to the path. Only the host's runtime names it (`LiveDefaultsTests`).
    public static let system = TmuxSocketProbe { path in classify(connectResult(to: path)) }

    /// What `connect()` answered as a state: 0 is a live server; `ENOENT` (no file) and
    /// `ECONNREFUSED` (a file nobody listens on) are no server; anything else says nothing.
    static func classify(_ result: (status: Int32, error: Int32)) -> TmuxSocketState {
        if result.status == 0 { return .live }
        return result.error == ENOENT || result.error == ECONNREFUSED ? .absent : .unknown
    }

    /// `connect()` on a new Unix socket to `path`, and the `errno` when it failed. A path too
    /// long for a socket address is `ENAMETOOLONG`; a socket that cannot be made (`makeSocket`
    /// fails, as when the process is out of descriptors), its `errno`.
    static func connectResult(
        to path: String, makeSocket: () -> Int32 = { socket(AF_UNIX, SOCK_STREAM, 0) }
    ) -> (status: Int32, error: Int32) {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else { return (-1, ENAMETOOLONG) }
        let descriptor = makeSocket()
        guard descriptor >= 0 else { return (-1, errno) }
        defer { close(descriptor) }
        _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let status = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        return (status, status == 0 ? 0 : errno)
    }
}
