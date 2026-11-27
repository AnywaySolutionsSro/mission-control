import Darwin
import Dispatch
import Foundation
import MCProtocol
import Synchronization

/// Connects to a `UnixSocketServer`.
public enum UnixSocketClient {
    /// Connects to the socket at `path`. Throws unless the listening process runs as this user.
    public static func connect(path: String) async throws -> LineConnection {
        try connect(path: path, peerCheck: PeerCredentials.isSameUser)
    }

    static func connect(path: String, peerCheck: (Int32) -> Bool) throws -> LineConnection {
        let address = try SocketAddress(path: path)
        let handle = try SocketHandle.adopt(socket(AF_UNIX, SOCK_STREAM, 0), call: "socket")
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
/// closes the connection and throws `LineCodecError.tooLarge`; at most one cap plus one read
/// chunk is ever buffered. Use one reader at a time; writes may come from any task.
public actor LineConnection {
    static let readChunkBytes = 65_536

    private let handle: SocketHandle
    private var buffer = Data()

    init(handle: SocketHandle) {
        self.handle = handle
    }

    /// The next line without its newline, or `nil` at end of stream or after `close()`.
    /// An unterminated tail at end of stream is discarded.
    public func readLine() async throws -> Data? {
        while !handle.isShutdown {
            let split: LineSplitter.Split?
            do {
                split = try LineSplitter.next(in: buffer)
            } catch {
                close()
                throw error
            }
            if let split {
                buffer = split.rest
                return split.line
            }
            let chunk = try await handle.readChunk(maxBytes: Self.readChunkBytes)
            guard !chunk.isEmpty else { return nil }
            buffer.append(chunk)
        }
        return nil
    }

    /// Writes `data` in full. Throws `LineCodecError.tooLarge` above the line cap.
    public func write(_ data: Data) async throws {
        guard !handle.isShutdown else { throw SocketError.closed }
        guard data.count <= LineCodec.maxLineBytes else { throw LineCodecError.tooLarge }
        try await handle.writeAll(data)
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

    /// Wraps a freshly created descriptor: close-on-exec, no SIGPIPE, blocking.
    /// A failed `fd` throws with `errno`; a configuration failure closes it.
    static func adopt(_ fd: Int32, call: String) throws(SocketError) -> SocketHandle {
        let handle = SocketHandle(fd: try Posix.check(fd, call))
        try Posix.check(fcntl(fd, F_SETFD, FD_CLOEXEC), "fcntl")
        var one: Int32 = 1
        try Posix.check(
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)),
            "setsockopt"
        )
        try handle.setNonBlocking(false)
        return handle
    }

    func setNonBlocking(_ enabled: Bool) throws(SocketError) {
        let flags = try Posix.check(fcntl(fd, F_GETFL), "fcntl")
        try Posix.check(fcntl(fd, F_SETFL, enabled ? flags | O_NONBLOCK : flags & ~O_NONBLOCK), "fcntl")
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
                continuation.resume(with: self.blockingWrite(data))
            }
        }
    }

    private func blockingRead(maxBytes: Int) -> Result<Data, SocketError> {
        var bytes = [UInt8](repeating: 0, count: maxBytes)
        let (count, code) = bytes.withUnsafeMutableBytes { raw in
            let count = Darwin.read(fd, raw.baseAddress, maxBytes)
            return (count, errno)
        }
        guard count >= 0 else { return .failure(.system(call: "read", code: code)) }
        return .success(Data(bytes[0..<count]))
    }

    private func blockingWrite(_ data: Data) -> Result<Void, SocketError> {
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                guard written > 0 else { return .failure(.system(call: "write", code: errno)) }
                offset += written
            }
            return .success(())
        }
    }
}
