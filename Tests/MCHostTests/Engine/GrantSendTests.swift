import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A standing grant's message to its own idle session goes through `handle`, as a click's.
@Suite(.timeLimit(.minutes(1)))
struct GrantSendTests {
    private static func isDelivered(_ reply: ServerMessage) -> Bool {
        guard case .inputState(_, _, .delivered) = reply else { return false }
        return true
    }

    @Test func aGrantsMessageToItsIdleSessionIsSent() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, supervisor, recorder) = try SupervisorGrantServiceTests.grantEngine(harness, drivers: DriveScripts.drivers)
        let scope = SupervisorGrantServiceTests.sessions
        let draft = try #require(GrantDraft(scope: scope, projectPath: harness.projectPath, durationSeconds: 3_600))
        #expect(await engine.handle(.giveGrant(draft: draft)) == [])
        let brief = try #require(SessionBrief(
            title: "One", prompt: "Do it", workflow: .implement, agent: .claude, model: nil, effort: nil, mode: .rules,
            isolation: .sameCheckout, stepId: nil))
        let message = ThreadMessage(id: UUID(), projectPath: harness.projectPath, role: .supervisor, body: "x",
                                    at: harness.clock.now, ideaId: nil, action: .startBrief(brief))
        try SupervisorStore(store: harness.store).insert(message, runId: nil)
        await supervisor.recordProposal(of: message, thread: harness.projectPath)
        await supervisor.waitForGrants()
        let session = try #require(try harness.store.sessions().first)
        try harness.store.upsert(session.with(status: .idle, lastActivity: harness.clock.now))
        let grant = try #require(try GrantStore(store: harness.store).live(now: harness.clock.now).first).id
        let before = recorder.transport?.written.count ?? 0
        // Sent under an id of its own (the Supervisor's mark): delivered, nothing refused.
        let reply = await engine.performGranted(.sendText(sessionId: session.id, text: "go on"), grant: grant)
        #expect(!reply.isEmpty && reply.allSatisfy(Self.isDelivered), "\(reply)")
        #expect(await eventually { (recorder.transport?.written.count ?? 0) > before })
        #expect(recorder.transport?.written.last.map { "\($0)".contains("go on") } == true)
    }

    @Test func aGrantsMessageToASessionSinceWidenedIsRefusedWithItsReason() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let (engine, supervisor, recorder) = try SupervisorGrantServiceTests.grantEngine(harness, drivers: DriveScripts.drivers)
        let draft = try #require(GrantDraft(scope: SupervisorGrantServiceTests.sessions, projectPath: harness.projectPath, durationSeconds: 3_600))
        #expect(await engine.handle(.giveGrant(draft: draft)) == [])
        let brief = try #require(SessionBrief(
            title: "One", prompt: "Do it", workflow: .implement, agent: .claude, model: nil, effort: nil, mode: .plan,
            isolation: .sameCheckout, stepId: nil))
        let message = ThreadMessage(id: UUID(), projectPath: harness.projectPath, role: .supervisor, body: "x",
                                    at: harness.clock.now, ideaId: nil, action: .startBrief(brief))
        try SupervisorStore(store: harness.store).insert(message, runId: nil)
        await supervisor.recordProposal(of: message, thread: harness.projectPath)
        await supervisor.waitForGrants()
        let session = try #require(try harness.store.sessions().first)
        // The owner approved the plan with "accept edits": the grant's message no longer goes.
        try harness.store.upsert(session.with(status: .idle, lastActivity: harness.clock.now).with(permissionMode: .acceptEdits))
        let grant = try #require(try GrantStore(store: harness.store).live(now: harness.clock.now).first).id
        let before = recorder.transport?.written.count ?? 0
        let reply = await engine.performGranted(.sendText(sessionId: session.id, text: "go on"), grant: grant)
        #expect(reply == [.error(HostEngine.grantWideMode(.acceptEdits))])
        #expect((recorder.transport?.written.count ?? 0) == before)
        let compact = await engine.performGranted(.runCommand(sessionId: session.id, command: .compact(instructions: nil)), grant: grant)
        #expect(compact == [.error(HostEngine.grantWideMode(.acceptEdits))])
    }

    @Test func aGrantsStartWhoseGrantMayNotActIsNeverLaunched() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let start = HostEngine.NewSession(
            projectPath: harness.projectPath, prompt: "Fix the build", mode: .plan, agent: .claude, model: nil, effort: nil,
            isolation: .sameCheckout, origin: nil, title: nil, grant: UUID())
        let reply = await harness.engine.startSession(start)
        #expect(reply.count == 1 && reply.first.map { "\($0)".contains(HostEngine.startFailed) } == true, "\(reply)")
        #expect(harness.recorder.specs.isEmpty)
        #expect(try harness.store.sessions().isEmpty)
    }
}
