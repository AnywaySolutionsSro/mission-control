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
