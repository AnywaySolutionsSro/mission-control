import Darwin
import Dispatch
import Foundation
import Synchronization

public enum SocketError: Error, Equatable, Sendable {
    /// The path is empty, relative, or contains NUL.
    case invalidPath
    /// The path does not fit `sockaddr_un.sun_path` (with its terminating NUL).
    case pathTooLong(maxBytes: Int)
    /// The socket's directory could not be created, is not a directory, is not ours,
    /// or is not mode 0700.
    case insecureDirectory(String)
    /// Something other than our own socket exists at the path; it is left untouched.
    case pathOccupied(String)
    /// Another server is listening on the path; its socket is left untouched.
    case alreadyRunning
    /// `start()` was called on a server that is running or stopped.
    case alreadyStarted
    /// The peer does not run as this user.
    case peerRejected
    /// The connection was closed locally.
    case closed
    /// A read or write made no progress within the socket's timeout.
    case timedOut
    /// A write reported zero bytes written.
    case writeStalled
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

/// Device and inode of a file, to recognise our own socket file later.
struct FileIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

/// A JSON-lines server on a Unix domain socket, for this user only.
///
/// `start()` uses (or creates) a parent directory that is ours and mode 0700, replaces a socket
/// file only when it is our own and nothing listens on it, binds the socket (0600) and accepts
/// connections. Peers whose uid differs from `getuid()`, and connections beyond
/// `maxConnections`, are closed before the handler sees them. Each accepted connection runs
/// `handler` in its own task and is closed when the handler returns.
///
/// `idleTimeout` is a receive timeout on every read: a connection that sends nothing for that
/// long fails its `readLine()` with `SocketError.timedOut` and is closed. A handler that has
/// read its line may hold the connection as long as it likes before writing. Pass `nil` for
/// long-lived connections that legitimately stay silent.
public final class UnixSocketServer: Sendable {
    public typealias Handler = @Sendable (LineConnection) async -> Void
    /// Accepts on a listening descriptor; returns the new descriptor (or -1) and `errno`.
    typealias Acceptor = @Sendable (Int32) -> (fd: Int32, code: Int32)

    public static let defaultIdleTimeout: Duration = .seconds(10)
    public static let defaultMaxConnections = 64
    static let backlog: Int32 = 128

    struct Options: Sendable {
        var idleTimeout: Duration? = UnixSocketServer.defaultIdleTimeout
        var maxConnections = UnixSocketServer.defaultMaxConnections
        var peerCheck: @Sendable (Int32) -> Bool = PeerCredentials.isSameUser
        var acceptor: Acceptor = UnixSocketServer.systemAccept
        /// How long accepting pauses after a failure such as `EMFILE`, instead of spinning.
        var acceptBackoff: Duration = .milliseconds(100)
    }

    private enum Phase {
        case idle
        case running(any DispatchSourceRead, FileIdentity)
        case stopped
    }

    private struct State {
        var phase = Phase.idle
        var connections: [ObjectIdentifier: SocketHandle] = [:]
    }

    private let address: SocketAddress
    private let handler: Handler
    private let options: Options
    /// Serialises start, stop and accept so no connection is admitted after `stop()`.
    private let queue = DispatchQueue(label: "MCSocket.accept")
    private let state = Mutex(State())

    /// Throws `SocketError.invalidPath` or `.pathTooLong` for an unusable path.
    public convenience init(
        path: String,
        idleTimeout: Duration? = defaultIdleTimeout,
        maxConnections: Int = defaultMaxConnections,
        handler: @escaping Handler
    ) throws {
        try self.init(
            path: path,
            options: Options(idleTimeout: idleTimeout, maxConnections: maxConnections),
            handler: handler
        )
    }

    init(path: String, options: Options, handler: @escaping Handler) throws {
        self.address = try SocketAddress(path: path)
        self.options = options
        self.handler = handler
    }

    public var path: String {
        address.path
    }

    /// Connections whose handler is still running.
    var connectionCount: Int {
        state.withLock { $0.connections.count }
    }

    static let systemAccept: Acceptor = { fd in
        let accepted = Darwin.accept(fd, nil, nil)
        return (accepted, errno)
    }

    public func start() throws {
        try queue.sync {
            try state.withLock { state in
                guard case .idle = state.phase else { throw SocketError.alreadyStarted }
                state.phase = try listen()
            }
        }
    }

    /// Stops accepting, closes every open connection and removes the socket file if it is
    /// still the one this server bound. Idempotent.
    public func stop() {
        queue.sync {
            let open = state.withLock { state in
                if case .running(let source, let identity) = state.phase {
                    source.cancel()
                    Self.unlink(address.path, ifStill: identity)
                }
                state.phase = .stopped
                defer { state.connections = [:] }
                return Array(state.connections.values)
            }
            open.forEach { $0.shutdown() }
        }
    }

    private func listen() throws -> Phase {
        try Self.prepareDirectory(for: address.path)
        try Self.removeStaleSocket(at: address)
        let listener = try Self.bindListener(address)
        try listener.handle.setNonBlocking(true)
        let source = DispatchSource.makeReadSource(fileDescriptor: listener.handle.fd, queue: queue)
        // The handler holds the listener and the source until cancellation releases it.
        source.setEventHandler { [self] in acceptPending(on: listener.handle, source: source) }
        source.resume()
        return .running(source, listener.identity)
    }

