import Darwin
import Foundation

/// Copies bytes between the ssh channel (stdin and stdout) and the host's control socket.
/// It reads no file, starts no process and interprets nothing it carries.
public enum RelayBridge {
    static let bufferSize = 64 * 1024

    /// A connected stream socket at `path`, or nil. A path too long for `sockaddr_un` fails.
    public static func connect(path: String) -> Int32? {
        var address = sockaddr_un()
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        let bytes = Array(path.utf8)
        guard bytes.count < capacity else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        // `mc-relay` replaces itself with tmux in attach mode: no socket may pass through an exec.
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        var on: Int32 = 1
        // A host that went away must end the relay with an error, not kill it with SIGPIPE.
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    /// Writes all of `bytes`; false when the descriptor refuses.
    static func writeAll(_ fd: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let written = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
            guard written > 0 else { return false }
            offset += written
        }
        return true
    }

    static func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { writeAll(fd, $0) }
    }

    /// Pumps `input` → `socket` and `socket` → `output` until either side ends. True when
    /// one side closed cleanly, false on a read, write or poll error.
    public static func pump(
        input: Int32,
        output: Int32,
        socket: Int32,
        wait: (UnsafeMutablePointer<pollfd>, nfds_t, Int32) -> Int32 = { poll($0, $1, $2) }
    ) -> Bool {
        var fds = [pollfd(fd: input, events: Int16(POLLIN), revents: 0), pollfd(fd: socket, events: Int16(POLLIN), revents: 0)]
        let targets = [socket, output]
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 1)
        defer { buffer.deallocate() }
        while wait(&fds, nfds_t(fds.count), -1) > 0 {
            for index in fds.indices where fds[index].revents != 0 {
                let count = read(fds[index].fd, buffer.baseAddress, bufferSize)
                guard count > 0 else { return count == 0 }
                guard writeAll(targets[index], UnsafeRawBufferPointer(rebasing: buffer[..<count])) else { return false }
            }
        }
        return false
    }
}
