import Darwin
import Dispatch
import Foundation
import MCProtocol
import Synchronization

/// Connects to a `UnixSocketServer`.
public enum UnixSocketClient {
    /// Connects to the socket at `path`. Throws unless the listening process runs as this user.
    /// With a `sendTimeout`, a write that makes no progress for that long throws
    /// `SocketError.timedOut`.
    public static func connect(path: String, sendTimeout: Duration? = nil) async throws -> LineConnection {
        try connect(path: path, sendTimeout: sendTimeout, peerCheck: PeerCredentials.isSameUser)
    }

    static func connect(
        path: String,
        sendTimeout: Duration?,
        peerCheck: (Int32) -> Bool
    ) throws -> LineConnection {
        let address = try SocketAddress(path: path)
        let handle = try SocketHandle.adopt(
            socket(AF_UNIX, SOCK_STREAM, 0), call: "socket", sendTimeout: sendTimeout)
        try address.withSockaddr { address, length in
            _ = try Posix.check(Darwin.connect(handle.fd, address, length), "connect")
        }
        guard peerCheck(handle.fd) else { throw SocketError.peerRejected }
        return LineConnection(handle: handle)
    }
}

/// A JSON-lines connection over a Unix socket.
///
/// Lines are capped at `LineCodec.maxLineBytes` including the newline. A longer incoming line
/// throws `LineCodecError.tooLarge`; at most one cap plus one read chunk is ever buffered.
/// Any read error (including a receive timeout, `SocketError.timedOut`) closes the connection.
/// Use one reader at a time; writes may come from any task.
public actor LineConnection {
    static let readChunkBytes = 65_536

    private let handle: SocketHandle
    private var buffer = Data()

    init(handle: SocketHandle) {
        self.handle = handle
    }

    /// The executable of the process on the other end, as the kernel knows it now
    /// (`LOCAL_PEERPID`, then `proc_pidpath`); `nil` when that process is gone.
    public nonisolated var peerExecutable: String? {
        PeerCredentials.pid(of: handle.fd).flatMap(ProcessIdentity.executable)
    }

    /// The next line without its newline, or `nil` at end of stream or after `close()`.
    /// An unterminated tail at end of stream is discarded.
    public func readLine() async throws -> Data? {
        var outcome: Result<Data?, any Error>?
        while outcome == nil, !handle.isShutdown {
            outcome = await advance()
        }
        return try (outcome ?? .success(nil)).get()
    }

    /// One step of `readLine`: a complete line, end of stream (`.success(nil)`), a failure
    /// (after which the connection is closed), or `nil` once one more chunk is buffered.
    private func advance() async -> Result<Data?, any Error>? {
        do {
            if let split = try LineSplitter.next(in: buffer) {
                buffer = split.rest
                return .success(split.line)
            }
            let chunk = try await handle.readChunk(maxBytes: Self.readChunkBytes)
            guard !chunk.isEmpty else { return .success(nil) }
            buffer.append(chunk)
            return nil
        } catch {
            close()
            return .failure(error)
        }
    }

    /// Writes `data` in full. Throws `LineCodecError.tooLarge` above the line cap.
    public func write(_ data: Data) async throws {
        guard !handle.isShutdown else { throw SocketError.closed }
        guard data.count <= LineCodec.maxLineBytes else { throw LineCodecError.tooLarge }
        try await handle.writeAll(data)
    }

    /// From the next read on, a read that gets nothing for `duration` fails with
    /// `SocketError.timedOut` and closes the connection. A socket that refuses the option
    /// (its peer already closed) fails its next read anyway.
    public func setReceiveTimeout(_ duration: Duration) {
        try? handle.setTimeout(SO_RCVTIMEO, duration, toleratesClosedPeer: true)
    }

    /// From the next write on, a write that makes no progress for `duration` fails with
    /// `SocketError.timedOut`. For a peer that may stop reading without closing.
    public func setSendTimeout(_ duration: Duration) {
        try? handle.setTimeout(SO_SNDTIMEO, duration, toleratesClosedPeer: true)
    }

    /// Half-closes the socket: the peer reads end of stream after what was written, and
    /// this side can still read until the peer closes.
    public func finishWriting() {
        handle.shutdownWrite()
    }

    /// Shuts the socket down in both directions, waking any pending read or write.
    /// The descriptor itself is closed once no operation can still use it.
    public func close() {
        handle.shutdown()
    }
}

/// Finds the first complete line in a buffer while enforcing the line cap.
enum LineSplitter {
    struct Split: Equatable {
        let line: Data
        let rest: Data
    }

    private static let newline = UInt8(ascii: "\n")

    /// The first line (without its newline) and the bytes after it, or `nil` when no line is
    /// complete yet. Throws `.tooLarge` once the line, newline included, cannot fit the cap.
    static func next(in buffer: Data, maxLineBytes: Int = LineCodec.maxLineBytes) throws(LineCodecError) -> Split? {
        guard let newlineIndex = buffer.firstIndex(of: newline) else {
            guard buffer.count < maxLineBytes else { throw .tooLarge }
            return nil
        }
        let lineEnd = buffer.index(after: newlineIndex)
        guard buffer.distance(from: buffer.startIndex, to: lineEnd) <= maxLineBytes else { throw .tooLarge }
        return Split(line: Data(buffer[buffer.startIndex..<newlineIndex]), rest: Data(buffer[lineEnd...]))
    }
}

