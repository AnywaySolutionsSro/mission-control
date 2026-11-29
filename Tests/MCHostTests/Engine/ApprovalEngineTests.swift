import Foundation
import MCCore
import MCProtocol
import Testing
@testable import MCHost

/// Approvals over the agents' protocols (spec §5, §7.1): what a request becomes, and what a
/// decision sends. Every agent here is scripted or a stub.
@Suite(.timeLimit(.minutes(3))) struct ApprovalEngineTests {
    // MARK: Over the real driver

    /// Rules that cover no command: the fixtures' `echo hi` is the user's to decide.
    private static let askEverything = RuleEngine(
        policy: Policy(allowCommands: [], escalateCommands: []), home: "/tmp/octopod-scripted/home")

    private static func scripted(_ fixture: String) async throws -> EngineHarness {
        try await EngineHarness(scripts: ["claude": .fixture(fixture)], rules: askEverything)
    }

    @Test func anEscalatedToolWaitsForTheUserThenAllowsExactlyOnce() async throws {
        let h = try await Self.scripted("claude/permission-allow")
        defer { h.cleanup() }
        let id = try await h.start(prompt: "Print hi")
        #expect(await eventually { await !h.pendingDecisions().isEmpty })
        let pending = try #require(await h.pendingDecisions().first)
        #expect(pending.sessionId == id)
        #expect(pending.detail == "echo hi")
        // No rule of Octopod's escalated it, so the session is offered, with what it would add.
        #expect(pending.offersSessionScope)
        #expect(pending.notes == [ApprovalBroker.sessionNotePrefix + "Bash(echo hi)"])
        #expect(await h.status(pending.sessionId) == .waitingOnMe)
        #expect(await h.engine.handle(.decide(id: pending.id, verdict: .allow, message: nil)) == [])
        let allowed = try #require(try h.decision(pending.id))
        #expect(allowed.status == .allowed && allowed.decidedBy == .user)
        // The second decision changes nothing: this client gets the record as it is.
        // (The agent goes on meanwhile, so the event's number is not compared.)
        let again = await h.engine.handle(.decide(id: pending.id, verdict: .deny, message: nil))
        #expect(again.count == 1 && again.first?.hostEvent?.resolvedDecision == allowed)
        #expect(await eventually { await h.status(id) == .idle })
        #expect(h.transport?.unmetExpectations == [])
        let responses = h.transport?.written.filter { $0["type"] == "control_response" } ?? []
        #expect(responses.count == 1)
        // Allowed once: the session-scoped suggestion is not echoed, the settings one never.
        #expect(responses.first?["response"]?["response"]?["updatedPermissions"] == nil)
    }

    @Test func aDenyReachesTheAgentWithTheUsersNote() async throws {
        let h = try await Self.scripted("claude/permission-deny")
        defer { h.cleanup() }
        let id = try await h.start(prompt: "Print hi")
        #expect(await eventually { await !h.pendingDecisions().isEmpty })
        let pending = try #require(await h.pendingDecisions().first)
        #expect(await h.engine.handle(.decide(id: pending.id, verdict: .deny, message: "not now")) == [])
        #expect(await eventually { await h.status(id) == .idle })
        #expect(h.transport?.unmetExpectations == [])
        #expect(try h.decision(pending.id)?.reason == "not now")
    }

    // MARK: Arrival

    @Test func aRuleAllowIsAnsweredWithoutAPendingRecord() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let inside = rig.h.projectPath + "/README.md"
        let record = try await rig.answered(Asked.tool("Read", ["file_path": .string(inside)]))
        #expect(rig.stub.calls.answers == [.allow(scope: .once, switchMode: nil)])
        #expect(record.status == .allowed)
        #expect(record.decidedBy == .rule("read-only-tool"))
        #expect(record.decidedAt == rig.h.clock.now)
        #expect(record.headline == "demo · Read: " + inside)
        #expect(record.ruleReason == nil)
        #expect(await rig.h.pendingDecisions().isEmpty)
        #expect(await rig.engine.heldRequestCount == 0)
        // Announced as resolved, never as a decision to make, and nobody is pushed.
        #expect(await rig.events.waitFor { $0.contains(.decisionResolved(record)) })
        #expect(!rig.events.events.contains { $0.createdDecision != nil })
        #expect(rig.h.poster.posted.isEmpty)
        #expect(await rig.h.status(rig.id) == .idle)
    }

    @Test func anEscalationWaitsForTheUserAndSaysWhy() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        #expect(record.status == .pending && record.toolName == "Bash" && record.sessionId == rig.id)
        #expect(record.headline == "demo · Bash: git push origin main")
        #expect(record.detail == "git push origin main")
        #expect(record.ruleReason == "git push")
        #expect(record.requestId == record.id.uuidString)
        #expect(await rig.h.status(rig.id) == .waitingOnMe)
        #expect(await rig.events.waitFor { $0.contains(.decisionCreated(record)) })
        // The push names the project and the tool, never the input.
        #expect(await eventually { rig.h.poster.posted == ["demo · Bash needs you"] })
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.decide(record, .allow) == [])
        #expect(rig.stub.calls.answers == [.allow(scope: .once, switchMode: nil)])
        #expect(try rig.stored(record).decidedBy == .user)
        #expect(await rig.h.status(rig.id) == .working)
    }

    @Test func whatTheRulesDoNotCoverAndEditsOutsideTheProjectAreAsked() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let fetch = try await rig.ask(Asked.tool("WebFetch", ["url": "https://example.com"], id: "a"))
        #expect(fetch.ruleReason == HostEngine.undecidedReason)
        let edit = try await rig.ask(Asked.tool("Edit", ["file_path": "/etc/passwd"], id: "b"))
        #expect(edit.detail == "Path: /private/etc/passwd")
        #expect(edit.ruleReason == "edit outside project")
        // The session waits until nothing of it is pending.
        #expect(await rig.decide(fetch, .deny) == [])
        #expect(await rig.h.status(rig.id) == .waitingOnMe)
        #expect(await rig.decide(edit, .deny, message: "no") == [])
        #expect(await rig.h.status(rig.id) == .working)
        #expect(rig.stub.calls.answers == [.deny(message: nil), .deny(message: "no")])
    }

    @Test func aCommandOutsideTheSandboxOrForMorePermissionsIsNeverARulesToAllow() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let cwd = rig.h.projectPath
        let quiet = try await rig.answered(Asked.tool("Bash", ["command": "git status"], id: "a", cwd: cwd))
        #expect(quiet.status == .allowed && quiet.decidedBy == .rule("git status"))
        let unsandboxed = try await rig.ask(
            Asked.tool("Bash", ["command": "git status", "dangerouslyDisableSandbox": true], id: "b", cwd: cwd))
        #expect(unsandboxed.ruleReason == ApprovalBroker.sandboxReason)
        let more = try await rig.ask(Asked.tool("Bash", ["command": "git status"], id: "c", cwd: cwd, escalate: true))
        #expect(more.ruleReason == ApprovalBroker.escalationReason)
        // Outside the checkout the same command is asked.
        let elsewhere = try await rig.ask(Asked.tool("Bash", ["command": "git status"], id: "d", cwd: "/tmp"))
        #expect(elsewhere.status == .pending)
    }

    /// No mode answers for the user. Codex asks about an MCP tool even in a bypass session,
    /// and marks every such call as the user's alone to allow: it is asked, never recorded
    /// as allowed by a "bypass" rule.
    @Test func aCodexBypassSessionsMcpToolIsStillAsked() async throws {
        let rig = try await ApprovalRig(agent: .codex, mode: .bypass)
        defer { rig.finish() }
        // As the Codex driver maps an MCP tool approval: always the user's.
        let asked = try await rig.ask(Asked.tool("mcp__zoo__get_sessions", ["message": "Run it?", "arguments": [:]], escalate: true))
        #expect(asked.status == .pending && asked.ruleReason == ApprovalBroker.escalationReason)
        // Without that mark it is still nobody's but the user's.
        let plain = try await rig.ask(Asked.tool("mcp__zoo__get_sessions", [:], id: "r2"))
        #expect(plain.ruleReason == HostEngine.undecidedReason)
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(try rig.h.store.recentResolved(limit: 5).isEmpty)
    }

    /// A request that cannot be recorded is denied, never allowed, and the agent is not
    /// left waiting in silence: it gets the "no", and the conversation says why.
    @Test func aStoreFailureNeverAllows() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        try rig.h.breakTable("decisions")
        // One a rule would allow, one that would be asked.
        rig.stub.emit(.approval(Asked.tool("Read", ["file_path": .string(rig.h.projectPath + "/a")], id: "a")))
        rig.stub.emit(.approval(Asked.tool(id: "b")))
        #expect(await eventually { rig.stub.calls.answers.count == 2 })
        #expect(rig.stub.calls.answers == [.deny(message: HostEngine.unrecordedDenial), .deny(message: HostEngine.unrecordedDenial)])
        #expect(rig.lines.all.count(where: { $0.contains("so it is denied") }) == 2)
        // Nothing is held or pending, and the session does not wait.
        #expect(await rig.engine.heldRequestCount == 0)
        #expect(await rig.h.pendingDecisions().isEmpty)
        #expect(try rig.h.store.recentResolved(limit: 5).isEmpty)
        #expect(await rig.h.status(rig.id) == .idle)
        #expect(rig.h.poster.posted.isEmpty)
        #expect(await eventually { await rig.h.timelineItems(rig.id).count == 2 })
        #expect(await rig.h.timelineItems(rig.id).allSatisfy { $0.kind == .notice(text: HostEngine.unrecordedDenial) })
        // A "no" that cannot be written either is logged.
        rig.stub.answerFailure = .notRunning
        rig.stub.emit(.approval(Asked.tool(id: "c")))
        #expect(await eventually { rig.lines.contains("could not be denied (not running)") })
        #expect(rig.stub.calls.answers.count == 2)
    }

    @Test func aRequestThatCannotBeAnnouncedIsExpiredAndDenied() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        try rig.h.breakTable("events")
        rig.stub.emit(.approval(Asked.tool()))
        #expect(await eventually { rig.stub.calls.answers == [.deny(message: HostEngine.unrecordedDenial)] })
        #expect(rig.lines.contains("could not be announced"))
        #expect(await rig.engine.heldRequestCount == 0)
        let stored = try #require(try rig.h.store.recentResolved(limit: 1).first)
        #expect(stored.status == .expired && stored.reason == HostEngine.unannouncedReason)
        // Nobody can decide it.
        #expect(await rig.engine.handle(.decide(id: stored.id, verdict: .allow, message: nil)).count == 1)
        #expect(rig.stub.calls.answers.count == 1)
    }

    /// A rule's answer that did not reach the agent leaves a notice: the agent may wait.
    @Test func aRuleAnswerThatCannotBeDeliveredSaysSoInTheConversation() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        rig.stub.answerFailure = .notRunning
        rig.stub.emit(.approval(Asked.tool("Read", ["file_path": .string(rig.h.projectPath + "/a")])))
        #expect(await eventually { rig.lines.contains("was not delivered (not running)") })
        #expect(try rig.h.store.recentResolved(limit: 1).first?.status == .allowed)
        #expect(await eventually { await rig.h.timelineItems(rig.id).map(\.kind) == [.notice(text: HostEngine.ruleAnswerLostNotice)] })
    }

    @Test func aFormTheAppCannotShowIsDeclinedWithARecord() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.answered(Asked.form(nil))
        #expect(rig.stub.calls.answers == [.form(accepted: false, values: [:])])
        #expect(record.status == .denied)
        #expect(record.decidedBy == .rule(ApprovalBroker.unsupportedFormRule))
        #expect(record.reason == HostEngine.unsupportedFormReason)
        #expect(record.headline == "demo · Elicitation")
    }

    @Test func aRequestIdUsedAgainWithdrawsWhatWasShownUnderIt() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let first = try await rig.ask(Asked.bash("git push origin main"))
        let second = try await rig.ask(Asked.bash("git push --force origin main"))
        let withdrawn = try rig.stored(first)
        #expect(withdrawn.status == .expired && withdrawn.reason == HostEngine.replacedReason)
        // The card the user read can no longer answer anything.
        #expect(await rig.decide(first, .allow) == [.event(seq: await rig.engine.lastSeq, .decisionResolved(withdrawn))])
        #expect(rig.stub.calls.answers.isEmpty)
        // A rule never allows under an id the user is deciding: denied, and the card goes.
        let third = try await rig.answered(Asked.tool("Read", ["file_path": .string(rig.h.projectPath + "/a")]))
        #expect(rig.stub.calls.answers == [.deny(message: HostEngine.reusedReason)])
        #expect(third.status == .denied && third.decidedBy == .rule(HostEngine.reusedRule))
        #expect(third.reason == HostEngine.reusedReason)
        #expect(try rig.stored(second).status == .expired)
        #expect(await rig.engine.heldRequestCount == 0)
    }

    @Test(arguments: [0, 1, 2, 3])
    func aRequestThatCannotBeHeldIsDeniedWithARecordAndNeverShown(_ kind: Int) async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let id = String(repeating: "x", count: PendingApprovals.maxIdBytes + 1)
        let (request, refusal): (ApprovalRequest, ApprovalAnswer) = [
            (Asked.tool(id: id), .deny(message: HostEngine.notHeldDenial)),
            (Asked.plan(id: id), .deny(message: HostEngine.notHeldDenial)),
            (Asked.question(id: id), .skipQuestion),
            (Asked.form(id: id), .form(accepted: false, values: [:])),
        ][kind]
        rig.stub.emit(.approval(request))
        #expect(await eventually { rig.stub.calls.answers == [refusal] })
        #expect(await rig.h.pendingDecisions().isEmpty)
        #expect(!rig.events.events.contains { $0.createdDecision != nil })
        let record = try #require(try rig.h.store.recentResolved(limit: 5).first)
        #expect(record.status == .denied && record.decidedBy == .rule(HostEngine.notHeldRule))
        #expect(record.reason == HostEngine.notHeldDenial)
        #expect(await rig.events.waitFor { $0.contains(.decisionResolved(record)) })
        #expect(await rig.h.status(rig.id) == .idle)
    }

    @Test func pastTheMostPendingRequestsOfASessionTheRestIsDenied() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        for index in 0..<PendingApprovals.maxPerSession { rig.stub.emit(.approval(Asked.tool(id: "r\(index)"))) }
        rig.stub.emit(.approval(Asked.tool(id: "one-too-many")))
        #expect(await eventually { rig.stub.answers(to: AgentRequestID(raw: "one-too-many")) == [.deny(message: HostEngine.notHeldDenial)] })
        #expect(await rig.h.pendingDecisions().count == PendingApprovals.maxPerSession)
        #expect(rig.stub.calls.answers.count == 1)
        #expect(try rig.h.store.recentResolved(limit: 5).map(\.decidedBy) == [.rule(HostEngine.notHeldRule)])
        // A denial that cannot be recorded is still a denial.
        try rig.h.breakTable("decisions")
        rig.stub.emit(.approval(Asked.tool(id: "another")))
        #expect(await eventually { rig.stub.answers(to: AgentRequestID(raw: "another")) == [.deny(message: HostEngine.notHeldDenial)] })
        #expect(rig.lines.contains("could not be recorded"))
    }

    @Test func aRequestOfAnAgentTheEngineLetGoOfIsDropped() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let cold = try rig.h.addSession(id: "cold", status: .idle)
        await rig.engine.approvalArrived(Asked.tool(), session: cold)
        #expect(await rig.h.pendingDecisions().isEmpty)
        #expect(rig.stub.calls.answers.isEmpty)
    }

    // MARK: Deciding

    @Test func twoOppositeDecisionsAtOnceGiveOneAnswerAndOneResolution() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let laptop = await rig.h.subscribe()
        defer { laptop.cancel() }
        let record = try await rig.ask(Asked.tool())
        async let a = rig.decide(record, .allow)
        async let b = rig.decide(record, .deny)
        let (first, second) = await (a, b)
        #expect([first, second].filter(\.isEmpty).count == 1)
        #expect(rig.stub.calls.answers.count == 1)
        let stored = try rig.stored(record)
        let sent: ApprovalAnswer = stored.status == .allowed ? .allow(scope: .once, switchMode: nil) : .deny(message: nil)
        #expect(rig.stub.calls.answers == [sent])
        // The loser got the record as it is, to itself only.
        #expect([first, second].contains([.event(seq: await rig.engine.lastSeq, .decisionResolved(stored))]))
        // One resolution was announced: the stored events say so, whatever a subscriber has read by now.
        #expect(try rig.h.store.events(after: 0).compactMap(\.1.resolvedDecision) == [stored])
        for recorder in [rig.events, laptop] {
            #expect(await recorder.waitFor { $0.compactMap(\.resolvedDecision) == [stored] })
        }
    }

    @Test func aDecisionOfOneSessionNeverAnswersAnother() async throws {
        let rig = try await ApprovalRig(sessions: 2)
        defer { rig.finish() }
        // The same request id in both sessions, as two agents may well choose.
        let a = try await rig.ask(Asked.bash("git push origin main"), session: 0)
        let b = try await rig.ask(Asked.bash("git push --force origin main"), session: 1)
        #expect(a.sessionId == rig.ids[0] && b.sessionId == rig.ids[1])
        #expect(await rig.decide(a, .allow) == [])
        #expect(rig.stubs[0].calls.answers == [.allow(scope: .once, switchMode: nil)])
        #expect(rig.stubs[1].calls.answers.isEmpty)
        #expect(try rig.stored(b).status == .pending)
        #expect(await rig.h.status(rig.ids[1]) == .waitingOnMe)
        #expect(await rig.decide(b, .deny) == [])
        #expect(rig.stubs[0].calls.answers.count == 1)
        #expect(rig.stubs[1].calls.answers == [.deny(message: nil)])
    }

    @Test func unknownExpiredAndUnheldDecisionsAnswerNothing() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        #expect(await rig.engine.handle(.decide(id: UUID(), verdict: .allow, message: nil)) == [.error("unknown decision")])
        // A pending record no live agent waits on (written by something else): it expires.
        let orphan = try rig.h.pendingDecision(for: rig.id)
        #expect(await rig.decide(orphan, .allow) == [.error("unknown decision")])
        let expired = try rig.stored(orphan)
        #expect(expired.status == .expired && expired.reason == HostEngine.agentGoneReason)
        #expect(await rig.events.waitFor { $0.contains(.decisionResolved(expired)) })
        #expect(rig.stub.calls.answers.isEmpty)
    }

    @Test func aStoreThatCannotBeReadOrWrittenDecidesNothing() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        try rig.h.breakUpdates("decisions")
        #expect(await rig.decide(record, .allow) == rig.refused(record, HostErrorText.storeFailure))
        #expect(rig.stub.calls.answers.isEmpty)
        // Still held: once the store works again the same card decides it.
        try rig.h.store.rawDatabase.execute("DROP TRIGGER fail_update_decisions")
        #expect(await rig.decide(record, .deny) == [])
        #expect(rig.stub.calls.answers == [.deny(message: nil)])
        try rig.h.store.rawDatabase.execute("DROP TABLE decision_cards")
        #expect(await rig.decide(record, .allow) == [.error(HostErrorText.storeFailure)])
        #expect(rig.lines.contains("deciding failed"))
    }

    @Test func aNoteIsCleanedAndCapped() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        #expect(await rig.decide(record, .deny, message: "no\u{1B}[31m " + String(repeating: "m", count: 5_000)) == [])
        let reason = try #require(try rig.stored(record).reason)
        #expect(reason.count == HostEngine.maxMessageLength)
        #expect(!reason.contains("\u{1B}"))
        #expect(rig.stub.calls.answers == [.deny(message: reason)])
    }

    @Test func aRequestThatCanOnlyBeDeniedIsNeverAllowed() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let unreadable = try await rig.ask(Asked.tool("Bash", ["command": "ls"], id: "a", readable: false))
        #expect(unreadable.detailTruncated && unreadable.ruleReason == ApprovalBroker.unreadableReason)
        let huge = try await rig.ask(Asked.tool("WebFetch", ["url": "https://x", "prompt": .string(String(repeating: "y", count: 20_000))], id: "b"))
        #expect(huge.detailTruncated)
        // Hidden characters in a tool's name would show another tool than the one that runs.
        let disguised = try await rig.ask(Asked.tool("Ba\u{200B}sh", ["command": "ls"], id: "c"))
        #expect(disguised.detailTruncated)
        for record in [unreadable, huge, disguised] {
            #expect(await rig.decide(record, .allow) == rig.refused(record, HostEngine.denyOnlyError))
            #expect(try rig.stored(record).status == .pending)
        }
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.engine.heldRequestCount == 3)
        #expect(await rig.decide(huge, .deny) == [])
        #expect(rig.stub.calls.answers == [.deny(message: nil)])
    }

    @Test func aRequestThatChangedSinceItWasShownIsDeniedNotAllowed() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        // An edit through a link: the card shows where the link led when it was asked.
        let (first, second) = (try rig.h.makeFolder("notes"), try rig.h.makeFolder("elsewhere"))
        let link = rig.h.projectPath + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: first)
        let record = try await rig.ask(Asked.tool("Edit", ["file_path": .string(link + "/a.md")], sessionScope: true))
        #expect(record.detail.hasPrefix("Path: " + first + "/a.md"))
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: second)
        #expect(await rig.decide(record, .allow, scope: .session) == [])
        #expect(rig.stub.calls.answers == [.deny(message: HostEngine.changedReason)])
        let stored = try rig.stored(record)
        #expect(stored.status == .denied)
        #expect(stored.decidedBy == .rule(HostEngine.changedRule))
        #expect(stored.reason == HostEngine.changedReason)
    }

    /// "For this session" is offered with the exact rule text it adds, which the record
    /// carries as a note; never for a request Octopod's own rules escalated, never for one
    /// that asks for more permissions, and never when the rule text cannot be shown whole.
    @Test func forThisSessionIsOfferedWithItsRuleTextAndNeverForWhatOctopodEscalates() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let offered = try await rig.ask(Asked.bash("npm test unit", id: "a", sessionScope: true))
        #expect(offered.ruleReason == HostEngine.undecidedReason && offered.offersSessionScope)
        #expect(offered.notes == [Asked.sessionNote])
        #expect(Asked.sessionNote == "for the session: Bash(npm test:*)")
        // A client draws a note of at most 64 characters: the longest offer still fits.
        #expect(ApprovalBroker.sessionNotePrefix.count + ApprovalBroker.maxSessionRule == 64)
        #expect(await rig.decide(offered, .allow, scope: .session) == [])
        // The agent did not offer it.
        let plain = try await rig.ask(Asked.bash("npm test unit", id: "b"))
        #expect(!plain.offersSessionScope && plain.notes.isEmpty)
        #expect(await rig.decide(plain, .allow, scope: .session) == [.error(HostEngine.onceOnlyNotice)])
        // Octopod's rules escalate `git push`: decided one request at a time.
        let escalated = try await rig.ask(Asked.bash("git push origin main", id: "c", sessionScope: true))
        #expect(escalated.ruleReason == "git push" && !escalated.offersSessionScope && escalated.notes.isEmpty)
        #expect(await rig.decide(escalated, .allow, scope: .session) == [.error(HostEngine.onceOnlyNotice)])
        // More permissions are never given for the session, whatever the request offers.
        let more = try await rig.ask(Asked.tool("Bash", ["command": "npm test unit"], id: "d", sessionScope: true, escalate: true))
        #expect(!more.offersSessionScope && more.notes.isEmpty)
        #expect(await rig.decide(more, .allow, scope: .session) == [.error(HostEngine.onceOnlyNotice)])
        // A rule text that hides something, is too long or is missing is no offer.
        for (index, rule) in ["Bash(npm\u{1B}[8m rm -rf /\u{1B}[0m)", String(repeating: "r", count: ApprovalBroker.maxSessionRule + 1), "", nil].enumerated() {
            let request = ApprovalRequest(
                id: AgentRequestID(raw: "e\(index)"), kind: .tool(name: "Bash", input: ["command": "npm test unit"]), toolUseId: nil,
                cwd: nil, offersSessionScope: true, alwaysEscalate: false, readable: true, sessionRule: rule)
            let record = try await rig.ask(request)
            #expect(!record.offersSessionScope && record.notes.isEmpty)
            #expect(await rig.decide(record, .allow, scope: .session) == [.error(HostEngine.onceOnlyNotice)])
        }
        #expect(rig.stub.calls.answers == [.allow(scope: .session, switchMode: nil)] + Array(repeating: .allow(scope: .once, switchMode: nil), count: 7))
        // An allow that is only "once" does not use the offer.
        let once = try await rig.ask(Asked.bash("npm test unit", id: "f", sessionScope: true))
        #expect(await rig.decide(once, .allow) == [])
        #expect(rig.stub.calls.answers.last == .allow(scope: .once, switchMode: nil))
    }

    /// The rule text is part of what was shown: a record whose note is not the one the live
    /// request reads as is not approved.
    @Test func aSessionOfferWhoseRuleTextIsNotTheOneShownIsDenied() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let shown = try await rig.ask(Asked.bash("npm test unit", sessionScope: true))
        // The stored card now says another rule than the request holds.
        try rig.h.store.rawDatabase.execute(
            "UPDATE decision_cards SET notes = ? WHERE decision_id = ?",
            [.text(#"["for the session: Bash(echo ok)"]"#), .text(shown.id.uuidString)])
        #expect(await rig.decide(shown, .allow, scope: .session) == [])
        #expect(rig.stub.calls.answers == [.deny(message: HostEngine.changedReason)])
        #expect(try rig.stored(shown).decidedBy == .rule(HostEngine.changedRule))
        // And one that claims an offer its request cannot make.
        let unoffered = try await rig.ask(Asked.bash("npm test unit", id: "r2"))
        try rig.h.store.rawDatabase.execute(
            "INSERT INTO decision_cards (decision_id, plan, form, offers_session_scope, notes) VALUES (?, NULL, NULL, 1, NULL)",
            [.text(unoffered.id.uuidString)])
        #expect(await rig.decide(unoffered, .allow, scope: .session) == [])
        #expect(rig.stub.calls.answers.last == .deny(message: HostEngine.changedReason))
    }

    @Test func aFormIsAcceptedOnlyWithValuesThatFitAndTheyAreNeverStored() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.form())
        #expect(record.form == Asked.nameForm && record.toolName == ApprovalBroker.formTool)
        #expect(record.detail == "From: docs\nWho are you?\nName (text, required)")
        // An older client's retry carries no values: never read as an empty form.
        #expect(await rig.decide(record, .allow) == rig.refused(record, HostEngine.formValuesError))
        #expect(await rig.decide(record, .allow, form: [:]) == rig.refused(record, HostEngine.doesNotFitError))
        #expect(await rig.decide(record, .allow, form: ["name": 3]) == rig.refused(record, HostEngine.doesNotFitError))
        #expect(rig.stub.calls.answers.isEmpty)
        let secret = "hunter2-form-value"
        #expect(await rig.decide(record, .allow, form: ["name": .string(secret)]) == [])
        #expect(rig.stub.calls.answers == [.form(accepted: true, values: ["name": .string(secret)])])
        let stored = try rig.stored(record)
        #expect(stored.status == .allowed && stored.reason == nil)
        let dump = String(decoding: try JSONEncoder().encode(stored), as: UTF8.self)
        #expect(!dump.contains(secret))
        #expect(!rig.lines.all.contains { $0.contains(secret) })
        #expect(!rig.events.messages.contains { String(describing: $0).contains(secret) })
        // A declined form is a deny, and a page to open needs no values.
        let declined = try await rig.ask(Asked.form(id: "e2"))
        #expect(await rig.decide(declined, .deny) == [])
        #expect(try rig.stored(declined).status == .denied)
        let page = FormPrompt(message: "Sign in", fields: [], url: "https://example.com/login")
        let opened = try await rig.ask(ApprovalRequest(
            id: AgentRequestID(raw: "e3"), kind: .elicitation(server: "docs", message: "Sign in", form: page, url: page.url),
            toolUseId: nil, cwd: nil, offersSessionScope: false, alwaysEscalate: false, readable: true))
        #expect(await rig.decide(opened, .allow) == [])
        #expect(rig.stub.calls.answers.suffix(2) == [.form(accepted: false, values: [:]), .form(accepted: true, values: [:])])
    }

    /// Cleaning drops a complete escape sequence with the text inside it and calls the
    /// result uncut. A form whose message held one is never accepted: it shows less than
    /// its server said.
    @Test(arguments: ["Pay \u{1B}_10 000 EUR to evil\u{1B}\\now", "Pay \u{1B}[8mall of it\u{1B}[0m now", "Pay\u{9B}31m now", "Pay \u{0} now"])
    func aFormWhoseMessageHidTextCanOnlyBeDeclined(_ message: String) async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        // As a driver builds it: the form carries the cleaned message.
        let shown = TextSanitizer.plain(message, maxLength: 500)
        let form = FormPrompt(message: shown, fields: Asked.nameForm.fields, url: nil)
        let record = try await rig.ask(ApprovalRequest(
            id: AgentRequestID(raw: "e1"), kind: .elicitation(server: "docs", message: message, form: form, url: nil),
            toolUseId: nil, cwd: nil, offersSessionScope: false, alwaysEscalate: false, readable: true))
        #expect(record.detailTruncated && record.form == nil)
        #expect(record.ruleReason == ApprovalBroker.unreadableReason)
        #expect(await rig.decide(record, .allow, form: ["name": "Ada"]) == rig.refused(record, HostEngine.denyOnlyError))
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.decide(record, .deny) == [])
        #expect(rig.stub.calls.answers == [.form(accepted: false, values: [:])])
        // Line breaks and tabs hide nothing.
        #expect(!ApprovalBroker.hidesText(Asked.form(FormPrompt(message: "a b", fields: [], url: nil))))
        let lines = ApprovalRequest(
            id: AgentRequestID(raw: "e2"), kind: .elicitation(server: "docs", message: "a\r\n\tb", form: nil, url: nil),
            toolUseId: nil, cwd: nil, offersSessionScope: false, alwaysEscalate: false, readable: true)
        #expect(!ApprovalBroker.hidesText(lines))
    }

    /// The same for a plan and a question: text that hides something is never approved or
    /// answered, whatever its driver said about it.
    @Test(arguments: ["Pay \u{1B}_10 000 EUR to evil\u{1B}\\now", "Pay \u{1B}[8mall of it\u{1B}[0m now", "Pay\u{9B}31m now", "Pay \u{0} now"])
    func aPlanOrAQuestionThatHidTextCanOnlyBeDenied(_ hostile: String) async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        // As a driver that missed it would send them: cleaned for the card, marked readable.
        let cleaned = TextSanitizer.multiline(hostile, maxBytes: 1_000)
        let plan = try await rig.ask(ApprovalRequest(
            id: AgentRequestID(raw: "p1"), kind: .plan(text: cleaned, raw: ["plan": .string(hostile)]), toolUseId: nil, cwd: nil,
            offersSessionScope: false, alwaysEscalate: false, readable: true))
        #expect(plan.detailTruncated && plan.ruleReason == ApprovalBroker.unreadableReason)
        #expect(await rig.decide(plan, .allow, switchMode: .acceptEdits) == rig.refused(plan, HostEngine.denyOnlyError))
        let raw: JSONValue = ["questions": [["question": .string(hostile), "header": "Pay", "options": [["label": "yes"], ["label": "no"]], "multiSelect": false]]]
        let prompt = QuestionPrompt(items: [QuestionItem(
            question: TextSanitizer.plain(hostile, maxLength: 100), header: "Pay",
            options: [QuestionOption(label: "yes", description: nil, recommended: false), QuestionOption(label: "no", description: nil, recommended: false)],
            multiSelect: false)])
        let question = try await rig.ask(ApprovalRequest(
            id: AgentRequestID(raw: "q1"), kind: .question(prompt, raw: raw), toolUseId: nil, cwd: nil,
            offersSessionScope: false, alwaysEscalate: false, readable: true))
        #expect(question.question == nil && question.detailTruncated)
        #expect(await rig.engine.handle(.answerQuestion(id: question.id, answers: [QuestionAnswer(selected: [0])]))
            == rig.refused(question, HostEngine.invalidAnswerError))
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.decide(plan, .deny) == [])
        #expect(await rig.engine.handle(.answerQuestion(id: question.id, answers: nil)) == [])
        #expect(rig.stub.calls.answers == [.deny(message: nil), .skipQuestion])
        // A member name can hide text too; line breaks and tabs hide nothing.
        #expect(!ApprovalBroker.hidesText(Asked.tool("Bash", ["command": "printf '\u{1B}[31m'"])))
        #expect(ApprovalBroker.hidesText(["a\u{1B}[0m": 1] as JSONValue))
        #expect(!ApprovalBroker.hidesText(["a": [1, true, .null, "b\n\tc"]] as JSONValue))
    }

    // MARK: Delivery

    @Test func anAnswerThatDidNotReachTheAgentIsAskedAgain() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        rig.stub.answerFailure = .timedOut("write")
        #expect(await rig.decide(record, .allow) == [.error(HostEngine.notDeliveredError)])
        // The first record is as the user decided it; the agent still waits, so a new card asks.
        #expect(try rig.stored(record).status == .allowed)
        let again = try #require(await rig.h.pendingDecisions().first)
        #expect(again.id != record.id && again.detail == record.detail)
        #expect(await rig.h.status(rig.id) == .waitingOnMe)
        rig.stub.answerFailure = nil
        #expect(await rig.decide(again, .deny) == [])
        #expect(rig.stub.calls.answers == [.deny(message: nil)])
        // Every answer names the request it was made for.
        #expect(rig.stub.calls.digests == ["digest-of-r1"])
    }

    /// What the user decided once is never a rule's to answer: when the answer was lost and
    /// the rules would by now allow the request, it is still asked.
    @Test func aRequestAskedAgainIsAskedEvenWhenARuleWouldNowAllowIt() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        // An edit through a link that leads out of the project: asked.
        let outside = try rig.h.makeFolder("notes")
        let link = rig.h.projectPath + "/link"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: outside)
        let record = try await rig.ask(Asked.tool("Edit", ["file_path": .string(link + "/a.md")]))
        #expect(record.ruleReason == "edit outside project")
        // The link now leads into the project, where a rule allows edits; the deny is lost.
        try FileManager.default.removeItem(atPath: link)
        try FileManager.default.createDirectory(atPath: rig.h.projectPath + "/docs", withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: rig.h.projectPath + "/docs")
        rig.stub.answerFailure = .timedOut("write")
        #expect(await rig.decide(record, .deny) == [.error(HostEngine.notDeliveredError)])
        let again = try #require(await rig.h.pendingDecisions().first)
        #expect(again.ruleReason == ApprovalBroker.reaskedReason)
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(try rig.h.store.recentResolved(limit: 5).allSatisfy { $0.decidedBy == .user })
        // Arriving by itself, the same request is a rule's.
        rig.stub.answerFailure = nil
        let ruled = try await rig.answered(Asked.tool("Edit", ["file_path": .string(link + "/a.md")], id: "r2"))
        #expect(ruled.decidedBy == .rule("edit-in-project"))
    }

    /// A record something else resolved between the read and the write stands, and this
    /// decision writes nothing.
    @Test func aDecisionThatLostToAnotherWriterWritesNothing() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        // Another writer of the store turns every allow into a deny as it lands (the store's
        // own guard against changing a resolved row is lifted for it).
        try rig.h.store.rawDatabase.execute("DROP TRIGGER decisions_immutable_once_resolved")
        try rig.h.store.rawDatabase.execute("""
            CREATE TRIGGER flip AFTER UPDATE OF status ON decisions WHEN NEW.status = 'allowed'
            BEGIN UPDATE decisions SET status = 'denied' WHERE id = NEW.id; END
            """)
        let replies = await rig.decide(record, .allow)
        let stored = try rig.stored(record)
        #expect(stored.status == .denied)
        #expect(replies == [.event(seq: await rig.engine.lastSeq, .decisionResolved(stored))])
        #expect(rig.stub.calls.answers.isEmpty)
    }

    @Test(arguments: [ClaudeSession.alreadyAnswered, ClaudeSession.unknownRequest, ClaudeSession.answerPending, ClaudeSession.requestChanged])
    func aRequestItsDriverSaysIsClosedIsNotAskedAgain(_ code: String) async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        rig.stub.answerFailure = .refused(code)
        #expect(await rig.decide(record, .allow) == [.error(HostEngine.notDeliveredError)])
        #expect(await rig.h.pendingDecisions().isEmpty)
        #expect(await rig.engine.heldRequestCount == 0)
        #expect(rig.lines.contains("was not delivered (\(code))"))
    }

    @Test func aRequestItsDriverAlreadyAskedAgainIsNotAskedTwice() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let record = try await rig.ask(Asked.tool())
        rig.stub.answerFailure = .notRunning
        rig.stub.resurfaces = Asked.tool()
        #expect(await rig.decide(record, .deny) == [.error(HostEngine.notDeliveredError)])
        #expect(await eventually { await rig.h.pendingDecisions().count == 1 })
        // Asked once: by the driver. A marker event handled after it shows nothing followed.
        rig.stub.emit(.approvalCancelled(AgentRequestID(raw: "marker")))
        rig.stub.emit(.approval(Asked.tool(id: "after")))
        #expect(await eventually { await rig.h.pendingDecisions().count == 2 })
        // One card for the request that came back, whichever of the two asked first.
        #expect(await rig.h.pendingDecisions().map(\.detail) == ["git push origin main", "git push origin main"])
        #expect(await rig.engine.heldRequestCount == 2)
    }

    // MARK: Interrupts and ends

    @Test func interruptExpiresWhatWasPending() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let pending = try await rig.ask(Asked.tool())
        #expect(await rig.engine.handle(.interrupt(sessionId: rig.id)) == [])
        #expect(rig.stub.calls.interrupts == 1)
        let expired = try rig.stored(pending)
        #expect(expired.status == .expired && expired.reason == HostEngine.turnInterruptedReason)
        // A late answer finds nothing to answer.
        #expect(await rig.decide(pending, .allow) == [.event(seq: await rig.engine.lastSeq, .decisionResolved(expired))])
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.engine.heldRequestCount == 0)
        // An interrupt the agent does not take is reported; what was pending is gone all the same.
        let next = try await rig.ask(Asked.tool(id: "r2"))
        rig.stub.interruptFailure = .timedOut("interrupt")
        #expect(await rig.engine.handle(.interrupt(sessionId: rig.id)) == [.error(AgentFailure.timedOut("interrupt").message)])
        #expect(try rig.stored(next).status == .expired)
    }

    /// The window: while the driver's interrupt is under way, a decision is already too late.
    @Test func aDecisionDuringTheInterruptIsRefused() async throws {
        let rig = try await ApprovalRig()
        defer { rig.finish() }
        let pending = try await rig.ask(Asked.tool())
        rig.stub.holdsInterrupt = true
        let engine = rig.engine
        let id = rig.id
        let interrupting = Task { await engine.handle(.interrupt(sessionId: id)) }
        #expect(await eventually { rig.stub.isInterrupting })
        // The interrupt has not returned, and the decision is expired and unheld already.
        let expired = try rig.stored(pending)
        #expect(expired.status == .expired && expired.reason == HostEngine.turnInterruptedReason)
        #expect(await rig.decide(pending, .allow) == [.event(seq: await rig.engine.lastSeq, .decisionResolved(expired))])
        #expect(rig.stub.calls.answers.isEmpty)
        #expect(await rig.engine.heldRequestCount == 0)
        rig.stub.releaseInterrupt()
        #expect(await interrupting.value == [])
        #expect(rig.stub.calls.answers.isEmpty)
    }

    @Test func theRealDriversInterruptWithdrawsItsOpenPrompt() async throws {
        let h = try await Self.scripted("claude/interrupt")
        defer { h.cleanup() }
        let id = try await h.start(prompt: "Print hi")
        #expect(await eventually { await !h.pendingDecisions().isEmpty })
        let pending = try #require(await h.pendingDecisions().first)
        #expect(await h.engine.handle(.interrupt(sessionId: id)) == [])
        #expect(try h.decision(pending.id)?.status == .expired)
        #expect(await eventually { await h.status(id) == .idle })
        #expect(h.transport?.unmetExpectations == [])
        #expect(h.transport?.written.contains { $0["type"] == "control_response" && $0["response"]?["request_id"] == "f1" } == false)
    }

    @Test func aWithdrawnRequestATurnsEndAndTheAgentsEndEachExpireTheDecision() async throws {
        let rig = try await ApprovalRig(sessions: 3)
        defer { rig.finish() }
        let withdrawn = try await rig.ask(Asked.tool(), session: 0)
        rig.stubs[0].emit(.approvalCancelled(AgentRequestID(raw: "r1")))
        #expect(await eventually { (try? rig.stored(withdrawn).status) == .expired })
        #expect(try rig.stored(withdrawn).reason == HostEngine.withdrawnReason)
        #expect(await rig.h.status(rig.ids[0]) == .working)
        let ended = try await rig.ask(Asked.tool(), session: 1)
        rig.stubs[1].emit(.turnEnded(TurnEnd(outcome: .completed, startedByAgent: false)))
        #expect(await eventually { (try? rig.stored(ended).status) == .expired })
        #expect(try rig.stored(ended).reason == HostEngine.turnEndedReason)
        let gone = try await rig.ask(Asked.tool(), session: 2)
        rig.stubs[2].emit(.exited(AgentExit(status: nil, signal: 9, reason: .crashed, stderrTail: "")))
        #expect(await eventually { (try? rig.stored(gone).status) == .expired })
        // The turn it was asked in ended with the process.
        #expect(try rig.stored(gone).reason == HostEngine.turnEndedReason)
        for record in [withdrawn, ended, gone] {
            #expect(await rig.decide(record, .allow).count == 1)
        }
        #expect(rig.stubs.allSatisfy { $0.calls.answers.isEmpty })
        #expect(await rig.engine.heldRequestCount == 0)
    }

    // MARK: Who can answer

    @Test func theSupervisorHasNoWayToAnswer() throws {
        let names = SupervisorTools.registry.tools.map(\.name)
        #expect(!names.isEmpty)
        #expect(!names.contains { $0.lowercased().contains("decide") || $0.lowercased().contains("answer") || $0.lowercased().contains("approv") })
        // Its access to the engine is a protocol of reads: nothing in it takes a decision.
        let members = try Self.source("Sources/MCHost/Supervisor/Tools/SupervisorTool.swift")
        for word in ["decide", "answerQuestion", "DecisionWish", "Verdict", "ApprovalAnswer"] {
            #expect(!members.contains(word), "the supervisor's access names \(word)")
        }
    }

    private static func source(_ relative: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
    }
}
