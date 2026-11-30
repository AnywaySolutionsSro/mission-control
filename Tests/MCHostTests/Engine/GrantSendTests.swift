import Foundation
import MCProtocol
import Testing
@testable import MCHost

/// A standing grant's message to its own idle session goes through `handle`, as a click's.
@Suite(.timeLimit(.minutes(1)))
struct GrantSendTests {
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
        #expect(await engine.performGranted(.sendText(sessionId: session.id, text: "go on"), grant: grant) == [])
        #expect(await eventually { (recorder.transport?.written.count ?? 0) > before })
        #expect(recorder.transport?.written.last.map { "\($0)".contains("go on") } == true)
    }
}