    /// Runs on `queue`. Accepts until the backlog is empty (`EAGAIN`). Any other failure
    /// (`EMFILE`, `ENFILE`, …) pauses the source for `acceptBackoff` rather than spinning.
    private func acceptPending(on listener: SocketHandle, source: any DispatchSourceRead) {
        while acceptNext(on: listener, source: source) {}
    }

    /// Accepts one connection. Returns false once the backlog is drained or accepting failed.
    private func acceptNext(on listener: SocketHandle, source: any DispatchSourceRead) -> Bool {
        let (fd, code) = options.acceptor(listener.fd)
        guard fd >= 0 else {
            if code == EINTR { return true }
            if code != EAGAIN { backOff(source) }
            return false
        }
        // A descriptor that cannot be configured is closed by its handle and skipped. A peer
        // that already wrote and closed (fire-and-forget hooks) is still read.
        if let handle = try? SocketHandle.adopt(
            fd, call: "accept", receiveTimeout: options.idleTimeout, toleratesClosedPeer: true
        ) {
            admit(handle)
        }
        return true
    }

    private func backOff(_ source: any DispatchSourceRead) {
        source.suspend()
        let (seconds, attoseconds) = options.acceptBackoff.components
        let nanoseconds = Int(seconds) * 1_000_000_000 + Int(attoseconds / 1_000_000_000)
        queue.asyncAfter(deadline: .now() + .nanoseconds(nanoseconds)) { source.resume() }
    }

    private func admit(_ handle: SocketHandle) {
        let id = ObjectIdentifier(handle)
        let admitted = options.peerCheck(handle.fd) && state.withLock { state in
            guard state.connections.count < options.maxConnections else { return false }
            state.connections[id] = handle
            return true
        }
        guard admitted else {
            handle.shutdown()
            return
        }
        let connection = LineConnection(handle: handle)
        Task { [self] in
            await handler(connection)
            await connection.close()
            state.withLock { _ = $0.connections.removeValue(forKey: id) }
        }
    }

    /// Uses the socket's directory only if it is a real directory owned by us with mode 0700.
    /// A missing directory is created 0700; an existing one is never modified.
    static func prepareDirectory(for path: String) throws(SocketError) {
        let directory = (path as NSString).deletingLastPathComponent
        var info = stat()
        if lstat(directory, &info) != 0 {
            do {
                try FileManager.default.createDirectory(
                    atPath: directory,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch {
                throw .insecureDirectory(directory)
            }
            // The umask may have narrowed the mode; this directory is ours, so set it exactly.
            try Posix.check(chmod(directory, 0o700), "chmod")
            try Posix.check(lstat(directory, &info), "lstat")
        }
        guard info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == getuid(),
              info.st_mode & 0o777 == 0o700
        else { throw .insecureDirectory(directory) }
    }

    /// Removes an old socket file only if it is our socket and nothing is listening on it.
    static func removeStaleSocket(at address: SocketAddress) throws(SocketError) {
        var info = stat()
        guard lstat(address.path, &info) == 0 else { return }
        guard info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == getuid() else { throw .pathOccupied(address.path) }
        try checkStaleProbe(probe(address))
        try Posix.check(Darwin.unlink(address.path), "unlink")
    }

    /// `errno` from connecting to `address`, or 0 when something accepted the connection.
    private static func probe(_ address: SocketAddress) throws(SocketError) -> Int32 {
        let handle = try SocketHandle.adopt(socket(AF_UNIX, SOCK_STREAM, 0), call: "socket")
        return address.withSockaddr { pointer, length in
            Darwin.connect(handle.fd, pointer, length) == 0 ? 0 : errno
        }
    }

    /// Only "nobody listens" (`ECONNREFUSED`) or "already gone" (`ENOENT`) allow removal.
    static func checkStaleProbe(_ code: Int32) throws(SocketError) {
        guard code != 0 else { throw .alreadyRunning }
        guard code == ECONNREFUSED || code == ENOENT else { throw .system(call: "connect", code: code) }
    }

    private static func unlink(_ path: String, ifStill identity: FileIdentity) {
        var info = stat()
        guard lstat(path, &info) == 0, FileIdentity(info) == identity else { return }
        Darwin.unlink(path)
    }

    /// A bound, listening socket at `address`, mode 0600, and the identity of its file. Its
    /// parent directory is 0700, so no other user can reach the socket before `chmod`.
    static func bindListener(_ address: SocketAddress) throws(SocketError) -> (handle: SocketHandle, identity: FileIdentity) {
        let listener = try SocketHandle.adopt(socket(AF_UNIX, SOCK_STREAM, 0), call: "socket")
        try address.withSockaddr { (pointer, length) throws(SocketError) in
            _ = try Posix.check(Darwin.bind(listener.fd, pointer, length), "bind")
        }
        try Posix.check(chmod(address.path, 0o600), "chmod")
        var info = stat()
        try Posix.check(lstat(address.path, &info), "lstat")
        try Posix.check(Darwin.listen(listener.fd, backlog), "listen")
        return (listener, FileIdentity(info))
    }
}
