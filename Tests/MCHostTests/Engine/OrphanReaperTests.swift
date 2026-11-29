import Foundation
import Testing
@testable import MCHost

private let t0 = Date(timeIntervalSince1970: 1_800_000_000.123456)

private func id(pid: Int32, pgid: Int32, started: Date) -> ProcessIdentity {
    ProcessIdentity(pid: pid, pgid: pgid, startedAt: started)
}

private func probe(
    startTimes: [Int32: Date], executables: [Int32: String], pgids: [Int32: Int32], kills: KillLog = KillLog()
) -> OrphanReaper.Probe {
    OrphanReaper.Probe(
        startTime: { startTimes[$0] }, executable: { executables[$0] }, pgid: { pgids[$0] },
        killGroup: { group, signal in kills.add(group, signal) })
}

@Suite struct OrphanReaperTests {
    @Test func orphansAreKilledOnlyWhenEverythingMatches() {
        let kills = KillLog()
        let killed = OrphanReaper.reap(
            [("a", id(pid: 10, pgid: 10, started: t0), "/bin/claude"), ("b", id(pid: 11, pgid: 11, started: t0), "/bin/claude")],
            probe: probe(
                startTimes: [10: t0, 11: t0 + 60], executables: [10: "/bin/claude", 11: "/bin/claude"], pgids: [10: 10, 11: 11],
                kills: kills),
            log: { _ in })
        #expect(killed == ["a"])                    // b's start time differs: a reused pid
        #expect(kills.all == ["10:\(SIGKILL)"])
    }

    @Test(arguments: [
        // Another program runs under the pid, or the pid leads another group now.
        ("/bin/other", Int32(20), t0, Int32(20)),
        ("/bin/claude", 21, t0, 20),
        // One microsecond apart is another process; the pid is gone.
        ("/bin/claude", 20, t0 + 0.000_001, 20),
        ("/bin/claude", 20, t0, 99),
    ])
    func anyFieldThatDiffersSparesTheProcess(executable: String, group: Int32, started: Date, probed: Int32) {
        let live = probe(startTimes: [probed: started], executables: [20: executable], pgids: [20: group])
        #expect(!OrphanReaper.matches(id(pid: 20, pgid: 20, started: t0), executable: "/bin/claude", probe: live))
    }

    @Test func aStartTimeIsComparedInWholeMicroseconds() {
        // The same microsecond, written with different rounding, is the same process.
        let live = probe(startTimes: [20: t0 + 0.000_000_1], executables: [20: "/bin/claude"], pgids: [20: 20])
        #expect(OrphanReaper.matches(id(pid: 20, pgid: 20, started: t0), executable: "/bin/claude", probe: live))
        #expect(OrphanReaper.microseconds(t0) == 1_800_000_000_123_456)
        // A time no process started at never equals anything, itself included.
        for odd in [Date(timeIntervalSince1970: .nan), Date(timeIntervalSince1970: .infinity), Date(timeIntervalSince1970: -1),
                    Date(timeIntervalSince1970: 1e300)] {
            #expect(OrphanReaper.microseconds(odd) == nil)
            let same = probe(startTimes: [20: odd], executables: [20: "/bin/claude"], pgids: [20: 20])
            #expect(!OrphanReaper.matches(id(pid: 20, pgid: 20, started: odd), executable: "/bin/claude", probe: same))
        }
    }

    @Test func theHostsOwnGroupLaunchdAndANamelessProgramAreNeverTargets() {
        let own = getpgrp()
        let everything = OrphanReaper.Probe(
            startTime: { _ in t0 }, executable: { _ in "/bin/claude" }, pgid: { $0 == 30 ? own : $0 }, killGroup: { _, _ in })
        #expect(!OrphanReaper.matches(id(pid: 30, pgid: own, started: t0), executable: "/bin/claude", probe: everything))
        #expect(!OrphanReaper.matches(id(pid: 1, pgid: 31, started: t0), executable: "/bin/claude", probe: everything))
        #expect(!OrphanReaper.matches(id(pid: 31, pgid: 1, started: t0), executable: "/bin/claude", probe: everything))
        #expect(!OrphanReaper.matches(id(pid: 31, pgid: 0, started: t0), executable: "/bin/claude", probe: everything))
        // An agent leads its own group. A process that only belongs to a group is not one of ours,
        // even when the kernel agrees with every recorded field.
        let member = OrphanReaper.Probe(
            startTime: { _ in t0 }, executable: { _ in "/bin/claude" }, pgid: { _ in 32 }, killGroup: { _, _ in })
        #expect(!OrphanReaper.matches(id(pid: 31, pgid: 32, started: t0), executable: "/bin/claude", probe: member))
        #expect(!OrphanReaper.matches(id(pid: 31, pgid: 31, started: t0), executable: "", probe: everything))
        #expect(OrphanReaper.matches(id(pid: 31, pgid: 31, started: t0), executable: "/bin/claude", probe: everything))
    }

    @Test func theProbeThatFindsNothingKillsNothing() {
        let none = OrphanReaper.Probe.none
        #expect(none.startTime(10) == nil)
        #expect(none.executable(10) == nil)
        #expect(none.pgid(10) == nil)
        none.killGroup(10, SIGKILL)
        #expect(OrphanReaper.reap([("a", id(pid: 10, pgid: 10, started: t0), "/bin/claude")], probe: none, log: { _ in }) == [])
    }

    /// The system probe against a child of this test: a `/bin/sleep` in its own process group.
    @Test(.realProcesses) func theSystemProbeReadsAndKillsARealChildByItsGroup() async throws {
        let directory = URL(fileURLWithPath: realTemporaryDirectory())
        let transport = SubprocessTransport(TransportSpec(
            executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["300"], environment: [:], workingDirectory: directory))
        let stream = try transport.start()
        let identity = try #require(await transport.identity())
        let live = OrphanReaper.Probe.live
        // Read the same way the transport recorded it, so the two compare equal.
        #expect(live.startTime(identity.pid).flatMap(OrphanReaper.microseconds) == OrphanReaper.microseconds(identity.startedAt))
        #expect(live.pgid(identity.pid) == identity.pgid)
        let program = try #require(live.executable(identity.pid))
        #expect(program.hasSuffix("/sleep"))
        // Group 1 is launchd's: asking for it does nothing at all.
        live.killGroup(1, SIGKILL)
        let logged = DriveLog()
        #expect(OrphanReaper.reap([("s", identity, program)], probe: live, log: logged.sink) == ["s"])
        #expect(logged.contains("killed the orphaned agent of session s"))
        var exit: AgentExit?
        for await event in stream {
            if case .exited(let reported) = event { exit = reported }
        }
        #expect(exit?.signal == SIGKILL)
        // A pid nobody has: nothing to read.
        #expect(live.startTime(4_190_000) == nil)
        #expect(live.executable(4_190_000) == nil)
        #expect(live.pgid(4_190_000) == nil)
        _ = await transport.stop(grace: .zero)
    }
}
