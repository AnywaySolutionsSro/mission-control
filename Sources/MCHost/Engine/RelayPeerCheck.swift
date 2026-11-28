import Darwin
import Foundation
import MCSocket

/// Which connections on the control socket may announce a device (`relayHello`).
///
/// The socket is open to every process of this user, so a first line alone proves nothing:
/// a session's agent could write one with `nc -U` to register an address and key ahead of
/// time (so a later real connection from there raises no "new device" alert), or to flood
/// alerts. The line is honoured only when the kernel says the process that connected is
/// running the host's own copy of `mc-relay`.
///
/// This holds against any process that is not the relay. A process that can start the real
/// `mc-relay` with an environment of its choosing runs as this user already; that boundary
/// is the operating system's, not this check's (SECURITY.md).
public struct RelayPeerCheck: Sendable {
    let admits: @Sendable (LineConnection) -> Bool

    /// Only a peer whose executable is the file at `relay` (the same file, not just the
    /// same name: compared by device and inode).
    public static func executable(at relay: URL) -> RelayPeerCheck {
        RelayPeerCheck { connection in isSameFile(connection.peerExecutable, relay.path) }
    }

    /// No connection may announce a device.
    public static let nobody = RelayPeerCheck { _ in false }

    /// True when both paths name one existing regular file. Never for a peer that is gone
    /// (`first` nil).
    static func isSameFile(_ first: String?, _ second: String) -> Bool {
        var a = stat()
        var b = stat()
        guard let first, stat(first, &a) == 0, stat(second, &b) == 0, a.st_mode & S_IFMT == S_IFREG else { return false }
        return a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }
}
