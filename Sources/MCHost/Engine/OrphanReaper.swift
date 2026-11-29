import Darwin
import Foundation

/// Kills the agents a host left behind when it died: processes recorded for its sessions
/// that still run (spec §6.3, R7).
///
/// A recorded process is killed only when everything still matches what was recorded: the
/// pid runs, started at the recorded time, runs the recorded executable and leads (or
/// belongs to) the recorded process group. A pid that was reused by another program fails
/// at least the start time. The whole group is killed, so the agent's own children go too.
///
/// Two cases are left running, as they would be after a terminal closed:
/// - a descendant that made its own session (`setsid`): it is in another group;
/// - the members of a group whose leader (the agent) is gone: with no leader the pid
///   cannot be checked, and the group's number alone identifies nothing.
public enum OrphanReaper {
    /// How processes are read and killed: the system's in the app, tables in tests.
    public struct Probe: Sendable {
        /// When the process started, or `nil` when no such process runs.
        public var startTime: @Sendable (Int32) -> Date?
        /// The path of the program the process runs.
        public var executable: @Sendable (Int32) -> String?
        public var pgid: @Sendable (Int32) -> Int32?
        /// Sends a signal to a whole process group.
        public var killGroup: @Sendable (_ pgid: Int32, _ signal: Int32) -> Void

        public init(
            startTime: @escaping @Sendable (Int32) -> Date?, executable: @escaping @Sendable (Int32) -> String?,
            pgid: @escaping @Sendable (Int32) -> Int32?, killGroup: @escaping @Sendable (_ pgid: Int32, _ signal: Int32) -> Void
        ) {
            self.startTime = startTime
            self.executable = executable
            self.pgid = pgid
            self.killGroup = killGroup
        }
    }

    static let microsecondsPerSecond: Double = 1_000_000
    /// Start times are compared in whole microseconds, which is what the kernel reports.
    /// A date outside what fits is never equal to anything.
    static let maxSeconds: Double = 100_000_000_000

    /// The ids of the sessions whose recorded process was killed.
    @discardableResult
    static func reap(
        _ recorded: [(sessionId: String, identity: ProcessIdentity, executable: String)], probe: Probe,
        log: @Sendable (String) -> Void
    ) -> [String] {
        var killed: [String] = []
        for entry in recorded where matches(entry.identity, executable: entry.executable, probe: probe) {
            probe.killGroup(entry.identity.pgid, SIGKILL)
            killed.append(entry.sessionId)
            log("host: killed the orphaned agent of session \(entry.sessionId) (process group \(entry.identity.pgid))")
        }
        return killed
    }

    /// The agents that dead brokers left running (`BrokerScan.dead`'s `agentAlive`): each
    /// group is killed only when its leader still is the process the broker's `meta.json`
    /// named, checked once more at this moment (`matches(_:probe:)`). The program is not
    /// compared: the broker recorded the path it started, which the kernel may name
    /// otherwise (a script, a link). Returns the ids of the sessions whose agent was killed.
    @discardableResult
    static func reapAgents(
        _ found: [(sessionId: String, identity: ProcessIdentity)], probe: Probe, log: @Sendable (String) -> Void
    ) -> [String] {
        var killed: [String] = []
        for entry in found where matches(entry.identity, probe: probe) {
            probe.killGroup(entry.identity.pgid, SIGKILL)
            killed.append(entry.sessionId)
            log("host: killed the agent a dead broker left for session \(entry.sessionId) (process group \(entry.identity.pgid))")
        }
        return killed
    }

    /// Every field agrees with the live process (`matches(_:probe:)`), and so does its program.
    static func matches(_ identity: ProcessIdentity, executable: String, probe: Probe) -> Bool {
        guard !executable.isEmpty, matches(identity, probe: probe) else { return false }
        return probe.executable(identity.pid) == executable
    }

    /// Pid, group and start time agree with the live process, and the process leads its own
    /// group, as every agent the host or a broker spawns does: a group the agent merely
    /// belongs to is somebody else's. A pid or group of 0 or 1 names the caller's own group
    /// or `launchd`'s, and the host's own group is never a target either.
    static func matches(_ identity: ProcessIdentity, probe: Probe) -> Bool {
        guard identity.pid > 1, identity.pgid == identity.pid, identity.pgid != getpgrp(),
              let recorded = microseconds(identity.startedAt),
              let started = probe.startTime(identity.pid).flatMap(microseconds), started == recorded
        else { return false }
        return probe.pgid(identity.pid) == identity.pgid
    }

    /// `date` in whole microseconds since 1970; `nil` when it is not a time a process can
    /// have started at (not finite, negative or absurdly far).
    static func microseconds(_ date: Date) -> Int64? {
        let seconds = date.timeIntervalSince1970
        guard seconds.isFinite, seconds >= 0, seconds < maxSeconds else { return nil }
        return Int64((seconds * microsecondsPerSecond).rounded())
    }
}

extension OrphanReaper.Probe {
    /// Finds no process and kills nothing.
    public static let none = OrphanReaper.Probe(startTime: { _ in nil }, executable: { _ in nil }, pgid: { _ in nil }, killGroup: { _, _ in })

    /// The system's processes. The start time is read the way `SubprocessTransport` reads
    /// it when it records an identity, so the two compare equal for the same process.
    public static let live = OrphanReaper.Probe(
        startTime: { Spawn.startTime(of: $0) },
        executable: { pid in
            var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
            let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
            return length > 0 ? String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self) : nil
        },
        pgid: { pid in
            let group = getpgid(pid)
            return group > 0 ? group : nil
        },
        killGroup: { group, signal in
            // Never from a test that did not opt in (`RealProcesses`).
            guard group > 1, !RealProcesses.refused else { return }
            _ = killpg(group, signal)
        })
}