/// Owns one socket descriptor. Blocking I/O runs on private serial queues, so the
/// cooperative thread pool never blocks. `close(2)` happens in `deinit`, after every
/// queued operation has released the handle, so the descriptor number is never reused
/// under an in-flight call.
final class SocketHandle: Sendable {
    let fd: Int32
    private let isShut = Mutex(false)
    private let readQueue = DispatchQueue(label: "MCSocket.read")
    private let writeQueue = DispatchQueue(label: "MCSocket.write")

    init(fd: Int32) {
        self.fd = fd
    }

    deinit {
        Darwin.close(fd)
    }

    /// Wraps a freshly created descriptor: close-on-exec, no SIGPIPE, blocking, and the
    /// optional `SO_RCVTIMEO` / `SO_SNDTIMEO`. A failed `fd` throws with `errno`; a
    /// configuration failure throws and the handle closes the descriptor.
    ///
    /// `toleratesClosedPeer` is for accepted sockets: a peer that wrote its line and closed
    /// before we got here makes `setsockopt` fail with `EINVAL` (or `ECONNRESET`), yet what
    /// it sent is still buffered and must be read. Those two errors are then ignored.
    static func adopt(
        _ fd: Int32,
        call: String,
        receiveTimeout: Duration? = nil,
        sendTimeout: Duration? = nil,
        toleratesClosedPeer: Bool = false
    ) throws(SocketError) -> SocketHandle {
        let handle = SocketHandle(fd: try Posix.check(fd, call))
        try Posix.check(fcntl(fd, F_SETFD, FD_CLOEXEC), "fcntl")
        var one: Int32 = 1
        try handle.checkOption(
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)),
            toleratesClosedPeer: toleratesClosedPeer
        )
        try handle.setNonBlocking(false)
        if let receiveTimeout {
            try handle.setTimeout(SO_RCVTIMEO, receiveTimeout, toleratesClosedPeer: toleratesClosedPeer)
        }
        if let sendTimeout {
            try handle.setTimeout(SO_SNDTIMEO, sendTimeout, toleratesClosedPeer: toleratesClosedPeer)
        }
        return handle
    }

    /// The `setsockopt` errors a socket whose peer already closed reports.
    static func isClosedPeer(_ code: Int32) -> Bool {
        code == EINVAL || code == ECONNRESET
    }

    func checkOption(_ result: Int32, toleratesClosedPeer: Bool) throws(SocketError) {
        let code = errno
        if result < 0, !(toleratesClosedPeer && Self.isClosedPeer(code)) {
            throw .system(call: "setsockopt", code: code)
        }
    }

    func setNonBlocking(_ enabled: Bool) throws(SocketError) {
        let flags = try Posix.check(fcntl(fd, F_GETFL), "fcntl")
        try Posix.check(fcntl(fd, F_SETFL, enabled ? flags | O_NONBLOCK : flags & ~O_NONBLOCK), "fcntl")
    }

    func setTimeout(_ option: Int32, _ duration: Duration, toleratesClosedPeer: Bool) throws(SocketError) {
        var value = SocketIO.timeval(duration)
        try checkOption(
            setsockopt(fd, SOL_SOCKET, option, &value, socklen_t(MemoryLayout<timeval>.size)),
            toleratesClosedPeer: toleratesClosedPeer
        )
    }

    var isShutdown: Bool {
        isShut.withLock { $0 }
    }

    /// Shuts both directions down once; later calls do nothing.
    func shutdown() {
        let first = isShut.withLock { shut in
            defer { shut = true }
            return !shut
        }
        if first {
            Darwin.shutdown(fd, SHUT_RDWR)
        }
    }

    /// Shuts the sending direction down; reading is unaffected.
    func shutdownWrite() {
        Darwin.shutdown(fd, SHUT_WR)
    }

    /// Up to `maxBytes` bytes; empty at end of stream.
    func readChunk(maxBytes: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            readQueue.async {
                continuation.resume(with: self.blockingRead(maxBytes: maxBytes))
            }
        }
    }

    func writeAll(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            writeQueue.async {
                if let error = self.blockingWrite(data) {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func blockingRead(maxBytes: Int) -> Result<Data, SocketError> {
        var bytes = [UInt8](repeating: 0, count: maxBytes)
        let (count, code) = bytes.withUnsafeMutableBytes { raw in
            SocketIO.retryingInterrupts { Darwin.read(fd, raw.baseAddress, maxBytes) }
        }
        guard count >= 0 else { return .failure(SocketIO.error(call: "read", code: code)) }
        return .success(Data(bytes[0..<count]))
    }

    private func blockingWrite(_ data: Data) -> SocketError? {
        data.withUnsafeBytes { raw in
            SocketIO.writeAll(count: raw.count) { offset, remaining in
                Darwin.write(fd, raw.baseAddress! + offset, remaining)
            }
        }
    }
}
