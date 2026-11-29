import Foundation

/// Port forwards a crashed app left behind.
///
/// Each `ssh -L` forward is its own process (`PortForwardCommand`). When the app quits it
/// stops them, but after a crash or a kill they live on with launchd as their parent, and
/// keep their local ports bound. At launch they are found and asked to exit.
///
/// A process is one of ours only when all of this holds: it belongs to this user (`ps -x`),
/// its parent is launchd (no running app owns it), and its command line is the exact shape
/// `PortForwardCommand` writes: the ssh executable, `-N`, its own connection, the
/// forward-only options and one `-L` between two loopback addresses. Anyone's hand-typed
/// ssh, and the forwards of an app that is still running, are left alone.
public enum OrphanedForwards {
    public static let ps = URL(fileURLWithPath: "/bin/ps")
    public static let psArguments = ["-x", "-o", "pid=,ppid=,command="]
    /// launchd, the parent of every orphan.
    static let orphanParent: pid_t = 1

    /// How a forward's command line starts, and the options right before its `-L`.
    static let prefix = ([PortForwardCommand.executable.path, "-N"] + PortForwardCommand.ownConnection)
        .joined(separator: " ") + " "
    static let marker = " " + (PortForwardCommand.forwardOnly + ["-L", "127.0.0.1:"]).joined(separator: " ")

    /// The Studio's side of a forward (`ListenAddress.forwardTarget`): only ever its loopback.
    static let loopbackTargets: Set<String> = ["127.0.0.1", "[::1]"]

    /// The pids of the orphaned forwards in a `ps -x -o pid=,ppid=,command=` listing.
    static func orphans(in listing: String) -> [pid_t] {
        listing.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = pid_t(fields[0]), let parent = pid_t(fields[1]),
                  pid > 1, parent == orphanParent, isForward(String(fields[2]))
            else { return nil }
            return pid
        }
    }

    static func isForward(_ command: String) -> Bool {
        guard command.hasPrefix(prefix), let options = command.range(of: marker) else { return false }
        // `-L 127.0.0.1:<local>:<loopback>:<remote> -- <host>`, and nothing else after it.
        let rest = command[options.upperBound...].split(separator: " ")
        guard rest.count == 3, rest[1] == "--",
              let afterLocal = rest[0].firstIndex(of: ":"), let beforeRemote = rest[0].lastIndex(of: ":"),
              afterLocal < beforeRemote
        else { return false }
        let target = rest[0][rest[0].index(after: afterLocal)..<beforeRemote]
        return Int(rest[0][..<afterLocal]) != nil && Int(rest[0][rest[0].index(after: beforeRemote)...]) != nil
            && loopbackTargets.contains(String(target))
    }

    /// Asks every orphaned forward in a `ps` listing to exit, through `terminate`. Returns
    /// how many there were. A nil listing could not be read: nothing is touched. The app
    /// passes the real listing and the real signal (`Sources/Octopod/OctopodApp.swift`);
    /// nothing here runs `ps` or signals a process.
    @discardableResult
    public static func sweep(listing: String?, terminate: (pid_t) -> Void) -> Int {
        let found = listing.map(orphans(in:)) ?? []
        for pid in found {
            terminate(pid)
        }
        return found.count
    }
}
