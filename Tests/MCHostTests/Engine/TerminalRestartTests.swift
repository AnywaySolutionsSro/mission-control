import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// ZF1 (Z0 M-5): what a terminal window ran is kept in the store, so a host that restarted
/// still waits for it before it gives the conversation back.
@Suite(.timeLimit(.minutes(1))) struct TerminalRestartTests {
    private static let agent = ProcessIdentity(pid: 4_242, pgid: 4_242, startedAt: TerminalHandoffTests.started)

    @Test func anOpenKeepsTheWindowsProcessesInTheStore() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        let session = try await t.started()
        t.tmux.set { $0.panes[session.name] = [4_242] }
        t.processes.run(4_242, startedAt: TerminalHandoffTests.started)
        #expect(await t.open(session.id) == [])
        #expect(try t.h.store.terminalProcesses(sessionId: session.id) == [Self.agent])
        t.processes.end(4_242)
        #expect(await t.comeBack(session.id) == [])
        #expect(try t.h.store.terminalProcesses(sessionId: session.id).isEmpty)
    }

    @Test func aTerminalsAgentIsKnownAfterARestart() async throws {
        let t = try await HandoffHarness()
        defer { t.h.cleanup() }
        // The host restarted: nothing is in memory, the store knows what the window ran.
        let session = try t.h.addSession(id: "before", status: .idle).with(drive: .terminal)
        try t.h.store.upsert(session)
        try t.h.store.saveTerminalProcesses([Self.agent], sessionId: session.id)
        t.processes.run(4_242, startedAt: TerminalHandoffTests.started)
        // Its window went; its agent did not, and outlives a kill.
        t.tmux.set { $0.windows = [] }
        t.processes.set { $0.survivesKill = true }
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: LaptopKey().raw))
        let required: [ServerMessage] = [.failure(HostError(.presenceRequired, message: PresenceGate.Refusal.missing.message))]
        #expect(await t.engine.handle(.returnFromTerminal(sessionId: session.id), client: laptop) == required)
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .terminal)
        // Once it is gone the tick gives the session back, and the store forgets it.
        t.processes.end(4_242)
        try await t.engine.reconcileSessions()
        #expect(t.drive(session.id) == .structured)
        #expect(try t.h.store.terminalProcesses(sessionId: session.id).isEmpty)
    }

    @Test func aStoreThatCannotKeepTheProcessesIsLoggedAndTheMemoryStillHasThem() async throws {
        let lines = DriveLog()
        let t = try await HandoffHarness(log: LogSink(write: lines.sink))
        defer { t.h.cleanup() }
        let session = try await t.started()
        t.tmux.set { $0.panes[session.name] = [4_242] }
        t.processes.run(4_242, startedAt: TerminalHandoffTests.started)
        try t.h.store.rawDatabase.execute("ALTER TABLE terminal_processes RENAME TO gone")
        #expect(await t.open(session.id) == [])
        #expect(lines.contains("storing the terminal processes of session \(session.id) failed"))
        #expect(await t.engine.terminalProcesses(of: session.id) == [Self.agent])
        // Unread from the store, what a window ran is not known: its agent counts as running,
        // and nothing is given back.
        #expect(await t.engine.terminalProcesses(of: "other") == nil)
        #expect(lines.contains("reading the terminal processes of session other failed"))
        t.processes.end(4_242)
        t.tmux.set { $0.windows = [] }
        await t.engine.forgetTerminalProcessesForTests(session.id)
        let laptop = ClientOutbox()
        laptop.setPresence(.remote(key: LaptopKey().raw))
        let required: [ServerMessage] = [.failure(HostError(.presenceRequired, message: PresenceGate.Refusal.missing.message))]
        #expect(await t.engine.handle(.returnFromTerminal(sessionId: session.id), client: laptop) == required)
        #expect(await t.comeBack(session.id) == returnError(.store))
        #expect(t.drive(session.id) == .terminal)
    }

    @Test func theStoreKeepsABoundedListAndSkipsWhatCannotBeAProcess() throws {
        let store = try Store(path: ":memory:")
        let many = (0..<20).map { ProcessIdentity(pid: Int32(100 + $0), pgid: Int32(100 + $0), startedAt: TerminalHandoffTests.started) }
        try store.saveTerminalProcesses(many, sessionId: "s")
        #expect(try store.terminalProcesses(sessionId: "s") == Array(many.prefix(Store.maxTerminalProcesses)))
        let bad = ProcessIdentity(pid: 5, pgid: 5, startedAt: Date(timeIntervalSince1970: .nan))
        try store.saveTerminalProcesses([bad, Self.agent], sessionId: "s")
        #expect(try store.terminalProcesses(sessionId: "s") == [Self.agent])
        // A row whose numbers do not fit a process is not one.
        try store.rawDatabase.execute(
            "INSERT INTO terminal_processes (session_id, pid, pgid, started_us) VALUES ('s', 9223372036854775807, 1, 1)")
        #expect(try store.terminalProcesses(sessionId: "s") == [Self.agent])
        try store.rawDatabase.execute(
            "INSERT INTO terminal_processes (session_id, pid, pgid, started_us) VALUES ('s', 1, 9223372036854775807, 1)")
        #expect(try store.terminalProcesses(sessionId: "s") == [Self.agent])
        // Removing the session forgets them.
        try store.saveTerminalProcesses([Self.agent], sessionId: "t")
        try store.removeSession(id: "t")
        #expect(try store.terminalProcesses(sessionId: "t").isEmpty)
        try store.saveTerminalProcesses([], sessionId: "s")
        #expect(try store.terminalProcesses(sessionId: "s").isEmpty)
    }
}
