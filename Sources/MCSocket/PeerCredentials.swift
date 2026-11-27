import Darwin

/// Who is on the other end of a connected Unix socket.
enum PeerCredentials {
    /// The effective uid of the peer, or `nil` when `getpeereid` fails.
    static func uid(of fd: Int32) -> uid_t? {
        var uid = uid_t()
        var gid = gid_t()
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        return uid
    }

    /// True only when the peer runs as the same user as this process.
    @Sendable static func isSameUser(_ fd: Int32) -> Bool {
        uid(of: fd) == getuid()
    }
}

/// Turns POSIX `-1 + errno` results into thrown errors.
enum Posix {
    /// Returns `result` when it is non-negative, otherwise throws with the current `errno`.
    @discardableResult
    static func check(_ result: Int32, _ call: String) throws(SocketError) -> Int32 {
        guard result >= 0 else { throw .system(call: call, code: errno) }
        return result
    }
}

/// Blocking read/write helpers, separated from the syscalls so every path is testable.
enum SocketIO {
    /// Runs `operation` until it does not fail with `EINTR`. Returns its result and the
    /// `errno` captured right after it.
    static func retryingInterrupts(_ operation: () -> Int) -> (result: Int, code: Int32) {
        var result: Int
        var code: Int32
        repeat {
            result = operation()
            code = errno
        } while result < 0 && code == EINTR
        return (result, code)
    }

    /// Writes `count` bytes through `write(offset, remaining)`, which returns the bytes written
    /// or -1 with `errno`. Returns `nil` on success.
    static func writeAll(count: Int, _ write: (_ offset: Int, _ remaining: Int) -> Int) -> SocketError? {
        var offset = 0
        while offset < count {
            let (written, code) = retryingInterrupts { write(offset, count - offset) }
            guard written != 0 else { return .writeStalled }
            guard written > 0 else { return error(call: "write", code: code) }
            offset += written
        }
        return nil
    }

    /// `EAGAIN` from a blocking socket means `SO_RCVTIMEO` / `SO_SNDTIMEO` expired.
    static func error(call: String, code: Int32) -> SocketError {
        code == EAGAIN ? .timedOut : .system(call: call, code: code)
    }

    static func timeval(_ duration: Duration) -> Darwin.timeval {
        let (seconds, attoseconds) = duration.components
        return Darwin.timeval(tv_sec: Int(seconds), tv_usec: Int32(attoseconds / 1_000_000_000_000))
    }
}
