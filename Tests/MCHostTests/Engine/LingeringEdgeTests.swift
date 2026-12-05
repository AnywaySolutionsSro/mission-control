import Foundation
import MCProtocol
import Testing
@testable import MCHost

extension HostEngine {
    /// Lists the agent of `sessionId` as lingering, as a refused attach does.
    func plantLingeringAgent(_ sessionId: String) {
        lingering.agents.append(sessionId)
    }

    /// An end of the listed `id` is under way.
    func markEnding(_ id: String) {
        lingering.ending.insert(id)
    }

    /// A launch of the session is under way, which never finishes here.
    func markStarting(_ sessionId: String) {
        drive.starting[sessionId] = Task { .failure(.refused("test")) }
    }

    /// The sessions a listed terminal holds, by the terminal's name.
    var lingeringConflicts: [String: String] { lingering.conflicts }
}

/// I7's lingering terminals and agents, on the paths where their state moved meanwhile:
/// an end already under way, an agent taken over, a launch in progress, a store that cannot
/// answer, and a session the store no longer holds.
@Suite(.timeLimit(.minutes(1)))
struct LingeringEdgeTests {
    private static func terminal(_ name: String, conversation: String) -> LingeringTerminal {
        LingeringTerminal(
            name: name, sessionId: "$7", agent: .claude, conversationId: conversation, folder: "/var/empty", pid: 5_100,
            startedAt: Date(timeIntervalSince1970: 1_800_000_000))
    }

    @Test func aMessageWithItsIdToASessionAnOldTerminalHoldsIsDroppedThenRefused() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        try rig.store.setConversation(DurableRig.conversation, sessionId: id)
        await host.engine.plantLingering(Self.terminal("demo-old", conversation: DurableRig.conversation))
        await host.engine.markConflicts()
        let clientId = UUID()
        #expect(await host.engine.handle(.sendText(sessionId: id, text: "hi", clientId: clientId)) == [
            .inputState(sessionId: id, clientId: clientId, state: .dropped), .error(HostEngine.lingeringText("demo-old")),
        ])
    }

    @Test func conflictsFoundTogetherAreNotedInTheOrderOfTheirSessions() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let one = try await rig.startSession(on: host)
        let two = try await rig.startSession(on: host)
        let other = "66666666-6666-4666-8666-666666666666"
        try rig.store.setConversation(DurableRig.conversation, sessionId: one)
        try rig.store.setConversation(other, sessionId: two)
        await host.engine.plantLingering(Self.terminal("demo-a", conversation: DurableRig.conversation))
        await host.engine.plantLingering(Self.terminal("demo-b", conversation: other))
        await host.engine.markConflicts()
        #expect(await host.engine.lingeringConflicts == [one: "demo-a", two: "demo-b"])
        let noted = rig.lines.all.filter { $0.contains("may run the conversation of session") }
        #expect(noted.count == 2)
        #expect(noted.first?.contains(min(one, two)) == true)
    }

    @Test func aStoreThatCannotAnswerKeepsTheMarks() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        try rig.store.setConversation(DurableRig.conversation, sessionId: id)
        await host.engine.plantLingering(Self.terminal("demo-old", conversation: DurableRig.conversation))
        await host.engine.markConflicts()
        try rig.store.rawDatabase.execute("ALTER TABLE sessions RENAME TO gone")
        await host.engine.markConflicts()
        #expect(await host.engine.lingeringConflicts == [id: "demo-old"])
    }

    @Test func anEndAlreadyUnderWayIsNotStartedAgain() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        await host.engine.plantLingering(Self.terminal("demo-old", conversation: DurableRig.conversation))
        await host.engine.markEnding("terminal:demo-old")
        #expect(await host.engine.endLingeringSessions(["terminal:demo-old"]) == [.lingeringSessions(await host.engine.lingeringList())])
        #expect(!rig.lines.contains("ended the terminal session demo-old"))
    }

    @Test func anAgentTakenOverMeanwhileIsNoLongerListedAndNothingIsStopped() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        await host.engine.plantLingeringAgent(id)
        #expect(await host.engine.lingeringList().map(\.id) == ["agent:" + id])
        #expect(await host.engine.endLingeringSessions(["agent:" + id]) == [.lingeringSessions([])])
        #expect(rig.agents.last(of: id)?.stops == 0)
    }

    @Test func anAgentWhoseSessionIsStartingIsNotStoppedNow() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        await host.engine.stopAgent(of: id)
        await host.engine.plantLingeringAgent(id)
        await host.engine.markStarting(id)
        let reply = await host.engine.endLingeringSessions(["agent:" + id])
        #expect(reply.last == .error(HostEngine.lingeringBusy))
        #expect(await host.engine.lingeringList().map(\.id) == ["agent:" + id])
    }

    @Test func aListedAgentWhoseSessionIsGoneIsNotShown() async throws {
        let rig = try DurableRig()
        defer { rig.cleanup() }
        let host = try await rig.host()
        let id = try await rig.startSession(on: host)
        await host.engine.plantLingeringAgent(id)
        try rig.store.removeSession(id: id)
        #expect(await host.engine.lingeringList().isEmpty)
    }
}
