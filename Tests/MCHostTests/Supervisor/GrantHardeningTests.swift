import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// The re-review's hardenings: no prompt reaches an agent whose grant ended while it launched,
/// the text rules see through look-alikes and hidden scalars, and `interruptOnStart` stays small.
@Suite(.timeLimit(.minutes(1))) struct GrantHardeningTests {
    typealias T = SupervisorGrantServiceTests

    @Test func aGrantRevokedWhileItsAgentLaunchesSendsItNothing() async throws {
        let harness = try EngineHarness()
        defer { harness.cleanup() }
        let store = harness.store
        let revokeOnLaunch = SupervisorLogs.Box(true)
        // The agent launches (`ensureRunning`), and the user revokes every grant at that moment.
        var drivers = DriveScripts.drivers
        let claude = try #require(drivers[.claude])
        drivers[.claude] = { spec, makeTransport in
            if revokeOnLaunch.withLock({ $0 }) { _ = try? GrantStore(store: store).revoke(nil, at: harness.clock.now) }
            return claude(spec, makeTransport)
        }
        let (engine, supervisor, recorder) = try T.grantEngine(harness, drivers: drivers)
        let draft = try #require(GrantDraft(scope: T.sessions, projectPath: harness.projectPath, durationSeconds: 3_600))
        #expect(await engine.handle(.giveGrant(draft: draft)) == [])
        let brief = SessionBrief(title: "One", prompt: "Do the secret step", workflow: .implement, agent: .claude, model: nil,
                                 effort: nil, mode: .rules, isolation: .sameCheckout, stepId: nil)!
        let message = ThreadMessage(id: UUID(), projectPath: harness.projectPath, role: .supervisor, body: "x",
                                    at: harness.clock.now, ideaId: nil, action: .startBrief(brief))
        try SupervisorStore(store: store).insert(message, runId: nil)
        await supervisor.recordProposal(of: message, thread: harness.projectPath)
        await supervisor.waitForGrants()
        // The agent was launched and stopped, and was never told the prompt.
        #expect(!recorder.transports.isEmpty)
        let written = recorder.transports.flatMap(\.writtenRaw).map { String(decoding: $0, as: UTF8.self) }
        #expect(!written.contains { $0.contains("Do the secret step") })
        #expect(recorder.stops > 0)
        #expect(try store.sessions().isEmpty)
        // Its claim stays (the agent may have started), and the card turns stale.
        let record = try #require(try ProposalStore(store: store).records(messages: [message.id]).first)
        #expect(record.proposal.state == .stale && record.proposal.doneBy == nil)
        #expect(try ProposalStore(store: store).starts(record.proposal.id) == [0])
    }

    @Test func theTextRulesSeeThroughLookAlikesAndHiddenScalars() {
        let refused: [(String, String)] = [
            ("\u{FF0F}clear", GrantText.command),               // fullwidth solidus
            ("\u{FEFF}/clear", GrantText.command),              // byte order mark first
            ("\u{200B} /compact", GrantText.command),           // zero-width space first
            ("read \u{FF20}Sources/a.swift", GrantText.mention), // fullwidth commercial at
            ("read \u{FE6B}Sources/a.swift", GrantText.mention), // small commercial at
            ("read @\u{200B}Sources/a.swift", GrantText.mention), // hidden scalar after @
            ("read @\u{FEFF}x", GrantText.mention),
            ("read @\u{0007}x", GrantText.mention),             // a control scalar after @
        ]
        for (text, reason) in refused {
            #expect(GrantText.refusal(text) == reason, "\(text.unicodeScalars.map { String($0.value, radix: 16) })")
        }
        #expect(GrantText.refusal("a @ b, and a tab @\tx, and a line @\nnext") == nil)
        #expect(GrantText.refusal("Carry on with step two.") == nil)
        #expect(GrantText.folded("a\u{200B}b\u{FEFF}c\n\u{FF0F}") == "abc\n/")
    }

    @Test func interruptOnStartHoldsOnlyGrantsWithAStartOnItsWay() async throws {
        try await withGrantRig { rig in
            // Revoked with its sessions, but nothing in flight: nothing is kept.
            try await rig.give(T.sessions)
            _ = await rig.service.handle(.revokeGrants(id: nil, interruptSessions: true), client: nil)
            #expect(await rig.service.interruptOnStart.isEmpty)
            // Revoked as its start launches: kept while it is on its way, gone once it settles.
            try await rig.give(T.sessions)
            let service = rig.service
            let seen = SupervisorLogs.Box<Set<UUID>>([])
            rig.afterClaim.withLock { $0 = {
                _ = await service.handle(.revokeGrants(id: nil, interruptSessions: true), client: nil)
                let kept = await service.interruptOnStart
                seen.withLock { $0 = kept }
            } }
            try await rig.propose(.startBrief(rig.brief(isolation: .sameCheckout)))
            #expect(seen.withLock { $0 }.count == 1)
            #expect(await rig.service.interruptOnStart.isEmpty)
            #expect(rig.sent.last == .interrupt(sessionId: "s-grant-1"))
        }
    }
}
