import Darwin
import Foundation

/// A direct connection to a Unix socket, for when host and client run on one Mac.
public final class LocalSocketChannel: ByteChannel {
    private let core: DescriptorChannel

    /// Connects to the socket at `path`. Throws `ChannelError.invalidSocketPath` for a path
    /// that is empty, contains NUL or does not fit `sun_path`, `.system` if connecting fails,
    /// and `.peerRejected` unless the listening process runs as `expectedPeerUID` (by
    /// default this user), so a socket planted by another user is never trusted.
    public init(path: String, expectedPeerUID: uid_t = getuid()) throws {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty,
              !bytes.contains(0),
              bytes.count < MemoryLayout.size(ofValue: address.sun_path)
        else { throw ChannelError.invalidSocketPath }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

        let fd = try check(socket(AF_UNIX, SOCK_STREAM, 0))
        do {
            try check(fcntl(fd, F_SETFD, FD_CLOEXEC))
            _ = try withUnsafePointer(to: &address) {
                try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    try check(connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)))
                }
            }
            var peerUID: uid_t = 0
            var peerGID: gid_t = 0
            try check(getpeereid(fd, &peerUID, &peerGID))
            guard peerUID == expectedPeerUID else { throw ChannelError.peerRejected }
        } catch {
            Darwin.close(fd)
            throw error
        }
        core = DescriptorChannel(
            readFD: fd,
            writeFD: fd,
            interrupt: { _ = shutdown(fd, SHUT_RDWR) },
            release: { _ = Darwin.close(fd) }
        )
    }

    public func lines() -> AsyncThrowingStream<Data, any Error> {
        core.lines()
    }

    public var bytesReceived: Int64 { core.bytesReceived }

    public func write(_ data: Data) async throws {
        try await core.write(data)
    }

    public func close() async {
        core.close()
    }
}
