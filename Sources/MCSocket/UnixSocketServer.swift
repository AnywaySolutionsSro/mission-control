import Darwin
import Dispatch
import Foundation
import Synchronization

public enum SocketError: Error, Equatable, Sendable {
    /// The path is empty, relative, or contains NUL.
    case invalidPath
    /// The path does not fit `sockaddr_un.sun_path` (with its terminating NUL).
    case pathTooLong(maxBytes: Int)
    /// The socket's directory could not be created, is not a directory, or is not ours.
    case insecureDirectory(String)
    /// Something other than our own socket exists at the path; it is left untouched.
    case pathOccupied(String)
    /// `start()` was called on a server that is running or stopped.
    case alreadyStarted
    /// The peer does not run as this user.
    case peerRejected
    /// The connection was closed locally.
    case closed
    /// A system call failed with `code` (an `errno` value).
    case system(call: String, code: Int32)
}

/// A validated absolute path that fits `sockaddr_un`.
struct SocketAddress: Sendable {
    /// 104 bytes of `sun_path` on macOS, minus the terminating NUL.
    static let maxPathBytes = MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1

    let path: String

    init(path: String) throws(SocketError) {
        guard path.hasPrefix("/"), !path.utf8.contains(0) else { throw .invalidPath }
        guard path.utf8.count <= Self.maxPathBytes else { throw .pathTooLong(maxBytes: Self.maxPathBytes) }
        self.path = path
    }

    func withSockaddr<R, E: Error>(_ body: (UnsafePointer<sockaddr>, socklen_t) throws(E) -> R) throws(E) -> R {
        var address = sockaddr_un()
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return try withUnsafePointer(to: &address) { (pointer) throws(E) in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { (generic) throws(E) in
                try body(generic, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}

/// A JSON-lines server on a Unix domain socket, for this user only.
///
/// `start()` creates the parent directory (0700), replaces a stale socket only when it is a
/// socket owned by this user, binds the socket (0600) and accepts connections. Peers whose uid
/// differs from `getuid()` are closed before the handler sees them. Each accepted connection
/// runs `handler` in its own task and is closed when the handler returns.
public final class UnixSocketServer: Sendable {
    public typealias Handler = @Sendable (LineConnection) async -> Void

    static let backlog: Int32 = 128

    private enum Phase {
        case idle
        case running(any DispatchSourceRead)
        case stopped
    }

    private struct State {
        var phase = Phase.idle
        var connections: [ObjectIdentifier: SocketHandle] = [:]
    }

    private let address: SocketAddress
    private let handler: Handler
    private let peerCheck: @Sendable (Int32) -> Bool
    /// Serialises start, stop and accept so no connection is admitted after `stop()`.
    private let queue = DispatchQueue(label: "MCSocket.accept")
    private let state = Mutex(State())

    /// The socket path. Throws `SocketError.invalidPath` or `.pathTooLong` for an unusable path.
    public convenience init(path: String, handler: @escaping Handler) throws {
        try self.init(path: path, peerCheck: PeerCredentials.isSameUser, handler: handler)
    }

    init(path: String, peerCheck: @escaping @Sendable (Int32) -> Bool, handler: @escaping Handler) throws {
        self.address = try SocketAddress(path: path)
        self.peerCheck = peerCheck
        self.handler = handler
    }

    public var path: String {
        address.path
    }

    public func start() throws {
        try queue.sync {
            try state.withLock { state in
                guard case .idle = state.phase else { throw SocketError.alreadyStarted }
                state.phase = .running(try listen())
            }
        }
    }

    /// Stops accepting, closes every open connection and removes the socket file. Idempotent.
    public func stop() {
        queue.sync {
            let open = state.withLock { state in
                if case .running(let source) = state.phase {
                    source.cancel()
                    unlink(address.path)
                }
                state.phase = .stopped
                defer { state.connections = [:] }
                return Array(state.connections.values)
            }
            open.forEach { $0.shutdown() }
        }
    }

    private func listen() throws -> any DispatchSourceRead {
        try Self.prepareDirectory(for: address.path)
        try Self.removeStaleSocket(at: address.path)
        let listener = try Self.bindListener(address)
        try listener.setNonBlocking(true)
        let source = DispatchSource.makeReadSource(fileDescriptor: listener.fd, queue: queue)
        // The source holds the listener until it is cancelled; the handle then closes it.
        source.setEventHandler { [self] in acceptPending(on: listener) }
        source.resume()
        return source
    }

    /// Runs on `queue`. Accepts until the backlog is empty (`EAGAIN`) or accept fails.
    private func acceptPending(on listener: SocketHandle) {
        while let handle = try? SocketHandle.adopt(accept(listener.fd, nil, nil), call: "accept") {
            admit(handle)
        }
    }

    private func admit(_ handle: SocketHandle) {
        guard peerCheck(handle.fd) else {
            handle.shutdown()
            return
        }
        let id = ObjectIdentifier(handle)
        state.withLock { $0.connections[id] = handle }
        let connection = LineConnection(handle: handle)
        Task { [self] in
            await handler(connection)
            await connection.close()
            state.withLock { _ = $0.connections.removeValue(forKey: id) }
        }
    }

    static func prepareDirectory(for path: String) throws(SocketError) {
        let directory = (path as NSString).deletingLastPathComponent
        // Creation may fail because the path already exists; the checks below decide.
        try? FileManager.default.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var info = stat()
        guard lstat(directory, &info) == 0,
              info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid()
        else { throw .insecureDirectory(directory) }
        try Posix.check(chmod(directory, 0o700), "chmod")
    }

    static func removeStaleSocket(at path: String) throws(SocketError) {
        var info = stat()
        guard lstat(path, &info) == 0 else { return }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { throw .pathOccupied(path) }
        try Posix.check(unlink(path), "unlink")
    }

    /// A bound, listening socket at `address`, mode 0600. Its parent directory must be 0700,
    /// so no other user can reach the socket in the window before `chmod`.
    static func bindListener(_ address: SocketAddress) throws(SocketError) -> SocketHandle {
        let listener = try SocketHandle.adopt(socket(AF_UNIX, SOCK_STREAM, 0), call: "socket")
        try address.withSockaddr { (pointer, length) throws(SocketError) in
            _ = try Posix.check(Darwin.bind(listener.fd, pointer, length), "bind")
        }
        try Posix.check(chmod(address.path, 0o600), "chmod")
        try Posix.check(Darwin.listen(listener.fd, backlog), "listen")
        return listener
    }
}
